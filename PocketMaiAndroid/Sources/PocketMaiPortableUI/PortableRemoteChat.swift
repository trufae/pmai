import Foundation
import MaiACP
import MaiChat
import MaiCore
import Observation

/// The activity keeps a single local chat and a single remote client alive across recreation.
@MainActor @Observable public final class PortableQuestions {
  public static let local = PortableQuestions()
  public static let remote = PortableQuestions()
  var enabled = UserDefaults.standard.bool(forKey: "askUser") {
    didSet { UserDefaults.standard.set(enabled, forKey: "askUser") }
  }
  var question: UserQuestion?
  var selection = Set<Int>()
  var text = ""
  private var id = UUID()
  private var reply: CheckedContinuation<UserQuestion.Answer, Error>?

  public func run(_ request: ProviderRequest, provider: any ChatProvider,
    emit: @escaping ProviderEventHandler) async throws -> [AgentMessage] {
    guard enabled else {
      let response = try await provider.complete(request, emit: emit)
      return request.messages + [response.message]
    }
    let runtime = AgentRuntime()
    try await runtime.register(provider)
    try await runtime.register(tool: AskUserTool { question, _ in try await self.ask(question) })
    let result = try await runtime.run(.init(provider: provider.descriptor.id, model: request.model,
      messages: request.messages, toolNames: [AskUserTool.name], options: request.options,
      sessionID: request.sessionID)) { event in
      if case .provider(_, let value) = event { await emit(value) }
    }
    return result.transcript
  }

  func ask(_ item: UserQuestion) async throws -> UserQuestion.Answer {
    guard reply == nil else { throw CancellationError() }
    let token = UUID()
    id = token
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
        question = item
        selection = []
        text = ""
        reply = continuation
      }
    } onCancel: { Task { @MainActor in if self.id == token { self.finish(nil) } } }
  }

  func finish(_ answer: UserQuestion.Answer?) {
    if let answer { reply?.resume(returning: answer) }
    else { reply?.resume(throwing: CancellationError()) }
    question = nil
    reply = nil
  }
}

/// Android's remote screen shares the same ACP client and host store as the CLI.
@MainActor @Observable
public final class PortableRemoteChat {
  public var invitation = ""
  public var draft = ""
  public var error: String?
  public private(set) var status = ""
  public private(set) var hosts: [ACPRemoteHost] = []
  public private(set) var selected: ACPRemoteHost?
  public private(set) var busy = false
  @ObservationIgnored private var batteryTask: Task<Void, Never>?
  deinit { batteryTask?.cancel() }
  private(set) var battery: BatteryStatus?
  public private(set) var connected = false {
    didSet {
      batteryTask?.cancel()
      battery = nil
      guard connected, let host = client else { return }
      batteryTask = Task { [weak self] in
        await host.monitorBattery { [weak self] reading in self?.battery = reading }
      }
    }
  }
  public private(set) var messages: [Message] = []
  public private(set) var streamed = ""
  private let preparation: Task<Void, any Error>?
  private let store: ACPRemoteHostStore
  private var client: ACPClient?
  private var operation: Task<Void, Never>?
  private var generation = 0
  nonisolated private static let disk = DispatchQueue(
    label: "io.github.trufae.mai.portable-remotes", qos: .utility)

  public struct Message: Codable, Identifiable, Sendable {
    public var id = UUID()
    public let role: String
    public var text: String
  }
  private struct Conversation: Codable, Sendable {
    var sessionID: String
    var messages: [Message]
  }

  public init(directory: URL, preparation: Task<Void, any Error>? = nil) {
    self.preparation = preparation
    store = ACPRemoteHostStore(directory: directory)
    let store = store
    Task { [weak self] in
      do {
        let hosts = try await Self.onDisk { try store.hosts() }
        guard let self, self.hosts.isEmpty else { return }
        self.hosts = hosts
      } catch {
        if self?.generation == 0 { self?.error = error.localizedDescription }
      }
    }
  }

  public func pair() {
    guard !busy else { return }
    let text = invitation.trimmingCharacters(in: .whitespacesAndNewlines)
    run {
      var profile = try ACPRemoteConnection.parse(text)
      if profile.requiresApproval == true {
        self.status =
          "Waiting for host approval. Forwiroh requires device approval, then ACP chat approval."
        let pairing = ACPClient(
          configuration: .init(
            command: profile.name,
            webSocketURL: profile.url, bearerToken: profile.token,
            forwirohInvitation: profile.forwirohInvitation))
        self.client = pairing
        profile.token = try await pairing.requestPairing(
          clientID: UUID().uuidString, name: "PocketMai Android")
        profile.requiresApproval = false
      }
      try Task.checkCancellation()
      let approved = profile
      let store = self.store
      let (host, hosts) = try await Self.onDisk {
        let host = try store.pair(approved)
        return (host, try store.hosts())
      }
      self.hosts = hosts
      try Task.checkCancellation()
      self.invitation = ""
      try await self.open(host)
    }
  }

  public func connect(_ host: ACPRemoteHost) {
    guard !busy else { return }
    run { try await self.open(host) }
  }

  private func open(_ host: ACPRemoteHost) async throws {
    await client?.disconnect()
    connected = false
    selected = host
    let store = store
    let (saved, token) = try await Self.onDisk {
      let saved = try Self.conversation(in: store.sessionFile(for: host))
      let token = try String(contentsOf: store.tokenFile(for: host), encoding: .utf8)
      return (saved, token)
    }
    try Task.checkCancellation()
    messages = saved?.messages ?? []
    let client = ACPClient(
      configuration: .init(
        command: host.name, permission: .reject,
        remoteWorkingDirectory: host.cwd, readClientFiles: false,
        webSocketURL: host.url, bearerToken: token, sessionID: saved?.sessionID),
      onQuestion: { try await PortableQuestions.remote.ask($0) },
      onDisconnect: { await PortableQuestions.remote.finish(nil) })
    self.client = client
    status = "Connecting to \(host.name)…"
    let session = try await client.connect()
    try Task.checkCancellation()
    try await save(Conversation(sessionID: session, messages: messages), host: host)
    try Task.checkCancellation()
    connected = true
    status = "Connected to \(host.name) · \(host.cwd)"
  }

  public func send() {
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !busy, connected, let client, let host = selected, !text.isEmpty else { return }
    draft = ""
    messages.append(Message(role: "user", text: text))
    streamed = ""
    run {
      let session = try await client.connect()
      _ = try await client.prompt(text) { event in
        if case .textDelta(let delta) = event { await self.append(delta) }
      }
      self.messages.append(Message(role: "assistant", text: self.streamed))
      self.streamed = ""
      try await self.save(Conversation(sessionID: session, messages: self.messages), host: host)
    }
  }

  private func append(_ delta: String) { streamed += delta }

  public func disconnect() {
    PortableQuestions.remote.finish(nil)
    generation += 1
    operation?.cancel()
    operation = nil
    let previous = client
    client = nil
    busy = false
    connected = false
    status = "Disconnected"
    Task { await previous?.disconnect() }
  }

  private func run(_ body: @escaping @MainActor () async throws -> Void) {
    busy = true
    error = nil
    generation += 1
    let attempt = generation
    operation = Task {
      do {
        try await preparation?.value
        try Task.checkCancellation()
        try await body()
      } catch {
        if generation == attempt {
          self.error = error.localizedDescription
          connected = false
          await client?.disconnect()
        }
      }
      if generation == attempt {
        busy = false
        operation = nil
      }
    }
  }

  nonisolated private static func conversation(in file: URL) throws -> Conversation? {
    do { return try JSONDecoder().decode(Conversation.self, from: Data(contentsOf: file)) }
    catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
  }
  private func save(_ conversation: Conversation, host: ACPRemoteHost) async throws {
    let file = store.sessionFile(for: host)
    try await Self.onDisk { try ACPStateFiles.write(conversation, to: file) }
  }

  nonisolated private static func onDisk<T: Sendable>(
    _ operation: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try Task.checkCancellation()
    return try await withCheckedThrowingContinuation { continuation in
      disk.async { continuation.resume(with: Result(catching: operation)) }
    }
  }
}
