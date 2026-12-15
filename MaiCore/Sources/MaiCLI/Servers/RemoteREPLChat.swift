import Foundation
import MaiACP
import MaiCore

/// Keeps the ACP worker attached to the REPL that owns a chat's live turn.
actor RemoteREPLChat {
  private struct Chat {
    var cwd: String
    var transcript: [AgentMessage] = []
    var historyStore: AgentChatStore?
    var live: [ACPConversationMessage] = []
    var timings: [String: ToolRunTiming] = [:]
    var activities: [String: String] = [:]
    var state: JSONValue = .null
    var updates: [JSONValue] = []
    var revision = 0

    mutating func append(_ update: JSONValue) {
      revision += 1
      updates.append(update)
      if updates.count > 256 { updates.removeFirst(128) }
    }

    func response(id: UUID, after cursor: Int?) throws -> JSONValue {
      let updates: [JSONValue]
      if let cursor, (revision - self.updates.count...revision).contains(cursor) {
        updates = Array(self.updates.suffix(revision - cursor))
      } else {
        let messages: [AgentMessage]
        if let historyStore {
          guard let chat = try historyStore.loadChatHistory(id: id) else {
            throw JSONRPCError.invalidParams("The complete REPL chat is unavailable")
          }
          messages = chat.messages
        } else {
          messages = transcript
        }
        updates = [
          ACPConversationTranscript.snapshot(messages, timings: timings, activities: activities, live: live), state,
        ]
      }
      return .object(["cursor": .integer(revision), "updates": .array(updates)])
    }
  }

  private var chats: [UUID: Chat] = [:]
  private var listeners: [UUID: [UUID: AsyncStream<Void>.Continuation]] = [:]
  private var enabled = false
  private var revision = 0

  func setEnabled(_ enabled: Bool) {
    self.enabled = enabled
    if !enabled { retain([]) }
  }

  func retainIfEnabled(_ ids: Set<UUID>) -> Bool {
    guard enabled else { return false }
    retain(ids)
    return true
  }

  private func retain(_ ids: Set<UUID>) {
    for id in Array(chats.keys) where !ids.contains(id) {
      chats[id] = nil
      wake(id)
    }
  }

  func checkpoint(
    _ id: UUID, cwd: String, messages: [AgentMessage], running: Bool,
    limit: (id: String, summary: String)?,
    modal: (id: String, question: String)?, historyStore: AgentChatStore?
  ) {
    guard enabled else { return }
    let state: JSONValue = .object([
      "sessionUpdate": .string("_pmai/session_state"), "localREPL": .bool(true),
      "running": .bool(running),
      "limit": limit.map { .object(["id": .string($0.id), "summary": .string($0.summary)]) }
        ?? .null,
      "modal": modal.map { .object(["id": .string($0.id), "question": .string($0.question)]) }
        ?? .null,
    ])
    var chat = chats.removeValue(forKey: id) ?? Chat(cwd: cwd, revision: revision)
    defer { chats[id] = chat }
    let newRunState = chat.state.objectValue?["running"]?.boolValue != running
    if chat.transcript != messages || chat.cwd != cwd || newRunState
      || chat.historyStore?.directoryURL != historyStore?.directoryURL
    {
      if newRunState || chat.cwd != cwd { chat.live = [] }
      chat.cwd = cwd
      chat.transcript = messages
      chat.historyStore = historyStore
      chat.updates = []
      chat.revision += 1
    }
    if chat.state != state || chat.updates.isEmpty {
      chat.state = state
      chat.append(state)
      revision = max(revision, chat.revision)
      wake(id)
    }
  }

  func record(_ event: AgentEvent, chatID: UUID) {
    guard var chat = chats.removeValue(forKey: chatID) else { return }
    defer { chats[chatID] = chat }
    let update: JSONValue
    switch event {
    case .provider(_, .textDelta(let text)) where !text.isEmpty:
      update = Self.chunk(.agentMessageChunk, text)
    case .provider(_, .reasoningDelta(let text)) where !text.isEmpty:
      update = Self.chunk(.agentThoughtChunk, text)
    case .userMessage(_, let message):
      update = .object([
        "sessionUpdate": .string(ACP.Update.userMessageChunk.rawValue),
        "messageId": .string(message.id), "content": ACP.ContentBlock.text(message.text).json,
      ])
    case .toolStarted(_, let call):
      let timing = chat.timings[call.id] ?? ToolRunTiming()
      chat.timings[call.id] = timing
      chat.activities[call.id] = call.activityLabel
      update = ACPConversationTranscript.toolUpdate(call, kind: .toolCall, timing: timing)
    case .toolUpdated(_, let call):
      chat.activities[call.id] = call.activityLabel
      update = ACPConversationTranscript.toolUpdate(
        call, kind: .toolCallUpdate, timing: chat.timings[call.id])
    case .toolFinished(_, let result):
      chat.timings[result.callID]?.finishedAt = Date()
      update = ACPConversationTranscript.toolFinished(result, timing: chat.timings[result.callID])
    default: return
    }
    ACPConversationTranscript.apply(update, to: &chat.live)
    chat.append(update)
    revision = max(revision, chat.revision)
    wake(chatID)
  }

  private static func chunk(_ kind: ACP.Update, _ text: String) -> JSONValue {
    .object(["sessionUpdate": .string(kind.rawValue), "content": ACP.ContentBlock.text(text).json])
  }

  func owns(_ id: UUID, cwd: String) -> Bool { chats[id]?.cwd == cwd }

  func read(_ id: UUID, cwd: String, after cursor: Int?) async throws -> JSONValue {
    guard let chat = chats[id], chat.cwd == cwd else { return .null }
    if cursor == chat.revision {
      let token = UUID()
      let (signal, listener) = AsyncStream<Void>.makeStream()
      listeners[id, default: [:]][token] = listener
      let deadline = Task {
        do { try await Task.sleep(for: .seconds(15)) } catch { return }
        listener.finish()
      }
      var iterator = signal.makeAsyncIterator()
      _ = await iterator.next()
      deadline.cancel()
      listeners[id]?[token] = nil
      if listeners[id]?.isEmpty == true { listeners[id] = nil }
    }
    guard let current = chats[id], current.cwd == cwd else { return .null }
    return try current.response(id: id, after: cursor)
  }

  private func wake(_ id: UUID) {
    guard let waiting = listeners.removeValue(forKey: id) else { return }
    for listener in waiting.values { listener.finish() }
  }
}

struct RemoteREPLInput: Sendable {
  static let endpointKey = "PMAI_PRIVATE_REPL_ENDPOINT"

  let chatID: UUID
  let cwd: String
  let text: String
  let promptID: String?
  let deadline = ContinuousClock.now.advanced(by: .seconds(20))
  let answer: AsyncThrowingStream<Void, any Error>.Continuation

  static func handle(
    _ message: JSONRPCMessage, chat: RemoteREPLChat, events: AsyncStream<REPLEvent>.Continuation
  ) async throws -> JSONRPCMessage? {
    guard let rpcID = message.id, let fields = message.params?.objectValue,
      let id = fields["sessionId"]?.stringValue.flatMap(UUID.init(uuidString:)),
      let cwd = fields["cwd"]?.stringValue
    else { throw JSONRPCError.invalidParams("A REPL chat is required") }
    let result: JSONValue
    switch message.method {
    case "read":
      result = try await chat.read(id, cwd: cwd, after: fields["cursor"]?.intValue)
    case "input":
      guard let text = fields["text"]?.stringValue, !text.isEmpty, text.utf8.count <= 64 * 1024,
        await chat.owns(id, cwd: cwd)
      else { throw JSONRPCError.invalidParams("The live REPL chat is unavailable") }
      let (responses, answer) = AsyncThrowingStream<Void, any Error>.makeStream()
      let input = Self(
        chatID: id, cwd: cwd, text: text,
        promptID: fields["promptId"]?.stringValue, answer: answer)
      guard case .enqueued = events.yield(.remoteInput(input)) else {
        throw JSONRPCTransportError.closed
      }
      let deadline = Task {
        do { try await Task.sleep(until: input.deadline, clock: .continuous) } catch { return }
        answer.finish(throwing: JSONRPCError.invalidParams("The local REPL is busy"))
      }
      defer { deadline.cancel() }
      var iterator = responses.makeAsyncIterator()
      _ = try await iterator.next()
      result = .object([:])
    default: throw JSONRPCError.methodNotFound(message.method ?? "")
    }
    return .response(id: rpcID, result: result)
  }
}
