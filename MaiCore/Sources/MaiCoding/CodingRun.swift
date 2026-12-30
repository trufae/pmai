import Foundation
import MaiACP
import MaiCore
import MaiOpenAI
import Observation

public struct CodingTask: Codable, Identifiable, Sendable {
  public enum State: String, Codable, Sendable {
    case draft = "Draft", running = "Running", waiting = "Needs approval", done = "Done"
    case stopped = "Stopped", interrupted = "Interrupted", failed = "Failed"
  }

  public let id: UUID
  public let project: UUID
  public let title: String
  public let context: String?
  public var cwd: String
  public var prompt: String
  public var sessionID: String?
  public var state: State = .draft
  public var result = ""
  public var failure: String?
  public var updated = Date()

  public init(project: UUID, title: String, cwd: String, prompt: String, context: String? = nil) {
    id = UUID()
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
  public private(set) var options: [RemoteSessionOption] = []
  @ObservationIgnored private var answer: CheckedContinuation<String?, Never>?
  @ObservationIgnored private var operation: Task<Void, Never>?
  @ObservationIgnored private var client: (any RemoteSessionClient)?
  @ObservationIgnored private let save: @MainActor () -> Void

  public init(_ task: CodingTask, save: @escaping @MainActor () -> Void) {
    id = task.id
    record = task
    self.save = save
    if task.state == .running || task.state == .waiting { record.state = .interrupted }
  }

  private func mark(_ state: CodingTask.State) {
    record.state = state
    record.updated = Date()
    save()
  }

  public func respond(_ choice: String?) {
    guard let answer else { return }
    self.answer = nil
    permission = nil
    mark(.running)
    answer.resume(returning: choice)
  }

  private func ask(_ request: JSONValue) async -> String? {
    guard !Task.isCancelled, operation?.isCancelled == false, answer == nil else { return nil }
    return await withCheckedContinuation { pending in
      permission = request
      answer = pending
      mark(.waiting)
    }
  }

  public func stop() {
    operation?.cancel()
    respond(nil)
    if let client { Task { await client.cancel(); await client.disconnect() } }
  }

  private func receive(_ update: JSONValue) {
    ACPConversationTranscript.apply(update, to: &transcript)
  }

  /// A nil prompt restores the server transcript without replaying a turn.
  public func run(on host: RemoteHostConnection, prompt: String?, newWorktree: Bool = false,
    model: String? = nil) {
    guard !busy, prompt != nil || record.sessionID != nil else { return }
    busy = true
    record.failure = nil
    if let prompt { record.prompt = prompt }
    let previous = record.state
    mark(.running)
    operation = Task {
      do {
        if newWorktree && record.sessionID == nil {
          let workspace = try host.workspace(cwd: record.cwd)
          do { record.cwd = try await workspace.createWorktree() }
          catch { await workspace.close(); throw error }
          await workspace.close()
          save()
        }
        try Task.checkCancellation()
        transcript = []
        let session = try host.makeSession(cwd: record.cwd, sessionID: record.sessionID,
          onUpdate: { [weak self] update in await self?.receive(update) },
          onPermission: { [weak self] request in await self?.ask(request) },
          onDisconnect: { [weak self] in await self?.respond(nil) })
        client = session
        record.sessionID = try await session.connect()
        save()
        options = try await session.configurationOptions()
        if let model {
          options = try await session.setConfigurationOption(id: "model", value: .string(model))
        }
        try Task.checkCancellation()
        if let prompt {
          let messageID = UUID()
          transcript.append(.init(role: "user", text: prompt, remoteID: messageID.uuidString))
          let stop = try await session.prompt(.init(text: prompt, clientMessageID: messageID)) { _ in }
          record.result = transcript.last(where: { $0.role == "assistant" })?.text ?? ""
          mark(Task.isCancelled || stop == .cancelled ? .stopped : .done)
        } else {
          record.result = transcript.last(where: { $0.role == "assistant" })?.text ?? record.result
          mark(previous)
        }
      } catch {
        if !Task.isCancelled { record.failure = error.localizedDescription }
        mark(Task.isCancelled ? .stopped : .failed)
      }
      await client?.disconnect()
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
