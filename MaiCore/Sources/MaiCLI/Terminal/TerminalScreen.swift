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

/// Keeps the prompt on screen while agents print.
///
/// The terminal is split into a scroll region — every row but the last few —
/// where replies, tool lines, and child-agent blocks land, and rows below it
/// that never scroll: any question or voice panel, a status line and the input,
/// one row per line being typed. Buffer mode shows live thinking in the status
/// line. Output is written at the region's saved cursor and the caret goes
/// back to the input, so a person keeps typing while a run streams and nothing
/// lands in their text. The region starts at the top row, which is what
/// terminals require to keep scrolled-out lines in the scrollback.
/// Buffer mode instead paints that region from a retained transcript on the
/// alternate screen, allowing navigation and reflow without moving the footer.
///
/// One lock serialises everything that touches the tty: a block from a child
/// agent, a streamed delta, and a keystroke's redraw are each written whole.
final class TerminalScreen: LineEditorSurface, @unchecked Sendable {
  private static let currentLock = NSLock()
  nonisolated(unsafe) private static var installed: TerminalScreen?

  /// The screen the REPL activated, so a command that hands the terminal to
  /// another program, such as an editor, can step aside and come back.
  static var current: TerminalScreen? {
    currentLock.withLock { installed }
  }

  static func install(_ screen: TerminalScreen?) {
    currentLock.withLock { installed = screen }
  }

  private let lock = NSLock()
  private var suspendedWrites: [(String, FileHandle)]?
  private var cooked = termios()
  private var rows = 24
  private var columns = 80
  private var ui = ConfiguredTerminalUI()
  private let colorsEnabled: Bool
  private let bufferColorsEnabled: Bool
  private var voiceStatus: String?
  private var voiceConversation: String?
  private var voiceParentConversation: String?
  private var statusText = ""
  private var statusContext: ContextUsage?
  private var contextCells: Range<Int>?
  private var indexing: (id: UUID, done: Int, total: Int)?
  // One-based cells of the visible position labels, excluding clipped hints.
  private var statusPositionCells: Range<Int>?
  private var viewPositionCells: Range<Int>?
  private var statusNeedsAttention = false
  /// The rotating tab-completion options for the status row.
  private var completionMenu: CompletionMenu?
  private var statusCompletionMenu: CompletionMenu? { hasTextSelection ? nil : completionMenu }
  private var questionText: String?
  /// The active question takes precedence over the classic thinking panel.
  private var panelRows: [String] = []
  private var paintedPanelRows: [String] = []
  private var paintedPanelOrigin = 0
  private var paintedPanelWidth = 0
  /// The input as drawn, one styled string per row below the status line.
  private var inputRows = [""]
  private var caretRow = 0
  private var caretColumn = 0
  private var cursorHidden = false
  private var dialog: TerminalDialog?
  private var outputEndedLine: Bool {
    get { outputConversation.outputEndedLine }
    set { outputConversation.outputEndedLine = newValue }
  }
  /// Retained in both modes so switching to buffer includes earlier output.
  private var conversations: [String: TerminalConversation] = [:]
  private var archivedConversations: Set<String> = []
  private var selectedConversation = "initial"
  private var chatTabs = TerminalChatTabs()
  private var drawnTabRows: [[TerminalChatTabs.Cell]] = []
  private var animatedTabCells: [(row: Int, column: Int, style: String)] = []
  private var paintedTabFrame = ""
  private var processConversations: [AgentPID: String] = [:]
  private var markdownTemplate: MarkdownTerminalRenderer?
  private var outputConversation: TerminalConversation {
    let id = TerminalConversationScope.id ?? selectedConversation
    if let conversation = conversations[id] { return conversation }
    let conversation = TerminalConversation()
    conversation.transcript.configureThinking(ui.thinking)
    conversation.transcript.configureTools(ui.tools)
    conversation.transcript.configureToolCalls(ui.toolCalls)
    conversation.transcript.configureToolGroups(ui.toolGroups)
    conversation.transcript.configureWrap(ui.wrap)
    conversation.transcript.configureMarkdown(markdownTemplate)
    conversation.transcript.configureColors(transcriptColors)
    conversations[id] = conversation
    return conversation
  }
  private var isOutputVisible: Bool {
    ui.mode != .buffer || TerminalConversationScope.id == nil
      || TerminalConversationScope.id == selectedConversation
  }

  /// Hidden agents may still be watched in the view without replacing the prompt's output.
  private func prepareOutputDrawing() -> Bool {
    guard active else { return false }
    guard isOutputVisible else {
      if ui.mode == .buffer, let source = view?.source {
        if source == .conversations {
          requestScrollDraw(.view)
        } else if source == .voice, voiceConversation == TerminalConversationScope.id {
          requestScrollDraw(.view)
        } else if case .conversation(let watched) = source,
          watched == TerminalConversationScope.id {
          requestScrollDraw(.view)
        }
      }
      return false
    }
    return true
  }
  private var transcript: TerminalOutputBuffer {
    get { outputConversation.transcript }
    set { outputConversation.transcript = newValue }
    _modify {
      let conversation = outputConversation
      yield &conversation.transcript
    }
  }
  private var thinkingBlock: Int? {
    get { outputConversation.thinkingBlock }
    set { outputConversation.thinkingBlock = newValue }
  }
  private var replyBlock: Int? {
    get {
      if let owner = TerminalConversationScope.replyOwner {
        return outputConversation.auxiliaryReplyBlocks[owner]
      }
      return outputConversation.replyBlock
    }
    set {
      if let owner = TerminalConversationScope.replyOwner {
        outputConversation.auxiliaryReplyBlocks[owner] = newValue
      } else { outputConversation.replyBlock = newValue }
    }
  }
  private var toolBlocks: [Int: Int] {
    get { outputConversation.toolBlocks }
    set { outputConversation.toolBlocks = newValue }
    _modify {
      let conversation = outputConversation
      yield &conversation.toolBlocks
    }
  }
  /// Tool handles remain unique across conversations and /clear.
  private var nextToolBlock = 0
  private var paintedOutputRows: [String] = []
  private var paintedOutputOrigin = 0
  private var notifications: [(text: String, expires: DispatchTime)] = []
  private var notificationFrame: (rows: Range<Int>, columns: Range<Int>)?
  private var lastOutputDraw: UInt64 = 0
  private struct Panes: OptionSet {
    let rawValue: Int
    static let main = Self(rawValue: 1)
    static let view = Self(rawValue: 2)
    static let both: Self = [.main, .view]
  }
  private var pendingScrollDraw: Panes = []
  private var scrollDrawGeneration: UInt64 = 0
  private var outputBatch: String?
  private var shellCaret: (row: Int, column: Int)?
  private var view: TerminalView?
  private var savedViews: [UUID: (view: TerminalView, open: Bool)] = [:]
  private var aggregateSections: [String: (Int, TerminalOutputBuffer.Version)] = [:]
  private var aggregateOrder: [String] = []
  private var viewTask: Task<Void, Never>?
  private var viewDiffDirectory: URL?
  private var viewGeneration = UUID()
  private var viewSearching = false
  private enum ViewSeparatorDrag {
    case pressed(column: Int, row: Int)
    case dragging(position: Int, frame: UUID?)
  }
  private var viewSeparatorDrag: ViewSeparatorDrag?
  private var scrollbarDrag: (view: Bool, bar: TerminalScrollbar, grab: Int, row: Int)?
  private var textSelection: TerminalTextSelection? {
    didSet {
      if textSelection?.scrollEvent == nil { stopSelectionScroll() }
      if active, ui.mode == .buffer, paintedStatusKey != nil,
        (oldValue?.isEmpty == false) != hasTextSelection
      {
        drawStatusLine()
      }
    }
  }
  private var hasTextSelection: Bool { textSelection?.isEmpty == false }
  private var selectionScroll: (id: UUID, timer: DispatchSourceTimer)?
  private var outputTextPane: TerminalTextSelection.Pane?
  private var viewTextPane: TerminalTextSelection.Pane?
  private var paintedViewRows: [String] = []
  private var active = false
  private var resizeTimer: DispatchSourceTimer?
  #if !os(Windows)
  private var resizeSource: DispatchSourceSignal?
  #endif
  private var activitySource: DispatchSourceTimer?
  private var activityInterval: DispatchTimeInterval = .seconds(1)
  private var animatingStatus = false
  private var activityStartedAt: UInt64?
  private var displayedActivitySecond: UInt64 = 0
  private var animator = BrailleAnimator.randomStyle()
  private var paintedActivityMarker = ""
  private var paintedActivityTimer = ""
  /// Static status content, with the independently updated marker and timer masked.
  private var paintedStatusKey: String?
  /// Keystrokes that arrived while the terminal was asked for its cursor
  /// position, kept for the editor.
  private var typeahead: [UInt8] = []

  private static let saveCursor = "\u{1B}7"
  private static let restoreCursor = "\u{1B}8"
  private static let clearLine = "\u{1B}[2K"
  private static let clearBelow = "\u{1B}[J"
  private static let reset = "\u{1B}[0m"
  private static let enterBuffer = "\u{1B}[?1049h\u{1B}[2J"
  private static let leaveBuffer = "\u{1B}[r\u{1B}[?1049l"
  private static let enableMouse = "\u{1B}[?1000h\u{1B}[?1006h"
  private static let enableDragMouse = "\u{1B}[?1002h"
  private static let disableMouse = "\u{1B}[?1002l\u{1B}[?1006l\u{1B}[?1000l"

  private var mouseTracking: String {
    Self.enableMouse + Self.enableDragMouse
  }

  /// Nil unless both stdin and stdout are terminals; piped sessions keep the
  /// plain one-line-at-a-time prompt.
  init?() {
    guard isatty(STDIN_FILENO) != 0, isatty(STDOUT_FILENO) != 0 else { return nil }
    let environment = ProcessInfo.processInfo.environment
    colorsEnabled = environment["NO_COLOR"] == nil
    bufferColorsEnabled = colorsEnabled && environment["TERM"] != "dumb"
  }

  func configure(ui: ConfiguredTerminalUI) {
    lock.withLock {
      refreshSize()
      guard self.ui != ui else { return }
      let highlightChanged = self.ui.highlight != ui.highlight
      let previousMode = self.ui.mode
      let previousUI = self.ui
      self.ui = ui
      if ui.scrollbar != previousUI.scrollbar { scrollbarDrag = nil }
      if ui.mode != .buffer {
        notifications.removeAll()
        textSelection = nil
        dialog = nil
        view = nil
        savedViews.removeAll()
        stopViewTask()
        viewSeparatorDrag = nil
        scrollbarDrag = nil
      }
      for conversation in conversations.values {
        conversation.transcript.configureThinking(ui.thinking)
        conversation.transcript.configureTools(ui.tools)
        conversation.transcript.configureToolCalls(ui.toolCalls)
        conversation.transcript.configureToolGroups(ui.toolGroups)
        conversation.transcript.configureWrap(ui.wrap)
        conversation.transcript.configureColors(transcriptColors)
      }
      guard active else { return }
      if ui.mode != previousMode {
        clampInputRows()
        transcript.follow()
        // Keyboard protocol stacks belong to each screen independently.
        // Restore the old screen's mode before enabling it on the new one.
        write(TerminalInputModes.disable)
        if ui.mode == .buffer {
          write(Self.enterBuffer + TerminalInputModes.enable + mouseTracking)
          redrawBuffer()
          return
        }
        write(Self.disableMouse + Self.leaveBuffer + TerminalInputModes.enable)
        updateActivityTimer()
        write("\u{1B}[1;\(regionBottom)r" + move(row: regionBottom, column: 1) + Self.saveCursor)
        outputEndedLine = true
        drawInputRows()
      }
      if ui.mode == .buffer && ui != previousUI {
        if highlightChanged { highlightFirstHit() }
        redrawBuffer()
        return
      }
      paintedPanelRows = []
      drawStatusRow()
      placeCaret()
    }
  }

  func bindConversation(_ id: String, to pid: AgentPID) {
    lock.withLock { processConversations[pid] = id }
  }

  var focusedTabClose: REPLTabSelection? {
    lock.withLock {
      guard let chat = chatTabs.selected else { return nil }
      if let pid = chatTabs.subtabs.focused { return .closeAgent(chatID: chat, pid: pid) }
      return .close(chat)
    }
  }

  /// Resolve the key against the same ordering and active row shown on screen.
  func numberedTabShortcut(_ number: Int, allowsAgents: Bool) -> TerminalChatTabs.Action? {
    lock.withLock {
      refreshSize()
      if number == 0 {
        guard active, contentOrigin == 3, allowsAgents else { return nil }
        chatTabs.agentShortcuts.toggle()
        drawChatTabs()
        placeCaret()
        return nil
      }
      guard contentOrigin == 3, chatTabs.agentShortcuts else { return .select(.slot(number)) }
      guard allowsAgents, let chat = chatTabs.selected else { return nil }
      if number == 1 { return .agent(.session(chatID: chat, pid: nil)) }
      let index = number - 2
      guard chatTabs.subtabs.agents.indices.contains(index) else { return nil }
      return .agent(.session(chatID: chat, pid: chatTabs.subtabs.agents[index].pid))
    }
  }

  private var showsWorkingRow: Bool {
    guard ui.tools.isTransient else { return false }
    if let pid = chatTabs.subtabs.focused {
      return chatTabs.subtabs.agents.first { $0.pid == pid }?.status == .working
    }
    return chatTabs.tabs.first { $0.id == chatTabs.selected }?.status == .working
  }

  func setChatTabs(_ tabs: [TerminalChatTabs.Tab], selected: UUID, subtabs: TerminalChatTabs.AgentTabs) {
    lock.withLock {
      guard tabs != chatTabs.tabs || selected != chatTabs.selected || subtabs != chatTabs.subtabs else { return }
      let previousOrigin = contentOrigin
      let wasWorking = showsWorkingRow
      let previousTab = chatTabs.selected
      let changedTab = previousTab != selected
      if changedTab, let previousTab { rememberView(in: previousTab, open: true) }
      chatTabs.update(tabs, selected: selected, subtabs: subtabs)
      if !savedViews.isEmpty {
        let openTabs = Set(tabs.map(\.id))
        savedViews = savedViews.filter { openTabs.contains($0.key) }
      }
      if changedTab {
        let restored = savedViews[selected]?.open == true ? savedViews.removeValue(forKey: selected)?.view : nil
        if view != nil || restored != nil {
          presentView(restored)
          return
        }
      }
      guard active, ui.mode == .buffer else { return }
      if previousOrigin != contentOrigin || wasWorking != showsWorkingRow {
        redrawBuffer()
      } else {
        drawChatTabs()
        placeCaret()
      }
    }
  }

  func openShellTab(_ tab: UUID) throws -> LocalShell {
    let id = "chat:\(tab)"
    return try lock.withLock {
      let shell = try LocalShell(split: false, columns: outputColumns, rows: max(1, outputHeight)) {
        [weak self] text in
        self?.appendShellOutput(text, to: id)
      }
      TerminalConversationScope.$id.withValue(id) { outputConversation.shell = shell }
      return shell
    }
  }

  private func appendShellOutput(_ text: String, to id: String) {
    lock.withLock {
      guard let conversation = conversations[id] else { return }
      conversation.transcript.append(text)
      if active, selectedConversation == id { requestScrollDraw() }
    }
  }

  func removeShellTab(_ tab: UUID) {
    lock.withLock { conversations["chat:\(tab)"] = nil }
  }

  func activateConversation(_ id: String) {
    lock.withLock { _ = archivedConversations.remove(id) }
  }

  func releaseConversation(for pid: AgentPID, removing: Bool) {
    lock.withLock {
      let id = processConversations[pid] ?? "agent:\(pid.rawValue)"
      archivedConversations.insert(id)
      if removing {
        processConversations[pid] = nil
        conversations[id] = nil
        archivedConversations.remove(id)
        if selectedConversation == id { selectedConversation = "initial" }
      } else {
        evictArchivedConversations()
      }
    }
  }

  private func evictArchivedConversations() {
    guard view?.source != .conversations else { return }
    for id in archivedConversations where id != selectedConversation {
      if id == voiceConversation { continue }
      if view?.source == .conversation(id) { continue }
      if savedViews.values.contains(where: { $0.view.source == .conversation(id) }) { continue }
      // A deliberately anchored reading position stays pinned until released.
      if conversations[id]?.transcript.isFollowing == true { conversations[id] = nil }
    }
  }

  func conversationID(for context: AgentEventContext) -> String? {
    lock.withLock {
      guard let pid = context.pid else { return nil }
      return processConversations[pid] ?? (context.depth > 0 ? "agent:\(pid.rawValue)" : nil)
    }
  }

  /// Seed resumed and newly forked threads once; subsequent switches retain
  /// their streaming blocks, command output and exact scroll position.
  func selectConversation(
    _ id: String, messages: [AgentMessage], window: ChatHistoryWindow? = nil
  ) {
    lock.withLock {
      guard selectedConversation != id else { return }
      notifications.removeAll()
      selectedConversation = id
      evictArchivedConversations()
      scrollbarDrag = nil
      if let source = view?.source {
        switch source {
        case .current, .pins, .log, .iconlog, .thinking, .tools: view?.buffer.follow()
        default: break
        }
      }
      let isNew = conversations[id] == nil
      seedConversationLocked(id, messages: messages)
      if isNew { outputConversation.historyWindow = window }
      layoutPanel()
      paintedPanelRows = []
      guard active, ui.mode == .buffer else { return }
      refreshSize()
      redrawBuffer()
    }
  }

  func hasConversation(_ id: String) -> Bool {
    lock.withLock { conversations[id] != nil }
  }

  func seedConversation(_ id: String, messages: [AgentMessage]) {
    lock.withLock { seedConversationLocked(id, messages: messages) }
  }

  private func seedConversationLocked(_ id: String, messages: [AgentMessage]) {
    TerminalConversationScope.$id.withValue(id) {
      if conversations[id] == nil {
        var calls: [String: Int] = [:]
        for message in messages where message.role != .system {
          outputConversation.messageLines.append(
            (message.id, max(0, transcript.logicalLineCount - 1)))
          if message.role == .assistant {
            if !message.reasoning.isEmpty {
              let block = transcript.appendThinking(message.reasoning)
              transcript.finishThinking(block)
            }
            if !message.text.isEmpty {
              let block = transcript.appendReply(message.text)
              transcript.finishReply(block)
              if !message.toolCalls.isEmpty { transcript.markReplyActivity(block) }
              outputConversation.messageReplyBlocks[message.id] = block
              if let rating = message.rating { transcript.setReplyRating(rating, at: block) }
            }
            for call in message.toolCalls {
              calls[call.id] = transcript.appendTool(call: call, result: nil)
            }
            if let metrics = message.replyMetrics {
              transcript.append("✓ " + metrics.turnSummary + "\n")
            }
          } else if message.role == .user, !message.text.isEmpty {
            transcript.appendUserMessage(message.text)
          } else if !message.text.isEmpty {
            transcript.append("\(message.role.rawValue): \(message.text)\n")
          }
          for result in message.toolResults {
            transcript.appendTool(call: nil, result: result, to: calls.removeValue(forKey: result.callID))
          }
        }
      }
    }
  }

  var historyWindow: ChatHistoryWindow? {
    lock.withLock { conversations[selectedConversation]?.historyWindow }
  }

  func configureHistory(
    window: ChatHistoryWindow?, totalCount: Int, loader: @escaping @Sendable (TerminalHistoryPage) -> Void
  ) {
    lock.withLock {
      let conversation = outputConversation
      if var window {
        // Releasing inference context to disk must not change the page being
        // read, or discard command output and replies retained on the screen.
        let previous = conversation.historyWindow
        let lower = min(previous?.range.lowerBound ?? 0, window.totalCount)
        let upper: Int
        if let previous, previous.hasLater {
          upper = min(previous.range.upperBound, window.totalCount)
        } else {
          upper = window.totalCount
        }
        window.range = lower..<max(lower, upper)
        conversation.historyWindow = window
      } else if let previous = conversation.historyWindow, totalCount < previous.totalCount {
        conversation.historyWindow = nil
      }
      conversation.historyLoader = conversation.historyWindow == nil ? nil : loader
    }
  }

  /// Replace a bounded transcript window, anchoring to a message shared by
  /// both windows. Disk I/O is done by the REPL event loop before this call.
  func replaceHistory(messages: [AgentMessage], window: ChatHistoryWindow?) {
    lock.withLock {
      let old = outputConversation
      let anchor = old.transcript.readingAnchor
      let marker = anchor.flatMap { point in old.messageLines.last { $0.1 <= point.line } }
      let id = selectedConversation
      conversations[id] = nil
      seedConversationLocked(id, messages: messages)
      let current = outputConversation
      if let anchor, let marker,
        let line = current.messageLines.first(where: { $0.0 == marker.0 })?.1
      {
        current.transcript.restoreAnchor(line: line + anchor.line - marker.1, glyph: anchor.glyph)
      }
      current.historyWindow = window
      current.historyLoader = old.historyLoader
      if active, ui.mode == .buffer { redrawBuffer() }
    }
  }

  // MARK: - Lifecycle

  /// True when the last output ended with a newline, so the next thing
  /// printed starts a fresh row.
  var outputIsAtLineStart: Bool {
    lock.withLock { outputEndedLine }
  }

  var isBufferMode: Bool {
    lock.withLock { ui.mode == .buffer }
  }

  var viewNeedsMessages: Bool {
    lock.withLock { view?.needsMessages == true }
  }

  var viewTodoScope: AgentTodoScope? {
    lock.withLock { view?.source.todoScope }
  }

  func updateViewTodo(_ text: String) {
    lock.withLock {
      view?.updateTodo(text)
      if active, ui.mode == .buffer { drawViewRows(); placeCaret() }
    }
  }

  func updateViewMessages(_ messages: [AgentMessage]) {
    lock.withLock {
      view?.updateMessages(messages)
      if active, ui.mode == .buffer { drawViewRows(); placeCaret() }
    }
  }

  var viewNeedsHistory: Bool { lock.withLock { view?.source == .history } }

  func updateViewHistory(_ text: String) {
    lock.withLock {
      guard view?.source == .history else { return }
      view?.updateText(text)
      if active, ui.mode == .buffer { drawViewRows(); placeCaret() }
    }
  }

  /// Cancel and invalidate before replacing a view, including a same-source reopen.
  private func stopViewTask() {
    viewTask?.cancel()
    viewTask = nil
    viewGeneration = UUID()
  }

  func watchViewDiffs(in directory: URL) {
    lock.withLock { watchViewDiffsLocked(in: directory) }
  }

  private func watchViewDiffsLocked(in directory: URL) {
    guard active, view?.source == .diffs else { return }
    guard viewTask == nil || viewDiffDirectory != directory else { return }
    stopViewTask()
    viewDiffDirectory = directory
    let generation = viewGeneration
    viewTask = Task.detached(priority: .utility) { [weak self] in
      while !Task.isCancelled {
        let text = await TerminalGitDiff.text(in: directory)
        guard !Task.isCancelled else { return }
        self?.updateViewDiff(text, generation: generation)
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
      }
    }
  }

  func watchViewJobs(_ operation: @escaping @Sendable (Int) async -> String) {
    lock.withLock {
      view?.jobsOperation = operation
      watchViewJobsLocked()
    }
  }

  private func watchViewJobsLocked() {
    guard active, ui.mode == .buffer, view?.source == .jobs,
      viewTask == nil, let operation = view?.jobsOperation else { return }
    let generation = viewGeneration
    viewTask = Task.detached(priority: .utility) { [weak self] in
      while !Task.isCancelled {
        guard let width = self?.lock.withLock({
          self?.paneContentWidth(inView: true)
        }) else { return }
        let text = await operation(width)
        guard !Task.isCancelled else { return }
        self?.updateViewText(text, source: .jobs, generation: generation)
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
      }
    }
  }

  var viewNeedsPrompt: Bool { lock.withLock { view?.source == .prompt } }

  func runViewPrompt(title: String, operation: @escaping @Sendable (String) async throws -> String) {
    setView(.prompt, title: title)
    lock.withLock {
      guard view?.source == .prompt else { return }
      view?.promptOperation = operation
      view?.updateText("Waiting for a completed reply…")
      if active, ui.mode == .buffer { drawViewRows(); placeCaret() }
    }
  }

  /// Called with the selected conversation's transcript after its turn settles.
  /// Message identity ensures identical replies in separate turns still run the prompt.
  func updateViewPrompt(_ messages: [AgentMessage]) {
    lock.withLock {
      guard view?.source == .prompt, let operation = view?.promptOperation,
        let reply = try? TranscriptCopy.text(for: .lastAssistantReply, in: messages),
        let message = reply.messages.first else { return }
      if let previous = view?.promptReply,
        previous.conversation == selectedConversation, previous.id == message.id,
        previous.text == reply.text { return }
      stopViewTask()
      view?.promptReply = (selectedConversation, message.id, reply.text)
      let generation = viewGeneration
      view?.updateText("Running prompt…")
      viewTask = Task { [weak self] in
        let text: String
        do { text = try await operation(reply.text) }
        catch { text = "Prompt failed: \(error.localizedDescription)" }
        guard !Task.isCancelled else { return }
        self?.updateViewText(text, source: .prompt, generation: generation)
      }
      if active, ui.mode == .buffer { drawViewRows(); placeCaret() }
    }
  }

  private func updateViewDiff(_ text: String, generation: UUID) {
    updateViewText(text, source: .diffs, generation: generation)
  }

  private func updateViewText(_ text: String, source: TerminalViewSource, generation: UUID) {
    lock.withLock {
      guard generation == viewGeneration, view?.source == source else { return }
      if source == .prompt { viewTask = nil }
      view?.updateText(text)
      if active, ui.mode == .buffer { drawViewRows(); placeCaret() }
    }
  }

  func openShellView() throws {
    try lock.withLock {
      guard let tab = chatTabs.selected else { return }
      let source = TerminalViewSource.shell(UUID())
      let shell = try LocalShell(split: true, columns: max(1, outputColumns), rows: max(1, contentHeight / 2)) {
        [weak self] text in
        self?.appendShellView(text, tab: tab, source: source)
      }
      savedViews[tab] = nil
      presentView(TerminalView(source: source, title: "shell", shell: shell, focused: true,
        preferredHeight: view?.preferredHeight, preferredWidth: view?.preferredWidth,
        vertical: view?.vertical == true))
    }
  }

  private func appendShellView(_ text: String, tab: UUID, source: TerminalViewSource) {
    lock.withLock {
      if view?.source == source {
        view?.buffer.append(text)
        if active { requestScrollDraw(.view) }
      } else if savedViews[tab]?.view.source == source {
        savedViews[tab]?.view.buffer.append(text)
      }
    }
  }

  func stopShellViews() async {
    let shells = lock.withLock { ([view?.shell] + savedViews.values.map { $0.view.shell }).compactMap { $0 } }
    for shell in shells { await shell.stop() }
  }

  var shellHasFocus: Bool {
    lock.withLock { view?.focused == true && view?.shell != nil }
  }

  func sendShellKeys(_ bytes: [UInt8]) {
    lock.withLock {
      guard view?.focused == true, let shell = view?.shell else { return }
      do {
        try shell.send(Data(bytes))
        view?.buffer.follow()
      } catch {
        view?.buffer.append("\nShell input failed: \(error.localizedDescription). Tab returns to chat.\n")
        requestScrollDraw(.view)
      }
    }
  }

  func setView(_ source: TerminalViewSource?, title: String = "") {
    lock.withLock {
      guard ui.mode == .buffer else { return }
      guard let source else { closeViewLocked(); return }
      let label = title.components(separatedBy: .controlCharacters).joined(separator: " ")
      let sidebar = source == .sessions || source == .forks
      let next = TerminalView(source: source, title: label, preferredHeight: view?.preferredHeight,
        preferredWidth: sidebar ? min(36, columns / 2) : view?.preferredWidth,
        vertical: sidebar || view?.vertical == true,
        fullscreen: !sidebar && view?.fullscreen == true, markdown: markdownTemplate)
      if let tab = chatTabs.selected { savedViews[tab] = nil }
      presentView(next)
    }
  }

  func toggleView() {
    lock.withLock {
      guard ui.mode == .buffer else { return }
      if view != nil {
        closeViewLocked()
      } else if let tab = chatTabs.selected, let saved = savedViews.removeValue(forKey: tab) {
        presentView(saved.view)
      } else {
        presentView(TerminalView(source: .tools(nil), title: "tools", markdown: markdownTemplate))
      }
    }
  }

  private func closeViewLocked() {
    guard view != nil else { return }
    if view?.shell == nil, let tab = chatTabs.selected { rememberView(in: tab, open: false) }
    presentView(nil)
  }

  private func rememberView(in tab: UUID, open: Bool) {
    guard var view else { return }
    view.focused = false
    if view.source == .prompt, viewTask != nil { view.promptReply = nil }
    savedViews[tab] = (view, open)
  }

  private func presentView(_ next: TerminalView?) {
    stopViewTask()
    aggregateSections = [:]
    aggregateOrder = []
    view = next
    if view?.source == .conversations { view?.buffer.clear() }
    evictArchivedConversations()
    viewSearching = false
    viewSeparatorDrag = nil
    scrollbarDrag = nil
    clampInputRows()
    guard active else { return }
    refreshSize()
    watchViewJobsLocked()
    write(mouseTracking)
    redrawBuffer()
  }

  var viewShowsSessions: Bool { lock.withLock { view?.source == .sessions } }
  var viewShowsForks: Bool { lock.withLock { view?.source == .forks } }

  func updateViewForks(_ text: String) {
    lock.withLock {
      guard view?.source == .forks, view?.text != text else { return }
      view?.updateText(text)
      if active { drawViewRows(); placeCaret() }
    }
  }

  func updateViewSessions(_ tree: TerminalSessionTree) {
    lock.withLock {
      guard view?.source == .sessions, view?.sessions != tree else { return }
      if view?.sessions?.chatID != tree.chatID { view?.buffer.restoreAnchor(line: 0, glyph: 0) }
      view?.sessions = tree
      view?.updateText(tree.text)
      if active { drawViewRows(); placeCaret() }
    }
  }

  var viewHasFocus: Bool {
    lock.withLock { ui.mode == .buffer && view?.focused == true && viewHeight > 0 }
  }

  func closeView() { setView(nil) }

  func clearView() {
    lock.withLock {
      guard ui.mode == .buffer, let source = view?.source else { return }
      let ids: [String]
      switch source {
      case .sessions, .forks: return
      case .conversations:
        ids = conversations.keys.filter { $0 != "initial" && $0 != selectedConversation }
      case .conversation(let id): ids = [id]
      case .voice: ids = voiceConversation.map { [$0] } ?? []
      case .current, .thinking, .tools, .iconlog: ids = [selectedConversation]
      default: ids = []
      }
      for id in ids { conversations[id]?.clearOutput() }
      view?.buffer.clear()
      aggregateSections = [:]
      aggregateOrder = []
      guard active else { return }
      redrawBuffer()
    }
  }

  func resizeView(lines: Int) {
    lock.withLock {
      guard active, ui.mode == .buffer, view != nil else { return }
      refreshSize()
      moveViewSeparator(to: isVerticalView ? viewColumn - 1 - lines : viewFooterRow + lines)
    }
  }

  func setViewSearching(_ searching: Bool) {
    lock.withLock {
      viewSearching = searching
      placeCaret()
    }
  }

  func toggleViewLayout() {
    lock.withLock { toggleViewLayoutLocked() }
  }

  private func toggleViewLayoutLocked() {
    guard view != nil else { return }
    view?.vertical.toggle()
    viewSeparatorDrag = nil
    scrollbarDrag = nil
    redrawBuffer()
  }

  func toggleViewFullscreen() {
    lock.withLock {
      guard view != nil else { return }
      view?.fullscreen.toggle()
      viewSeparatorDrag = nil
      scrollbarDrag = nil
      redrawBuffer()
    }
  }

  /// Setting changes apply to every pane; only the focused pane jumps to its first hit.
  private func highlightFirstHit() {
    TerminalConversationScope.$id.withValue(nil) {
      transcript.configureHighlight(ui.highlight)
      updateViewBuffer()
      view?.buffer.configureHighlight(ui.highlight)
      if view?.focused == true, viewHeight > 0 {
        let width = paneContentWidth(inView: true)
        _ = view?.buffer.scrollToFirstHighlight(width: width)
      } else {
        _ = transcript.scrollToFirstHighlight(width: paneContentWidth(inView: false))
      }
    }
  }

  func scrollToHighlight() {
    lock.withLock {
      guard active, ui.mode == .buffer else { return }
      refreshSize()
      highlightFirstHit()
      redrawBuffer()
    }
  }

  func toggleViewFocus() -> Bool {
    lock.withLock {
      guard active, let focused = view?.focused, viewHeight > 0 else { return false }
      setViewFocus(!focused)
      return true
    }
  }

  func focusPrompt() {
    lock.withLock { setViewFocus(false) }
  }

  /// Called under the screen lock.
  private func setViewFocus(_ focused: Bool) {
    guard let previous = view?.focused, previous != focused else { return }
    view?.focused = focused
    guard active else { return }
    drawViewRows()
    if isVerticalView { drawStatusLine() }
    placeCaret()
  }

  func scrollView(lines: Int) {
    lock.withLock {
      guard active, ui.mode == .buffer, viewHeight > 0 else { return }
      refreshSize()
      updateViewBuffer()
      let height = viewContentHeight
      let width = paneContentWidth(inView: true)
      if view?.buffer.scroll(lines: lines, width: width, height: height) == true {
        requestScrollDraw(.view)
      }
    }
  }

  func handleMouse(_ event: TerminalMouseEvent, allowViewFocus: Bool) -> TerminalMouseSelection? {
    // A routine click on a tab or a disclosure must not repaint the
    // entire old viewport before navigating to the new one.
    if case .press = event.action, lock.withLock({ textSelection != nil }) { dismissSelection() }
    if event.row <= 2 {
      let (handled, selection) = handleTabMouse(event)
      if handled { return selection }
    }
    if case .rightPress = event.action { return nil }
    if case .scroll(let direction, let horizontal) = event.action {
      if !horizontal { scrollOutput(wheel: direction, pages: 0, toEnd: nil, mouse: event) }
      return nil
    }
    var historyRequest: (loader: @Sendable (TerminalHistoryPage) -> Void, page: TerminalHistoryPage)?
    var viewSelection: TerminalMouseSelection?
    lock.withLock {
      guard active, ui.mode == .buffer else { return }
      refreshSize()
      if case .press = event.action, let frame = notificationFrame,
        frame.rows.contains(event.row), frame.columns.contains(event.column) {
        notifications.removeAll()
        drawMainRows()
        return
      }
      // Mouse hit-testing must use the viewport after any queued wheel reports.
      if !pendingScrollDraw.isEmpty { drawScrollFrame() }
      switch event.action {
      case .drag, .release:
        if textSelection?.dragging == true {
          viewSelection = handleTextDrag(event, allowViewFocus: allowViewFocus)
          return
        }
      default: break
      }
      if case .press = event.action, event.row == statusRow, contextCells?.contains(event.column) == true,
        let context = statusContext, let window = context.windowTokens {
        let prefix = context.isEstimated ? "~" : ""
        _ = showNotificationLocked("Context \(prefix)\(context.usedTokens)/\(window) tokens · \(max(0, window - context.usedTokens)) left")
        placeCaret()
        return
      }
      if case .press = event.action, event.row == statusRow,
        statusPositionCells?.contains(event.column) == true
      {
        let conversation = outputConversation
        conversation.transcript.follow()
        if conversation.historyWindow?.hasLater == true, let loader = conversation.historyLoader {
          historyRequest = (loader, .latest)
        }
        drawScrollFrame(.main)
        return
      }
      if case .press = event.action, viewHeight > 0, isInViewFooter(event) {
        if viewPositionCells?.contains(event.column) == true {
          view?.buffer.follow()
          drawScrollFrame(.view)
          return
        }
        let offset = event.column - viewColumn
        if offset < viewPickerButton.count, let view, let tab = chatTabs.selected {
          viewSeparatorDrag = nil
          scrollbarDrag = nil
          viewSelection = .pickView(tab, title: view.title)
          return
        }
        if offset >= viewColumns - viewLayoutButton.count {
          toggleViewLayoutLocked()
          return
        }
      }
      let targetsView = scrollbarDrag?.view ?? isInView(event)
      if handleScrollbarMouse(event) {
        if !targetsView, let conversation = conversations[selectedConversation],
          let window = conversation.historyWindow, let loader = conversation.historyLoader
        {
          if event.row <= outputOrigin, conversation.transcript.isAtBeginning, window.hasEarlier {
            historyRequest = (loader, .earlier)
          } else if event.row >= regionBottom, conversation.transcript.isFollowing, window.hasLater
          {
            historyRequest = (loader, .later)
          }
        }
        return
      }
      if case .press = event.action {
        let inOutput = isInOutput(event)
        let inView = isInView(event)
        if allowViewFocus, viewHeight > 0 {
          if (inView && sessionAtMouseRow(event.row) == nil)
            || ((isVerticalView || view?.fullscreen == true) && isInViewFooter(event)) {
            setViewFocus(true)
          } else if inOutput || (event.row == statusRow && event.column <= statusColumns)
            || (event.row >= firstInputRow && event.row <= rows && event.column <= columns)
          {
            setViewFocus(false)
          }
        }
        if var pane = inView ? viewTextPane : outputTextPane, pane.contains(event) {
          pane.offset = textPaneOffset(inView: inView, width: pane.width)
          if inView { viewTextPane = pane } else { outputTextPane = pane }
          let point = pane.point(at: event)
          textSelection = TerminalTextSelection(inView: inView, anchor: point, end: point)
          viewSeparatorDrag = nil
          return
        }
      }
      guard viewHeight > 0, view?.fullscreen != true else { viewSeparatorDrag = nil; return }
      switch event.action {
      case .press:
        let onSeparator = isVerticalView
          ? event.column == viewColumn - 1 && event.row <= regionBottom
          : isInViewFooter(event)
        viewSeparatorDrag = onSeparator ? .pressed(column: event.column, row: event.row) : nil
        return
      case .drag:
        guard viewSeparatorDrag != nil else { return }
        queueViewSeparator(at: isVerticalView ? event.column : event.row)
      case .release:
        guard let drag = viewSeparatorDrag else { return }
        viewSeparatorDrag = nil
        // The horizontal footer also serves as the divider. A click focuses
        // the view once the button is released without dragging.
        if case .pressed(let column, let row) = drag, event.column == column, event.row == row {
          if allowViewFocus, !isVerticalView, isInViewFooter(event) { setViewFocus(true) }
          return
        }
        moveViewSeparator(to: isVerticalView ? event.column : event.row)
      case .scroll, .rightPress:
        return
      }
    }
    if let historyRequest { historyRequest.loader(historyRequest.page) }
    return viewSelection
  }

  private func queueViewSeparator(at position: Int) {
    if case .dragging(_, let frame?) = viewSeparatorDrag {
      viewSeparatorDrag = .dragging(position: position, frame: frame)
      return
    }
    // Let queued motion reports settle on the latest cell before reflowing.
    // Release always applies its final position immediately.
    let frame = UUID()
    viewSeparatorDrag = .dragging(position: position, frame: frame)
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in
      guard let self else { return }
      self.lock.withLock {
        guard case .dragging(let position, let pendingFrame) = self.viewSeparatorDrag,
          pendingFrame == frame else { return }
        self.viewSeparatorDrag = .dragging(position: position, frame: nil)
        self.refreshSize()
        self.moveViewSeparator(to: position)
      }
    }
  }

  private func moveViewSeparator(to position: Int) {
    guard active, viewHeight > 0, view?.fullscreen != true else { return }
    if isVerticalView {
      let previousWidth = viewColumns
      let width = max(1, min(columns - 2, columns - position))
      view?.preferredWidth = width
      guard width != previousWidth else { return }
      paintedOutputRows = []
      paintedViewRows = []
    } else {
      let previousHeight = viewHeight
      let height = TerminalView.height(availableRows: contentHeight, preferredHeight: position - contentOrigin)
      view?.preferredHeight = height
      guard height != previousHeight else { return }
    }
    writeFrame {
      drawOutputRows()
      drawStatusLine()
    }
  }

  private func handleTextDrag(_ event: TerminalMouseEvent, allowViewFocus: Bool) -> TerminalMouseSelection? {
    guard var selection = textSelection,
      let pane = selection.inView ? viewTextPane : outputTextPane else { return nil }
    selection.end = pane.point(at: event)
    selection.moved = selection.moved || selection.anchor != selection.end || !pane.contains(event)
    if case .release = event.action { selection.dragging = false }
    selection.scrollEvent = selection.dragging && pane.scrollDirection(at: event) != 0 ? event : nil
    if selection.dragging || selection.moved {
      textSelection = selection
      drawTextSelection(inView: selection.inView)
      if textSelection?.scrollEvent != nil { startSelectionScroll() }
      return nil
    }

    // Text rows may also be clickable. Activate them on release after a stationary press.
    textSelection = nil
    if selection.inView {
      if let source = view?.source, let id = projectedConversationID(source),
        let start = view?.buffer.activityHeader(at: event.row - pane.row),
        conversations[id]?.transcript.toggleActivityFrame(start: start) == true
      {
        view?.buffer.pinViewport(activity: start)
        drawOutputRows()
        placeCaret()
        return nil
      }
      if let source = view?.source, let id = projectedConversationID(source),
        let index = view?.buffer.toolCall(at: event.row - pane.row)
      {
        view?.buffer.pinViewport()
        conversations[id]?.transcript.toggleToolCall(index)
        drawOutputRows()
        placeCaret()
        return nil
      }
      guard allowViewFocus, let session = sessionAtMouseRow(event.row) else { return nil }
      setViewFocus(false)
      return .agent(session)
    }
    let row = event.row - outputOrigin
    if let index = transcript.toolCall(at: row) {
      transcript.pinViewport()
      transcript.toggleToolCall(index)
    } else if !transcript.toggleDetails(row: row) && !transcript.toggleActivityFrame(row: row)
      && !transcript.toggleToolGroup(row: row, showLatest: true) {
      return nil
    }
    drawOutputRows()
    placeCaret()
    return nil
  }

  private func startSelectionScroll() {
    guard selectionScroll == nil else { return }
    let id = UUID()
    let timer = DispatchSource.makeTimerSource(queue: .global())
    timer.schedule(deadline: .now(), repeating: .milliseconds(65))
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      self.lock.withLock {
        guard self.selectionScroll?.id == id else { return }
        self.scrollTextSelection()
      }
    }
    selectionScroll = (id, timer)
    timer.resume()
  }

  private func stopSelectionScroll() {
    selectionScroll?.timer.cancel()
    selectionScroll = nil
  }

  private func scrollTextSelection() {
    refreshSize()
    guard dialog == nil, let selection = textSelection, let event = selection.scrollEvent,
      let pane = selection.inView ? viewTextPane : outputTextPane else {
      stopSelectionScroll()
      return
    }
    let direction = pane.scrollDirection(at: event)
    let moved = TerminalConversationScope.$id.withValue(nil) {
      if selection.inView {
        updateViewBuffer()
        return view?.buffer.scroll(lines: direction, width: pane.width, height: pane.lines.count) ?? false
      }
      return transcript.scroll(lines: direction, width: pane.width, height: pane.lines.count)
    }
    if moved { drawScrollFrame(selection.inView ? .view : .main) } else { stopSelectionScroll() }
  }

  private func sessionAtMouseRow(_ row: Int) -> REPLAgentSwitch? {
    guard let sessions = view?.sessions,
      let index = view?.buffer.visibleLine(at: row - contentOrigin),
      sessions.rows.indices.contains(index) else { return nil }
    return .session(chatID: sessions.chatID, pid: sessions.rows[index].pid)
  }

  private func handleTabMouse(_ event: TerminalMouseEvent) -> (Bool, TerminalMouseSelection?) {
    lock.withLock {
      guard active, ui.mode == .buffer, drawnTabRows.indices.contains(event.row - 1) else { return (false, nil) }
      let action: TerminalChatTabs.Action?
      switch event.action {
      case .scroll(let direction, _):
        action = .scroll(direction)
      case .press, .rightPress:
        viewSeparatorDrag = nil
        scrollbarDrag = nil
        var column = 1
        action = drawnTabRows[event.row - 1].first { cell in
          let start = column
          column += Self.displayWidth(cell.text)
          return (start..<column).contains(event.column)
        }?.action
      case .release, .drag: return (false, nil)
      }
      if case .rightPress = event.action {
        switch action {
        case .select(.chat(let id)), .select(.close(.some(let id))):
          return (true, .tab(.menu(id, column: event.column)))
        default: return (true, nil)
        }
      }
      switch action {
      case .select(let target): return (true, .tab(target))
      case .agent(let target): return (true, .agent(target))
      case .toggleView: return (true, chatTabs.selected.map(TerminalMouseSelection.toggleView))
      case .scroll(let direction):
        chatTabs.scroll(direction, row: event.row)
        drawChatTabs()
        placeCaret()
      case nil: break
      }
      return (true, nil)
    }
  }

  /// Enters raw mode, reserves the bottom rows, and draws them. Call before the
  /// input thread starts reading: locating the cursor needs stdin for a moment.
  func activate() {
    lock.withLock { activateLocked() }
  }

  private func activateLocked(enterBuffer: Bool = true) {
    guard !active else { return }
    measure()
    var raw = termios()
    guard tcgetattr(STDIN_FILENO, &cooked) == 0 else { return }
    raw = cooked
    raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
    raw.c_iflag &= ~tcflag_t(IXON | ICRNL)
    #if os(Windows)
    WindowsConsole.prepareRawMode(&raw)
    #endif
    guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else { return }
    active = true
    if let directory = viewDiffDirectory { watchViewDiffsLocked(in: directory) }
    watchViewJobsLocked()
    paintedPanelRows = []
    clampInputRows()
    if ui.mode == .buffer {
      // Kitty keeps a separate keyboard mode stack for the alternate screen.
      write((enterBuffer ? Self.enterBuffer : "") + TerminalInputModes.enable + mouseTracking)
      redrawBuffer()
      watchResizes()
      updateActivityTimer()
      return
    }
    // One newline per reserved row scrolls exactly as much as it takes for
    // the current row to end up inside the region, whatever row it was on.
    let row = currentOutputRow(fallback: rows)
    let bottom = regionBottom
    var out = TerminalInputModes.enable
    out += String(repeating: "\n", count: reservedRows)
    out += "\u{1B}[1;\(bottom)r"
    out += move(row: min(row, bottom), column: 1)
    out += Self.saveCursor
    write(out)
    outputEndedLine = true
    drawStatusRow()
    drawInputRows()
    placeCaret()
    watchResizes()
    updateActivityTimer()
  }

  /// Gives the whole terminal back: the region is released, the reserved rows
  /// are cleared, and the tty returns to the mode the shell left it in.
  func deactivate() {
    lock.withLock { stopViewTask(); deactivateLocked() }
  }

  /// Steps aside for another program that needs the tty, then comes back with
  /// the same status and input on screen.
  func suspendTerminal(_ action: () -> Void) {
    lock.withLock {
      let wasActive = active
      if wasActive { deactivateLocked() }
      action()
      if wasActive { activateLocked() }
    }
  }

  /// Network terminals await reads and writes while the REPL input is parked.
  /// Release the screen lock across those awaits so transport callbacks can run.
  func suspendTerminalAsync(_ action: () async throws -> Void) async rethrows {
    let wasActive = lock.withLock {
      let wasActive = active
      if wasActive { deactivateLocked() }
      suspendedWrites = []
      return wasActive
    }
    defer {
      let writes = lock.withLock {
        let writes = suspendedWrites ?? []
        suspendedWrites = nil
        if wasActive { activateLocked() }
        return writes
      }
      for (text, handle) in writes { write(text, to: handle) }
    }
    try await action()
  }

  /// Restore cooked input immediately, but keep the buffer visible until the
  /// command requests a handoff. Short commands can return without switching
  /// screens; interactive programs start with the correct tty settings.
  func suspendTerminal(deferBufferHandoff action: (_ handoff: () -> Void) -> Void) {
    lock.withLock {
      guard active, ui.mode == .buffer else {
        action({})
        return
      }
      deactivateLocked(leaveBuffer: false)
      var handedOff = false
      action {
        guard !handedOff else { return }
        write(Self.leaveBuffer)
        handedOff = true
      }
      activateLocked(enterBuffer: handedOff)
    }
  }

  /// Tool handoffs require the REPL to own the terminal.
  func handOverTerminal(_ action: () throws -> Void) throws {
    try lock.withLock {
      guard active else {
        throw NSError(domain: "pmai.terminal", code: 1, userInfo: [
          NSLocalizedDescriptionKey: "The terminal is currently owned by another interface. Return to the pmai prompt before running an interactive program."
        ])
      }
      deactivateLocked()
      defer { activateLocked() }
      try action()
    }
  }

  private func deactivateLocked(leaveBuffer: Bool = true) {
    guard active else { return }
    pendingScrollDraw = []
    scrollDrawGeneration &+= 1
    viewSeparatorDrag = nil
    scrollbarDrag = nil
    paintedStatusKey = nil
    textSelection = nil
    refreshSize()
    setCursorHidden(false)
    if view?.source == .diffs || view?.source == .jobs { stopViewTask() }
    notifications.removeAll()
    resizeTimer?.cancel()
    resizeTimer = nil
    #if !os(Windows)
    resizeSource?.cancel()
    resizeSource = nil
    #endif
    activitySource?.cancel()
    activitySource = nil
    if ui.mode == .buffer {
      write(Self.disableMouse + TerminalInputModes.disable + (leaveBuffer ? Self.leaveBuffer : ""))
      _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &cooked)
      active = false
      return
    }
    write(Self.restoreCursor + (outputEndedLine ? "" : "\n"))
    // Resetting the region homes the cursor.  We use our tracked row so we
    // never have to ask the terminal for its cursor position (which risks
    // leaking CPR responses like `[9;1R` into the prompt).
    let row = currentOutputRow(fallback: regionBottom)
    write(
      "\u{1B}[r" + move(row: max(1, row), column: 1) + "\n" + Self.clearBelow
        + TerminalInputModes.disable)
    _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &cooked)
    active = false
  }

  // MARK: - Output

  func configureTools(_ display: ToolResultDisplay) {
    lock.withLock {
      guard ui.tools != display else { return }
      ui.tools = display
      transcript.configureTools(display)
      guard active, ui.mode == .buffer else { return }
      redrawBuffer()
    }
  }

  func writeTool(call: ToolCall?, result: ToolResult?, prefix: String, block: Int?) -> Int {
    lock.withLock {
      if isOutputVisible { refreshSize() }
      let line = block.flatMap { toolBlocks.removeValue(forKey: $0) }
      let index = transcript.appendTool(call: call, result: result, prefix: prefix, to: line)
      let handle = nextToolBlock
      nextToolBlock += 1
      if result == nil { toolBlocks[handle] = index }
      if ui.mode == .buffer {
        outputEndedLine = true
        if prepareOutputDrawing() { requestScrollDraw() }
      }
      return handle
    }
  }

  func configureMarkdown(_ renderer: MarkdownTerminalRenderer?) {
    lock.withLock {
      markdownTemplate = renderer
      for conversation in conversations.values { conversation.transcript.configureMarkdown(renderer) }
      transcript.configureMarkdown(renderer)
      view?.configureMarkdown(renderer)
      guard ui.mode == .buffer, prepareOutputDrawing() else { return }
      redrawBuffer()
    }
  }

  func writeReply(_ text: String, rendered: String) -> Int {
    lock.withLock {
      if isOutputVisible { refreshSize() }
      let block = transcript.appendReply(text, to: replyBlock)
      replyBlock = block
      if ui.mode == .buffer { outputEndedLine = true }
      guard prepareOutputDrawing() else { return block }
      if ui.mode == .buffer {
        requestScrollDraw()
      } else if !rendered.isEmpty {
        write(Self.restoreCursor + rendered + Self.saveCursor)
        outputEndedLine = rendered.hasSuffix("\n")
      }
      if ui.mode != .buffer { placeCaret() }
      return block
    }
  }

  func markReplyActivity(_ blocks: Set<Int>) {
    lock.withLock {
      for block in blocks.sorted() { transcript.markReplyActivity(block) }
      if prepareOutputDrawing() { requestScrollDraw() }
    }
  }

  func writeQueuedMessage(_ message: AgentMessage, label: String) {
    lock.withLock {
      transcript.appendQueuedMessage(message, label: label)
      if active, ui.mode == .buffer { requestScrollDraw() }
    }
  }

  func updateQueuedMessage(_ message: AgentMessage) {
    lock.withLock {
      var changed = false
      for conversation in conversations.values {
        if conversation.transcript.updateQueuedMessage(message) { changed = true }
      }
      if changed, active, ui.mode == .buffer { requestScrollDraw() }
    }
  }

  func discardQueuedMessages(where matches: (String) -> Bool) {
    lock.withLock {
      if discardQueuedMessagesLocked(where: matches), active, ui.mode == .buffer {
        requestScrollDraw()
      }
    }
  }

  private func discardQueuedMessagesLocked(where matches: (String) -> Bool) -> Bool {
    var changed = false
    for conversation in conversations.values {
      if conversation.transcript.discardQueuedMessages(where: matches) { changed = true }
    }
    return changed
  }

  func writeUserMessage(_ text: String, prompt: String, queuedMessageID: String? = nil) {
    lock.withLock {
      refreshSize()
      let removedPreview = queuedMessageID.map { id in
        discardQueuedMessagesLocked { $0 == id }
      } ?? false
      transcript.appendUserMessage(text, prompt: prompt)
      if removedPreview, active, ui.mode == .buffer, !isOutputVisible { requestScrollDraw() }
      guard prepareOutputDrawing() else { return }
      if ui.mode == .buffer {
        requestScrollDraw()
      } else {
        let rendered = TerminalOutputBuffer.userMessage(text, prompt: prompt,
          width: max(1, columns - 1), colors: bufferColorsEnabled ? ui : nil,
          markdown: markdownTemplate)
        write(Self.restoreCursor + (outputEndedLine ? "" : "\n")
          + rendered + "\n" + Self.saveCursor)
        placeCaret()
      }
      outputEndedLine = true
    }
  }

  func writeDisclosure(title: String, text: String, markdown: Bool) -> Bool {
    lock.withLock {
      guard ui.mode == .buffer else { return false }
      transcript.appendDisclosure(title: title, text: text, markdown: markdown)
      outputEndedLine = true
      if prepareOutputDrawing() { requestScrollDraw() }
      return true
    }
  }

  /// A command document is a separate completed block, so later reply deltas
  /// cannot be appended into its table or list.
  func writeMarkdown(_ text: String, rendered: String) {
    lock.withLock {
      refreshSize()
      let block = transcript.appendReply(text)
      transcript.finishReply(block)
      guard prepareOutputDrawing() else { return }
      if ui.mode == .buffer {
        requestScrollDraw()
      } else {
        write(Self.restoreCursor + rendered + Self.saveCursor)
      }
      outputEndedLine = true
      if ui.mode != .buffer { placeCaret() }
    }
  }

  func finishReply(rendered: String, messageID: String? = nil) {
    lock.withLock {
      guard let replyBlock else { return }
      transcript.finishReply(replyBlock)
      if let messageID { outputConversation.messageReplyBlocks[messageID] = replyBlock }
      self.replyBlock = nil
      guard prepareOutputDrawing() else { return }
      if ui.mode == .buffer {
        requestScrollDraw()
      } else if !rendered.isEmpty {
        write(Self.restoreCursor + rendered + Self.saveCursor)
        outputEndedLine = rendered.hasSuffix("\n")
      }
      if ui.mode != .buffer { placeCaret() }
    }
  }

  func showReplyRating(_ rating: MessageRating, messageID: String) -> Bool {
    lock.withLock {
      guard let block = outputConversation.messageReplyBlocks[messageID] else { return false }
      transcript.setReplyRating(rating, at: block)
      guard ui.mode == .buffer else { return false }
      if prepareOutputDrawing() { requestScrollDraw() }
      return true
    }
  }

  /// Retains reasoning for /view thinking. Classic full mode also prints it.
  func writeThinking(_ text: String, full: Bool) {
    guard !text.isEmpty else { return }
    lock.withLock {
      if isOutputVisible { refreshSize() }
      let starting = thinkingBlock == nil
      thinkingBlock = transcript.appendThinking(text, to: thinkingBlock)
      // Opening the block can move an Activity border. Subsequent deltas
      // only change the status preview (drawn by setThinking) and /view thinking.
      if ui.mode == .buffer, !starting {
        if active, isOutputVisible, view?.source == .thinking { requestScrollDraw(.view) }
        return
      }
      guard prepareOutputDrawing() else { return }
      if ui.mode == .buffer {
        outputEndedLine = true
        requestScrollDraw()
      } else if full {
        write(Self.restoreCursor + text + Self.saveCursor)
        outputEndedLine = text.hasSuffix("\n")
      }
      if ui.mode != .buffer { placeCaret() }
    }
  }

  func finishThinking() {
    lock.withLock {
      guard let thinkingBlock else { return }
      transcript.finishThinking(thinkingBlock)
      self.thinkingBlock = nil
      guard prepareOutputDrawing() else { return }
      if ui.mode == .buffer {
        requestScrollDraw()
      } else if !outputEndedLine {
        write(Self.restoreCursor + "\n" + Self.saveCursor)
        outputEndedLine = true
      }
      if ui.mode != .buffer { placeCaret() }
    }
  }

  func appendThinkingBlock(_ text: String) {
    lock.withLock {
      refreshSize()
      let block = transcript.appendThinking(text)
      transcript.finishThinking(block)
      guard ui.mode == .buffer, prepareOutputDrawing() else { return }
      requestScrollDraw()
      if ui.mode != .buffer { placeCaret() }
    }
  }

  /// Writes into the scroll region, leaving the caret on the input row.
  func write(_ text: String, to handle: FileHandle) {
    guard !text.isEmpty else { return }
    lock.withLock {
      // Background notices belong to the REPL after the host releases the tty.
      if suspendedWrites != nil { suspendedWrites?.append((text, handle)); return }
      guard active else {
        handle.write(Data(TerminalThemeStyle.resolve(text).utf8))
        return
      }
      if isOutputVisible { refreshSize() }
      transcript.append(text)
      guard prepareOutputDrawing() else { return }
      if ui.mode == .buffer {
        outputEndedLine = text.hasSuffix("\n")
        drawOutputRows()
        placeCaret()
        return
      }
      if handle === FileHandle.standardOutput {
        write(Self.restoreCursor + text + Self.saveCursor)
      } else {
        write(Self.restoreCursor)
        handle.write(Data(TerminalThemeStyle.resolve(text).utf8))
        write(Self.saveCursor)
      }
      outputEndedLine = text.hasSuffix("\n")
      placeCaret()
    }
  }

  /// Replaces the status line above the input; an unchanged line is not redrawn.
  func setStatus(
    _ text: String, context: ContextUsage? = nil, animating: Bool = false, attention: Bool = false, question: String? = nil,
    waiting: Bool? = nil
  ) {
    setStatus(
      text, context: context, animating: animating, style: nil, attention: attention, question: question, waiting: waiting)
  }

  /// Replaces the status line and optionally switches the Braille animation style.
  func setStatus(
    _ text: String, context: ContextUsage? = nil, animating: Bool, style: BrailleAnimator.Style?, attention: Bool = false,
    question: String? = nil, waiting: Bool? = nil
  ) {
    lock.withLock {
      refreshSize()
      let questionChanged = questionText != question
      if questionChanged {
        let previousCount = inputRows.count + panelRows.count
        questionText = question
        clampInputRows()
        if active {
          resizeRegion(inputRows: previousCount, to: inputRows.count + panelRows.count)
          paintedPanelRows = []
          drawInputRows()
        }
      }
      let attentionChanged = statusNeedsAttention != attention
      statusNeedsAttention = attention
      let animationChanged = animatingStatus != animating
      animatingStatus = animating
      var activityRestarted = animationChanged && animating
      let isWaiting = waiting ?? animating
      let waitingChanged = isWaiting != (activityStartedAt != nil)
      if waitingChanged {
        activityStartedAt = isWaiting ? DispatchTime.now().uptimeNanoseconds : nil
        displayedActivitySecond = 0
        scheduleResizeChecks()
      }
      if animationChanged {
        displayedActivitySecond = 0
        if animating {
          animator = BrailleAnimator.randomStyle()
          animator.start()
        }
      }
      if let style {
        animator = style == .random ? BrailleAnimator.randomStyle() : BrailleAnimator(style: style)
        animator.start()
        activityRestarted = true
      }
      updateActivityTimer()
      guard text != statusText || context != statusContext || animationChanged || waitingChanged || activityRestarted || attentionChanged || questionChanged
      else { return }
      statusContext = context
      statusText = text
      // Keep the status current while a completion menu is visible.
      guard active else { return }
      drawStatusRow()
      placeCaret()
    }
  }

  func setVoiceConversation(_ id: String, parent: String) {
    lock.withLock {
      voiceConversation = id
      voiceParentConversation = parent
      seedConversationLocked(id, messages: [])
      if active, ui.mode == .buffer { redrawBuffer() }
    }
  }

  /// Echo voice activity into the text conversation unless it is already being watched.
  var voiceOutputDestination: String? {
    lock.withLock {
      guard !(view?.source == .voice && viewHeight > 0),
        selectedConversation != voiceConversation else { return nil }
      return voiceParentConversation
    }
  }

  /// Voice gets a dedicated reserved row, or a fixed header in its view.
  func setVoiceStatus(_ text: String?) {
    lock.withLock {
      guard voiceStatus != text else { return }
      refreshSize()
      let previous = panelRows
      voiceStatus = text
      layoutPanel()
      guard active else { return }
      if previous.count != panelRows.count {
        resizeRegion(inputRows: inputRows.count + previous.count,
          to: inputRows.count + panelRows.count)
        drawStatusRow()
        drawInputRows()
      } else { drawPanelRows() }
      if ui.mode == .buffer, view?.source == .voice { drawViewRows() }
      placeCaret()
    }
  }

  /// Emits an ANSI command without treating it as scrolling output.
  func emitControlSequence(_ sequence: String) {
    lock.withLock { write(sequence) }
  }

  /// Classic previews can leave blank rows between model turns.
  func setThinking(_ text: String?, display: ThinkingDisplay? = nil) {
    lock.withLock {
      refreshSize()
      let conversation = outputConversation
      guard conversation.thinkingText != text || conversation.thinkingDisplay != display else { return }
      conversation.thinkingText = text
      conversation.thinkingDisplay = display
      guard isOutputVisible else { return }
      if ui.mode == .buffer {
        if active { drawStatusLine() }
        return
      }
      guard questionText == nil else { return }
      let previousRows = panelRows
      layoutPanel()
      guard panelRows != previousRows else { return }
      guard active else { return }
      if panelRows.count != previousRows.count {
        resizeRegion(
          inputRows: inputRows.count + previousRows.count,
          to: inputRows.count + panelRows.count)
        drawStatusRow()
        drawInputRows()
      } else {
        drawPanelRows()
      }
      placeCaret()
    }
  }

  // MARK: - LineEditorSurface

  /// Up to half the screen, so the output keeps room of its own.
  func maximumInputRows() -> Int {
    lock.withLock {
      refreshSize()
      return maximumInputRowsLocked
    }
  }

  private var maximumInputRowsLocked: Int {
    max(1, min(rows / 2, rows - 5, rows - 2 - panelRows.count))
  }

  func drawInput(rows: [String], caretRow: Int, caretColumn: Int) {
    lock.withLock {
      refreshSize()
      let previousCount = inputRows.count
      inputRows = rows.isEmpty ? [""] : rows
      self.caretRow = caretRow
      self.caretColumn = caretColumn
      guard active else { return }
      clampInputRows()
      if inputRows.count != previousCount {
        resizeRegion(
          inputRows: previousCount + panelRows.count, to: inputRows.count + panelRows.count)
        drawStatusRow()
      }
      drawInputRows()
      placeCaret()
    }
  }

  func acceptInput(styled: String) {
    acceptInput(styled: styled, userMessage: nil)
  }

  func acceptUserInput(text: String, styled: String) {
    acceptInput(styled: styled, userMessage: text)
  }

  func clearSubmittedInput() {
    acceptInput(styled: nil, userMessage: nil)
  }

  private func acceptInput(styled: String?, userMessage: String?) {
    lock.withLock {
      refreshSize()
      let previousCount = inputRows.count
      inputRows = [""]
      caretRow = 0
      caretColumn = 0
      guard active else { return }
      let hideCommand = ui.mode == .buffer && userMessage.map(TerminalOutputBuffer.isCommand) == true
      if let userMessage {
        if !hideCommand { transcript.appendUserMessage(userMessage) }
      } else if let styled {
        transcript.append((outputEndedLine ? "" : "\n") + styled + "\n")
      }
      if ui.mode == .buffer {
        transcript.follow()
        if styled != nil && !hideCommand { outputEndedLine = true }
        if previousCount != 1 {
          redrawBuffer()
        } else {
          drawOutputRows()
          drawStatusRow()
          drawInputRows()
          placeCaret()
        }
        return
      }
      if let styled {
        write(Self.restoreCursor + (outputEndedLine ? "" : "\n") + styled + "\n" + Self.saveCursor)
        outputEndedLine = true
      }
      if previousCount != 1 {
        resizeRegion(inputRows: previousCount + panelRows.count, to: 1 + panelRows.count)
        drawStatusRow()
      }
      drawInputRows()
      placeCaret()
    }
  }

  func cancelInput() {
    acceptInput(styled: "^C")
  }

  func dismissSelection() {
    lock.withLock {
      guard active, ui.mode == .buffer else { return }
      refreshSize()
      // Repaint to clear the app selection and any Shift+mouse selection
      // held by the terminal while keeping both panes' scroll anchors.
      writeFrame {
        write("\u{1B}[2J")
        redrawBuffer()
      }
    }
  }

  func copyTextSelection() -> Bool {
    let text = lock.withLock { () -> String? in
      guard active, textSelection != nil else { return nil }
      refreshSize()
      if !pendingScrollDraw.isEmpty { drawScrollFrame() }
      guard let selection = textSelection,
        let pane = selection.inView ? viewTextPane : outputTextPane else { return nil }
      let lines: ArraySlice<TerminalOutputBuffer.Row>
      if selection.rows.clamped(to: pane.rows) == selection.rows {
        lines = pane.lines(in: selection.rows)
      } else {
        lines = TerminalConversationScope.$id.withValue(nil) {
          let rows = selection.inView
            ? view?.buffer.textRows(in: selection.rows, width: pane.width) ?? []
            : transcript.textRows(in: selection.rows, width: pane.width)
          return rows[...]
        }
      }
      let text = selection.text(in: lines, width: pane.width)
      guard !text.isEmpty else { return nil }
      textSelection = nil
      drawTextSelection(inView: selection.inView)
      return text
    }
    guard let text else { return false }
    let copyInTerminal = ProcessInfo.processInfo.environment["SSH_TTY"] != nil
    if copyInTerminal {
      copyToTerminalClipboard(text)
    } else {
      Task {
        do { try await SystemClipboard.write(text) }
        catch { copyToTerminalClipboard(text) }
      }
    }
    return true
  }

  private func copyToTerminalClipboard(_ text: String) {
    let encoded = Data(text.utf8).base64EncodedString()
    lock.withLock {
      if active { write("\u{1B}]52;c;\(encoded)\u{7}") }
    }
  }

  private func drawTextSelection(inView: Bool) {
    writeFrame {
      if inView { drawViewRows() } else { drawMainRows() }
      placeCaret()
    }
  }

  func clearScreen() {
    clearScreen(clearOutput: false)
  }

  func clearScreen(clearOutput: Bool) {
    lock.withLock {
      guard active else { return }
      refreshSize()
      if clearOutput {
        notifications.removeAll()
        outputConversation.clearOutput()
      }
      if ui.mode == .buffer {
        transcript.follow()
        write("\u{1B}[2J")
        redrawBuffer()
        return
      }
      write("\u{1B}[2J" + move(row: 1, column: 1) + Self.saveCursor)
      outputEndedLine = true
      paintedPanelRows = []
      drawStatusRow()
      drawInputRows()
      placeCaret()
    }
  }

  func emit(_ text: String) {
    write(text, to: .standardOutput)
  }

  /// Called under the screen lock, before tool-group and divider hit-testing.
  private func handleScrollbarMouse(_ event: TerminalMouseEvent) -> Bool {
    if case .press = event.action {
      scrollbarDrag = nil
      let inView = isInView(event)
      guard inView || isInOutput(event) else { return false }
      if inView { updateViewBuffer() }
      let width = paneContentWidth(inView: inView)
      let origin = inView ? viewColumn : outputColumn
      let paneWidth = inView ? viewColumns : outputColumns
      let gutter = max(1, paneWidth - width)
      let barColumn = origin + (ui.scrollbar < 0 ? 0 : paneWidth - gutter)
      guard event.column >= barColumn, event.column < barColumn + gutter,
        width < paneWidth || hasBlockScrollbar(inView: inView) else { return false }
      viewSeparatorDrag = nil
      let height = inView ? viewContentHeight : outputHeight
      let row = event.row - (inView ? contentOrigin + viewHeaderRows : outputOrigin)
      guard row >= 0 else { return false }
      let bar = TerminalConversationScope.$id.withValue(nil) {
        inView
          ? view!.buffer.scrollbar(width: width, height: height)
          : transcript.scrollbar(width: width, height: height)
      }
      guard (bar.leadingRows..<(bar.leadingRows + bar.height)).contains(row) else { return false }
      let grab = bar.thumb.contains(row) ? row - bar.thumb.lowerBound : bar.thumb.count / 2
      // The visible part of Activity can change height or reveal a nested tool
      // group during the drag. Keep mapping the pointer to the original track.
      scrollbarDrag = (inView, bar, grab, event.row)
      // Preserve the grabbed cell rather than jumping when pressing the handle.
      if bar.thumb.contains(row) { return true }
    }
    guard let drag = scrollbarDrag else { return false }
    if case .release = event.action { scrollbarDrag = nil }
    switch event.action {
    case .drag, .release:
      if event.row == drag.row { return true }
    case .press: break
    case .scroll, .rightPress: return false
    }
    scrollbarDrag?.row = event.row
    let height = drag.view ? viewContentHeight : outputHeight
    if drag.view { updateViewBuffer() }
    let width = paneContentWidth(inView: drag.view)
    guard height > 0 else {
      scrollbarDrag = nil
      return true
    }
    TerminalConversationScope.$id.withValue(nil) {
      let row = event.row - (drag.view ? contentOrigin + viewHeaderRows : outputOrigin)
      let offset = drag.bar.offset(at: row, grab: drag.grab)
      if drag.view {
        view?.buffer.scroll(to: offset, width: width, height: height)
      } else {
        transcript.scroll(to: offset, width: width, height: height)
      }
    }
    drawScrollFrame(drag.view ? .view : .main)
    return true
  }

  func scrollOutput(wheel: Int, pages: Int) {
    scrollOutput(wheel: wheel, pages: pages, toEnd: nil)
  }

  func scrollOutput(toEnd: Bool) {
    scrollOutput(wheel: 0, pages: 0, toEnd: toEnd)
  }

  private func scrollOutput(wheel: Int, pages: Int, toEnd: Bool?, mouse: TerminalMouseEvent? = nil) {
    var historyRequest: (loader: @Sendable (TerminalHistoryPage) -> Void, page: TerminalHistoryPage)?
    lock.withLock {
      guard active, ui.mode == .buffer else { return }
      refreshSize()
      let inView = viewHeight > 0 && (mouse.map { isInView($0) || view?.fullscreen == true }
        ?? (view?.focused == true))
      let changed: Bool
      if inView {
        updateViewBuffer()
        let height = viewContentHeight
        let width = paneContentWidth(inView: true)
        changed = view?.buffer.scroll(
          lines: toEnd.map { $0 ? Int.max : Int.min }
            ?? (wheel * max(1, ui.scroll) + pages * max(1, height - 1)),
          width: width, height: height) ?? false
      } else {
        changed = TerminalConversationScope.$id.withValue(nil) {
          let width = paneContentWidth(inView: false)
          let direction = wheel + pages
          if toEnd == nil, direction != 0,
            transcript.scrollToolGroup(direction: direction, width: width, height: outputHeight)
          {
            return true
          }
          return transcript.scroll(
            lines: toEnd.map { $0 ? Int.max : Int.min }
              ?? (wheel * max(1, ui.scroll) + pages * max(1, outputHeight - 1)),
            width: width, height: outputHeight)
        }
      }
      let conversation = outputConversation
      if !inView, let window = conversation.historyWindow, let loader = conversation.historyLoader {
        let direction = toEnd.map { $0 ? 1 : -1 } ?? (wheel + pages)
        if direction < 0, transcript.isAtBeginning, window.hasEarlier { historyRequest = (loader, .earlier) }
        if direction > 0, transcript.isFollowing, window.hasLater { historyRequest = (loader, .later) }
      }
      if changed {
        let panes: Panes = inView ? .view : .main
        if wheel != 0 && pages == 0 {
          requestScrollDraw(panes)
        } else {
          drawScrollFrame(panes)
        }
      }
    }
    if let historyRequest { historyRequest.loader(historyRequest.page) }
  }

  func drawSeparator(styled: String?) {
    // The status row is the separator here, and the REPL keeps it current.
  }

  /// Puts the rotating tab-completion options on the status row above the
  /// prompt, with the selected option on a background of its own, or restores
  /// the REPL's status when the menu closes.
  func drawCompletionMenu(_ menu: CompletionMenu?) {
    lock.withLock {
      refreshSize()
      guard completionMenu != menu else { return }
      completionMenu = menu
      guard active else { return }
      drawStatusRow()
      placeCaret()
    }
  }

  func bell() {
    lock.withLock { write("\u{7}") }
  }

  func suspendProcess() {
    // The Windows console has no job control, so Ctrl+Z is simply ignored.
    #if !os(Windows)
      suspendTerminal {
        // The input thread can inherit a blocked SIGTSTP. SIGSTOP cannot be
        // blocked, so raw mode is restored only after the shell resumes us.
        _ = raise(SIGSTOP)
      }
    #endif
  }

  func pendingInput() -> [UInt8] {
    lock.withLock {
      let pending = typeahead
      typeahead = []
      return pending
    }
  }

  func showDialog(_ dialog: TerminalDialog) -> Bool {
    lock.withLock {
      guard active, ui.mode == .buffer else { return false }
      refreshSize()
      self.dialog = dialog
      placeCaret()
      drawDialog()
      return true
    }
  }

  var activeHelp: HelpBrowser? {
    lock.withLock {
      guard case .help(let browser) = dialog else { return nil }
      return browser
    }
  }

  func helpMouse(_ event: TerminalMouseEvent, browser: inout HelpBrowser) {
    lock.withLock {
      let frame = dialogFrame
      guard (frame.column..<(frame.column + frame.width)).contains(event.column) else { return }
      browser.mouse(event, row: event.row - frame.row - 1, column: event.column - frame.column - 1)
    }
  }

  var activePicker: TerminalListPicker? {
    lock.withLock {
      guard case .list(let picker) = dialog else { return nil }
      return picker
    }
  }

  var pickerSelection: Int? { activePicker?.selected }

  func movePicker(by offset: Int) {
    lock.withLock {
      guard case .list(var picker) = dialog else { return }
      refreshSize()
      let previous = picker.selected
      picker.move(by: offset)
      guard picker.selected != previous else { return }
      dialog = .list(picker)
      drawDialog()
    }
  }

  func filterPicker(_ query: String) {
    lock.withLock {
      guard case .list(var picker) = dialog, picker.filter != query else { return }
      refreshSize()
      picker.setFilter(query)
      dialog = .list(picker)
      drawDialog()
    }
  }

  func showPickerFeedback(_ text: String) {
    lock.withLock {
      guard case .list(var picker) = dialog else { return }
      picker.feedback = TerminalListPicker.singleLine(text)
      dialog = .list(picker)
      drawDialog()
    }
  }

  func closeDialog() {
    lock.withLock {
      guard dialog != nil else { return }
      dialog = nil
      if active, ui.mode == .buffer { redrawBuffer() }
    }
  }

  func selectPickerItem(at event: TerminalMouseEvent) -> Int? {
    lock.withLock {
      refreshSize()
      guard case .list(var picker) = dialog else { return nil }
      let frame = dialogFrame
      guard (frame.column..<(frame.column + frame.width)).contains(event.column) else { return nil }
      let items = picker.visibleItems(height: frame.height - 2 - (picker.feedback == nil ? 0 : 1))
      let index = items.startIndex + event.row - frame.row - 1
      guard items.indices.contains(index) else { return nil }
      picker.select(at: index)
      dialog = .list(picker)
      return items[index]
    }
  }

  func dialogContains(_ event: TerminalMouseEvent) -> Bool {
    lock.withLock {
      let frame = dialogFrame
      return (frame.row..<(frame.row + frame.height)).contains(event.row)
        && (frame.column..<(frame.column + frame.width)).contains(event.column)
    }
  }

  private var dialogFrame: (row: Int, column: Int, height: Int, width: Int) {
    if case .list(let picker) = dialog,
      case .top(let row, let column, let maxItems) = picker.placement {
      let top = min(row, rows - 2)
      let height = min(min(maxItems, picker.labels.count) + 2, rows - top + 1)
      let width = min(40, columns)
      return (top, min(column, columns - width + 1), height, width)
    }
    let vertical = min(3, max(0, (rows - 5) / 2))
    let horizontal = min(3, max(0, (columns - 16) / 2))
    return (vertical + 1, horizontal + 1, rows - 2 * vertical, columns - 2 * horizontal)
  }

  private func drawDialog() {
    guard let dialog else { return }
    let (top, column, height, width) = dialogFrame
    let bordered = width >= 3
    let innerWidth = bordered ? width - 2 : width
    let background = ui.backgroundLine.isEmpty ? ui.inputBackground : ui.backgroundLine
    let base = bufferColorsEnabled ? [
      TerminalLineEditor.backgroundColorCode(background),
      TerminalLineEditor.foregroundColorCode(ui.foreground),
    ].compactMap { $0 } : []
    let selection = bufferColorsEnabled ? [
      TerminalLineEditor.backgroundColorCode(ui.selectionBackground),
      TerminalLineEditor.foregroundColorCode(ui.selectionForeground),
    ].compactMap { $0 } : []
    let style = base.isEmpty ? Self.reset : Self.reset + "\u{1B}[\(base.joined(separator: ";"))m"
    let highlight = selection.isEmpty ? "\u{1B}[7m" : "\u{1B}[\(selection.joined(separator: ";"))m"

    func fill(_ text: String, to width: Int, with cell: String = " ") -> String {
      let clipped = Self.truncated(text, width: width)
      return clipped + String(repeating: cell, count: width - Self.displayWidth(clipped))
    }
    func edge(_ text: String, left: String, right: String) -> String {
      let line = fill(" \(text) ", to: innerWidth, with: bordered ? "─" : " ")
      return bordered ? left + line + right : line
    }

    let (heading, footer, lines): (String, String, [String])
    switch dialog {
    case .help(var browser):
      (heading, footer, lines) = browser.render(width: innerWidth, height: height - 2,
        style: style, highlight: highlight, fill: { fill($0, to: $1) })
      self.dialog = .help(browser)
    case .list(var picker):
      let feedbackRows = picker.feedback == nil ? 0 : 1
      let visible = picker.visibleItems(height: height - 2 - feedbackRows)
      self.dialog = .list(picker)
      heading = picker.filter.map { "Filter / \($0)" } ?? picker.title
      let count = picker.matchCount
      let position = visible.count < count ? " · \(picker.position)/\(count)" : ""
      let escape = picker.returnsOnEscape ? "Esc back" : "Esc cancel"
      if let controls = picker.controls {
        footer = controls + position
      } else if case .top = picker.placement {
        footer = "↑/↓ · Enter · Esc\(position)"
      } else if let toggle = picker.toggle {
        let filter = picker.filter == nil ? "/ filter" : "Ctrl+U clear"
        let action = switch toggle {
        case .group: "Enter open · Space toggle group"
        case .server: "Enter tools · Space toggle server"
        case .item: "Space/Enter toggle"
        }
        footer = "\(action) · Esc \(picker.returnsOnEscape ? "back" : "close") · \(filter)\(position)"
      } else if picker.spaceToggles {
        footer = "Space toggle · Enter save · \(escape)"
      } else {
        let controls = picker.filter == nil ? "/ filter · ↑/↓, j/k, wheel" : "↑/↓, wheel · Ctrl+U clear"
        let edit = picker.editingSelection == nil ? "" : (picker.filter == nil ? "e edit · " : "Ctrl+E edit · ")
        let delete = picker.deletingSelection == nil ? "" : (picker.filter == nil ? "d delete · " : "Ctrl+D delete · ")
        footer = "\(edit)\(delete)\(controls) · Click or Enter select · \(escape)\(position)"
      }
      var listLines = visible.isEmpty ? [fill(" No matching items", to: innerWidth)] : visible.map { index in
        let selected = index == picker.selected
        let label = (selected ? " › " : "   ") + picker.labels[index]
        return (selected ? highlight : "") + fill(label, to: innerWidth)
      }
      if let feedback = picker.feedback, height >= 4 {
        while listLines.count < height - 3 { listLines.append(fill("", to: innerWidth)) }
        listLines.append(fill(" " + feedback, to: innerWidth))
      }
      lines = listLines
    case .value(let title, let beforeCaret, let afterCaret, let detail, let adjusts, let range):
      heading = title
      footer = (range != nil ? "←/→ +/- adjust · " : adjusts ? "+/- adjust · " : "") + "Enter save · Esc back · Ctrl+U clear"
      let prefix = innerWidth > 1 ? " " : ""
      let available = innerWidth - prefix.count
      var before = ""
      var cells = 0
      let cursor = String(afterCaret.first ?? " ")
      let caretWidth = max(1, Self.displayWidth(cursor))
      for character in beforeCaret.reversed() {
        let characterWidth = Self.displayWidth(String(character))
        guard cells + characterWidth + caretWidth <= available else { break }
        before.append(character)
        cells += characterWidth
      }
      let caret = caretWidth <= available && Self.displayWidth(cursor) > 0 ? cursor : " "
      let remaining = available - cells - Self.displayWidth(caret)
      let after = fill(String(afterCaret.dropFirst()), to: remaining)
      var valueLines = [prefix + String(before.reversed()) + highlight + caret + style + after]
      if let range, let value = Double(beforeCaret + afterCaret), range.contains(value), height > 3 {
        let start = String(format: "%g", range.lowerBound)
        let end = String(format: "%g", range.upperBound)
        let width = ui.meters.width(available: available - start.count - end.count - 2, preferred: 28)
        if width > 0 {
          let fraction = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
          let bar = ui.meterStyle.bar(fraction, width: width)
          valueLines.append(prefix + fill(start + " " + bar + " " + end, to: available))
        }
      }
      if let detail, available > 0, height > 2 + valueLines.count {
        var buffer = TerminalOutputBuffer()
        buffer.append(TerminalListPicker.singleLine(detail))
        valueLines += buffer.visibleRows(width: available, height: Int.max).prefix(height - 2 - valueLines.count)
          .map { prefix + fill($0, to: available) }
      }
      lines = valueLines
    }
    var frame = move(row: top, column: column) + style
      + edge(heading, left: "╭", right: "╮")
    for row in 0..<(height - 2) {
      frame += move(row: top + row + 1, column: column)
      if bordered { frame += "│" }
      frame += (row < lines.count ? lines[row] : String(repeating: " ", count: innerWidth)) + style
      if bordered { frame += "│" }
    }
    frame += move(row: top + height - 1, column: column)
      + edge(footer, left: "╰", right: "╯") + Self.reset
    writeFixedRows(frame, showingDialog: true)
  }

  // MARK: - Drawing

  /// The pinned question or thinking preview, status row, and input rows.
  private var reservedRows: Int { 1 + panelRows.count + inputRows.count }

  private var regionBottom: Int { max(1, rows - reservedRows) }

  private var contentOrigin: Int {
    guard ui.mode == .buffer, rows >= 3, !chatTabs.tabs.isEmpty else { return 1 }
    return regionBottom >= 3 && !chatTabs.subtabs.agents.isEmpty ? 3 : 2
  }
  private var contentHeight: Int { max(0, regionBottom - contentOrigin + 1) }

  private var isVerticalView: Bool {
    view?.vertical == true && view?.fullscreen != true && columns >= 3 && contentHeight >= 3
  }

  private var viewHeight: Int {
    guard ui.mode == .buffer, let view else { return 0 }
    if view.fullscreen { return max(0, contentHeight - 1) }
    if isVerticalView { return contentHeight }
    return TerminalView.height(availableRows: contentHeight, preferredHeight: view.preferredHeight)
  }

  private var viewHeaderRows: Int { view?.source == .voice ? 1 : 0 }
  private var viewContentHeight: Int { max(1, viewHeight - viewHeaderRows) }

  private var viewColumns: Int {
    isVerticalView ? max(1, min(columns - 2, view?.preferredWidth ?? (columns - 1) / 2)) : columns
  }
  private var viewColumn: Int { isVerticalView ? outputColumns + 2 : 1 }
  private var viewFooterRow: Int { isVerticalView ? statusRow : contentOrigin + viewHeight }
  private var viewPickerButton: String { viewColumns >= 3 ? "[≡]" : "" }
  private var viewLayoutButton: String { viewColumns >= 7 && view?.fullscreen != true ? "[/]" : "" }
  private var outputColumn: Int { 1 }
  private var outputColumns: Int { isVerticalView ? columns - viewColumns - 1 : columns }
  private var outputOrigin: Int { contentOrigin + (viewHeight > 0 && !isVerticalView ? viewHeight + 1 : 0) }
  private var outputHeight: Int {
    if view?.fullscreen == true, viewHeight > 0 { return 0 }
    return max(0, regionBottom - outputOrigin + 1)
  }

  private func isInView(_ event: TerminalMouseEvent) -> Bool {
    event.row >= contentOrigin && event.row < contentOrigin + viewHeight
      && event.column >= viewColumn && event.column < viewColumn + viewColumns
  }

  private func isInViewFooter(_ event: TerminalMouseEvent) -> Bool {
    event.row == viewFooterRow && (viewColumn..<(viewColumn + viewColumns)).contains(event.column)
  }

  private func isInOutput(_ event: TerminalMouseEvent) -> Bool {
    event.row >= outputOrigin && event.row < outputOrigin + outputHeight
      && event.column >= outputColumn && event.column < outputColumn + outputColumns
  }

  private func paneContentWidth(inView: Bool) -> Int {
    TerminalConversationScope.$id.withValue(nil) {
      if inView {
        let height = viewContentHeight
        let columns = viewColumns
        return view?.buffer.contentWidth(
          columns: columns, height: height, scrollbar: ui.scrollbar) ?? columns
      }
      return transcript.contentWidth(
        columns: outputColumns, height: outputHeight, scrollbar: ui.scrollbar, toolGroupScrollbar: true)
    }
  }

  private func hasBlockScrollbar(inView: Bool) -> Bool {
    TerminalConversationScope.$id.withValue(nil) {
      inView ? view?.buffer.hasBlockScrollbar == true : transcript.hasBlockScrollbar
    }
  }

  private var firstInputRow: Int { rows - inputRows.count + 1 }
  private var statusRow: Int { firstInputRow - 1 }
  private var statusColumns: Int { isVerticalView ? outputColumns : columns }

  /// Moves the region's bottom edge for an input area of another height.
  ///
  /// When the input grows, the region loses rows: its content scrolls up only
  /// as far as the last output needs to stay inside, and the saved output
  /// cursor follows it. When the input shrinks, the region takes the freed
  /// rows back as blank ones below the output, where the next output lands.
  private func resizeRegion(inputRows previousCount: Int, to count: Int) {
    if ui.mode == .buffer {
      scrollbarDrag = nil
      paintedOutputRows = []
      paintedViewRows = []
      write("\u{1B}[1;\(regionBottom)r")
      if drawnTabRows.count != contentOrigin - 1 { drawChatTabs() }
      drawOutputRows()
      return
    }
    let previousBottom = max(1, rows - 1 - previousCount)
    let bottom = max(1, rows - 1 - count)
    var out = ""
    // Every restore is followed by a save: the saved position must survive
    // being restored more than once, and not every terminal keeps it.
    if bottom < previousBottom {
      write(Self.restoreCursor)
      let outputRow = currentOutputRow(fallback: previousBottom)
      out += Self.saveCursor
      let scroll = max(0, min(outputRow, previousBottom) - bottom)
      if scroll > 0 {
        out += move(row: previousBottom, column: 1) + String(repeating: "\n", count: scroll)
        out += Self.restoreCursor + "\u{1B}[\(scroll)A" + Self.saveCursor
      }
      out += "\u{1B}[1;\(bottom)r" + Self.restoreCursor + Self.saveCursor
    } else if bottom > previousBottom {
      out += "\u{1B}[1;\(bottom)r"
      for row in (previousBottom + 1)...bottom {
        out += move(row: row, column: 1) + Self.clearLine
      }
      out += Self.restoreCursor + Self.saveCursor
    }
    write(out)
  }

  private func drawStatusRow() {
    drawPanelRows()
    drawStatusLine()
  }

  private func redrawBuffer() {
    // Repaint the full buffer, including the margins around the dialog.
    let overlay = dialog
    dialog = nil
    paintedStatusKey = nil
    textSelection = nil
    outputTextPane = nil
    viewTextPane = nil
    paintedOutputRows = []
    paintedViewRows = []
    paintedPanelRows = []
    write("\u{1B}[1;\(regionBottom)r")
    drawChatTabs()
    drawOutputRows()
    drawStatusRow()
    drawInputRows()
    dialog = overlay
    placeCaret()
    drawDialog()
  }

  private func drawChatTabs() {
    animatedTabCells.removeAll(keepingCapacity: true)
    if contentOrigin != 3 { chatTabs.agentShortcuts = false }
    guard contentOrigin > 1 else {
      drawnTabRows = []
      updateActivityTimer()
      return
    }
    let width = max(0, columns - 1)
    paintedTabFrame = TerminalChatTabs.spinnerFrame
    drawnTabRows = [chatTabs.layout(width: width, viewOpen: view != nil, workingFrame: paintedTabFrame)]
    if contentOrigin == 3 {
      drawnTabRows.append(chatTabs.agentLayout(width: width, workingFrame: paintedTabFrame))
    }
    let background = bufferColorsEnabled
      ? TerminalLineEditor.backgroundColorCode(ui.backgroundLine) : nil
    let foreground = bufferColorsEnabled
      ? TerminalLineEditor.foregroundColorCode(ui.foreground) : nil
    let selection = bufferColorsEnabled ? [
      TerminalLineEditor.backgroundColorCode(ui.selectionBackground),
      TerminalLineEditor.foregroundColorCode(ui.selectionForeground),
    ].compactMap { $0 } : []
    let inactive = [background, foreground].compactMap { $0 }
    let base = inactive.isEmpty ? "" : "\u{1B}[\(inactive.joined(separator: ";"))m"
    let highlight = selection.isEmpty ? "\u{1B}[1;7m"
      : "\u{1B}[1;\(selection.joined(separator: ";"))m"
    var lines = ""
    for (index, cells) in drawnTabRows.enumerated() {
      let row = index + 1
      lines += move(row: row, column: 1) + Self.reset + base + Self.clearLine
      var column = 1
      for cell in cells {
        let style = cell.selected ? highlight : base
        if cell.animating { animatedTabCells.append((row, column, style)) }
        lines += style + cell.text + Self.reset
        column += Self.displayWidth(cell.text)
      }
    }
    writeFixedRows(lines)
    updateActivityTimer()
  }

  private func drawOutputRows() {
    pendingScrollDraw = []
    scrollDrawGeneration &+= 1
    lastOutputDraw = DispatchTime.now().uptimeNanoseconds
    drawViewRows()
    drawMainRows()
  }

  /// Keep confirmations outside the transcript, including its selection and search data.
  func showNotification(_ value: String) -> Bool {
    lock.withLock { showNotificationLocked(value) }
  }

  private func showNotificationLocked(_ value: String) -> Bool {
    guard active, ui.mode == .buffer, isOutputVisible, outputHeight > 0, outputColumns >= 12 else {
      return false
    }
    let text = TerminalListPicker.singleLine(value)
    let expires = DispatchTime.now() + .seconds(4)
    notifications.removeAll { $0.text == text }
    notifications.insert((text, expires), at: 0)
    if notifications.count > 3 { notifications.removeLast() }
    drawMainRows()
    DispatchQueue.global().asyncAfter(deadline: expires) { [weak self] in
      self?.expireNotifications()
    }
    return true
  }

  private func expireNotifications() {
    lock.withLock {
      let now = DispatchTime.now()
      guard let last = notifications.last, last.expires <= now else { return }
      notifications.removeAll { $0.expires <= now }
      if active, ui.mode == .buffer { drawMainRows() }
    }
  }

  // Compose the overlay into the row cache so moving or removing it repaints
  // the underlying chat, even if none of the transcript text has changed.
  private func overlayNotifications(on lines: inout [String], column: Int, width: Int) {
    guard !notifications.isEmpty, width >= 12, !hasTextSelection else { return }
    let bordered = lines.count >= 5
    let visible = notifications.prefix(min(lines.count, bordered ? lines.count - 2 : 1))
    let maxWidth = min(68, width - 2)
    let inner = min(maxWidth - 6, visible.map { Self.displayWidth($0.text) }.max() ?? 0)
    let left = column + width - inner - 7
    let top = outputOrigin + (lines.count >= 8 ? 1 : 0)
    let background = TerminalLineEditor.backgroundColorCode(ui.backgroundLine)
    func style(_ foreground: String) -> String {
      guard bufferColorsEnabled else { return Self.reset }
      let codes = [background, TerminalLineEditor.foregroundColorCode(foreground)].compactMap { $0 }
      return Self.reset + "\u{1B}[\(codes.joined(separator: ";"))m"
    }
    let accent = style(ui.successForeground)
    let body = style(ui.foreground)
    let edge = String(repeating: "─", count: inner + 4)
    var box = [String]()
    if bordered { box.append(accent + "╭" + edge + "╮") }
    for item in visible {
      let text = Self.truncated(item.text, width: inner)
      let padding = String(repeating: " ", count: max(0, inner - Self.displayWidth(text)))
      box.append(accent + "│ ✓ " + body + text + padding + accent + " │")
    }
    if bordered { box.append(accent + "╰" + edge + "╯") }
    notificationFrame = (top..<(top + box.count), left..<(left + inner + 6))
    for (offset, line) in box.enumerated() {
      lines[top - outputOrigin + offset] += move(row: top + offset, column: left) + line + Self.reset
    }
  }

  private func drawMainRows() {
    notificationFrame = nil
    guard outputHeight > 0 else {
      paintedOutputRows = []
      outputTextPane = nil
      if textSelection?.inView == false { textSelection = nil }
      return
    }
    conversations[selectedConversation]?.shell?.resize(columns: outputColumns, rows: outputHeight)
    var width = outputColumns
    var lines = TerminalConversationScope.$id.withValue(nil) {
      let selection = viewHeight > 0 ? view?.source.selection : nil
      transcript.configureExcluding(selection == .all ? nil : selection)
      transcript.configureHighlight(ui.highlight)
      width = paneContentWidth(inView: false)
      let working = showsWorkingRow && transcript.isFollowing && outputHeight > 1
      var rows = transcript.visibleTextRows(
        width: width, height: outputHeight - (working ? 1 : 0), pinToolGroups: true)
      if working { rows.append(transcript.workingRow(width: width)) }
      return rows
    }
    lines += Array(repeating: .placeholder(), count: max(0, outputHeight - lines.count))
    let column = outputColumn + (ui.scrollbar < 0 ? outputColumns - width : 0)
    var visible = selectedTextRows(lines, inView: false, row: outputOrigin, column: column, width: width)
      .map { paintPaneContent($0, width: width) }
    if width < outputColumns || hasBlockScrollbar(inView: false) {
      let bar = TerminalConversationScope.$id.withValue(nil) {
        transcript.scrollbar(width: width, height: outputHeight)
      }
      visible = visible.enumerated().map { index, text in
        paneRow(text, row: outputOrigin + index, index: index, column: outputColumn,
          columns: outputColumns, width: width, bar: bar)
      }
    }
    overlayNotifications(on: &visible, column: column, width: width)
    var out = ""
    let origin = outputOrigin
    for (index, text) in visible.enumerated() {
      let row = origin + index
      let previousIndex = row - paintedOutputOrigin
      if paintedOutputRows.indices.contains(previousIndex), paintedOutputRows[previousIndex] == text { continue }
      out += clearPaneRow(row: row, column: outputColumn, width: outputColumns, fill: "")
        + text + Self.reset
    }
    paintedOutputRows = visible
    paintedOutputOrigin = origin
    writeFixedRows(out)
  }

  private var scrollbarColors: ConfiguredTerminalUI? {
    bufferColorsEnabled ? ui : nil
  }

  private func textPaneOffset(inView: Bool, width: Int) -> Int {
    TerminalConversationScope.$id.withValue(nil) {
      inView ? view?.buffer.visibleRowOffset(width: width) ?? 0 : transcript.visibleRowOffset(width: width)
    }
  }

  private func selectedTextRows(
    _ lines: [TerminalOutputBuffer.Row], inView: Bool, row: Int, column: Int, width: Int
  ) -> [String] {
    var styled = lines.map(\.text)
    var pane = TerminalTextSelection.Pane(row: row, column: column, width: width, lines: lines)
    let selecting = textSelection?.inView == inView
    if selecting { pane.offset = textPaneOffset(inView: inView, width: width) }
    let previous = inView ? viewTextPane : outputTextPane
    if inView { viewTextPane = pane } else { outputTextPane = pane }
    guard var selection = textSelection, selecting else { return styled }
    // Keep an edge drag across viewport shifts while discarding selections invalidated by reflow.
    guard let previous, previous.row == row, previous.column == column,
      previous.width == width, previous.lines.count == lines.count,
      previous.offset == pane.offset || selection.scrollEvent != nil else {
      textSelection = nil
      return styled
    }
    let shared = selection.rows.clamped(to: previous.rows).clamped(to: pane.rows)
    guard shared.isEmpty || previous.lines(in: shared).elementsEqual(pane.lines(in: shared)) else {
      textSelection = nil
      return styled
    }
    if let event = selection.scrollEvent, previous.offset != pane.offset {
      selection.end = pane.point(at: event)
      selection.moved = true
      textSelection = selection
    }
    let colors = bufferColorsEnabled ? [
      TerminalLineEditor.foregroundColorCode(ui.selectionForeground),
      TerminalLineEditor.backgroundColorCode(ui.selectionBackground),
    ].compactMap { $0 } : []
    let highlight = "\u{1B}[\(colors.isEmpty ? "7" : colors.joined(separator: ";"))m"
    for row in selection.rows.clamped(to: pane.rows) {
      if let cells = selection.cells(in: row, width: width) {
        let index = row - pane.offset
        styled[index] = TerminalTextSelection.transform(lines[index].text, cells: cells, highlight: highlight).styled
      }
    }
    return styled
  }

  private func paneRow(
    _ text: String, row: Int, index: Int, column: Int, columns: Int, width: Int,
    bar: TerminalScrollbar
  ) -> String {
    // With no dedicated gutter, the Activity border doubles as the track.
    let gutter = max(1, columns - width)
    let cell = bar.cell(at: index, width: gutter, ui: scrollbarColors)
    if ui.scrollbar < 0 {
      return cell + move(row: row, column: column + gutter) + text
    }
    guard !cell.isEmpty else { return text }
    return text + Self.reset + move(row: row, column: column + columns - gutter) + cell
  }

  private func updateViewBuffer() {
    guard let source = view?.source else { return }
    if view?.needsMessages == true || source.todoScope != nil || source == .jobs || source == .history || source == .diffs || source == .prompt || source == .sessions || source == .forks { return }
    if source == .conversations {
      let ids = Set(conversations.keys.filter { $0 != "initial" && $0 != selectedConversation })
      if aggregateOrder.contains(where: { !ids.contains($0) }) {
        view?.buffer.clear()
        aggregateSections = [:]
        aggregateOrder = []
      }
      for id in ids.subtracting(aggregateOrder).sorted(by: {
        $0.localizedStandardCompare($1) == .orderedAscending
      }) {
        view?.buffer.append("── \(id) ──\n")
        let buffer = conversations[id]!.transcript
        if let block = view?.buffer.retain(buffer) {
          aggregateSections[id] = (block, buffer.contentVersion)
          aggregateOrder.append(id)
        }
      }
      for id in aggregateOrder {
        guard let section = aggregateSections[id], let buffer = conversations[id]?.transcript,
          section.1 != buffer.contentVersion else { continue }
        view?.buffer.retain(buffer, at: section.0)
        aggregateSections[id] = (section.0, buffer.contentVersion)
      }
    } else if let id = projectedConversationID(source) {
      view?.buffer.updateView(
        from: conversations[id]?.transcript ?? TerminalOutputBuffer(), selection: source.selection)
    }
  }

  private func projectedConversationID(_ source: TerminalViewSource) -> String? {
    switch source {
    case .current, .iconlog, .thinking, .tools: return selectedConversation
    case .voice: return voiceConversation ?? "voice:off"
    case .conversation(let watched): return watched
    default: return nil
    }
  }

  private func drawViewRows() {
    let height = viewHeight
    guard height > 0 else {
      view?.focused = false
      viewSeparatorDrag = nil
      viewTextPane = nil
      if textSelection?.inView == true { textSelection = nil }
      return
    }
    updateViewBuffer()
    view?.buffer.configureColors(scrollbarColors)
    view?.buffer.configureHighlight(ui.highlight)
    let width = paneContentWidth(inView: true)
    view?.shell?.resize(columns: width, rows: height)
    let voiceHeader = view?.source == .voice
      ? Self.voiceRow(voiceStatus ?? "Voice is off. Use /voice on to start.", width: width) : nil
    let headerRows = voiceHeader == nil ? 0 : 1
    let contentHeight = max(1, height - headerRows)
    var lines = height > headerRows
      ? view?.buffer.visibleTextRows(width: width, height: contentHeight) ?? []
      : []
    shellCaret = view?.shell == nil ? nil : view?.buffer.shellCaret(in: lines)
    if lines.isEmpty, voiceHeader == nil, view?.shell == nil {
      lines = [.placeholder(Self.truncated("No matching output yet.", width: width))]
    }
    lines += Array(repeating: .placeholder(), count: max(0, height - headerRows - lines.count))
    let column = viewColumn + (ui.scrollbar < 0 ? viewColumns - width : 0)
    var visible = selectedTextRows(lines, inView: true, row: contentOrigin + headerRows, column: column,
      width: width).map { paintPaneContent($0, width: width) }
    if let voiceHeader { visible.insert(voiceHeader, at: 0) }
    if width < viewColumns || hasBlockScrollbar(inView: true) {
      let bar = view!.buffer.scrollbar(width: width, height: contentHeight)
      visible = visible.enumerated().map { index, text in
        if index < headerRows { return text }
        return paneRow(text, row: contentOrigin + index, index: index - headerRows, column: viewColumn,
          columns: viewColumns, width: width, bar: bar)
      }
    }
    let focused = view?.focused == true
    let sessions = view?.source == .sessions
    let focus = focused ? "view focused" : (sessions ? "click to switch" : "click to focus")
    let controls = focused && view?.shell != nil ? " · Tab prompt · Ctrl+C interrupt · Ctrl+D EOF" : focused
      ? " · Space layout · Enter fullscreen · / search · j/k scroll · J/K page · g/G top/bottom · v/V resize · q close · Tab prompt"
      : (sessions ? "" : " · Tab on empty prompt")
    let resizeHint = isVerticalView ? "" : " · drag to resize"
    let percent = view!.buffer.isFollowing ? ""
      : "\(view!.buffer.scrollPercentage(width: width, height: contentHeight))%"
    let position = percent.isEmpty ? "" : " · " + percent
    let title = "── view: \(view?.title ?? "")" + (isVerticalView ? " · \(focus)" : "")
    let label = title + position + (isVerticalView ? "" : " · \(focus)") + controls + resizeHint + " ──"
    let separatorWidth = viewColumns
    let layoutButton = viewLayoutButton
    let suffix = layoutButton.isEmpty ? "" : " " + layoutButton
    let labelWidth = separatorWidth - suffix.count
    let pickerButton = viewPickerButton
    let prefix = !pickerButton.isEmpty && labelWidth > pickerButton.count ? pickerButton + " " : pickerButton
    let text = prefix + Self.truncated(label, width: labelWidth - prefix.count)
    viewPositionCells = nil
    if !position.isEmpty, text.hasPrefix(prefix + title + position) {
      let start = viewColumn + Self.displayWidth(prefix + title + " · ")
      viewPositionCells = start..<(start + percent.count)
    }
    let padded = text + String(repeating: " ", count: max(0, labelWidth - Self.displayWidth(text))) + suffix
    let background = TerminalLineEditor.backgroundColorCode(focused ? ui.selectionBackground : ui.backgroundLine)
    let foreground = TerminalLineEditor.foregroundColorCode(focused ? ui.selectionForeground : ui.foreground)
    let emphasis = focused ? "1" : nil
    let codes = background == nil ? [focused ? "7" : "2"]
      : [background, foreground, emphasis].compactMap { $0 }
    visible.append("\u{1B}[" + codes.joined(separator: ";") + "m" + padded + Self.reset)
    var out = ""
    for (index, text) in visible.enumerated() {
      if index < paintedViewRows.count, paintedViewRows[index] == text { continue }
      let separator = index == height
      let paneWidth = separator ? separatorWidth : viewColumns
      let column = separator && !isVerticalView ? 1 : viewColumn
      let row = separator ? viewFooterRow : contentOrigin + index
      out += clearPaneRow(row: row, column: column, width: paneWidth, fill: backgroundStyle)
        + text + Self.reset
    }
    if isVerticalView && paintedViewRows.isEmpty {
      for row in contentOrigin..<(contentOrigin + height) {
        out += move(row: row, column: viewColumn - 1) + Self.reset + backgroundStyle + "│"
      }
      out += move(row: statusRow, column: viewColumn - 1) + Self.reset + backgroundStyle + "│"
    }
    paintedViewRows = visible
    writeFixedRows(out)
  }

  private var backgroundStyle: String {
    guard bufferColorsEnabled,
      let code = TerminalLineEditor.backgroundColorCode(ui.background)
    else { return "" }
    return "\u{1B}[\(code)m"
  }

  /// Themes tint only the /view split, so the conversation keeps the terminal's
  /// own background and drops the theme background from every transcript row.
  private var transcriptColors: ConfiguredTerminalUI? {
    guard bufferColorsEnabled else { return nil }
    var colors = ui
    colors.background = ""
    return colors
  }

  private func clearPaneRow(row: Int, column: Int, width: Int, fill: String) -> String {
    // Erase blank cells with the pane background too, including empty rows.
    let erase = isVerticalView && width < columns ? "\u{1B}[\(width)X" : Self.clearLine
    return move(row: row, column: column) + Self.reset + fill + erase
  }

  private func paintPaneContent(_ text: String, width: Int) -> String {
    // Clip before adding the gutter or translating trailing spaces into
    // erase controls, so each renderer only touches its own pane.
    let bounded = isVerticalView ? TerminalThemeStyle.clippedRow(text, width: width).text : text
    return Self.eraseTrailingSpaces(bounded)
  }

  // Match space runs at the end of a row, ignoring its SGR styling.
  private static let trailingSpaceRuns = try! NSRegularExpression(
    pattern: #" ++(?=(?:\x1B\[[0-?]*[ -/]*m| )*\z)"#)

  private static func eraseTrailingSpaces(_ text: String) -> String {
    guard text.utf8.last == 32 || text.utf8.last == 109 else { return text }
    let matches = trailingSpaceRuns.matches(in: text, range: NSRange(text.startIndex..., in: text))
    guard !matches.isEmpty else { return text }
    var result = ""
    var start = text.startIndex
    for (index, match) in matches.enumerated() {
      guard let range = Range(match.range, in: text) else { continue }
      let count = match.range.length
      result += text[start..<range.lowerBound] + "\u{1B}[\(count)X"
      // Move only when there is another differently styled run to erase.
      if index + 1 < matches.count { result += "\u{1B}[\(count)C" }
      start = range.upperBound
    }
    return result + text[start...]
  }

  private func drawPanelRows() {
    let width = max(1, columns - 1)
    let origin = regionBottom + 1
    if origin != paintedPanelOrigin || width != paintedPanelWidth {
      paintedPanelRows = []
    }
    var out = ""
    var painted: [String] = []
    let colors = colorsEnabled
    for (index, line) in panelRows.enumerated() {
      let content = Self.truncated(line, width: width)
      let padded =
        content + String(repeating: " ", count: max(0, width - Self.displayWidth(content)))
      painted.append(padded)
      let previous = index < paintedPanelRows.count ? paintedPanelRows[index] : ""
      guard previous != padded else { continue }
      let prefix = zip(previous, padded).prefix { $0 == $1 }.count
      let suffix = zip(previous.dropFirst(prefix).reversed(), padded.dropFirst(prefix).reversed())
        .prefix { $0 == $1 }.count
      let column = Self.displayWidth(String(padded.prefix(prefix))) + 1
      out += move(row: origin + index, column: column) + Self.reset + backgroundStyle
      if questionText != nil {
        let codes = colors ? [
          TerminalLineEditor.foregroundColorCode(ui.selectionForeground),
          TerminalLineEditor.backgroundColorCode(ui.selectionBackground),
        ].compactMap { $0 } : []
        out += "\u{1B}[" + (codes.isEmpty ? "7" : codes.joined(separator: ";")) + "m"
      } else if colors {
        let code = TerminalLineEditor.foregroundColorCode(ui.thinkingForeground)
        out += "\u{1B}[3" + (code.map { ";" + $0 } ?? "") + "m"
      }
      // Overwrite only the changed span. Padding removes stale glyphs without
      // clearing a visible row before its replacement reaches the terminal.
      out += padded.dropFirst(prefix).dropLast(suffix)
      if previous.isEmpty { out += Self.reset + backgroundStyle + "\u{1B}[K" }
      out += Self.reset
    }
    paintedPanelRows = painted
    paintedPanelOrigin = origin
    paintedPanelWidth = width
    writeFixedRows(out)
  }

  func updateIndexProgress(id: UUID, done: Int, total: Int) {
    lock.withLock {
      guard total > 0 || indexing?.id == id else { return }
      indexing = total > 0 ? (id, done, total) : nil
      guard active, dialog == nil else { return }
      drawStatusLine()
      placeCaret()
    }
  }

  private func drawStatusLine() {
    let width = statusColumns
    let menu = statusCompletionMenu
    let marker = animatingStatus ? animator.frame() : String(statusText.prefix(1))
    let timer: String
    let activitySecond: UInt64?
    if let activityStartedAt {
      let elapsed = (DispatchTime.now().uptimeNanoseconds - activityStartedAt) / 1_000_000_000
      timer = " \(elapsed / 60)m\(elapsed % 60)s "
      activitySecond = elapsed
    } else {
      timer = ""
      activitySecond = nil
    }
    let indicator = TerminalConversationScope.$id.withValue(nil) {
      guard ui.mode == .buffer, !transcript.isFollowing else { return "" }
      let percent = transcript.scrollPercentage(
        width: paneContentWidth(inView: false), height: outputHeight)
      return "↑ \(percent)%"
    }
    let scrollHint = indicator.isEmpty ? "" : " " + indicator + " · "
    let right = Self.truncated(timer, width: width)
    // Keep the activity indicator in the same cell when the scroll hint appears.
    let leftWidth = max(0, width - Self.displayWidth(right))
    let clippedMarker = String(marker.prefix(max(0, leftWidth - 1)))
    let shownMarker = Self.displayWidth(clippedMarker) < leftWidth ? clippedMarker : ""
    let prefix = leftWidth > 0 ? " " + shownMarker : ""
    let selectionHint = hasTextSelection ? " Ctrl+C copy · Esc cancel ·" : ""
    let hints = selectionHint + scrollHint
    let labelWidth = max(0, leftWidth - Self.displayWidth(prefix))
    let thinking = menu == nil ? thinkingStatus(width: labelWidth - Self.displayWidth(hints)) : nil
    contextCells = nil
    var message = thinking ?? String(statusText.dropFirst())
    if let indexing, ui.meters != .off {
      message = " Indexing \(indexing.done)/\(indexing.total)"
      let cells = ui.meters.width(available: labelWidth - Self.displayWidth(hints + message) - 2, preferred: 24)
      if cells > 0 {
        message += " " + ui.meterStyle.bar(Double(indexing.done) / Double(indexing.total), width: cells)
      }
    } else if menu == nil, thinking == nil, ui.mode == .buffer, ui.meters != .off,
      let context = statusContext, let fraction = context.occupancy,
      let location = message.range(of: context.label)?.upperBound {
      let cells = ui.meters.width(available: labelWidth - Self.displayWidth(hints + message) - 2, preferred: 8)
      if cells > 0 {
        let start = 2 + Self.displayWidth(prefix + hints + String(message[..<location]))
        contextCells = start..<(start + cells)
        message.insert(contentsOf: " " + ui.meterStyle.bar(fraction, width: cells), at: location)
      }
    }
    let label = Self.truncated(hints + message + " ", width: labelWidth)
    statusPositionCells = nil
    if menu == nil, !indicator.isEmpty, label.hasPrefix(selectionHint + " " + indicator) {
      let start = 1 + Self.displayWidth(prefix + selectionHint + " ")
      statusPositionCells = start..<(start + Self.displayWidth(indicator))
    }
    let left = prefix + label
    let content = left + String(repeating: " ", count: max(0,
      width - Self.displayWidth(left) - Self.displayWidth(right))) + right
    let colors = colorsEnabled
    var prefixSequence = move(row: statusRow, column: 1)
    prefixSequence += Self.reset + (colors ? TerminalThemeStyle.base(ui) : "")
    if !isVerticalView { prefixSequence += Self.clearLine }
    let body: String
    let keyBody: String
    if let menu {
      body = completionMenuRow(menu, width: width, colors: colors)
      keyBody = body
    } else {
      body = statusContentStyle + content + Self.reset
      let maskedLeft = (leftWidth > 0 ? " " : "")
        + (animatingStatus ? String(repeating: " ", count: Self.displayWidth(shownMarker)) : shownMarker)
        + label
      let masked = maskedLeft + String(repeating: " ", count: max(0,
        width - Self.displayWidth(maskedLeft)))
      keyBody = statusContentStyle + masked + Self.reset
    }
    let key = (menu == nil ? "status\(animatingStatus)" : "menu") + prefixSequence + keyBody
      + "|\(Self.displayWidth(right))|\(Self.displayWidth(shownMarker))"
    if ui.mode == .buffer, paintedStatusKey == key { return }
    paintedStatusKey = ui.mode == .buffer ? key : nil
    paintedActivityMarker = menu == nil ? shownMarker : ""
    paintedActivityTimer = menu == nil ? right : ""
    if let activitySecond { displayedActivitySecond = activitySecond }
    writeFixedRows(prefixSequence + body)
  }

  private func thinkingStatus(width: Int) -> String? {
    guard ui.mode == .buffer, !statusNeedsAttention, questionText == nil, !hasTextSelection,
      view?.source != .thinking || viewHeight == 0,
      let conversation = conversations[selectedConversation], let text = conversation.thinkingText
    else { return nil }
    let label = " Thinking…"
    guard ui.thinking.showsLiveText else { return label }
    let available = width - Self.displayWidth(label) - 2
    let preview = ThinkingPreview.carouselLines(text, count: 1, width: available, measure: Self.displayWidth).first
    return preview.map { $0.isEmpty ? label : label + " " + $0 } ?? label
  }

  private var statusContentStyle: String {
    guard statusNeedsAttention else { return statusLineStyle }
    let warning = colorsEnabled ? TerminalLineEditor.foregroundColorCode(ui.warningForeground) : nil
    return "\u{1B}[" + (["1", "7"] + [warning].compactMap { $0 }).joined(separator: ";") + "m"
  }

  private var statusLineStyle: String {
    if isVerticalView, view?.focused != true {
      let background = TerminalLineEditor.backgroundColorCode(ui.selectionBackground)
      let foreground = colorsEnabled ? TerminalLineEditor.foregroundColorCode(ui.selectionForeground) : nil
      let codes = background == nil ? ["7", "1"] : [background, foreground, "1"].compactMap { $0 }
      return "\u{1B}[" + codes.joined(separator: ";") + "m"
    }
    let foreground = colorsEnabled ? TerminalLineEditor.foregroundColorCode(ui.foreground) : nil
    let background = TerminalLineEditor.backgroundColorCode(ui.backgroundLine)
    let codes = [background ?? "2", foreground].compactMap { $0 }
    return "\u{1B}[" + codes.joined(separator: ";") + "m"
  }

  /// One row of completion options, joined by two spaces. Each option is shown
  /// short — only the part after the shared prefix, which the input line
  /// already carries — so the repeated common part is not listed once per
  /// match. The selected option gets a background of its own, or plain reverse
  /// video when colors are off.
  private func completionMenuRow(_ menu: CompletionMenu, width: Int, colors: Bool) -> String
  {
    let separator = "  "
    let marker = "\u{1B}[7m"  // reverse video, always available
    let selectionCodes = colors ? [
      TerminalLineEditor.foregroundColorCode(ui.selectionForeground),
      TerminalLineEditor.backgroundColorCode(ui.selectionBackground),
    ].compactMap { $0 } : []
    let selection = selectionCodes.isEmpty
      ? marker : "\u{1B}[" + selectionCodes.joined(separator: ";") + "m"
    let labels = menu.options.map { option in
      option.isEmpty ? "↵" : option.components(separatedBy: .controlCharacters).joined(separator: " ")
    }
    guard labels.indices.contains(menu.selected) else { return "" }
    var first = menu.selected
    var needed = min(width, Self.displayWidth(labels[first]))
    while first > 0 {
      let extra = Self.displayWidth(labels[first - 1]) + separator.count
      guard needed + extra <= width else { break }
      first -= 1
      needed += extra
    }
    var out = ""
    var used = 0
    for index in first..<labels.count {
      if index > first {
        guard used + separator.count <= width else { break }
        out += separator
        used += separator.count
      }
      let room = max(0, width - used)
      guard room > 0 else { break }
      let label = labels[index]
      let shown =
        Self.displayWidth(label) > room
        ? TerminalScreen.truncated(label, width: room) : label
      guard !shown.isEmpty else { break }
      if index == menu.selected {
        out += selection
      }
      out += shown + Self.reset + (colors ? TerminalThemeStyle.base(ui) : "")
      used += Self.displayWidth(shown)
    }
    let pad = String(repeating: " ", count: max(0, width - used))
    return out + pad
  }

  private func updateActivityTimer() {
    let animatingTabs = ui.mode == .buffer && !animatedTabCells.isEmpty
    guard active, activityStartedAt != nil || animatingTabs else {
      activitySource?.cancel()
      activitySource = nil
      return
    }
    let interval: DispatchTimeInterval =
      animatingStatus ? .milliseconds(50) : animatingTabs ? .milliseconds(100) : .seconds(1)
    guard activitySource == nil || activityInterval != interval else { return }
    activitySource?.cancel()
    activityInterval = interval
    let source = DispatchSource.makeTimerSource(queue: .global())
    source.schedule(deadline: .now() + interval, repeating: interval)
    source.setEventHandler { [weak self] in self?.drawActivity() }
    activitySource = source
    source.resume()
  }

  // Sample the effect without rebuilding the status or traversing the transcript.
  private func drawActivity() {
    // A missed tick is disposable. Never queue animation behind a resize.
    guard lock.try() else { return }
    defer { lock.unlock() }
    guard active else { return }
    refreshSize()
    var out = ""
    if ui.mode == .buffer, dialog == nil, !animatedTabCells.isEmpty {
      let frame = TerminalChatTabs.spinnerFrame
      if frame != paintedTabFrame {
        for cell in animatedTabCells {
          out += move(row: cell.row, column: cell.column) + cell.style + frame + Self.reset
        }
        paintedTabFrame = frame
      }
    }
    // The completion menu owns the row; its first cell must not blink.
    guard let activityStartedAt, statusCompletionMenu == nil, statusColumns > 2 else {
      writeFixedRows(out)
      return
    }
    let elapsed = (DispatchTime.now().uptimeNanoseconds - activityStartedAt) / 1_000_000_000
    if elapsed != displayedActivitySecond {
      if ui.mode == .buffer, transcript.hasRunningToolSummary {
        transcript.refreshToolGroupTimes()
        drawOutputRows()
      }
      let timer = Self.truncated(" \(elapsed / 60)m\(elapsed % 60)s ", width: statusColumns)
      if Self.displayWidth(timer) != Self.displayWidth(paintedActivityTimer) {
        writeFixedRows(out)
        paintedStatusKey = nil
        drawStatusLine()
        return
      }
      let old = Array(paintedActivityTimer)
      let new = Array(timer)
      let first = zip(old, new).prefix { $0 == $1 }.count
      let last = zip(old.dropFirst(first).reversed(), new.dropFirst(first).reversed())
        .prefix { $0 == $1 }.count
      if first + last < new.count {
        out += move(row: statusRow, column: statusColumns - new.count + first + 1)
          + Self.reset + (colorsEnabled ? TerminalThemeStyle.base(ui) : "") + statusContentStyle
          + String(new[first..<(new.count - last)]) + Self.reset
      }
      paintedActivityTimer = timer
      displayedActivitySecond = elapsed
    }
    if animatingStatus {
      let markerWidth = min(animator.width, statusColumns - Self.displayWidth(paintedActivityTimer) - 1)
      if markerWidth > 0 {
        let marker = Array(animator.frame().prefix(markerWidth))
        let previous = Array(paintedActivityMarker)
        var index = 0
        while index < marker.count {
          if index < previous.count && marker[index] == previous[index] {
            index += 1
            continue
          }
          let start = index
          while index < marker.count && (index >= previous.count || marker[index] != previous[index]) {
            index += 1
          }
          out += move(row: statusRow, column: start + 2)
            + Self.reset + (colorsEnabled ? TerminalThemeStyle.base(ui) : "") + statusContentStyle
            + String(marker[start..<index]) + Self.reset
        }
        paintedActivityMarker = String(marker)
      }
    }
    writeFixedRows(out)
  }

  private func drawInputRows() {
    var out = ""
    let width = max(1, columns - 1)
    let background = colorsEnabled ? TerminalLineEditor.backgroundColorCode(ui.inputBackground) : nil
    let base = background.map { "\u{1B}[\($0)m" } ?? ""
    for (index, row) in inputRows.enumerated() {
      // Erase with the input background, including the final column reserved
      // for the caret. The editor's padded text stops one cell short of it.
      out +=
        move(row: firstInputRow + index, column: 1) + Self.reset + base + Self.clearLine
        + TerminalThemeStyle.clippedRow(row, width: width).text + Self.reset
    }
    writeFixedRows(out)
  }

  private func placeCaret() {
    if dialog == nil, view?.focused == true, view?.shell != nil, viewHeight > 0, let shellCaret {
      let width = paneContentWidth(inView: true)
      let origin = viewColumn + (ui.scrollbar < 0 ? viewColumns - width : 0)
      setCursorHidden(false)
      write(move(row: contentOrigin + shellCaret.row, column: origin + min(width - 1, shellCaret.column)))
      return
    }
    let hidden = dialog != nil || (view?.focused == true && !viewSearching && viewHeight > 0)
    setCursorHidden(hidden)
    guard !hidden else { return }
    write(
      move(
        row: min(rows, firstInputRow + caretRow),
        column: min(columns, max(1, 1 + caretColumn))))
  }

  private func setCursorHidden(_ hidden: Bool) {
    guard hidden != cursorHidden else { return }
    cursorHidden = hidden
    write(hidden ? "\u{1B}[?25l" : "\u{1B}[?25h")
  }

  /// A resize can still happen between measuring and writing. Fixed rows must
  /// never wrap into the transcript or scroll the prompt, even in that window.
  /// Scrolling output keeps normal autowrap.
  private func writeFixedRows(_ text: String, showingDialog: Bool = false) {
    guard !text.isEmpty else { return }
    let redrawPopup: Bool
    if !showingDialog, let dialog {
      guard case .list(let picker) = dialog, case .top = picker.placement else { return }
      redrawPopup = true
    } else {
      redrawPopup = false
    }
    // Hide the cursor before moving into the footer and put it back before
    // showing it, all in one write. Never borrow the saved output cursor.
    let caret = move(row: min(rows, firstInputRow + caretRow),
      column: min(columns, max(1, 1 + caretColumn)))
    write("\u{1B}[?25l\u{1B}[?7l" + text + "\u{1B}[?7h" + caret
      + (cursorHidden ? "" : "\u{1B}[?25h"))
    if redrawPopup { drawDialog() }
  }

  private func move(row: Int, column: Int) -> String {
    "\u{1B}[\(row);\(column)H"
  }

  private func write(_ text: String) {
    guard !text.isEmpty else { return }
    if outputBatch != nil {
      outputBatch! += text
      return
    }
    FileHandle.standardOutput.write(Data(TerminalThemeStyle.resolve(text).utf8))
  }

  /// Keep the first wheel response immediate and paint queued reports at up to
  /// 120 Hz. Each event still updates its anchor, including direction changes
  /// and clamping at the ends; only redundant terminal frames are coalesced.
  private func requestScrollDraw(_ panes: Panes = .both) {
    let now = DispatchTime.now().uptimeNanoseconds
    let interval: UInt64 = 8_333_333
    let elapsed = now - lastOutputDraw
    if elapsed >= interval {
      drawScrollFrame(panes)
      return
    }
    let scheduled = !pendingScrollDraw.isEmpty
    pendingScrollDraw.formUnion(panes)
    guard !scheduled else { return }
    scrollDrawGeneration &+= 1
    let generation = scrollDrawGeneration
    DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(interval - elapsed))) { [weak self] in
      guard let self else { return }
      self.lock.withLock {
        guard self.scrollDrawGeneration == generation else { return }
        guard self.active, self.ui.mode == .buffer else { return }
        self.refreshSize()
        self.drawScrollFrame()
      }
    }
  }

  private func drawScrollFrame(_ panes: Panes = []) {
    let dirty = pendingScrollDraw.union(panes)
    guard !dirty.isEmpty else { return }
    pendingScrollDraw = []
    scrollDrawGeneration &+= 1
    lastOutputDraw = DispatchTime.now().uptimeNanoseconds
    // One write carries the viewport, footer and caret together, reducing
    // syscalls and preventing intermediate frames from reaching the terminal.
    writeFrame {
      TerminalConversationScope.$id.withValue(nil) {
        if dirty.contains(.view) { drawViewRows() }
        if dirty.contains(.main) {
          drawMainRows()
          drawStatusLine()
        }
        placeCaret()
      }
    }
  }

  private func writeFrame(_ draw: () -> Void) {
    outputBatch = ""
    draw()
    let frame = outputBatch!
    outputBatch = nil
    write(frame)
  }

  private func measure() {
    var size = winsize()
    guard ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &size) == 0 else { return }
    if size.ws_row >= 3 { rows = Int(size.ws_row) }
    if size.ws_col > 0 { columns = Int(size.ws_col) }
  }

  /// Keeps the input area within what the screen allows; the editor draws
  /// it again in full at its next keystroke.
  private func clampInputRows() {
    layoutPanel()
    let maximum = maximumInputRowsLocked
    guard inputRows.count > maximum else { return }
    inputRows = Array(inputRows.suffix(maximum))
    caretRow = min(caretRow, maximum - 1)
  }

  private func layoutPanel() {
    defer {
      if let voiceStatus, rows >= 4,
        !(ui.mode == .buffer && view?.source == .voice
          && TerminalView.height(availableRows: rows - 1 - inputRows.count) > 0) {
        panelRows.append(Self.voiceRow(voiceStatus, width: max(1, columns - 1)))
      }
    }
    if let questionText {
      panelRows = REPLModalPrompt.questionRows(
        questionText, width: max(1, columns - 1), height: max(0, min(rows / 2, rows - 3)))
      return
    }
    let conversationID = TerminalConversationScope.id ?? selectedConversation
    guard ui.mode != .buffer, let conversation = conversations[conversationID],
      let thinkingDisplay = conversation.thinkingDisplay, thinkingDisplay != .full
    else {
      panelRows = []
      return
    }
    let count = min(thinkingDisplay.lineCount, rows / 4)
    guard count > 0 else {
      panelRows = []
      return
    }
    if let thinkingText = conversation.thinkingText {
      panelRows = !thinkingDisplay.showsLiveText
        ? ["Thinking…"]
        : ThinkingPreview.carouselLines(
          thinkingText, count: count, width: max(1, columns - 1), measure: Self.displayWidth)
    } else {
      panelRows = []
    }
    panelRows += Array(repeating: "", count: max(0, count - panelRows.count))
  }

  private func watchResizes() {
    // The input thread can be parked between prompts. Check geometry even
    // then, including when a PTY changes size without delivering SIGWINCH.
    let queue = DispatchQueue(label: "pmai.resize", qos: .userInteractive)
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.setEventHandler { [weak self] in self?.resizedIfNeeded() }
    resizeTimer = timer
    scheduleResizeChecks()
    timer.resume()
    #if !os(Windows)
      signal(SIGWINCH, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: queue)
      source.setEventHandler { [weak self] in
        guard let self else { return }
        self.lock.withLock { self.refreshSize(invalidated: true) }
      }
      resizeSource = source
      source.resume()
    #endif
  }

  private func scheduleResizeChecks() {
    // When the prompt is parked and animations are off, a quiet provider
    // can otherwise leave a signal-less PTY at the old size for a second.
    let interval: DispatchTimeInterval = activityStartedAt == nil ? .seconds(1) : .milliseconds(33)
    resizeTimer?.schedule(deadline: .now() + interval, repeating: interval)
  }

  func resizedIfNeeded() {
    lock.withLock { refreshSize() }
  }

  /// Called under `lock` before drawing: SIGWINCH delivery can lag behind a
  /// keystroke, streamed output, or an animation tick during a window drag.
  private func refreshSize(invalidated: Bool = false) {
    TerminalConversationScope.$id.withValue(nil) { refreshVisibleSize(invalidated: invalidated) }
  }

  private func refreshVisibleSize(invalidated: Bool) {
    guard active else { return }
    let previousRows = rows
    let previousColumns = columns
    measure()
    guard rows != previousRows || columns != previousColumns else {
      // A shrink and restore can coalesce into one signal. The emulator
      // may have discarded rows even though the dimensions match again.
      guard invalidated else { return }
      if ui.mode == .buffer {
        writeFrame { redrawBuffer() }
      } else {
        // Leave the saved transcript cursor alone on a late signal.
        paintedPanelRows = []
        drawStatusRow()
        drawInputRows()
        placeCaret()
      }
      return
    }
    scrollbarDrag = nil
    clampInputRows()
    if ui.mode == .buffer {
      writeFrame { redrawBuffer() }
      return
    }
    let bottom = regionBottom
    // The saved output position follows the terminal's resize. Erase the old
    // footer from that boundary, including rows reflowed above the new footer
    // and rows left behind when growing the window. Keep partial output intact.
    var out = Self.restoreCursor + Self.clearBelow
    out += "\u{1B}[1;\(bottom)r"
    out += move(row: bottom, column: 1) + Self.saveCursor
    write(out)
    outputEndedLine = true
    paintedPanelRows = []
    drawStatusRow()
    drawInputRows()
    placeCaret()
  }

  /// Returns the best-guess output row without querying the terminal.
  /// We used to ask the terminal for its cursor position (CPR), but that risks
  /// leaking responses like `[9;1R` into the input prompt when timing races or
  /// unexpected bytes land on stdin while we are waiting for the reply.
  private func currentOutputRow(fallback: Int) -> Int {
    fallback
  }

  // Keep the shortcut visible while following the newest words of a long utterance.
  private static func voiceRow(_ text: String, width: Int) -> String {
    guard displayWidth(text) > width, let divider = text.range(of: "  "),
      text[..<divider.lowerBound].hasSuffix("listening") || text[..<divider.lowerBound].hasSuffix("transcribing")
    else { return truncated(text, width: width) }
    var header = String(text[..<divider.upperBound])
    if displayWidth(header) + 12 > width, let separator = header.range(of: " · ") {
      header = String(header[..<separator.lowerBound]) + "  "
    }
    var remaining = width - displayWidth(header)
    guard remaining > 1 else { return truncated(header, width: width) }
    let body = text[divider.upperBound...]
    if displayWidth(String(body)) <= remaining { return header + body }
    var start = body.endIndex
    for character in body.reversed() {
      remaining -= displayWidth(String(character))
      guard remaining >= 1 else { break }
      start = body.index(before: start)
    }
    return header + "…" + body[start...]
  }

  private static func truncated(_ text: String, width: Int) -> String {
    guard displayWidth(text) > width else { return text }
    guard width > 2 else { return String(repeating: " ", count: max(0, width)) }
    var result = ""
    var used = 0
    for character in text {
      let characterWidth = displayWidth(String(character))
      guard used + characterWidth <= width - 2 else { break }
      result.append(character)
      used += characterWidth
    }
    return result + "… "
  }

  static func displayWidth(_ value: String) -> Int {
    TerminalLineEditor.displayWidth(of: value)
  }
}

