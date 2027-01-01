import Foundation
import MaiCore
import MaiMarkdown

#if canImport(Android)
  import Android
#elseif canImport(Musl)
  import Musl
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

/// Everything the REPL prints goes through here, so a streamed reply, a tool
/// line, and a block from a child agent are written one at a time and never
/// interleave.
///
/// The top-level agent streams as it always has. Children are different: each
/// one's text is collected until a natural boundary — a tool call, the next
/// model turn, the end of the run — and then printed as one block, every line
/// prefixed with the child's pid (`agent#3`), so two children working at once
/// stay readable and the prefix says who said what.
actor TerminalWriter {
  enum OutputMode: Sendable {
    case normal, progress, quiet
  }

  private let showsThinking: Bool
  private var thinkingDisplay = ConfiguredTerminalUI().thinking
  private var thinkingPreview = ThinkingPreview()
  private var thinkingActive = false
  private var thinkingPanelReserved = false
  private var lastThinkingDraw = Date.distantPast
  private var thinkingDrawTask: Task<Void, Never>?
  private var childReasoning: [AgentPID: String] = [:]
  private var wroteRootDelta = false
  private var streamedReplyBlocks: Set<Int> = []
  private var rootLineOpen = false
  nonisolated let outputMode: OutputMode
  private var progress: Bool { outputMode == .progress }
  private var progressLineOpen = false
  /// When set, output is collected for another surface instead of hitting the tty.
  private let capturesOutput: Bool
  private var captured: [String] = []
  /// Styles assistant markdown when set; nil prints replies verbatim.
  private var markdown: MarkdownTerminalRenderer?
  private var outputEndedLine = true
  private var tools = ConfiguredTerminalUI().tools
  /// Compact calls are printed once their outcome is known. Scope IDs by run
  /// because different agents can issue the same provider-generated call ID.
  private var compactToolCalls: [UUID: [String: (text: String, display: ToolCallDisplay, call: ToolCall)]] = [:]
  private var iconToolCalls: [UUID: Set<String>] = [:]
  private var iconLinePrefix: String?
  private var bufferToolCalls: [UUID: [String: Int]] = [:]
  private var ui = ConfiguredTerminalUI()
  private var subagentOutput = ConfiguredTerminalUI().subagentOutput
  /// Last requested title. A first empty value leaves the shell's title alone.
  private var terminalTitle: String?
  private var redactor: ContentRedactor?
  private let colorsStatus: Bool
  /// Whether stdout is a color terminal, for command output painted inline.
  private let colorsOutput: Bool
  /// ANSI control sequences are useful on a tty even when colors are disabled.
  private let terminalOutput: Bool
  /// The persistent screen, when the REPL runs on a terminal. Output written
  /// through it lands above the prompt instead of on top of it.
  private var screen: TerminalScreen?
  private var supervisor: AgentSupervisor?
  private var rootDestination: String?
  /// Text each child has streamed since its last block boundary.
  private var childText: [AgentPID: String] = [:]
  private var childPaths: [AgentPID: String] = [:]
  private var childToolCalls: [AgentPID: Int] = [:]
  private var childTokens: [AgentPID: Int] = [:]
  /// The usage of each child's call in progress; it joins `childTokens` when
  /// the next call starts, so a provider announcing usage more than once per
  /// call cannot inflate the count.
  private var childCallTokens: [AgentPID: Int] = [:]
  /// Children whose end has been printed, so a supervisor notice does not
  /// repeat what the run's own event already said.
  private var childrenEnded: Set<AgentPID> = []
  private var conversationWriters: [AgentPID: TerminalWriter] = [:]
  private var voiceProcess: AgentPID?
  private var voiceOutput: TerminalWriter?
  private var conversationConfigured = false
  private var replyOwner: String?

  func setVoiceProcess(_ pid: AgentPID?, parent: String? = nil) {
    voiceProcess = pid
    voiceOutput = nil
    if let pid, let parent { screen?.setVoiceConversation("agent:\(pid.rawValue)", parent: parent) }
  }

  func voiceInput(_ text: String, pid: AgentPID) {
    if let screen, screen.isBufferMode {
      TerminalConversationScope.$id.withValue("agent:\(pid.rawValue)") {
        userMessage(text)
      }
      guard let destination = screen.voiceOutputDestination else { return }
      TerminalConversationScope.$id.withValue(destination) {
        userMessage(text, prompt: "voice#\(pid.rawValue) you: ")
      }
    } else {
      userMessage(text, prompt: "voice#\(pid.rawValue) you: ")
    }
  }

  private let endpoints: ProviderBaseURLStore?

  init(
    capturesOutput: Bool = false, outputMode: OutputMode = .normal, showsThinking: Bool = true,
    endpoints: ProviderBaseURLStore? = nil
  ) {
    self.endpoints = endpoints
    self.capturesOutput = capturesOutput
    self.outputMode = capturesOutput ? .normal : outputMode
    self.showsThinking = showsThinking
    let environment = ProcessInfo.processInfo.environment
    let noColor = environment["NO_COLOR"] != nil || environment["TERM"] == "dumb"
    colorsStatus = !capturesOutput && isatty(STDERR_FILENO) != 0 && !noColor
    terminalOutput = !capturesOutput && isatty(STDOUT_FILENO) != 0
    colorsOutput = terminalOutput && !noColor
  }

  /// True when `paint` will add color: output goes to a color terminal rather
  /// than a pipe or captured command output.
  private var showsMeters: Bool {
    terminalOutput && REPLRedirection.current == nil && ui.meters != .off
  }

  func indexProgress() -> (@Sendable (Int, Int) -> Void)? {
    guard showsMeters, let screen, screen.isBufferMode else { return nil }
    let id = UUID()
    return { [weak screen] done, total in
      screen?.updateIndexProgress(id: id, done: done, total: total)
    }
  }

  func metered(_ label: String, used: Double?, remaining: Bool = false) -> String {
    guard showsMeters, let used, used.isFinite else { return label }
    let width = ui.meters.width(available: outputColumns - TerminalLineEditor.displayWidth(of: label) - 2)
    guard width > 0 else { return label }
    let pressure = remaining ? 1 - used : used
    let role: TerminalThemeStyle = pressure >= 0.95 ? .errorForeground
      : pressure >= 0.8 ? .warningForeground : .successForeground
    return label + " " + paint(ui.meterStyle.bar(used, width: width), role: role)
  }

  func quotaReport(_ status: MaiProviderStatus, provider: String, now: Date) -> String {
    guard showsMeters else { return status.summary(now: now, providerLabel: provider) }
    return status.summary(now: now, providerLabel: provider) { label, fraction in
      self.metered(label, used: fraction, remaining: true)
    }
  }

  func tokenSplit(input: Int, output: Int) -> String {
    guard showsMeters, input + output > 0 else { return "" }
    let left = "input \(ModelUsageFormat.count(input))"
    let right = "\(ModelUsageFormat.count(output)) output"
    let width = ui.meters.width(available: outputColumns - left.count - right.count - 3, preferred: 24)
    guard width > 0 else { return "" }
    let split = Int((Double(width) * Double(input) / Double(input + output)).rounded())
    let bar = paint(ui.meterStyle.bar(1, width: split), role: .infoForeground)
      + paint(ui.meterStyle.bar(0, width: width - split), role: .successForeground)
    return "\n\(left) \(bar) \(right)"
  }

  var paintsOutput: Bool { colorsOutput && REPLRedirection.current == nil }

  var outputColumns: Int {
    terminalOutput && REPLRedirection.current == nil ? TerminalLineEditor.terminalColumns() : 160
  }

  /// Styles a piece of stdout text, or returns it untouched where
  /// escapes would show as noise.
  func paint(_ text: String, color: String? = nil, role: TerminalThemeStyle? = nil, bold: Bool = false) -> String {
    guard paintsOutput else { return text }
    let codes = [bold ? "1" : nil, (role.map { $0.value(in: ui) } ?? color).flatMap(TerminalLineEditor.foregroundColorCode)]
      .compactMap { $0 }
    let annotation = retainsThemeStyles ? role?.marker ?? "" : ""
    guard !codes.isEmpty || !annotation.isEmpty else { return text }
    let style = codes.isEmpty ? "" : "\u{1B}[\(codes.joined(separator: ";"))m"
    return style + annotation + text + "\u{1B}[0m"
  }

  func paintHeading(_ text: String) -> String {
    paint(text, role: .infoForeground, bold: true)
  }

  func toolModeBadge(_ mode: AgentToolMode) -> String {
    let symbol = mode == .disabled ? "○" : mode == .hidden ? "◐" : "●"
    let role: TerminalThemeStyle = mode == .disabled ? .errorForeground
      : mode == .hidden ? .warningForeground : .successForeground
    return paint("[\(symbol) \(mode.rawValue)]", role: role, bold: true)
  }

  func toolGroupBadge(_ summary: AgentToolModeSummary) -> String {
    if summary.enabled == 0 {
      return paint("[○ disabled]", role: .errorForeground, bold: true)
    }
    if summary.disabled > 0 {
      return paint("[◐ mixed]", role: .warningForeground, bold: true)
    }
    if summary.hidden == summary.total {
      return paint("[◐ hidden]", role: .warningForeground, bold: true)
    }
    return paint("[● enabled]", role: .successForeground, bold: true)
  }

  func drainCaptured() -> String {
    let text = captured.joined()
    captured.removeAll()
    return text
  }

  func attach(screen: TerminalScreen?, supervisor: AgentSupervisor? = nil) {
    self.supervisor = supervisor
    self.screen = capturesOutput ? nil : screen
    self.screen?.configureMarkdown(markdown)
  }

  func checkpointSupervisor() -> AgentSupervisor? { supervisor }

  func releaseProcess(_ pid: AgentPID, removing: Bool) {
    conversationWriters[pid] = nil
    childText[pid] = nil
    childReasoning[pid] = nil
    childPaths[pid] = nil
    childToolCalls[pid] = nil
    childTokens[pid] = nil
    childCallTokens[pid] = nil
    childrenEnded.remove(pid)
    screen?.releaseConversation(for: pid, removing: removing)
  }

  func clearScreen() {
    guard terminalOutput, REPLRedirection.current == nil else { return }
    if let screen {
      screen.clearScreen(clearOutput: true)
    } else {
      FileHandle.standardOutput.write(Data("\u{1B}[2J\u{1B}[H".utf8))
    }
    outputEndedLine = true
  }

  /// Installs the renderer for replies. Captured output stays verbatim because
  /// it is shown by surfaces that do not interpret escape sequences.
  func configureMarkdown(_ renderer: MarkdownTerminalRenderer?) {
    var renderer = renderer
    renderer?.options.tableBorders = ui.tableBorders
    renderer?.options.meters = terminalOutput ? ui.meters : .off
    renderer?.options.meterStyle = ui.meterStyle
    renderer?.theme.boldColor = TerminalLineEditor.foregroundColorCode(ui.boldForeground) ?? ""
    renderer?.theme.italicColor = TerminalLineEditor.foregroundColorCode(ui.italicForeground) ?? ""
    renderer?.theme.colorOverrides = Dictionary(
      uniqueKeysWithValues: [
        ("90", ui.thinkingForeground), ("32", ui.toolCallForeground),
        ("92", ui.toolCallForeground), ("93", ui.warningForeground),
        ("94", ui.infoForeground), ("95", ui.promptForeground),
        ("96", ui.diffHeaderForeground), ("34", ui.infoForeground),
        ("36", ui.infoForeground),
      ].map { ($0.0, TerminalLineEditor.foregroundColorCode($0.1) ?? "") })
    markdown = capturesOutput ? nil : renderer
    screen?.configureMarkdown(markdown)
  }

  func configureTools(_ display: ToolResultDisplay) {
    if tools != display { finishIconLine() }
    tools = display
    screen?.configureTools(display)
  }

  func configureColors(_ ui: ConfiguredTerminalUI) {
    guard self.ui != ui else { return }
    self.ui = ui
    configureMarkdown(markdown)
  }

  func configureSubagentOutput(_ level: SubagentOutputLevel) {
    subagentOutput = level
  }

  func configureRedactor(_ redactor: ContentRedactor?) {
    self.redactor = redactor
  }

  func configureThinking(_ mode: ThinkingDisplay) {
    guard mode != thinkingDisplay else { return }
    TerminalConversationScope.$id.withValue(rootDestination) { finishThinking() }
    thinkingDisplay = mode
  }

  /// Sets the terminal/tab title with OSC 0. Control characters are removed
  /// so a user-supplied label cannot inject another ANSI command.
  func configureTerminalTitle(_ title: String) {
    let safe = String(title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard safe != terminalTitle else { return }
    let previous = terminalTitle
    terminalTitle = safe
    guard terminalOutput, !safe.isEmpty || previous?.isEmpty == false else { return }
    let sequence = "\u{1B}]0;\(safe)\u{7}"
    if let screen {
      screen.emitControlSequence(sequence)
    } else {
      FileHandle.standardOutput.write(Data(sequence.utf8))
    }
  }

  var markdownRenderer: MarkdownTerminalRenderer? {
    REPLRedirection.current == nil ? markdown : nil
  }

  /// Renders a complete text the way replies are rendered.
  func render(_ text: String) -> String {
    markdownRenderer?.render(text) ?? text
  }

  func renderTodoList(_ list: AgentTodoList) -> String {
    render(list.listing)
  }

  func resetResponse() {
    finishIconLine()
    finishThinking()
    wroteRootDelta = false
    streamedReplyBlocks.removeAll()
    rootLineOpen = false
    markdown?.reset()
  }

  func chatOutput(redactor: ContentRedactor?) async -> TerminalWriter {
    let output = TerminalWriter(outputMode: outputMode, showsThinking: showsThinking)
    await output.configureConversation(screen: screen, ui: ui, markdown: markdown, redactor: redactor)
    return output
  }

  func consumeChat(_ event: AgentEvent, output: TerminalWriter, redactor: ContentRedactor?) async {
    let context = event.terminalContext
    switch event {
    case .childStarted, .childQueued, .childFinished:
      await consume(event, redactor: redactor)
      return
    default: break
    }
    guard context.depth == 0 else {
      await consume(event, redactor: redactor)
      return
    }
    let destination = screen?.conversationID(for: context)
    if case .started = event, let destination { screen?.activateConversation(destination) }
    await output.consumeConversation(
      event, destination: destination, screen: screen, ui: ui, markdown: markdown, redactor: redactor)
  }

  func consume(
    _ event: AgentEvent, redactor: ContentRedactor? = nil, oneShotRuntime: AgentRuntime? = nil
  ) async {
    // Streamed text can belong to a turn that ends in a tool call.
    if outputMode == .quiet {
      guard case .finished(let context, _) = event, context.depth == 0 else { return }
    }
    if let oneShotRuntime, case .started(let context, let provider) = event,
      context.depth == 0, let pid = context.pid
    {
      let selection = await oneShotRuntime.activeSelection(for: pid)
      let model = selection?.model ?? ""
      let id = (selection?.provider ?? provider.id).rawValue
      let label = endpoints?.overrideLabel(for: id) ?? id
      let identity = "Using: \(context.agentID)@\(label)::\(model.isEmpty ? "default" : model)"
      status(MaiCLI.visibleUITitle(identity), color: .infoForeground)
    }
    let redactor = redactor ?? self.redactor
    let context = event.terminalContext
    // Resolve ancestry before buffer mode routes each conversation to its own writer.
    var childPath: String?
    switch event {
    case .childStarted(_, let child), .childQueued(_, let child):
      if let pid = child.pid {
        let parent = context.pid.flatMap { childPaths[$0] } ?? "/root"
        let name = child.agentID == "\(context.agentID).worker" ? "worker" : child.agentID
        childPath = parent + "/" + name.replacingOccurrences(of: "/", with: "∕")
        childPaths[pid] = childPath
      }
    default: break
    }
    let destination = screen?.conversationID(for: context)
    if let voiceProcess, context.pid == voiceProcess, context.depth > 0, screen?.isBufferMode != true {
      if voiceOutput == nil { voiceOutput = TerminalWriter(outputMode: outputMode, showsThinking: showsThinking) }
      await voiceOutput?.consumeConversation(
        event.terminalForegroundEvent, destination: nil, screen: screen,
        ui: ui, markdown: markdown, redactor: redactor, childPath: childPath)
      return
    }
    if case .started = event, let destination { screen?.activateConversation(destination) }
    if context.depth == 0 { rootDestination = destination }
    if let screen, screen.isBufferMode, context.depth > 0,
      let pid = context.pid, REPLRedirection.current == nil
    {
      if case .modelStarted = event, let supervisor, let destination, !screen.hasConversation(destination) {
        let messages = await supervisor.transcript(pid)
        screen.seedConversation(destination, messages: redactor?.unredact(messages) ?? messages)
      }
      let writer: TerminalWriter
      if let existing = conversationWriters[pid] { writer = existing }
      else {
        writer = TerminalWriter(outputMode: outputMode, showsThinking: showsThinking)
        conversationWriters[pid] = writer
      }
      await writer.consumeConversation(
        event.terminalForegroundEvent, destination: destination, screen: screen,
        ui: ui, markdown: markdown, redactor: redactor, childPath: childPath)
      if let voiceProcess, context.pid == voiceProcess, let echo = screen.voiceOutputDestination {
        if voiceOutput == nil { voiceOutput = TerminalWriter(outputMode: outputMode, showsThinking: showsThinking) }
        await voiceOutput?.consumeConversation(
          event.terminalForegroundEvent, destination: echo, screen: screen,
          ui: ui, markdown: markdown, redactor: redactor, replyOwner: "voice:\(voiceProcess.rawValue)", childPath: childPath)
      }
      return
    }
    TerminalConversationScope.$id.withValue(destination) { consumeEvent(event, childPath: childPath) }
  }

  private func consumeConversation(
    _ event: AgentEvent, destination: String?, screen: TerminalScreen?,
    ui: ConfiguredTerminalUI, markdown: MarkdownTerminalRenderer?, redactor: ContentRedactor?,
    replyOwner: String? = nil, childPath: String? = nil
  ) {
    configureConversation(screen: screen, ui: ui, markdown: markdown, redactor: redactor)
    self.replyOwner = replyOwner
    TerminalConversationScope.$id.withValue(destination) {
      TerminalConversationScope.$replyOwner.withValue(replyOwner) {
        if case .started = event { resetResponse() }
        consumeEvent(event, childPath: childPath)
      }
    }
  }

  private func configureConversation(
    screen: TerminalScreen?, ui: ConfiguredTerminalUI, markdown: MarkdownTerminalRenderer?,
    redactor: ContentRedactor?
  ) {
    if !conversationConfigured {
      self.markdown = markdown.map { MarkdownTerminalRenderer(theme: $0.theme, options: $0.options) }
      conversationConfigured = true
    }
    self.screen = screen
    self.ui = ui
    if let theme = markdown?.theme { self.markdown?.theme = theme }
    self.redactor = redactor
    tools = ui.tools
    thinkingDisplay = ui.thinking
    subagentOutput = ui.subagentOutput
  }

  private func consumeEvent(_ event: AgentEvent, childPath: String?) {
    switch event {
    case .warning(let context, let message) where context.depth == 0:
      finishReply()
      closeRootLine()
      status("warning: \(message)", color: .warningForeground)
    case .modelStarted(let context, let turn) where context.depth == 0:
      if turn > 1 {
        finishActivityReply()
        closeRootLine()
      }
      if progress {
        status("[pmai] model turn \(turn)", color: .infoForeground)
      } else if showsThinkingPreview { showThinking("") }
    case .provider(let context, .reasoningDelta(let text)) where context.depth == 0:
      if !progress { showThinking(text) }
    case .provider(let context, .toolCallDelta) where context.depth == 0:
      finishThinking(keepPanel: true)
    case .provider(let context, .textDelta(let text)) where context.depth == 0:
      finishThinking(keepPanel: true)
      if progress {
        emit(text, to: .standardError, continuingProgress: true)
        if !text.isEmpty { progressLineOpen = !text.hasSuffix("\n") }
      } else {
        writeReply(text)
        rootLineOpen = true
      }
      if !text.isEmpty { wroteRootDelta = true }
    case .toolStarted(let context, let call) where context.depth == 0:
      finishThinking(keepPanel: true)
      finishActivityReply()
      closeRootLine()
      toolStarted(call, context: context)
    case .toolFinished(let context, let result) where context.depth == 0:
      toolFinished(result, context: context)
    case .toolUpdated(let context, let call) where context.depth == 0:
      toolStarted(call, context: context, updating: true)
    case .userMessage(let context, let message) where context.depth == 0:
      finishActivityReply()
      closeRootLine()
      userMessage(message.text, prompt: "[from queue] ", queuedMessageID: message.id)
    case .transcriptEdited(let context, let report) where context.depth == 0:
      finishReply()
      closeRootLine()
      status("✂ context: \(report.summary)", color: .infoForeground)
    case .compactionStarted(let context, let estimated) where context.depth == 0:
      finishReply()
      closeRootLine()
      status(
        "✂ context: \(ModelUsageFormat.tokens(estimated, estimated: true)), compacting…",
        color: .infoForeground)
    case .compactionFailed(let context, let message) where context.depth == 0:
      status("✂ context: compaction failed: \(message)", color: .errorForeground)
    case .retrying(let context, let attempt, let limit, let delay, let error)
    where context.depth == 0:
      finishActivityReply()
      closeRootLine()
      status(
        "↻ retry \(attempt)/\(limit) in \(ModelUsageFormat.duration(delay)): \(error)",
        color: .warningForeground)
    case .finished(let context, let result) where context.depth == 0:
      finishIconLine()
      compactToolCalls[context.runID] = nil
      iconToolCalls[context.runID] = nil
      bufferToolCalls[context.runID] = nil
      finishThinking()
      let responseText = redactor?.unredact(result.response.text) ?? result.response.text
      if wroteRootDelta && !progress {
        finishReply(messageID: result.response.id)
      } else if result.interruption == nil {
        writeReply(responseText)
        finishReply(messageID: result.response.id)
      }
      streamedReplyBlocks.removeAll()
      closeRootLine(force: true)
      if outputMode != .quiet, let notice = result.autoModelNotice {
        status("Auto model · \(notice)", color: .infoForeground)
      }
      if outputMode != .quiet, let notice = result.autoEffortNotice {
        status("Auto effort · \(notice)", color: .infoForeground)
      }
      if progress {
        status("[pmai] " + (result.interruption == nil ? "done" : "paused"), color: .infoForeground)
      }
    case .childStarted(let parent, let child), .childQueued(let parent, let child):
      guard let pid = child.pid else { return }
      childToolCalls[pid] = 0
      childTokens[pid] = 0
      childCallTokens[pid] = 0
      childText[pid] = nil
      childrenEnded.remove(pid)
      guard subagentOutput != .none else { return }
      let starter = parent.pid.map { child.depth > 1 ? " by agent#\($0.rawValue)" : "" } ?? ""
      let path = childPath ?? child.agentID
      if case .childQueued = event {
        childBlock(pid, "↳ \(path) queued\(starter): waiting for a free agent slot")
      } else {
        childBlock(pid, "↳ \(path) started\(starter)")
      }
    case .childFinished:
      // The child's own `finished` event already printed its answer.
      break
    case .warning(let context, let message):
      guard let pid = context.pid, subagentOutput != .none else { return }
      flushChildText(pid)
      childBlock(pid, "warning: \(message)", color: .warningForeground)
    case .modelStarted(let context, let turn):
      guard let pid = context.pid else { return }
      flushChildText(pid)
      childTokens[pid, default: 0] += childCallTokens[pid] ?? 0
      childCallTokens[pid] = 0
      guard subagentOutput == .stats else { return }
      var facts = ["turn \(turn)"]
      let tools = childToolCalls[pid] ?? 0
      if tools > 0 { facts.append("\(tools) tool\(tools == 1 ? "" : "s")") }
      if let tokens = childTokens[pid], tokens > 0 { facts.append(ModelUsageFormat.tokens(tokens)) }
      childBlock(pid, "· " + facts.joined(separator: " · "))
    case .provider(let context, .reasoningDelta(let text)):
      guard showsThinking, let pid = context.pid, subagentOutput == .all else { return }
      if childReasoning[pid] == nil { flushChildText(pid) }
      childReasoning[pid, default: ""] += text
      if thinkingDisplay != .full && screen == nil {
        childReasoning[pid] = ThinkingPreview.tail(childReasoning[pid] ?? "")
      }
    case .provider(let context, .textDelta(let text)):
      if let pid = context.pid { flushChildReasoning(pid) }
      guard let pid = context.pid, subagentOutput == .all else { return }
      childText[pid, default: ""] += text
    case .provider(let context, .usage(let usage)):
      guard let pid = context.pid else { return }
      childCallTokens[pid] = usage.totalTokens
    case .toolStarted(let context, let call):
      guard let pid = context.pid else { return }
      flushChildText(pid)
      childToolCalls[pid, default: 0] += 1
      guard progress || subagentOutput == .all || subagentOutput == .tools else { return }
      toolStarted(call, context: context)
    case .toolFinished(let context, let result):
      guard context.pid != nil, progress || subagentOutput == .all || subagentOutput == .tools else {
        compactToolCalls[context.runID]?[result.callID] = nil
        return
      }
      toolFinished(result, context: context)
    case .toolUpdated(let context, let call):
      guard context.pid != nil, progress || subagentOutput == .all || subagentOutput == .tools else { return }
      toolStarted(call, context: context, updating: true)
    case .userMessage(let context, let message):
      guard let pid = context.pid else { return }
      screen?.discardQueuedMessages { $0 == message.id }
      flushChildText(pid)
      guard subagentOutput != .none else { return }
      childBlock(pid, "⇐ [from queue]: \(message.text)", color: .promptForeground)
    case .transcriptEdited(let context, let report):
      guard let pid = context.pid else { return }
      flushChildText(pid)
      guard subagentOutput != .none else { return }
      childBlock(pid, "✂ context: \(report.summary)", color: .infoForeground)
    case .compactionStarted(let context, let estimated):
      guard let pid = context.pid else { return }
      flushChildText(pid)
      guard subagentOutput != .none else { return }
      childBlock(
        pid, "✂ context: \(ModelUsageFormat.tokens(estimated, estimated: true)), compacting…",
        color: .infoForeground)
    case .compactionFailed(let context, let message):
      guard let pid = context.pid, subagentOutput != .none else { return }
      childBlock(pid, "✂ context: compaction failed: \(message)", color: .errorForeground)
    case .retrying(let context, let attempt, let limit, let delay, let error):
      guard let pid = context.pid else { return }
      flushChildText(pid)
      guard subagentOutput != .none else { return }
      childBlock(
        pid, "↻ retry \(attempt)/\(limit) in \(ModelUsageFormat.duration(delay)): \(error)",
        color: .warningForeground)
    case .finished(let context, let result):
      compactToolCalls[context.runID] = nil
      iconToolCalls[context.runID] = nil
      bufferToolCalls[context.runID] = nil
      guard let pid = context.pid else { return }
      flushChildText(pid)
      childrenEnded.insert(pid)
      guard subagentOutput != .none else { return }
      if let notice = result.autoModelNotice {
        childBlock(pid, "Auto model · \(notice)", color: .infoForeground)
      }
      if let notice = result.autoEffortNotice {
        childBlock(pid, "Auto effort · \(notice)", color: .infoForeground)
      }
      if let interruption = result.interruption {
        childBlock(pid, "↲ stopped: \(interruption.summary)", color: .errorForeground)
        return
      }
      var facts: [String] = []
      if result.modelTurns > 0 {
        facts.append("\(result.modelTurns) turn\(result.modelTurns == 1 ? "" : "s")")
      }
      if result.toolCalls > 0 {
        facts.append("\(result.toolCalls) tool\(result.toolCalls == 1 ? "" : "s")")
      }
      if let usage = result.usage, usage.totalTokens > 0 {
        facts.append(ModelUsageFormat.tokens(usage.totalTokens, estimated: usage.isEstimated))
      }
      let summary = facts.isEmpty ? "" : " · " + facts.joined(separator: " · ")
      let answer = AgentProcessInfo.oneLine(
        redactor?.unredact(result.response.text) ?? result.response.text, limit: 120)
      let path = childPaths[pid].map { " · " + $0 } ?? ""
      childBlock(pid, "↲ done\(path)\(summary)" + (answer.isEmpty ? "" : ": \(answer)"))
    default:
      break
    }
  }

  /// A child ended without an answer — it failed or was stopped — which the
  /// run itself never reports, so the supervisor's notice is printed instead.
  func processEnded(_ info: AgentProcessInfo) {
    if let screen, screen.isBufferMode {
      guard info.state != .completed else { return }
      TerminalConversationScope.$id.withValue("agent:\(info.pid.rawValue)") {
        status("✗ \(info.state.shortLabel)" + (info.failure.map { ": \($0)" } ?? ""), color: .errorForeground)
      }
      return
    }
    compactToolCalls[info.runID] = nil
    iconToolCalls[info.runID] = nil
    guard info.depth > 0, !childrenEnded.contains(info.pid) else { return }
    childrenEnded.insert(info.pid)
    flushChildText(info.pid)
    guard subagentOutput != .none else { return }
    let reason = info.failure.map { ": \($0)" } ?? ""
    childBlock(info.pid, "✗ \(info.state.shortLabel)\(reason)", color: .errorForeground)
  }

  /// Prints what a tool call is waiting on, for the person to answer at the
  /// prompt whenever they get to it.
  func approvalRequest(_ request: ApprovalRequest) {
    finishReply()
    closeRootLine()
    if request.runLimitSummary != nil,
      let question = REPLModalPrompt.approval(request, id: UUID(), editing: false).question
    {
      status(question, color: .warningForeground)
      return
    }
    let who = request.run.depth > 0 ? request.run.pid.map { "agent#\($0.rawValue) " } ?? "" : ""
    let kind = request.tool.annotations.approval.rawValue
    let choices = "? answer " + REPLModalPrompt.approvalHelp(request) + "; slash commands remain available"
    status(
      """
      ? \(who)wants to run \(kind) tool '\(request.tool.name)'
      ? arguments: \(request.call.arguments.compactJSONString)
      \(choices)
      """,
      color: .warningForeground)
  }

  func recoverAfterError(_ error: any Error) {
    finishThinking()
    finishReply()
    closeRootLine()
    let message = redactor?.unredact(error.localizedDescription) ?? error.localizedDescription
    status("error: \(message)", color: .errorForeground)
    if let error = error as? ProviderPolicyError {
      if error.isBillingFailure {
        status("Automatic retries skipped for this billing error.", color: .warningForeground)
        return
      }
      status(
        error.code == "acp_prompt_failed"
          ? "Automatic retries skipped because the agent may already have executed tools."
          : "Automatic retries skipped for this policy rejection.",
        color: .warningForeground)
    }
  }

  func recoverAfterCancellation() {
    finishThinking()
    finishReply()
    closeRootLine()
    status("cancelled", color: .warningForeground)
  }

  func recoverConversation(_ pid: AgentPID, error: (any Error)?) async {
    let writer = conversationWriters[pid] ?? self
    await TerminalConversationScope.$id.withValue("agent:\(pid.rawValue)") {
      if let error { await writer.recoverAfterError(error) }
      else { await writer.recoverAfterCancellation() }
    }
  }

  func prompt(_ value: String) { write(value) }

  func queueUserMessage(_ text: String, to pid: AgentPID, supervisor: AgentSupervisor,
    label: String) async
  {
    let message = AgentMessage.user(text)
    // Register the preview before a running agent can drain the inbox.
    screen?.writeQueuedMessage(message, label: label)
    if await supervisor.post(message, to: pid) == nil {
      screen?.discardQueuedMessages { $0 == message.id }
    }
  }

  func updateQueuedMessage(_ message: AgentMessage) {
    screen?.updateQueuedMessage(message)
  }

  func showQueuedMessages(_ messages: [AgentMessage], destination: String? = nil) {
    TerminalConversationScope.$id.withValue(destination) {
      for message in messages where message.role == .user
        && AgentProcessTools.deliveredChildPID(of: message) == nil
      {
        userMessage(message.text, prompt: "[from queue] ", queuedMessageID: message.id)
      }
    }
  }

  private func disclosure(_ title: String, text: String, markdown: Bool = false) {
    finishIconLine()
    if REPLRedirection.current == nil,
      screen?.writeDisclosure(title: title, text: text, markdown: markdown) == true { return }
    let body = (markdown ? render(text) : text).components(separatedBy: "\n")
      .map { "│ " + $0 }.joined(separator: "\n")
    line("╭ \(title)\n\(body)\n╰─")
  }

  func btwResponse(_ text: String, pid: AgentPID, question: String) {
    let prompt = AgentProcessInfo.oneLine(TerminalListPicker.singleLine(question), limit: 80)
    let title = "🤖 /btw \(pid)" + (prompt.isEmpty ? "" : " · " + prompt)
    disclosure(title, text: text.trimmingCharacters(in: .whitespacesAndNewlines), markdown: true)
  }

  func agentNotices(_ processes: [AgentProcessInfo]) {
    guard !processes.isEmpty else { return }
    let lines = processes.map { process in
      let outcome: String
      let color: TerminalThemeStyle
      var summary = TerminalListPicker.singleLine(process.attention?.summary ?? "")
      switch process.attention {
      case .approval: outcome = "needs approval"; color = .warningForeground
      case .input: outcome = "waiting for input"; color = .warningForeground
      case .error: outcome = "✗ stopped"; color = .errorForeground
      case .finished:
        outcome = "✓ finished"
        color = .successForeground
        let heading = summary.prefix { $0 == "#" }
        if !heading.isEmpty, summary.dropFirst(heading.count).first == " " {
          summary = String(summary.dropFirst(heading.count + 1))
        }
        summary = MarkdownInlineParser.plainText(summary)
          .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
      case nil: outcome = "changed"; color = .infoForeground
      }
      let name = process.agentID.hasSuffix(".worker") ? "worker" : process.agentID
      let label = TerminalListPicker.singleLine(name)
      let detail = summary.isEmpty ? "" : " · " + summary
      return "\(process.pid) \(label) " + paint(outcome, role: color)
        + detail + "  ·  /job log \(process.pid.rawValue)"
    }
    disclosure("🤖 " + (lines.count == 1 ? "Agent update" : "\(lines.count) agent updates"),
      text: lines.joined(separator: "\n"))
  }

  enum Tone {
    case error, warning, success, info
  }

  func note(_ value: String, tone: Tone? = nil) {
    let color: TerminalThemeStyle?
    switch tone {
    case .error: color = .errorForeground
    case .warning: color = .warningForeground
    case .success: color = .successForeground
    case .info: color = .infoForeground
    case nil: color = nil
    }
    status(value, color: color)
  }

  func showReplyRating(_ rating: MessageRating, messageID: String) -> Bool {
    REPLRedirection.current == nil && screen?.showReplyRating(rating, messageID: messageID) == true
  }

  func reminderAlert(_ title: String, audible: Bool) {
    line("Reminder: \(title)", to: .standardError)
    if audible, terminalOutput { FileHandle.standardOutput.write(Data([7])) }
  }

  @TaskLocal static var dialogFeedback: (@Sendable (String) -> Void)?

  var interactiveBuffer: Bool {
    screen?.isBufferMode == true && !capturesOutput && REPLRedirection.current == nil
  }

  func confirmation(_ value: String) {
    if interactiveBuffer, let screen {
      if let feedback = Self.dialogFeedback {
        feedback(value)
        return
      }
      if screen.showNotification(value) { return }
    }
    line(value)
  }

  func line(_ value: String = "", to handle: FileHandle = .standardOutput) {
    finishIconLine()
    if capturesOutput {
      captured.append(value + "\n")
      return
    }
    if !value.isEmpty { Self.dialogFeedback?(value) }
    // CLI diagnostics consistently use these prefixes on stderr. Keep stdout
    // (including quoted tool/assistant text) untouched.
    var output = value
    if handle === FileHandle.standardError, colorsStatus {
      let color: TerminalThemeStyle? =
        value.hasPrefix("error:")
        ? .errorForeground
        : value.hasPrefix("warning:") ? .warningForeground : nil
      output = value.components(separatedBy: "\n").map {
        styled($0, foreground: color)
      }.joined(separator: "\n")
    }
    emit(output + "\n", to: handle)
    if handle === FileHandle.standardOutput { outputEndedLine = true }
  }

  /// Prints a complete command document without sharing the reply stream's
  /// parser. Retain Markdown on the screen for resize and rendering changes;
  /// pipes, captures, and disabled Markdown can use a plain-text alternative.
  func markdown(_ value: String, plainText: String? = nil) {
    guard let renderer = markdownRenderer else {
      line(plainText ?? value)
      return
    }
    finishReply()
    closeRootLine()
    let source = value.hasSuffix("\n") ? value : value + "\n"
    let rendered = renderer.render(source)
    if let screen {
      screen.writeMarkdown(source, rendered: rendered)
    } else {
      emit(rendered, to: .standardOutput)
    }
    outputEndedLine = true
  }

  /// Command tables share reply layout and remain reflowable in buffer mode.
  /// Captures, redirects and Markdown-off output still get aligned plain text.
  func table(_ table: MarkdownTable) {
    let plain = MarkdownTableLayout.lines(
      for: table,
      width: terminalOutput ? TerminalLineEditor.terminalColumns() : Int.max,
      unicode: MarkdownTerminalEnvironment.detect(ProcessInfo.processInfo.environment).unicode,
      borders: ui.tableBorders
    ).map { $0.map(\.text).joined() }.joined(separator: "\n")
    markdown(table.markdown, plainText: plain)
  }

  /// A completed shell filter's bytes, with no extra newline or styling.
  func rawOutput(_ data: Data, to handle: FileHandle = .standardOutput) {
    guard !data.isEmpty else { return }
    emit(String(decoding: data, as: UTF8.self), to: handle)
    if handle === FileHandle.standardOutput { outputEndedLine = data.last == 10 }
  }

  // MARK: - Tool output

  private func toolStarted(_ call: ToolCall, context: AgentEventContext, updating: Bool = false) {
    func showPurpose() {
      guard !updating, let purpose = call.displayPurpose else { return }
      if context.depth > 0, let pid = context.pid {
        childBlock(pid, purpose, color: .thinkingForeground)
      } else {
        status(purpose, color: .thinkingForeground)
      }
    }
    // Progress must announce a call before it finishes, even with compact/icon UI settings.
    if progress {
      showPurpose()
      let preview = ToolCallPreview.render(call, display: .truncate)
      compactToolCalls[context.runID, default: [:]][call.id] = (String(preview.dropFirst(2)), .truncate, call)
      toolStatus(preview, context: context, color: .toolCallForeground, background: .toolCallBackground,
        call: call)
      return
    }
    if let screen, screen.isBufferMode, REPLRedirection.current == nil {
      finishReply()
      closeRootLine()
      let prefix = context.depth > 0 ? context.pid.map { childPrefix($0) } ?? "" : ""
      let previous = updating ? bufferToolCalls[context.runID]?[call.id] : nil
      let block = screen.writeTool(call: call, result: nil, prefix: prefix, block: previous)
      bufferToolCalls[context.runID, default: [:]][call.id] = block
      return
    }
    if tools.isTransient { return }
    let preview = ToolCallPreview.render(call, display: ui.toolCalls)
    if tools == .icons {
      if updating { return }
      iconToolCalls[context.runID, default: []].insert(call.id)
      toolIcon(ToolIcon.emoji(for: call.name), context: context)
      return
    }
    showPurpose()
    if tools == .lines(0) {
      compactToolCalls[context.runID, default: [:]][call.id] = (String(preview.dropFirst(2)), ui.toolCalls, call)
      guard call.displayPurpose != nil, !updating else { return }
    }
    toolStatus(preview, context: context, color: .toolCallForeground, background: .toolCallBackground,
      truncate: ui.toolCalls == .truncate, call: call, calls: ui.toolCalls)
  }

  private func toolFinished(_ result: ToolResult, context: AgentEventContext) {
    if progress {
      let call = compactToolCalls[context.runID]?.removeValue(forKey: result.callID)
      if compactToolCalls[context.runID]?.isEmpty == true { compactToolCalls[context.runID] = nil }
      let marker = result.isError ? "✘" : "✔"
      toolStatus("\(marker) \(call?.text ?? result.callID)", context: context,
        color: result.isError ? .errorForeground : .toolCallForeground, background: .toolCallBackground,
        call: call?.call)
      if result.isError {
        toolStatus(
          ToolResultPreview.render(
            result, display: .lines(3),
            maxLineLength: previewWidth(for: context, display: .lines(3), result: result)),
          context: context,
          color: .errorForeground, background: .toolResultBackground)
      }
      return
    }
    let block = bufferToolCalls[context.runID]?.removeValue(forKey: result.callID)
    if bufferToolCalls[context.runID]?.isEmpty == true { bufferToolCalls[context.runID] = nil }
    if let screen, screen.isBufferMode, REPLRedirection.current == nil {
      finishReply()
      closeRootLine()
      let prefix = context.depth > 0 ? context.pid.map { childPrefix($0) } ?? "" : ""
      _ = screen.writeTool(call: nil, result: result, prefix: prefix, block: block)
      return
    }
    let call = compactToolCalls[context.runID]?.removeValue(forKey: result.callID)
    if compactToolCalls[context.runID]?.isEmpty == true {
      compactToolCalls[context.runID] = nil
    }
    let wasIcon = iconToolCalls[context.runID]?.remove(result.callID) != nil
    if iconToolCalls[context.runID]?.isEmpty == true { iconToolCalls[context.runID] = nil }
    if wasIcon || tools.isTransient { return }
    if tools == .icons {
      toolIcon(ToolIcon.emoji(for: ""), context: context)
      return
    }
    // Finish a compact call in the same format even if the display setting
    // changed while it ran. Some rejected calls arrive without a start event.
    if call != nil || tools == .lines(0) {
      let marker = result.isError ? "✘" : "✔"
      toolStatus(
        "\(marker) \(call?.text ?? (result.isError ? "error" : "done"))",
        context: context, color: result.isError ? .errorForeground : .toolCallForeground,
        background: .toolCallBackground, truncate: (call?.display ?? ui.toolCalls) == .truncate,
        call: call?.call, calls: call?.display ?? ui.toolCalls)
    } else {
      toolStatus(
        ToolResultPreview.render(
          result, display: tools,
          maxLineLength: previewWidth(for: context, display: tools, result: result)),
        context: context,
        color: result.isError ? .errorForeground : .toolResultForeground,
        background: .toolResultBackground, diff: true)
    }
  }

  /// Classic output wraps at the terminal width, so a preview clipped to it
  /// keeps one row per line instead of several. Captures and redirects keep the
  /// text intact because nothing there wraps it.
  private func previewWidth(for context: AgentEventContext, display: ToolResultDisplay,
    result: ToolResult) -> Int {
    guard terminalOutput, REPLRedirection.current == nil,
      ToolResultPreview.clipsToWidth(result, display: display)
    else { return .max }
    let prefix = context.depth > 0 ? context.pid.map { childLabel($0) } ?? "" : ""
    return max(1, TerminalLineEditor.terminalColumns() - TerminalLineEditor.displayWidth(of: prefix))
  }

  private func toolStatus(
    _ text: String, context: AgentEventContext, color: TerminalThemeStyle,
    background: TerminalThemeStyle, diff: Bool = false, truncate: Bool = false,
    call: ToolCall? = nil, calls: ToolCallDisplay = .truncate
  ) {
    let prefix = context.depth > 0 ? context.pid.map { childPrefix($0) } ?? "" : ""
    var text = truncate && terminalOutput && REPLRedirection.current == nil
      ? TerminalToolBlock.truncatedCall(text, width: TerminalLineEditor.terminalColumns(), prefix: prefix)
      : text
    if colorsStatus, let call {
      text = TerminalToolBlock.highlightedCall(text, call: call, display: calls, color: color) { role in
        TerminalThemeStyle.resolve(role.marker, ui: ui) + (retainsThemeStyles ? role.marker : "")
      }
    }
    if context.depth > 0, let pid = context.pid {
      childBlock(pid, text, color: color, background: background, diff: diff)
    } else {
      status(text, color: color, background: background, diff: diff)
    }
  }

  /// Keep consecutive classic-mode calls on a single live output line.
  private func toolIcon(_ icon: String, context: AgentEventContext) {
    let prefix = context.depth > 0 ? context.pid.map { childPrefix($0) } ?? "" : ""
    if iconLinePrefix != prefix { finishIconLine() }
    let text = (iconLinePrefix == nil ? prefix : "") + icon
    iconLinePrefix = prefix
    if capturesOutput { captured.append(text) }
    else { emit(text, to: .standardError, continuingIcons: true) }
  }

  private func finishIconLine() {
    guard iconLinePrefix != nil else { return }
    iconLinePrefix = nil
    if capturesOutput { captured.append("\n") }
    else { emit("\n", to: .standardError, continuingIcons: true) }
  }

  // MARK: - Child blocks

  private func flushChildReasoning(_ pid: AgentPID) {
    guard let text = childReasoning.removeValue(forKey: pid) else { return }
    if let screen, screen.isBufferMode, REPLRedirection.current == nil {
      finishReply()
      closeRootLine()
      let body = styledLines(text, color: .thinkingForeground, diff: false).map {
        childPrefix(pid) + (colorsStatus ? "\u{1B}[3m\($0)\u{1B}[23m" : $0)
      }.joined(separator: "\n")
      screen.appendThinkingBlock(body)
      return
    }
    let visible =
      thinkingDisplay == .full
      ? text
      : !thinkingDisplay.showsLiveText
        ? "Thinking…"
        : ThinkingPreview.lines(text, count: thinkingDisplay.lineCount, width: 70).joined(
          separator: "\n")
    childBlock(pid, visible, color: .thinkingForeground, italic: true)
  }

  private func flushChildText(_ pid: AgentPID) {
    flushChildReasoning(pid)
    guard let text = childText.removeValue(forKey: pid) else { return }
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var trimmed = lines
    while trimmed.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
      trimmed.removeLast()
    }
    while trimmed.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
      trimmed.removeFirst()
    }
    guard !trimmed.isEmpty else { return }
    childBlock(pid, trimmed.map { "│ " + $0 }.joined(separator: "\n"))
  }

  /// One block from one child: every line carries the pid, and the whole
  /// block is written in one go so nothing else lands in the middle of it.
  private func childBlock(
    _ pid: AgentPID, _ text: String, color: TerminalThemeStyle? = nil,
    background: TerminalThemeStyle? = nil, italic: Bool = false, diff: Bool = false
  ) {
    finishReply()
    closeRootLine()
    let prefix = childPrefix(pid)
    let body = styledLines(text, color: color, background: background, diff: diff).map { line in
      prefix + (italic && colorsStatus ? "\u{1B}[3m\(line)\u{1B}[23m" : line)
    }.joined(separator: "\n")
    emitStatus(body)
  }

  private func childLabel(_ pid: AgentPID) -> String { "🤖 agent#\(pid.rawValue) " }

  private func childPrefix(_ pid: AgentPID) -> String {
    let label = childLabel(pid)
    guard colorsStatus else { return label }
    return styled(label, foreground: Self.childColors[abs(pid.rawValue) % Self.childColors.count])
  }

  private static let childColors: [TerminalThemeStyle] = [
    .promptForeground, .infoForeground, .toolCallForeground, .successForeground,
    .diffHeaderForeground, .toolResultForeground, .warningForeground, .thinkingForeground,
  ]

  // MARK: - Writing

  private func finishActivityReply() {
    finishReply()
    guard let screen, screen.isBufferMode, !streamedReplyBlocks.isEmpty else { return }
    screen.markReplyActivity(streamedReplyBlocks)
    streamedReplyBlocks.removeAll()
    wroteRootDelta = false
  }

  /// Writes what the markdown renderer still holds for the current reply.
  private func finishReply(messageID: String? = nil) {
    finishThinking()
    var output = ""
    if screen?.isBufferMode != true, var renderer = markdownRenderer {
      output = renderer.flush()
      markdown = renderer
    }
    if let screen, REPLRedirection.current == nil {
      screen.finishReply(rendered: output, messageID: messageID)
    } else {
      write(output)
    }
  }

  private func writeReply(_ text: String) {
    guard !text.isEmpty else { return }
    finishIconLine()
    // The alternate screen renders its own Markdown at pane width, lazily
    // for hidden tabs. Only the classic terminal needs a second byte stream.
    var output = text
    if screen?.isBufferMode != true, var renderer = markdownRenderer {
      output = renderer.feed(text)
      markdown = renderer
    }
    if let screen, REPLRedirection.current == nil {
      let block = screen.writeReply(text, rendered: output)
      if screen.isBufferMode { streamedReplyBlocks.insert(block) }
      if !output.isEmpty { outputEndedLine = output.hasSuffix("\n") }
    } else {
      write(output)
    }
  }

  private var showsThinkingPreview: Bool {
    thinkingDisplay != .full || screen?.isBufferMode == true && REPLRedirection.current == nil
  }

  private func showThinking(_ delta: String) {
    guard showsThinking, replyOwner == nil else { return }
    if !thinkingActive {
      finishReply()
      closeRootLine()
      thinkingActive = true
      thinkingPreview = ThinkingPreview()
      lastThinkingDraw = .distantPast
      if thinkingDisplay != .full && screen == nil && !capturesOutput {
        status("Thinking…", color: .thinkingForeground)
      }
      if !thinkingDisplay.showsLiveText { drawThinking() }
    }
    let safe = delta.unicodeScalars.filter {
      $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
    }
    let text = String(String.UnicodeScalarView(safe))
    let styled =
      paintsOutput
      ? styled(text, foreground: .thinkingForeground, italic: true) : text
    if !text.isEmpty {
      if let screen, REPLRedirection.current == nil {
        screen.writeThinking(styled, full: thinkingDisplay == .full)
      } else if thinkingDisplay == .full {
        write(styled)
      }
    }
    if showsThinkingPreview {
      guard thinkingDisplay.showsLiveText else { return }
      thinkingPreview.append(text)
      let now = Date()
      if now.timeIntervalSince(lastThinkingDraw) >= 0.05 {
        thinkingDrawTask?.cancel()
        drawThinking()
      } else if thinkingDrawTask == nil {
        thinkingDrawTask = Task {
          try? await Task.sleep(for: .milliseconds(50))
          guard !Task.isCancelled else { return }
          drawThinking()
        }
      }
    } else if !text.isEmpty {
      outputEndedLine = text.hasSuffix("\n")
    }
  }

  private func drawThinking() {
    thinkingDrawTask = nil
    if let screen {
      screen.setThinking(thinkingPreview.text, display: thinkingDisplay)
      thinkingPanelReserved = true
    }
    lastThinkingDraw = Date()
  }

  private func finishThinking(keepPanel: Bool = false) {
    if thinkingPanelReserved, thinkingActive || !keepPanel {
      screen?.setThinking(nil, display: keepPanel ? thinkingDisplay : nil)
      thinkingPanelReserved = keepPanel
    }
    guard thinkingActive else { return }
    thinkingDrawTask?.cancel()
    thinkingDrawTask = nil
    if let screen, REPLRedirection.current == nil {
      screen.finishThinking()
      outputEndedLine = true
    } else if thinkingDisplay == .full && !outputEndedLine {
      write("\n")
    }
    thinkingActive = false
    thinkingPreview = ThinkingPreview()
  }

  private func write(_ value: String) {
    guard !value.isEmpty else { return }
    finishIconLine()
    outputEndedLine = value.hasSuffix("\n")
    if capturesOutput {
      captured.append(value)
      return
    }
    emit(value, to: .standardOutput)
  }

  private func emit(_ value: String, to handle: FileHandle, continuingIcons: Bool = false,
    continuingProgress: Bool = false) {
    if !continuingProgress && progressLineOpen {
      progressLineOpen = false
      emit("\n", to: .standardError, continuingProgress: true)
    }
    if !value.isEmpty && !continuingIcons { finishIconLine() }
    if handle === FileHandle.standardOutput, let redirection = REPLRedirection.current {
      redirection.write(value)
      return
    }
    if let screen {
      screen.write(value, to: handle)
    } else {
      handle.write(Data(value.utf8))
    }
  }

  private func status(_ value: String, color: TerminalThemeStyle? = nil,
    background: TerminalThemeStyle? = nil, diff: Bool = false) {
    finishIconLine()
    if capturesOutput {
      captured.append(value + "\n")
      return
    }
    emitStatus(styledLines(value, color: color, background: background, diff: diff).joined(separator: "\n"))
  }

  private func userMessage(_ text: String, prompt: String = "you: ", queuedMessageID: String? = nil) {
    finishIconLine()
    if let screen, !capturesOutput, REPLRedirection.current == nil {
      screen.writeUserMessage(text, prompt: prompt, queuedMessageID: queuedMessageID)
    } else if colorsStatus {
      emitStatus(TerminalOutputBuffer.userMessage(text, prompt: prompt,
        width: max(1, outputColumns - 1), colors: ui, markdown: markdownRenderer))
    } else {
      status(prompt + text, color: .promptForeground)
    }
  }

  private func emitStatus(_ styled: String) {
    finishIconLine()
    if capturesOutput {
      captured.append(styled + "\n")
      return
    }
    emit(styled + "\n", to: .standardError)
  }

  var retainsThemeStyles: Bool { screen != nil && REPLRedirection.current == nil }

  private func styled(
    _ text: String, foreground: TerminalThemeStyle?, background: TerminalThemeStyle? = nil,
    italic: Bool = false
  ) -> String {
    let toolCall = background == .toolCallBackground
    let annotation = retainsThemeStyles
      ? [foreground, background, toolCall ? .toolCallBold : nil].compactMap { $0?.marker }.joined() : ""
    return Self.styled(text, foreground: foreground?.value(in: ui),
      background: background?.value(in: ui), bold: toolCall && ui.toolCallBold,
      italic: italic, annotation: annotation)
  }

  private static func styled(
    _ text: String, foreground: String?, background: String? = nil, bold: Bool = false,
    italic: Bool = false, annotation: String = ""
  ) -> String {
    var codes = [
      foreground.flatMap(TerminalLineEditor.foregroundColorCode),
      background.flatMap(TerminalLineEditor.backgroundColorCode),
    ].compactMap { $0 }
    if italic { codes.insert("3", at: 0) }
    if bold { codes.insert("1", at: 0) }
    guard !codes.isEmpty || !annotation.isEmpty else { return text }
    let style = codes.isEmpty ? "" : "\u{1B}[\(codes.joined(separator: ";"))m"
    return style + annotation + text + "\u{1B}[0m"
  }

  /// Tool previews add a two-character prefix. Remove only that prefix when
  /// inspecting a diff, preserving its context marker and source indentation.
  private func styledLines(_ value: String, color: TerminalThemeStyle?,
    background: TerminalThemeStyle? = nil, diff: Bool) -> [String] {
    let lines = value.components(separatedBy: "\n")
    guard colorsStatus else { return lines }
    return TerminalThemeStyle.lineRoles(value, color: color, background: background, diff: diff).map {
      styled($0.text, foreground: $0.foreground, background: $0.background)
    }
  }

  private func closeRootLine(force: Bool = false) {
    // The screen sees every write, including the echo of a submitted line,
    // so it knows better than this actor whether the output row is open.
    let ended = REPLRedirection.current != nil ? outputEndedLine
      : screen?.outputIsAtLineStart ?? outputEndedLine
    if (rootLineOpen || force) && !ended {
      write("\n")
    }
    rootLineOpen = false
  }
}
