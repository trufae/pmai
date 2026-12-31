import Foundation
import MaiCore

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

public struct OpenCodeChildSession: Identifiable, Sendable {
  public let id: String
  public let title: String
  public let agent: String?
  public let state: AgentProcessState?
}

/// OpenCode v2's native HTTP API. OpenTunnel is only the HTTPS transport;
/// it does not turn the server into an ACP gateway.
public actor OpenCodeClient: RemoteSessionClient {
  public nonisolated var supportsHistoryRewind: Bool { true }
  private let http: OpenCodeHTTP
  private let cwd: String
  private var sessionID: String?
  private var closed = false
  private var prompting = false
  private var configuring = false
  private var rewinding = false
  private var observation: Task<Void, Never>?
  private var observing = false
  private var history: [JSONValue] = []
  public private(set) var isConnected = false
  private let onUpdate: (@Sendable (JSONValue) async -> Void)?
  private let onPermission: (@Sendable (JSONValue) async throws -> String?)?
  private let onDisconnect: (@Sendable () async -> Void)?
  private let onConnectionFailure: (@Sendable (any Error) async -> Void)?

  public init(
    connection: OpenCodeConnection, sessionID: String? = nil,
    configuration: URLSessionConfiguration = .ephemeral,
    onUpdate: (@Sendable (JSONValue) async -> Void)? = nil,
    onPermission: (@Sendable (JSONValue) async throws -> String?)? = nil,
    onDisconnect: (@Sendable () async -> Void)? = nil,
    onConnectionFailure: (@Sendable (any Error) async -> Void)? = nil
  ) {
    http = OpenCodeHTTP(url: connection.url, token: connection.token, configuration: configuration)
    cwd = connection.cwd
    self.sessionID = sessionID
    self.onUpdate = onUpdate
    self.onPermission = onPermission
    self.onDisconnect = onDisconnect
    self.onConnectionFailure = onConnectionFailure
  }

  deinit { observation?.cancel(); http.close() }

  public func resumeUpdates() async throws {
    try checkOpen()
    guard isConnected, !prompting, !observing, let id = sessionID else { return }
    let running = try await sessionIsRunning(id)
    let restored = try await refreshHistory(id, full: true)
    try checkOpen()
    observing = running
    await publishObservationState(running: running, history: restored)
    guard running, !closed else { return }
    observation = Task { [weak self] in
      do {
        while !Task.isCancelled {
          guard let self else { return }
          guard try await self.pollResumedSession(id) else { return }
          try await Task.sleep(for: .seconds(1))
        }
      } catch {
        await self?.observationFailed(error)
      }
    }
  }

  private func sessionIsRunning(_ id: String) async throws -> Bool {
    let response = try await http.request(["api", "session", "active"])
    guard let active = response.objectValue?["data"]?.objectValue else { throw invalidResponse() }
    return active[id] != nil
  }

  public func childSessions() async throws -> [OpenCodeChildSession] {
    try checkOpen()
    guard let sessionID else { return [] }
    let response = try await http.request(["api", "session", "active"])
    guard let active = response.objectValue?["data"]?.objectValue else { throw invalidResponse() }
    var children: [OpenCodeChildSession] = []
    var cursor: String?
    var seen = Set<String>()
    repeat {
      try Task.checkCancellation()
      let query: [URLQueryItem] = if let cursor {
        [.init(name: "cursor", value: cursor)]
      } else {
        [.init(name: "parentID", value: sessionID), .init(name: "limit", value: "100")]
      }
      let response = try await http.request(["api", "session"], query: query)
      guard let sessions = response.objectValue?["data"]?.arrayValue else { throw invalidResponse() }
      for session in sessions {
        guard let fields = session.objectValue, let id = fields["id"]?.stringValue,
          fields["parentID"]?.stringValue == sessionID else { continue }
        let state: AgentProcessState? = if active[id] != nil {
          .running
        } else {
          switch fields["outcome"]?.stringValue {
          case "succeeded": .completed
          case "failed": .failed
          case "interrupted": .interrupted
          default: nil
          }
        }
        children.append(.init(id: id, title: fields["title"]?.stringValue ?? "Subagent",
          agent: fields["agent"]?.stringValue, state: state))
      }
      cursor = response.objectValue?["cursor"]?.objectValue?["next"]?.stringValue
      if let cursor, !seen.insert(cursor).inserted { throw invalidResponse() }
    } while cursor != nil
    try checkOpen()
    return children
  }

  public func childTranscript(_ id: String) async throws -> [ACPConversationMessage] {
    try checkOpen()
    let messages = try await readHistory(id)
    try checkOpen()
    var transcript: [ACPConversationMessage] = []
    ACPConversationTranscript.apply(snapshot(from: messages), to: &transcript)
    return transcript
  }

  private func publishObservationState(running: Bool, history: [JSONValue]) async {
    let completion = running ? nil : latestTurnCompletion(in: history)
    let message = sessionFailure(in: completion)?.errorDescription
    var update: [String: JSONValue] = [
      "sessionUpdate": .string("_pmai/session_state"), "running": .bool(running),
      "replyError": message.map(JSONValue.string) ?? .null,
    ]
    if let outcome = completion?["outcome"]?.stringValue,
      let prompt = history.lastIndex(where: { $0.objectValue?["type"]?.stringValue == "user" }),
      let id = history[prompt].objectValue?["id"]?.stringValue {
      update["completedTurn"] = .object([
        "promptId": .string(id), "outcome": .string(outcome),
        "precedingPromptId": latestPromptID(in: history[..<prompt]).map(JSONValue.string) ?? .null,
      ])
    }
    await onUpdate?(.object(update))
  }

  private func pollResumedSession(_ id: String) async throws -> Bool {
    try checkOpen()
    let running = try await sessionIsRunning(id)
    let updated = try await refreshHistory(id, full: !running)
    if running { try await answerPermissions(id) }
    try checkOpen()
    if !running {
      observing = false
      observation = nil
      await publishObservationState(running: false, history: updated)
    }
    return running
  }

  private func observationFailed(_ error: any Error) async {
    guard !closed else { return }
    observing = false
    observation = nil
    isConnected = false
    if let onConnectionFailure { await onConnectionFailure(error) }
    else { await onDisconnect?() }
  }

  public func workspace() async throws -> ACPWorkspaceSnapshot? {
    try checkOpen()
    let projects = try await http.request(["api", "project"])
    guard let projects = projects.arrayValue else { throw invalidResponse() }
    var snapshot = ACPWorkspaceSnapshot()
    snapshot.canManageSessions = true
    for project in projects {
      guard let fields = project.objectValue, let directory = fields["canonical"]?.stringValue
      else {
        throw invalidResponse()
      }
      let paths = [directory] + (fields["sandboxes"]?.arrayValue ?? []).compactMap(\.stringValue)
      for path in paths where !snapshot.folders.contains(where: { $0.cwd == path }) {
        snapshot.folders.append(
          .init(
            cwd: path,
            name: ACPWorkspaceFolder.displayName(
              for: path, name: path == directory ? fields["name"]?.stringValue : nil),
            updatedAt: fields["time"]?.objectValue?["updated"]?.numberValue.map {
              Date(timeIntervalSince1970: $0 / 1000)
            }))
      }
    }
    var cursor: String?
    var seen = Set<String>()
    repeat {
      var query = [
        URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "parentID", value: "null"),
      ]
      if let cursor { query.append(.init(name: "cursor", value: cursor)) }
      let page = try await http.request(["api", "session"], query: query)
      guard let sessions = page.objectValue?["data"]?.arrayValue else { throw invalidResponse() }
      for session in sessions {
        guard let fields = session.objectValue, let id = fields["id"]?.stringValue,
          let directory = fields["location"]?.objectValue?["directory"]?.stringValue
        else { throw invalidResponse() }
        if fields["time"]?.objectValue?["archived"]?.numberValue != nil { continue }
        snapshot.sessions.append(
          .init(
            sessionID: id, cwd: directory, title: fields["title"]?.stringValue ?? "OpenCode chat",
            updatedAt: fields["time"]?.objectValue?["updated"]?.numberValue.map {
              Date(timeIntervalSince1970: $0 / 1000)
            }))
        if !snapshot.folders.contains(where: { $0.cwd == directory }) {
          snapshot.folders.append(
            .init(cwd: directory, name: ACPWorkspaceFolder.displayName(for: directory)))
        }
      }
      cursor = page.objectValue?["cursor"]?.objectValue?["next"]?.stringValue
      if let cursor, !seen.insert(cursor).inserted { throw invalidResponse() }
    } while cursor != nil
    try checkOpen()
    isConnected = true
    return snapshot
  }

  public func connect() async throws -> String {
    try checkOpen()
    if sessionID == nil {
      guard !cwd.isEmpty else {
        throw JSONRPCError.invalidParams(
          "Choose an OpenCode project before starting a conversation.")
      }
      let result = try await http.request(
        ["api", "session"], method: "POST",
        body: .object([
          "location": .object(["directory": .string(cwd)])
        ]))
      guard let id = result.objectValue?["data"]?.objectValue?["id"]?.stringValue else {
        throw invalidResponse()
      }
      sessionID = id
    }
    let id = sessionID!
    _ = try await refreshHistory(id, full: true)
    try checkOpen()
    isConnected = true
    return id
  }

  public func manageSession(_ id: String, cwd: String, title: String?) async throws {
    try checkOpen()
    _ = try await http.request(
      ["api", "session", id], method: title == nil ? "DELETE" : "PATCH",
      body: title.map { .object(["title": .string($0)]) })
  }

  public func rewind(to messageID: String?) async throws {
    try checkOpen()
    guard isConnected, !prompting, !observing, !configuring, let id = sessionID else {
      throw JSONRPCError.invalidParams("Connect to an idle OpenCode session first.")
    }
    configuring = true
    rewinding = true
    defer {
      configuring = false
      rewinding = false
      if closed { http.close() }
    }
    let session = try await http.request(["api", "session", id])
    guard let info = session.objectValue?["data"]?.objectValue else { throw invalidResponse() }
    // Moving a pre-existing file revert can restore files even with files:false.
    guard info["revert"] == nil || info["revert"] == .null else {
      throw JSONRPCError.invalidParams("Finish or undo the pending revert in OpenCode first.")
    }
    // Refresh before choosing the beginning of a reset, including messages that
    // aren't rendered by the app (compactions and other session events).
    let messages = try await refreshHistory(id, full: true)
    guard let requested = messageID ?? messages.first?.objectValue?["id"]?.stringValue else {
      return
    }
    // Assistant content parts have display IDs like "message:0". Revert takes
    // the enclosing message ID, not the ID of the rendered content part.
    let exact = messages.first { $0.objectValue?["id"]?.stringValue == requested }
    let enclosing = exact ?? messages.first { message in
      guard let fields = message.objectValue, let id = fields["id"]?.stringValue,
        let content = fields["content"]?.arrayValue
      else { return false }
      return content.indices.contains { "\(id):\($0)" == requested }
    }
    guard let boundary = enclosing?.objectValue?["id"]?.stringValue else {
      throw JSONRPCError.invalidParams("This message is no longer in the OpenCode conversation.")
    }
    do {
      _ = try await http.request(
        ["api", "session", id, "revert", "stage"], method: "POST",
        body: .object(["messageID": .string(boundary), "files": .bool(false)]))
      try checkOpen()
      _ = try await http.request(["api", "session", id, "revert", "commit"], method: "POST")
    } catch {
      // A failed commit must not leave a staged deletion for the next prompt.
      // Read first: a lost response may mean it already committed successfully.
      let http = http
      await Task {
        let session = try? await http.request(["api", "session", id])
        if let revert = session?.objectValue?["data"]?.objectValue?["revert"]?.objectValue,
          revert["messageID"]?.stringValue == boundary,
          (revert["files"]?.arrayValue ?? []).isEmpty
        {
          _ = try? await http.request(["api", "session", id, "revert"], method: "DELETE")
        }
      }.value
      throw error
    }
    _ = try await refreshHistory(id, full: true)
  }

  public func configurationOptions() async throws -> [RemoteSessionOption] {
    try await loadConfiguration().options
  }

  public func promptCatalog() async throws -> PromptCatalog {
    try checkOpen()
    let query = [URLQueryItem(name: "location[directory]", value: cwd)]
    async let commandRequest = http.request(["api", "command"], query: query)
    async let skillRequest = http.request(["api", "skill"], query: query)
    let (commandResponse, skillResponse) = try await (commandRequest, skillRequest)
    guard let commandEntries = commandResponse.objectValue?["data"]?.arrayValue,
      let skillEntries = skillResponse.objectValue?["data"]?.arrayValue else { throw invalidResponse() }
    let skills = skillEntries.compactMap { value -> PromptCatalog.Entry? in
      guard let fields = value.objectValue, let name = fields["name"]?.stringValue,
        let id = fields["id"]?.stringValue, let content = fields["content"]?.stringValue
      else { return nil }
      return .init(kind: .skill, name: name, commandName: name, text: content,
        description: fields["description"]?.stringValue, skillID: id)
    }
    var catalog = PromptCatalog(builtins: [])
    catalog.entries = skills
    let entries = commandEntries.compactMap { value -> PromptCatalog.Entry? in
      guard let fields = value.objectValue, let name = fields["name"]?.stringValue else { return nil }
      return .init(kind: .user, name: name, commandName: name, text: "",
        description: fields["description"]?.stringValue, invocation: name)
    }
    catalog.entries.insert(contentsOf: entries, at: 0)
    return catalog
  }

  public func setConfigurationOption(id: String, value: JSONValue) async throws
    -> [RemoteSessionOption]
  {
    try checkOpen()
    guard isConnected, !prompting, !observing, !configuring, let sessionID else {
      throw JSONRPCError.invalidParams("Connect to an idle OpenCode session first.")
    }
    configuring = true
    defer { configuring = false }
    let state = try await loadConfiguration()
    guard let selected = value.stringValue,
      let option = state.options.first(where: { $0.id == id }), option.accepts(value)
    else {
      throw JSONRPCError.invalidParams("Choose an available OpenCode setting.")
    }
    if option.currentValue == value, id == "agent" || state.savedModel != nil {
      return state.options
    }
    if id == "agent" {
      _ = try await http.request(
        ["api", "session", sessionID, "agent"], method: "POST",
        body: .object(["agent": value]))
      return try await loadConfiguration().options
    }
    var model = state.model
    if id == "variant" {
      model["variant"] = selected.isEmpty ? nil : value
    } else if option.currentValue != value {
      let provider = id == "provider" ? selected : model["providerID"]?.stringValue
      guard
        let choice = state.models.first(where: {
          $0["providerID"]?.stringValue == provider
            && (id == "provider" || $0["id"]?.stringValue == selected)
        }), let modelID = choice["id"], let providerID = choice["providerID"]
      else {
        throw invalidResponse()
      }
      model = ["id": modelID, "providerID": providerID]
    }
    _ = try await http.request(
      ["api", "session", sessionID, "model"], method: "POST",
      body: .object(["model": .object(model)]))
    let updated = try await loadConfiguration()
    guard let saved = updated.savedModel,
      saved["id"] == model["id"], saved["providerID"] == model["providerID"],
      (saved["variant"]?.stringValue ?? "default") == (model["variant"]?.stringValue ?? "default")
    else {
      throw JSONRPCError.invalidParams("OpenCode did not confirm the model change. Refresh Chat Settings and try again.")
    }
    return updated.options
  }

  private struct ConfigurationState {
    var options: [RemoteSessionOption]
    var models: [[String: JSONValue]]
    var model: [String: JSONValue]
    var savedModel: [String: JSONValue]?
  }

  public func newChatAgents() async throws -> [RemoteChatAgent] {
    try checkOpen()
    guard !cwd.isEmpty else { return [] }
    let agents = try await agentCatalog(directory: cwd)
    try checkOpen()
    return Self.primaryAgents(agents).compactMap { fields in
      guard let id = fields["id"]?.stringValue else { return nil }
      return RemoteChatAgent(id: id, name: fields["name"]?.stringValue ?? id,
        detail: fields["description"]?.stringValue ?? fields["model"]?.objectValue?["id"]?.stringValue ?? "")
    }
  }

  private func agentCatalog(directory: String) async throws -> [[String: JSONValue]] {
    let response = try await http.request(["api", "agent"], query: [.init(name: "location[directory]", value: directory)])
    guard let agents = response.objectValue?["data"]?.arrayValue else { throw invalidResponse() }
    return agents.compactMap(\.objectValue)
  }

  private static func primaryAgents(_ agents: [[String: JSONValue]]) -> [[String: JSONValue]] {
    agents.filter {
      $0["hidden"]?.boolValue != true && $0["mode"]?.stringValue != "subagent"
        && $0["id"]?.stringValue != nil
    }
  }

  public func newChatOptions() async throws -> [RemoteSessionOption] {
    try checkOpen()
    guard !cwd.isEmpty else { return [] }
    return try await loadConfiguration(directory: cwd, info: [:]).options
  }

  private func loadConfiguration() async throws -> ConfigurationState {
    try checkOpen()
    guard isConnected, let sessionID else {
      throw JSONRPCError.invalidParams("Connect to OpenCode first.")
    }
    let session = try await http.request(["api", "session", sessionID])
    guard let info = session.objectValue?["data"]?.objectValue,
      let directory = info["location"]?.objectValue?["directory"]?.stringValue
    else { throw invalidResponse() }
    return try await loadConfiguration(directory: directory, info: info)
  }

  private func loadConfiguration(directory: String, info: [String: JSONValue]) async throws -> ConfigurationState {
    let query = [URLQueryItem(name: "location[directory]", value: directory)]
    async let catalogRequest = http.request(["api", "model"], query: query)
    async let agentsRequest = agentCatalog(directory: directory)
    let (catalog, agents) = try await (catalogRequest, agentsRequest)
    guard let entries = catalog.objectValue?["data"]?.arrayValue else { throw invalidResponse() }
    let models = entries.compactMap(\.objectValue).filter {
      $0["enabled"]?.boolValue != false && $0["id"]?.stringValue != nil
        && $0["providerID"]?.stringValue != nil
    }
    let primaryAgents = Self.primaryAgents(agents)
    // The agent list puts the server's default primary agent first.
    let agent = info["agent"]?.stringValue ?? primaryAgents.first?["id"]?.stringValue
    let savedModel = info["model"]?.objectValue
    var model = savedModel ?? [:]
    if model.isEmpty, let agent,
      let preferred = agents.first(where: { $0["id"]?.stringValue == agent })?["model"]?.objectValue,
      models.contains(where: { $0["id"] == preferred["id"] && $0["providerID"] == preferred["providerID"] })
    {
      model = preferred
    }
    if model.isEmpty {
      let fallback = try await http.request(["api", "model", "default"], query: query)
      if let fields = fallback.objectValue?["data"]?.objectValue,
        let id = fields["id"], let provider = fields["providerID"]
      {
        model = ["id": id, "providerID": provider]
      }
    }
    let provider = model["providerID"]?.stringValue ?? ""
    let modelID = model["id"]?.stringValue ?? ""
    var providers = Set<String>()
    let providerChoices = models.compactMap { fields -> RemoteSessionOption.Choice? in
      let id = fields["providerID"]!.stringValue!
      return providers.insert(id).inserted ? .init(id, id) : nil
    }
    var options: [RemoteSessionOption] = [
      .init(
        id: "provider", name: "Provider", currentValue: .string(provider), choices: providerChoices),
      .init(
        id: "model", name: "Model", currentValue: .string(modelID),
        choices: models.filter {
          $0["providerID"]?.stringValue == provider
        }.map { .init($0["id"]!.stringValue!, $0["name"]?.stringValue ?? $0["id"]!.stringValue!) }),
    ]
    let activeModel = models.first {
      $0["id"]?.stringValue == modelID && $0["providerID"]?.stringValue == provider
    }
    let variants = (activeModel?["variants"]?.arrayValue ?? []).compactMap {
      $0.objectValue?["id"]?.stringValue
    }
    if !variants.isEmpty || model["variant"]?.stringValue != nil {
      options.append(
        .init(
          id: "variant", name: "Variant", currentValue: model["variant"] ?? .string(""),
          choices: [.init("", "Default")] + variants.filter { !$0.isEmpty }.map { .init($0, $0) }))
    }
    if let agent, !primaryAgents.isEmpty {
      options.append(
        .init(
          id: "agent", name: "Agent", currentValue: .string(agent),
          choices: primaryAgents.map {
            .init($0["id"]!.stringValue!, $0["name"]?.stringValue ?? $0["id"]!.stringValue!)
          }))
    }
    try checkOpen()
    return ConfigurationState(options: options, models: models, model: model, savedModel: savedModel)
  }

  public func prompt(
    _ text: String, emit: @escaping @Sendable (ProviderEvent) async -> Void
  ) async throws -> ProviderStopReason {
    try await prompt(RemotePromptRequest(text: text), emit: emit)
  }

  public func prompt(
    _ request: RemotePromptRequest, emit: @escaping @Sendable (ProviderEvent) async -> Void
  ) async throws -> ProviderStopReason {
    try checkOpen()
    guard isConnected, !prompting, !observing, !configuring, let id = sessionID else {
      throw JSONRPCError.invalidParams("Connect to an idle OpenCode session first.")
    }
    let text = try request.textIncludingAttachments()
    let precedingPromptID = latestPromptID(in: history[...])
    prompting = true
    defer { prompting = false }
    let completedHistory: [JSONValue]
    do {
      // Admission returns before execution finishes. Never resend this POST on a
      // network failure: the server may already have accepted and run the prompt.
      var body: [String: JSONValue] = ["text": .string(text)]
      if let command = request.command { body["name"] = .string(command) }
      if let skillID = request.skillID {
        body["skills"] = .array([.object(["id": .string(skillID)])])
      }
      _ = try await http.request(
        ["api", "session", id, request.command == nil ? "prompt" : "command"], method: "POST",
        body: .object(body))
      if let clientID = request.clientMessageID {
        await onUpdate?(.object([
          "sessionUpdate": .string("_pmai/prompt_admitted"), "clientPromptId": .string(clientID.uuidString),
          "precedingPromptId": precedingPromptID.map(JSONValue.string) ?? .null,
        ]))
      }
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { [http] in
          _ = try await http.request(
            ["api", "experimental", "session", id, "wait"], method: "POST", timeout: 600)
        }
        group.addTask { [self] in
          while true {
            try Task.checkCancellation()
            _ = try await refreshHistory(id)
            try await answerPermissions(id)
            try await Task.sleep(for: .seconds(1))
          }
        }
        defer { group.cancelAll() }
        try await group.next()
      }
      completedHistory = try await refreshHistory(id, full: true)
    } catch {
      isConnected = false
      if Task.isCancelled && !closed {
        // Cancellation must still reach the host after the caller's task is cancelled.
        let http = http
        _ = await Task {
          try? await http.request(["api", "session", id, "interrupt"], method: "POST")
        }.value
        throw CancellationError()
      }
      throw error
    }
    // A completed turn can fail at the model provider while host authentication
    // and the session remain usable. Keep settings and retries available.
    let completion = latestTurnCompletion(in: completedHistory)
    if let failure = sessionFailure(in: completion) { throw failure }
    return completion?["outcome"]?.stringValue == "interrupted" ? .cancelled : .stop
  }

  private func latestTurnCompletion(in history: [JSONValue]) -> [String: JSONValue]? {
    for record in history.reversed() {
      guard let fields = record.objectValue else { continue }
      switch fields["type"]?.stringValue {
      case "idle": return fields
      case "user": return nil
      default: continue
      }
    }
    return nil
  }

  private func latestPromptID(in history: ArraySlice<JSONValue>) -> String? {
    history.last(where: { $0.objectValue?["type"]?.stringValue == "user" })?.objectValue?["id"]?.stringValue
  }

  private func sessionFailure(in completion: [String: JSONValue]?) -> SessionFailure? {
    guard completion?["outcome"]?.stringValue == "failed" else { return nil }
    return SessionFailure(errorDescription: completion?["error"]?.objectValue?["message"]?.stringValue
      ?? "OpenCode session failed.")
  }

  /// The host completed the turn with an error, without losing the connection.
  public struct SessionFailure: LocalizedError {
    public let errorDescription: String?
  }

  public func cancel() async {
    guard prompting || observing, !closed, let sessionID else { return }
    _ = try? await http.request(["api", "session", sessionID, "interrupt"], method: "POST")
  }

  public func disconnect() async {
    closed = true
    isConnected = false
    let observation = observation
    observation?.cancel()
    self.observation = nil
    observing = false
    // A cancelled rewind may still need to clear a staged deletion. Keep its
    // transport alive until that cleanup finishes, then rewind's defer closes it.
    if !rewinding { http.close() }
    await observation?.value
  }

  private func checkOpen() throws {
    try Task.checkCancellation()
    if closed { throw CancellationError() }
  }

  private func invalidResponse() -> JSONRPCError {
    .invalidParams(
      "Unexpected OpenCode response. This connection requires the OpenCode v2 HTTP API.")
  }

  private func readHistory(_ id: String) async throws -> [JSONValue] {
    var messages: [JSONValue] = []
    var cursor: String?
    var seen = Set<String>()
    repeat {
      try Task.checkCancellation()
      var query = [URLQueryItem(name: "limit", value: "200")]
      if let cursor {
        query.append(.init(name: "cursor", value: cursor))
      } else {
        query.append(.init(name: "order", value: "asc"))
      }
      let response = try await http.request(["api", "session", id, "message"], query: query)
      guard let page = response.objectValue?["data"]?.arrayValue else { throw invalidResponse() }
      messages += page
      cursor = response.objectValue?["cursor"]?.objectValue?["next"]?.stringValue
      if let cursor, !seen.insert(cursor).inserted { throw invalidResponse() }
    } while cursor != nil
    return messages
  }

  private func refreshHistory(_ id: String, full: Bool = false) async throws -> [JSONValue] {
    if full {
      history = try await readHistory(id)
    } else {
      let response = try await http.request(["api", "session", id, "context"])
      guard let active = response.objectValue?["data"]?.arrayValue else { throw invalidResponse() }
      var indices = Dictionary(
        history.enumerated().compactMap { index, message in
          message.objectValue?["id"]?.stringValue.map { ($0, index) }
        }, uniquingKeysWith: { first, _ in first })
      for message in active {
        guard let messageID = message.objectValue?["id"]?.stringValue else {
          throw invalidResponse()
        }
        if let index = indices[messageID] {
          history[index] = message
        } else {
          indices[messageID] = history.count
          history.append(message)
        }
      }
    }
    try checkOpen()
    await onUpdate?(snapshot(from: history))
    return history
  }

  private func snapshot(from history: [JSONValue]) -> JSONValue {
    // Context is a snapshot, including partially generated text and tool state.
    // Stable message/part IDs let the app replace it without duplicating deltas.
    var messages: [JSONValue] = []
    for message in history {
      guard let fields = message.objectValue, let messageID = fields["id"]?.stringValue,
        let type = fields["type"]?.stringValue
      else { continue }
      let created = fields["time"]?.objectValue?["created"] ?? .null
      if type == "user" {
        messages.append(
          .object([
            "remoteID": .string(messageID), "role": .string("user"),
            "text": fields["text"] ?? .string(""), "created": created,
          ]))
      } else if type == "assistant" {
        for (index, part) in (fields["content"]?.arrayValue ?? []).enumerated() {
          guard let part = part.objectValue, let kind = part["type"]?.stringValue else { continue }
          var entry: [String: JSONValue] = [
            "remoteID": .string("\(messageID):\(index)"), "created": created,
            "role": .string(kind == "reasoning" ? "thought" : "assistant"),
            "text": part["text"] ?? .string(""),
          ]
          if kind == "tool" {
            let state = part["state"]?.objectValue ?? [:]
            let content = (state["content"]?.arrayValue ?? []).compactMap {
              $0.objectValue?["text"]?.stringValue
            }
            entry["role"] = .string("tool")
            entry["toolID"] = part["id"]
            entry["status"] = state["status"]
            entry["toolName"] = part["name"]
            entry["toolInput"] = state["input"]
            entry["text"] = .string(
              ([part["name"]?.stringValue ?? "Tool"] + content
                + [state["error"]?.objectValue?["message"]?.stringValue].compactMap { $0 })
                .joined(separator: "\n"))
          }
          messages.append(.object(entry))
        }
      }
    }
    return .object([
      "sessionUpdate": .string("_pmai/message_snapshot"), "messages": .array(messages),
      "preserveHistory": .bool(!rewinding),
    ])
  }

  private func answerPermissions(_ id: String) async throws {
    let response = try await http.request(["api", "session", id, "permission"])
    guard let requests = response.objectValue?["data"]?.arrayValue else { throw invalidResponse() }
    for request in requests {
      guard let fields = request.objectValue, let requestID = fields["id"]?.stringValue else {
        throw invalidResponse()
      }
      let choices = [
        ("once", "Allow once", "allow_once"), ("always", "Always allow", "allow_always"),
        ("reject", "Reject", "reject_once"),
      ]
      let reply = try await onPermission?(
        .object([
          "toolCall": .object([
            "title": fields["action"] ?? .string("Tool permission"),
            "resources": fields["resources"] ?? .array([]),
            "metadata": fields["metadata"] ?? .null,
          ]),
          "options": .array(
            choices.map {
              .object([
                "optionId": .string($0.0), "name": .string($0.1), "kind": .string($0.2),
              ])
            }),
        ]))
      try checkOpen()
      let decision = choices.contains { $0.0 == reply } ? reply! : "reject"
      _ = try await http.request(
        ["api", "session", id, "permission", requestID, "reply"],
        method: "POST", body: .object(["decision": .string(decision)]))
    }
  }
}
