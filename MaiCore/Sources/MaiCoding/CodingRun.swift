import Foundation
import MaiACP
import MaiCore
import MaiOpenAI
import Observation

/// Replay edits in order when the final checkout or a one-shot request needs a fresh session.
public struct CodingSettings: Codable, Sendable {
  private struct Change: Codable, Sendable {
    let key: String
    let value: JSONValue
  }
  private var changes: [Change] = []
  public var instructions: String?

  public init() {}

  public mutating func record(_ key: String, _ value: JSONValue) {
    if key == "agent" { instructions = nil }
    changes.append(Change(key: key, value: value))
  }

  public func apply(to session: any RemoteSessionClient) async throws {
    for change in changes {
      try Task.checkCancellation()
      _ = try await session.setConfigurationOption(id: change.key, value: change.value)
    }
    if let instructions {
      guard let acp = session as? ACPClient else {
        throw JSONRPCError.invalidParams("This host cannot apply the edited system prompt.")
      }
      let agent = try await acp.agentProfiles().current
      _ = try await acp.setSessionInstructions(instructions, replacing: agent)
    }
  }
}

public struct CodingTask: Codable, Identifiable, Sendable {
  public enum State: String, Codable, Sendable {
    case draft = "Draft", running = "Running", waiting = "Needs approval", done = "Done"
    case stopped = "Stopped", interrupted = "Interrupted", failed = "Failed"
  }

  public struct Outgoing: Codable, Identifiable, Sendable {
    public let id: UUID
    public let text: String
    fileprivate var afterUser: String?
    fileprivate var newWorktree: Bool
    fileprivate let settings: CodingSettings
  }

  public fileprivate(set) var outbox: [Outgoing]?
  public let id: UUID
  public let project: UUID
  public fileprivate(set) var title: String
  public let context: String?
  public var pullContext: String?
  public var cwd: String
  public var prompt: String
  public var sessionID: String?
  public var agent: String?
  public var sharedModel: String?
  public var state: State = .draft
  public var result = ""
  public var failure: String?
  public var updated = Date()

  public init(project: UUID, title: String, cwd: String, prompt: String, context: String? = nil, id: UUID = UUID()) {
    self.id = id
    self.project = project
    self.title = title
    self.cwd = cwd
    self.prompt = prompt
    self.context = context
  }
}

@Observable @MainActor public final class CodingRun: Identifiable {
  public nonisolated let id: UUID
  public private(set) var record: CodingTask
  public private(set) var transcript: [ACPConversationMessage] = []
  public private(set) var permission: JSONValue?
  public private(set) var busy = false
  public private(set) var canInject = false
  public private(set) var sendingID: UUID?
  public var outbox: [CodingTask.Outgoing] { record.outbox ?? [] }
  public private(set) var remoteActive = false
  public private(set) var following = false
  public private(set) var reconnecting = false
  @ObservationIgnored private var restoring = false
  @ObservationIgnored private var replay: [ACPConversationMessage] = []
  @ObservationIgnored private var watcher: UUID?
  @ObservationIgnored private var attemptedRestore = false
  public private(set) var options: [RemoteSessionOption] = []
  public typealias QuestionHandler = @Sendable (UserQuestion) async throws -> UserQuestion.Answer
  @ObservationIgnored private let onQuestion: QuestionHandler?
  @ObservationIgnored private var connectionID: UUID?
  @ObservationIgnored private var hostPromptID: UUID?
  @ObservationIgnored private var runningOnHost = false
  @ObservationIgnored private var hostState: CodingTask.State?
  @ObservationIgnored private var observer: CheckedContinuation<Void, Error>?
  @ObservationIgnored private var answer: CheckedContinuation<String?, Never>?
  @ObservationIgnored private var operation: Task<Void, Never>?
  private var client: (any RemoteSessionClient)?
  public var batteryClient: ACPClient? { client as? ACPClient }
  @ObservationIgnored private let save: @MainActor () -> Void

  public init(_ task: CodingTask, onQuestion: QuestionHandler? = nil, save: @escaping @MainActor () -> Void) {
    id = task.id
    record = task
    self.save = save
    self.onQuestion = onQuestion
    if task.state == .running || task.state == .waiting { record.state = .interrupted }
  }

  public func rename(_ title: String) {
    let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name != record.title else { return }
    record.title = name
    save()
  }

  private func mark(_ state: CodingTask.State) {
    record.state = state
    record.updated = Date()
    save()
  }

  /// Opening settings can create a session before the first prompt is sent.
  public func configured(sessionID: String, options: [RemoteSessionOption]) {
    guard !busy, record.sessionID == nil || record.sessionID == sessionID else { return }
    record.sessionID = sessionID
    self.options = options
    save()
  }

  public func respond(_ choice: String?) {
    guard let answer else { return }
    self.answer = nil
    permission = nil
    if record.state == .waiting { mark(.running) }
    answer.resume(returning: choice)
  }

  private func ask(_ request: JSONValue, connection: UUID) async -> String? {
    guard connection == connectionID, !Task.isCancelled, operation?.isCancelled == false, answer == nil else { return nil }
    // The peer waits for cancelled permission handlers before reporting a disconnect.
    return await withTaskCancellationHandler {
      await withCheckedContinuation { pending in
        permission = request
        answer = pending
        mark(.waiting)
      }
    } onCancel: {
      Task { @MainActor in
        if connection == self.connectionID { self.respond(nil) }
      }
    }
  }

  // The host can replace the entire transcript on reconnect. Keep unconfirmed
  // messages in the saved task until the host acknowledges their IDs.
  private func stage(_ text: String, retryID: UUID?, newWorktree: Bool = false,
    settings: CodingSettings = .init()) -> CodingTask.Outgoing? {
    guard sendingID == nil else { return nil }
    if let retryID {
      guard let pending = outbox.first(where: { $0.id == retryID }) else { return nil }
      sendingID = retryID
      return pending
    }
    let pending = CodingTask.Outgoing(id: UUID(), text: text, newWorktree: newWorktree, settings: settings)
    record.outbox = outbox + [pending]
    sendingID = pending.id
    return pending
  }

  private func delivered(_ id: UUID, append: Bool = true, temporary: Bool = false) {
    guard let pending = outbox.first(where: { $0.id == id }) else { return }
    record.outbox?.removeAll { $0.id == id }
    if sendingID == id { sendingID = nil }
    if append && !transcript.contains(where: { $0.remoteID == id.uuidString }) {
      transcript.append(.init(id: id, role: "user", text: pending.text, remoteID: temporary ? nil : id.uuidString))
    }
    save()
  }

  // Older injection endpoints and OpenCode choose their own IDs. Match only
  // the next user message after the one we saw before sending.
  private func rememberBoundary(_ id: UUID) {
    guard let index = outbox.firstIndex(where: { $0.id == id }) else { return }
    record.outbox?[index].afterUser = transcript.last(where: { $0.role == "user" })?.remoteID ?? ""
    save()
  }

  private func reconcile() {
    guard !outbox.isEmpty else { return }
    for message in outbox {
      if transcript.contains(where: { $0.remoteID == message.id.uuidString && $0.role == "user" }) {
        delivered(message.id, append: false)
      } else if let after = message.afterUser {
        let start = after.isEmpty ? 0 : transcript.lastIndex(where: { $0.remoteID == after }).map { $0 + 1 }
        guard let start, let next = transcript[start...].first(where: { $0.role == "user" }),
          next.text == message.text else { continue }
        delivered(message.id, append: false)
      }
    }
  }

  public func enqueue(_ text: String, retryID: UUID? = nil) {
    guard busy, canInject, let client = client as? ACPClient,
      let pending = stage(text, retryID: retryID) else { return }
    rememberBoundary(pending.id)
    Task {
      do {
        try await client.inject(pending.text, messageID: pending.id)
        delivered(pending.id)
      } catch {
        if sendingID == pending.id { sendingID = nil }
      }
    }
  }

  public func stop() {
    canInject = false
    guard busy else { return }
    let pending = operation
    let current = client
    Task {
      await current?.cancel()
      pending?.cancel()
      guard client === current else { return }
      detached()
      await current?.disconnect()
    }
  }

  private func detached(_ token: UUID? = nil) {
    if let token, connectionID != token { return }
    connectionID = nil
    canInject = false
    respond(nil)
    observer?.resume(throwing: JSONRPCTransportError.closed)
    observer = nil
  }

  private func receive(_ update: JSONValue, connection: UUID) {
    guard connection == connectionID else { return }
    guard let object = update.objectValue, object["sessionUpdate"]?.stringValue == "_pmai/session_state",
      let running = object["running"]?.boolValue else {
      let kind = update.objectValue?["sessionUpdate"]?.stringValue
      if restoring {
        if kind == "_pmai/message_snapshot" {
          replay = transcript
        }
        ACPConversationTranscript.apply(update, to: &replay)
      } else {
        if kind == "_pmai/prompt_admitted",
          let id = update.objectValue?["clientPromptId"]?.stringValue.flatMap(UUID.init(uuidString:)) {
          delivered(id, temporary: true)
        }
        ACPConversationTranscript.apply(update, to: &transcript)
        if kind == "_pmai/message_snapshot" || kind == "user_message_chunk" { reconcile() }
      }
      return
    }
    runningOnHost = running
    let turn = object["lastTurn"]?.objectValue
    hostPromptID = turn?["promptId"]?.stringValue.flatMap(UUID.init(uuidString:))
    if let hostPromptID, !restoring { delivered(hostPromptID) }
    hostState = switch turn?["outcome"]?.stringValue {
    case "succeeded": .done
    case "interrupted": .interrupted
    case "failed": .failed
    default: nil
    }
    record.failure = object["replyError"]?.stringValue
    if !running {
      observer?.resume()
      observer = nil
    }
  }

  /// Observe with a separate, sessionless connection. Never resume the
  /// sender's transport just to view their messages.
  public func follow(on host: RemoteHostConnection) async throws {
    guard !busy, let id = record.sessionID else { return }
    let token = UUID()
    watcher = token
    defer {
      if watcher == token { watcher = nil; following = false }
    }
    let connection = try host.workspace(cwd: record.cwd)
    defer { Task { await connection.close() } }
    if case .remote(let reader, _) = connection {
      var feed = ACPConversationReader()
      while !Task.isCancelled && watcher == token {
        let response = try await withTaskCancellationHandler {
          try await reader.readConversation(id: id, cwd: record.cwd,
            checkpoint: feed.checkpoint, cursor: feed.cursor)
        } onCancel: { Task { await reader.disconnect() } }
        try Task.checkCancellation()
        guard watcher == token, !busy else { return }
        guard let response else { break }
        if !following { following = true }
        let fields = response.objectValue
        if fields?["checkpoint"]?.stringValue == feed.checkpoint,
          fields?["cursor"]?.stringValue == feed.cursor,
          fields?["snapshot"] == nil, fields?["updates"]?.arrayValue?.isEmpty != false { continue }
        feed.apply(response, to: &transcript)
        reconcile()
        if remoteActive != feed.running { remoteActive = feed.running }
        if !feed.running {
          if let reply = transcript.last(where: { $0.role == "assistant" }), record.result != reply.text {
            record.result = reply.text
          }
          switch feed.outcome {
          case "succeeded": if record.state != .done { record.state = .done }
          case "failed": if record.state != .failed { record.state = .failed }
          case "interrupted" where record.state != .stopped: record.state = .interrupted
          default: break
          }
        }
      }
    }
    if watcher == token && !Task.isCancelled { remoteActive = false }
    // Older hosts can still restore saved history through session/load.
    if !Task.isCancelled, watcher == token, transcript.isEmpty, !attemptedRestore {
      attemptedRestore = true
      run(on: host, prompt: nil)
    }
  }

  private func connect(to host: RemoteHostConnection, pending: CodingTask.Outgoing? = nil) async throws -> any RemoteSessionClient {
    let token = UUID()
    connectionID = token
    runningOnHost = false
    hostState = nil
    hostPromptID = nil
    replay = []
    // Keep the old transcript visible while session/load replays history.
    restoring = record.sessionID != nil
    let session = try host.makeSession(cwd: record.cwd, sessionID: record.sessionID, resumeID: id.uuidString,
      onUpdate: { [weak self] update in await self?.receive(update, connection: token) },
      onQuestion: onQuestion,
      onPermission: { [weak self] request in await self?.ask(request, connection: token) },
      onDisconnect: { [weak self] in await self?.detached(token) })
    client = session
    record.sessionID = try await session.connect()
    if !replay.isEmpty { transcript = replay }
    restoring = false
    replay = []
    reconcile()
    if let hostPromptID { delivered(hostPromptID) }
    save()
    if let pending, pending.id == sendingID, !runningOnHost { try await pending.settings.apply(to: session) }
    options = try await session.configurationOptions()
    try Task.checkCancellation()
    guard connectionID != nil else { throw JSONRPCTransportError.closed }
    return session
  }

  /// Reattach to the worker without resubmitting a prompt that may have run tools.
  private func recover(_ messageID: UUID, on host: RemoteHostConnection, failure: any Error) async throws {
    // The final snapshot and turn state can arrive just before the socket closes.
    if hostPromptID == messageID, hostState != nil, !runningOnHost { return }
    var delay = 1
    defer { reconnecting = false }
    while true {
      reconnecting = true
      detached()
      await client?.disconnect()
      try await Task.sleep(for: .seconds(delay))
      do {
        let session = try await connect(to: host)
        guard hostPromptID == messageID else { break }
        reconnecting = false
        if runningOnHost {
          canInject = await session.injectionSupported()
          try Task.checkCancellation()
          guard connectionID != nil else { throw JSONRPCTransportError.closed }
          if runningOnHost { try await withCheckedThrowingContinuation { observer = $0 } }
        }
        guard hostPromptID == messageID, hostState != nil else { break }
        return
      } catch {
        guard !(error is JSONRPCError), RemoteConnectionRecovery.shouldRetry(error) else { throw error }
        if reconnecting {
          if sendingID == messageID && delay >= RemoteConnectionRecovery.maximumReconnectDelay { throw error }
          guard let next = RemoteConnectionRecovery.nextReconnectDelay(after: delay, for: host.url) else { throw error }
          delay = next
        } else {
          delay = 1
        }
      }
    }
    throw failure
  }

  /// A nil prompt restores the server transcript without replaying a turn.
  public func run(on host: RemoteHostConnection, prompt: String?, newWorktree: Bool = false,
    model: String? = nil, settings: CodingSettings = .init(), initialOptions: [RemoteSessionOption]? = nil) {
    run(prompt: prompt, newWorktree: newWorktree, model: model, settings: settings,
      initialOptions: initialOptions) { host }
  }

  public func run(prompt: String?, retryID: UUID? = nil, newWorktree: Bool = false,
    model: String? = nil, settings: CodingSettings = .init(), initialOptions: [RemoteSessionOption]? = nil,
    host resolveHost: @escaping @MainActor () async throws -> RemoteHostConnection) {
    guard !busy, sendingID == nil, prompt != nil || record.sessionID != nil else { return }
    let pending = prompt.flatMap { stage($0, retryID: retryID, newWorktree: newWorktree, settings: settings) }
    guard prompt == nil || pending != nil else { return }
    if let initialOptions { options = initialOptions }
    watcher = nil
    following = false
    remoteActive = false
    busy = true
    runningOnHost = false
    record.failure = nil
    record.sharedModel = nil
    if let pending { record.prompt = pending.text }
    let previous = record.state
    mark(.running)
    operation = Task { [self] in
      do {
        let host = try await resolveHost()
        try Task.checkCancellation()
        record.agent = host.name
        if let pending, pending.newWorktree && record.sessionID == nil {
          let workspace = try host.workspace(cwd: record.cwd)
          do { record.cwd = try await workspace.createWorktree() }
          catch { await workspace.close(); throw error }
          await workspace.close()
          if let index = outbox.firstIndex(where: { $0.id == pending.id }) {
            record.outbox?[index].newWorktree = false
          }
          save()
        }
        try Task.checkCancellation()
        let session = try await connect(to: host, pending: pending)
        // A lost acknowledgement may be in the history just restored.
        let send = pending.flatMap { $0.id == sendingID ? $0 : nil }
        if runningOnHost {
          guard send == nil else { throw JSONRPCError.invalidParams("This host is busy. Reload the session to follow its progress.") }
          try await withCheckedThrowingContinuation { observer = $0 }
        }
        if let model {
          options = try await session.setConfigurationOption(id: "model", value: .string(model))
        }
        try Task.checkCancellation()
        if let send {
          hostState = nil
          record.failure = nil
          let messageID = send.id
          if await (session as? ACPClient)?.supportsClientMessageID != true { rememberBoundary(messageID) }
          canInject = await session.injectionSupported()
          defer { canInject = false }
          var cancelled = false
          do {
            let stop = try await session.prompt(.init(text: send.text, clientMessageID: messageID)) { _ in }
            cancelled = stop == .cancelled
          } catch {
            guard let acp = session as? ACPClient, await acp.promptConnectionLost else { throw error }
            try await recover(messageID, on: host, failure: error)
          }
          delivered(messageID)
          let current = transcript.reversed().prefix { $0.role != "user" }
          record.result = current.first(where: { $0.role == "assistant" })?.text ?? ""
          mark(Task.isCancelled || cancelled ? .stopped : hostState ?? .done)
        } else {
          record.result = transcript.last(where: { $0.role == "assistant" })?.text ?? record.result
          mark(Task.isCancelled ? .stopped : hostState ?? previous)
        }
      } catch {
        if !Task.isCancelled { record.failure = error.localizedDescription }
        mark(Task.isCancelled ? .stopped : (runningOnHost ? .interrupted : .failed))
      }
      if sendingID == pending?.id { sendingID = nil }
      restoring = false
      replay = []
      await client?.disconnect()
      detached()
      client = nil
      operation = nil
      busy = false
    }
  }

  /// One-shot text generation runs on the chosen endpoint without any host tools.
  public static func draft(_ text: String, using profile: ConfiguredProvider) async throws -> String {
    guard profile.kind == .openAI, let url = profile.baseURL, let model = profile.defaultModel else {
      throw JSONRPCError.invalidParams("Select a provider with a default model.")
    }
    let provider = OpenAICompatibleProvider(configuration: .init(baseURL: url, apiKey: profile.apiKey,
      additionalHeaders: profile.headers))
    let response = try await provider.complete(.init(model: model, messages: [.user(text)])) { _ in }
    return response.message.text
  }
}
