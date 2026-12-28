import Foundation
import MaiACP
import MaiCore
import MaiDocuments
import Observation
import MaiUI

@MainActor @Observable
final class MacConversation: Identifiable {
  let id = UUID()
  let hostID: UUID?
  var hostName: String
  let cwd: String
  let incognito: Bool
  var sessionID: String?
  var title: String
  private var transcript: [ACPConversationMessage] = []
  var messages: [ACPConversationMessage] {
    get { transcript }
    set {
      transcript = newValue
      prepareMessageRuns()
    }
  }
  // Keep only a small, evictable set of recently displayed Markdown rows.
  let renderedMessages: NSCache<NSUUID, MacMarkdownDocument> = {
    let cache = NSCache<NSUUID, MacMarkdownDocument>()
    cache.countLimit = 16
    cache.totalCostLimit = 512 * 1024
    return cache
  }()
  let find = MacConversationSearch()
  let voice = MacVoice()
  var webXDC: MacWebXDCSession?
  var showWebXDC = false

  func startWebXDC(_ app: WebXDCAppInfo) {
    guard !incognito else { return }
    if webXDC?.app.id != app.id || webXDC?.app.currentRevision != app.currentRevision {
      stopWebXDC()
      webXDC = MacWebXDCSession(app: app, conversation: self)
    }
    showWebXDC = true
  }
  func stopWebXDC() {
    webXDC?.stop()
    webXDC = nil
    showWebXDC = false
  }
  private(set) var messageRuns: [MacMessageRun] = []
  @ObservationIgnored private var messageRevision = 0
  @ObservationIgnored private var messagePreparation: Task<Void, Never>?
  var options: [RemoteSessionOption] = []
  var modelName: String? {
    guard let model = options.first(where: { $0.category == "model" }) else { return nil }
    return model.choices.first(where: { .string($0.id) == model.currentValue })?.name
      ?? model.currentValue.stringValue
  }
  var prompts = PromptCatalog(builtins: [])
  let aliases: CommandAliasStore
  let home: AgentHome
  var agents: [AgentProcessRecord] = []
  @ObservationIgnored private var draftSave: Task<Void, Never>?
  var draft = "" {
    didSet {
      cancelPendingSend()
      draftSave?.cancel()
      guard draftKey != nil else { return }
      if draft.isEmpty {
        saveDraft()
      } else {
        draftSave = Task { [weak self] in
          try? await Task.sleep(for: .milliseconds(350))
          guard !Task.isCancelled else { return }
          self?.saveDraft()
        }
      }
    }
  }

  private func saveDraft() {
    draftSave = nil
    if let draftKey { UserDefaults.standard.set(draft, forKey: draftKey) }
  }

  var busy = false
  var attachments: [MacAttachment] = [] {
    didSet { cancelPendingSend() }
  }
  var importingAttachments = false
  private(set) var connecting = false
  private(set) var openingHistory = false
  private(set) var sendOnConnect = false
  private var hasInput: Bool {
    !importingAttachments && (!attachments.isEmpty || draft.contains { !$0.isWhitespace })
  }
  var canSend: Bool { connected && !busy && hasInput }
  var canSendOnConnect: Bool {
    guard connecting, !sendOnConnect, hasInput else { return false }
    let prefix = draft.first { !$0.isWhitespace }
    return incognito || (prefix != "/" && prefix != "$")
  }

  func cancelPendingSend() {
    if sendOnConnect { sendOnConnect = false }
  }
  var connected = false
  var status = "Connecting…"
  var error: String?
  let questions = UserQuestions()
  var permission: JSONValue?
  var canEditMessages = false
  var canPinMessages = false
  var canRateMessages = false
  var canRewind = false
  var canEditAgentProfiles = false
  var agentProfiles: ACPAgentProfiles?
  var canManageAgents = false
  var canUseVoiceAgent = false
  var client: (any RemoteSessionClient)?
  var didChange: (() -> Void)?
  private var operation: Task<Void, Never>?
  @ObservationIgnored private var loadingMessages: [ACPConversationMessage]?
  private var closing = false
  private var submissionCancelled = false
  private struct PermissionRequest {
    let id: UUID
    let value: JSONValue
    let reply: CheckedContinuation<String?, Never>
  }
  private var permissions: [PermissionRequest] = []
  private var draftKey: String? {
    incognito ? nil : sessionID.map { "mac.draft.\(hostID?.uuidString ?? "local").\($0)" }
  }

  init(hostID: UUID?, hostName: String, cwd: String, sessionID: String?, title: String,
    home: AgentHome = .resolve(), incognito: Bool = false) {
    self.home = home
    self.incognito = incognito
    aliases = CommandAliasStore(home: home)
    self.hostID = hostID
    self.hostName = hostName
    self.cwd = cwd
    self.sessionID = sessionID
    self.title = title
    if let draftKey { draft = UserDefaults.standard.string(forKey: draftKey) ?? "" }
  }

  private func prepareMessageRuns() {
    messageRevision += 1
    guard messagePreparation == nil else { return }
    messagePreparation = Task { [weak self] in
      while !Task.isCancelled, let messages = self?.messages, let revision = self?.messageRevision {
        let worker = Task.detached(priority: .userInitiated) { MacMessageRun.grouped(messages) }
        let runs = await withTaskCancellationHandler {
          await worker.value
        } onCancel: { worker.cancel() }
        guard !Task.isCancelled, let self else { return }
        guard messageRevision == revision else { continue }
        messageRuns = runs
        find.update(messages)
        messagePreparation = nil
        return
      }
    }
  }

  func connect(preparing prepareClient: @escaping @MainActor () async throws -> any RemoteSessionClient) {
    guard !connected, !busy, !closing else { return }
    connecting = true
    openingHistory = sessionID != nil
    perform {
      defer { self.openingHistory = false }
      let client = try await prepareClient()
      guard !self.closing, !Task.isCancelled else {
        await client.disconnect()
        throw CancellationError()
      }
      self.client = client
      // Session loading replays history through the same callback as live
      // replies. Publish it once so the view starts at the completed tail.
      self.loadingMessages = client is OpenCodeClient ? self.messages : []
      defer { self.loadingMessages = nil }
      self.sessionID = try await client.connect()
      if let loaded = self.loadingMessages, !loaded.isEmpty || !self.messages.isEmpty {
        self.messages = loaded
      }
      self.loadingMessages = nil
      if let draftKey = self.draftKey { UserDefaults.standard.set(self.draft, forKey: draftKey) }
      // Fetch independent metadata together, then publish it in one UI turn.
      // Reading profiles can change the options returned by the ACP client.
      async let catalog = client.promptCatalog()
      let acp = client as? ACPClient
      let editable = await acp?.agentProfilesSupported() ?? false
      let profiles = editable ? try await acp?.agentProfiles() : nil
      let editing = await client.messageEditingSupported()
      let pinning = await client.messagePinningSupported()
      let rating = await client.messageRatingSupported()
      let rewind = await client.historyRewindSupported()
      let management = await acp?.agentManagementSupported() ?? false
      let voice = await acp?.voiceSupported() ?? false
      let prompts = try await catalog
      let options = try await client.configurationOptions()
      try Task.checkCancellation()
      self.options = options
      self.prompts = prompts
      self.canEditMessages = editing
      self.canPinMessages = pinning
      self.canRateMessages = rating
      self.canRewind = rewind
      self.canEditAgentProfiles = editable
      self.agentProfiles = profiles
      self.canManageAgents = management
      self.canUseVoiceAgent = voice
      self.connected = true
      self.status = "Ready"
    }
  }

  func connectFork(prompt: String, attachments: [MacAttachment],
    preparing prepareClient: @escaping @MainActor () async throws -> any RemoteSessionClient) {
    draft = prompt
    self.attachments = attachments
    connect(preparing: prepareClient)
    guard !prompt.isEmpty || !attachments.isEmpty, let operation else { return }
    Task {
      await operation.value
      guard canSend, draft == prompt, self.attachments.map(\.id) == attachments.map(\.id) else { return }
      draft = ""
      self.attachments = []
      submit(prompt, attachments: attachments, restoreDraft: true, literal: true)
    }
  }

  func fork(prompt: String, destinationCwd: String? = nil,
    open: @escaping (ACPSessionInfo, String, [MacAttachment]) -> Void)
  {
    guard canSend, let client, let sessionID else { return }
    let submittedDraft = draft
    let submittedAttachments = attachments
    perform {
      guard let result = try await client.forkSession(sessionID, cwd: self.cwd, destinationCwd: destinationCwd ?? self.cwd),
        result.sessionID != sessionID else {
        throw JSONRPCError.invalidParams("The host did not return a new conversation.")
      }
      guard !self.closing, !Task.isCancelled else { return }
      if self.draft == submittedDraft { self.draft = "" }
      let submittedIDs = Set(submittedAttachments.map(\.id))
      self.attachments.removeAll { submittedIDs.contains($0.id) }
      open(result, prompt, submittedAttachments)
    }
  }

  func send() {
    if canSendOnConnect {
      // Keep the draft in the editor until the handshake succeeds. Edits,
      // cancellation and failed connections all disarm this one-shot send.
      sendOnConnect = true
      return
    }
    if !incognito, draft.first(where: { !$0.isWhitespace }) == "/" {
      do {
        if let output = try aliases.handle(draft) {
          messages.append(.init(role: "assistant", text: output))
          draft = ""
          error = nil
          return
        }
      } catch { self.error = error.localizedDescription; return }
      if voice.handleCommand(draft, in: self) { draft = ""; return }
    }
    guard canSend, !closing, client != nil else { return }
    let submitted = attachments
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    draft = ""
    attachments = []
    submit(text, attachments: submitted, restoreDraft: true)
  }

  func sendVoice(_ text: String) { submit(text) }

  @discardableResult
  func sendApp(_ text: String, completion: @escaping (Result<String, Error>) -> Void) -> Bool {
    guard connected, !busy, !closing, client != nil else { return false }
    submit(text, completion: completion)
    return true
  }

  // A local prompt is always its own row. Publish it in the same update as
  // clearing the editor, without regrouping the entire conversation.
  private func appendPrompt(_ text: String, attachments: [MacAttachment]) -> UUID {
    let display = attachments.isEmpty ? text : ([text] + attachments.map { "Attached: \($0.name)" })
      .filter { !$0.isEmpty }.joined(separator: "\n\n")
    let message = ACPConversationMessage(role: "user", text: display)
    transcript.append(message)
    if messagePreparation == nil {
      messageRuns.append(.init(messages: [message], isActivity: false))
      find.update(transcript)
    } else {
      prepareMessageRuns()
    }
    if title == "New Chat" { title = String(display.prefix(80)) }
    return message.id
  }

  private func submit(_ text: String, attachments submittedAttachments: [MacAttachment] = [],
    restoreDraft: Bool = false, literal: Bool = false,
    completion: ((Result<String, Error>) -> Void)? = nil) {
    guard connected, !busy, !closing, let client else { return }
    let prefix = text.first { !$0.isWhitespace }
    let literal = literal || incognito || (prefix != "/" && prefix != "$")
    let expansion: [String]?
    do {
      if !literal, let output = try aliases.handle(text) {
        messages.append(.init(role: "assistant", text: output))
        completion?(.success(output))
        return
      }
      expansion = literal ? nil : try aliases.expand(text)
    } catch {
      self.error = error.localizedDescription
      if restoreDraft { draft = text; attachments = submittedAttachments + attachments }
      completion?(.failure(error))
      return
    }
    submissionCancelled = false
    let previousTitle = title
    let echo = literal ? appendPrompt(text, attachments: submittedAttachments) : nil
    perform {
      if let echo, self.submissionCancelled || self.closing || Task.isCancelled {
        if self.transcript.last?.id == echo {
          self.messages.removeLast()
          self.title = previousTitle
        }
        if restoreDraft, self.draft.isEmpty { self.draft = text }
        self.attachments.insert(contentsOf: submittedAttachments, at: 0)
        completion?(.failure(CancellationError()))
        return
      }
      self.status = "Working…"
      var remainingAttachments = submittedAttachments
      var sentPrompt = false
      do {
        for line in expansion ?? [text] {
          try Task.checkCancellation()
          if self.submissionCancelled || self.closing { break }
          var request = RemotePromptRequest(text: line)
          if !literal {
            if expansion != nil { try self.aliases.validateExecution(line) }
            if let output = try self.aliases.handle(line) {
              self.messages.append(.init(role: "assistant", text: output))
              continue
            }
            if self.voice.handleCommand(line, in: self, submitting: true) {
              await self.voice.finishCommand()
              if let error = self.voice.error { throw JSONRPCError.invalidParams(error) }
              continue
            }
            if try await self.runInputCommand(line, client: client) { continue }
            if let command = PromptSlashCommand.parse(line) {
              if let entry = self.prompts.entry(named: command.command), entry.kind != .system {
                request = .init(text: entry.invocation != nil || entry.skillID != nil ? command.remainder
                  : entry.message(arguments: command.remainder) ?? line, command: entry.invocation, skillID: entry.skillID)
              } else if line.hasPrefix("/"), CommandAliasStore.builtinNames.contains(command.command) {
                throw JSONRPCError.invalidParams("/\(command.command) is not available in this Mac conversation.")
              }
            }
          }
          let attached = remainingAttachments
          request.attachments = attached.map(\.content)
          if echo == nil { _ = self.appendPrompt(line, attachments: attached) }
          if !self.incognito { self.voice.beginReply() }
          sentPrompt = true
          let timing = StreamTimingRecorder()
          let reason = try await client.prompt(request) { event in
            if case .textDelta(let text) = event, !text.isEmpty { timing.noteTokenChunk() }
          }
          if reason == .stop || reason == .length {
            self.estimateReplyMetricsIfNeeded(timing.observation)
          }
          remainingAttachments.removeAll()
          if reason == .cancelled { self.submissionCancelled = true }
        }
      } catch {
        if restoreDraft {
          if self.draft.isEmpty { self.draft = text }
          self.attachments.insert(contentsOf: remainingAttachments, at: 0)
        }
        if sentPrompt, !self.incognito { self.voice.finishReply("", error: error.localizedDescription) }
        completion?(.failure(error))
        throw error
      }
      self.attachments.insert(contentsOf: remainingAttachments, at: 0)
      let reply = self.messages.reversed().prefix(while: { $0.role != "user" }).reversed()
        .filter { $0.role == "assistant" }.map(\.text).joined(separator: "\n\n")
      if sentPrompt, !self.incognito { self.voice.finishReply(reply) }
      completion?(.success(reply))
      self.status = "Ready"
      self.didChange?()
    }
  }

  // Older hosts send only text. Keep this estimate local and prefer host metrics.
  private func estimateReplyMetricsIfNeeded(_ timing: StreamTimingObservation) {
    guard let last = transcript.indices.last, transcript[last].role == "assistant",
      transcript[last].replyMetrics == nil, !transcript[last].text.isEmpty,
      !transcript[last].hasToolCalls else { return }
    let end = Date()
    let generation = ModelCallStats.resolveTiming(timing, end: end).generationSeconds
    guard generation > 0 else { return }
    let tokens = ModelCallStats.estimatedTokenCount(forCharacterCount: transcript[last].text.count)
    transcript[last].replyMetrics = ReplyMetrics(elapsedSeconds: end.timeIntervalSince(timing.requestStart),
      tokensPerSecond: Double(tokens) / generation, tokensEstimated: true)
    prepareMessageRuns()
  }

  /// Native settings and host commands use the same path when typed directly
  /// or expanded from an alias; prompt/skill commands continue through submit.
  private func runInputCommand(_ text: String, client: any RemoteSessionClient) async throws -> Bool {
    guard text.hasPrefix("/"), let command = PromptSlashCommand.parse(text) else { return false }
    if command.command == "stop" { submissionCancelled = true; await client.cancel(); return true }
    guard command.command == "model" || command.command == "set" else { return false }
    let fields = command.remainder.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
    options = try await client.configurationOptions()
    let key = command.command == "model" ? options.first { $0.category == "model" }?.id : fields.first
    let value = command.command == "model" ? command.remainder : (fields.count > 1 ? fields[1] : "")
    guard let key, let option = options.first(where: { $0.id == key }) else {
      if command.command == "set", fields.isEmpty {
        messages.append(.init(role: "assistant", text: options.map { "\($0.id): \($0.currentValue)" }.joined(separator: "\n")))
        return true
      }
      throw JSONRPCError.invalidParams("Unknown session setting. /set lists available settings.")
    }
    if value.isEmpty {
      messages.append(.init(role: "assistant", text: "\(option.name): \(option.currentValue)\n"
        + option.choices.map { "\($0.id) · \($0.name)" }.joined(separator: "\n")))
      return true
    }
    let selected: JSONValue
    if option.isBoolean, ["true", "on", "false", "off"].contains(value) {
      selected = .bool(["true", "on"].contains(value))
    } else {
      selected = .string(option.choices.first { $0.id == value || $0.name == value }?.id ?? value)
    }
    guard option.accepts(selected) else { throw JSONRPCError.invalidParams("Invalid value for \(key).") }
    options = try await client.setConfigurationOption(id: key, value: selected)
    try await refreshAgentProfiles()
    return true
  }

  func importAttachments(_ urls: [URL]) {
    guard !importingAttachments, !urls.isEmpty else { return }
    cancelPendingSend()
    importingAttachments = true
    let local = hostID == nil && !incognito
    Task {
      defer { importingAttachments = false }
      do {
        let imported = try await Task.detached(priority: .userInitiated) {
          try urls.map { try MacAttachment.load($0, allowsLocalReferences: local) }
        }.value
        attachments.append(contentsOf: imported)
      } catch { self.error = error.localizedDescription }
    }
  }

  func setOption(_ option: RemoteSessionOption, value: JSONValue) {
    guard connected, let client else { return }
    perform {
      self.options = try await client.setConfigurationOption(id: option.id, value: value)
      try await self.refreshAgentProfiles()
    }
  }

  func refreshAgentProfiles() async throws {
    guard canEditAgentProfiles, let client = client as? ACPClient else { return }
    agentProfiles = try await client.agentProfiles()
    options = try await client.configurationOptions()
  }

  func saveAgentProfile(_ agent: AgentDefinition, creating: Bool) async throws {
    guard !busy, connected, let client = client as? ACPClient else {
      throw JSONRPCError.invalidParams("Wait for this conversation to finish before editing its agent")
    }
    busy = true
    defer { busy = false }
    agentProfiles = try await client.agentProfiles(saving: agent, creating: creating)
    options = try await client.configurationOptions()
    didChange?()
  }

  func deleteAgentProfile(_ id: String) {
    guard let client = client as? ACPClient else { return }
    perform {
      self.agentProfiles = try await client.agentProfiles(deleting: id)
      self.options = try await client.configurationOptions()
    }
  }

  enum MessageAction {
    case rate(MessageRating?)
    case pin(Bool)
    case edit(String)
    case delete
  }

  func apply(_ action: MessageAction, to message: ACPConversationMessage) {
    guard connected, let client, let id = message.remoteID else { return }
    perform {
      switch action {
      case .rate(let rating): try await client.rateMessage(id, rating: rating)
      case .pin(let pinned): try await client.setMessagePinned(id, pinned: pinned)
      case .edit(let text): try await client.editMessage(id, text: text)
      case .delete: try await client.editMessage(id, text: nil)
      }
      self.didChange?()
    }
  }

  func rewind(_ message: ACPConversationMessage) {
    guard canRewind, let remoteID = message.remoteID, let client else { return }
    perform {
      try await client.rewind(to: remoteID)
      self.draft = message.text
      self.didChange?()
    }
  }

  func receive(_ update: JSONValue) async {
    let kind = update.objectValue?["sessionUpdate"]?.stringValue
    if kind == "_pmai/voice" {
      voice.receive(update)
      return
    }
    if kind == "config_option_update" {
      options = RemoteSessionOption.parse(update.objectValue?["configOptions"])
      return
    }
    if kind == "_pmai/message_snapshot" {
      let loading = loadingMessages != nil
      let previous = loadingMessages ?? messages
      let restored = await Task.detached(priority: .userInitiated) {
        var result = previous
        ACPConversationTranscript.apply(update, to: &result)
        return result
      }.value
      guard !closing, !Task.isCancelled else { return }
      if loading { loadingMessages = restored }
      else { messages = restored }
    } else if kind == "_pmai/session_state" {
      return
    } else if loadingMessages != nil {
      ACPConversationTranscript.apply(update, to: &loadingMessages!)
    } else {
      let count = transcript.count
      ACPConversationTranscript.apply(update, to: &transcript)
      // Ordinary streaming deltas only append to the final assistant row.
      // Snapshots, tool activity and pending history loads use the full reducer.
      if kind == "agent_message_chunk", messagePreparation == nil,
        let last = transcript.last, last.role == "assistant" {
        if transcript.count > count {
          messageRuns.append(.init(messages: [last], isActivity: false))
        } else if messageRuns.last?.id == last.id {
          messageRuns[messageRuns.count - 1].messages[0] = last
        }
        find.update(transcript)
      } else {
        prepareMessageRuns()
      }
    }
  }

  func refreshAgents() async {
    guard canManageAgents, let client = client as? ACPClient else { return }
    do { agents = try await client.sessionAgents() }
    catch { self.error = error.localizedDescription }
  }

  func launchAgent(_ task: String) {
    guard canManageAgents, let client = client as? ACPClient,
      !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    perform {
      self.agents = try await client.sessionAgents(task: task)
      if self.title == "New Chat" { self.title = String(task.prefix(80)) }
      self.didChange?()
    }
  }

  func stopAgent(_ pid: AgentPID) {
    guard let client = client as? ACPClient else { return }
    Task {
      do { agents = try await client.sessionAgents(stopping: pid) }
      catch { self.error = error.localizedDescription }
    }
  }

  private func perform(_ action: @escaping @MainActor () async throws -> Void) {
    guard !busy, !closing else { return }
    busy = true
    error = nil
    operation = Task {
      defer {
        busy = false
        operation = nil
        if connecting {
          connecting = false
          let pending = sendOnConnect
          cancelPendingSend()
          if pending, error == nil, !closing, !Task.isCancelled, canSend { send() }
        }
        webXDC?.flushChat()
      }
      do { try await action() }
      catch {
        cancelPendingSend()
        if !Task.isCancelled { self.error = error.localizedDescription }
        self.connected = await self.client?.isConnected ?? false
        status = connected ? "Ready" : "Disconnected"
      }
    }
  }

  func stop() {
    cancelPendingSend()
    submissionCancelled = true
    voice.stop()
    dismissPermissions()
    // The protocol cancellation lets the host save its interrupted transcript
    // before the prompt returns. Closing the transport would lose that result.
    Task { await client?.cancel() }
  }

  func close() async {
    cancelPendingSend()
    if let draftSave {
      draftSave.cancel()
      saveDraft()
    }
    closing = true
    voice.stop()
    stopWebXDC()
    defer { closing = false }
    dismissPermissions()
    messagePreparation?.cancel()
    messagePreparation = nil
    if client == nil {
      operation?.cancel()
      return
    }
    let client = client
    // Give the host a bounded opportunity to checkpoint interrupted work.
    // A broken transport must never hold up application termination forever.
    let deadline = Task {
      do { try await Task.sleep(for: .seconds(5)) } catch { return }
      await client?.disconnect()
    }
    defer { deadline.cancel() }
    await client?.cancel()
    await operation?.value
    if let acp = client as? ACPClient, canManageAgents,
      let running = try? await acp.sessionAgents() {
      for agent in running where !agent.state.isTerminal {
        _ = try? await acp.sessionAgents(stopping: agent.pid)
      }
    }
    await client?.disconnect()
    connected = false
  }

  func disconnected() {
    voice.stop()
    connected = false
    status = "Disconnected"
    dismissPermissions()
  }

  func askPermission(_ value: JSONValue) async -> String? {
    if let turn = value.objectValue?["_meta"]?.objectValue?["pmai"]?.objectValue?["voiceTurnId"]?.stringValue,
      !voice.acceptsPermission(turn) { return nil }
    let id = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !closing, !Task.isCancelled else { continuation.resume(returning: nil); return }
        permissions.append(.init(id: id, value: value, reply: continuation))
        permission = permissions.first?.value
      }
    } onCancel: { Task { @MainActor [weak self] in self?.cancelPermission(id) } }
  }

  func answerPermission(_ option: String?) {
    guard !permissions.isEmpty else { return }
    let request = permissions.removeFirst()
    permission = permissions.first?.value
    request.reply.resume(returning: option)
  }

  private func cancelPermission(_ id: UUID) {
    guard let index = permissions.firstIndex(where: { $0.id == id }) else { return }
    let request = permissions.remove(at: index)
    permission = permissions.first?.value
    request.reply.resume(returning: nil)
  }

  func dismissVoicePermissions(_ turnID: UUID) {
    let ids = permissions.filter {
      $0.value.objectValue?["_meta"]?.objectValue?["pmai"]?.objectValue?["voiceTurnId"]?.stringValue == turnID.uuidString
    }.map(\.id)
    for id in ids { cancelPermission(id) }
  }

  private func dismissPermissions() {
    questions.cancelAll()
    let pending = permissions
    permissions = []
    permission = nil
    for request in pending { request.reply.resume(returning: nil) }
  }
}
