import Foundation
import MaiCore
import MaiStandardTools

/// Drives one external ACP agent: starts it, negotiates a session, sends a
/// prompt, and forwards the streamed reply. It answers the agent's own
/// requests — permission and file reads — from a fixed policy, so a background
/// run never blocks on a question nobody is watching.
///
/// One client owns one child process and one ACP session, reused across
/// prompts so the agent keeps its context. `ACPProvider` pools them per
/// working directory.
public actor ACPClient {
  public struct Configuration: Sendable {
    public var command: String
    public var arguments: [String]
    public var environment: [String: String]?
    public var workingDirectory: URL?
    public var remoteWorkingDirectory: String?
    public var readClientFiles: Bool
    public var permission: ACPPermissionPolicy
    /// Optional limit for the whole agent turn, including its tool loop.
    public var promptTimeout: TimeInterval?
    public var webSocketURL: URL?
    public var bearerToken: String?
    public var resumeID: String?
    public var followsLocalREPL = false
    public var sessionID: String?
    public var forwirohInvitation: String?
    public var mcpServers: [JSONValue] = []
    public var forwardTools = true
    public var requiresIncognito = false
    /// Start each provider turn from the host's prepared conversation.
    public var replaceContext = false
    /// Install the host's instructions as the native base prompt.
    public var replacePrompt = false
    /// Native instructions supplied by ACPProvider before opening a session.
    public var systemPrompt: String?

    var usesCodexAdapter: Bool {
      ([command] + arguments).contains { URL(fileURLWithPath: $0).lastPathComponent == "codex-acp" }
    }

    public init(
      command: String,
      arguments: [String] = [],
      environment: [String: String]? = nil,
      workingDirectory: URL? = nil,
      permission: ACPPermissionPolicy = .auto,
      promptTimeout: TimeInterval? = nil,
      remoteWorkingDirectory: String? = nil,
      readClientFiles: Bool? = nil,
      webSocketURL: URL? = nil,
      bearerToken: String? = nil,
      sessionID: String? = nil,
      forwirohInvitation: String? = nil,
      resumeID: String? = nil
    ) {
      self.command = command
      self.arguments = arguments
      self.environment = environment
      self.workingDirectory = workingDirectory
      self.permission = permission
      self.promptTimeout = promptTimeout
      self.remoteWorkingDirectory = remoteWorkingDirectory
      let remoteExecution = webSocketURL != nil || remoteWorkingDirectory != nil
        || ["ssh", "docker", "podman", "vagrant", "chroot"].contains(URL(fileURLWithPath: command).lastPathComponent)
      self.readClientFiles = readClientFiles ?? !remoteExecution
      self.forwardTools = !remoteExecution
      self.webSocketURL = webSocketURL
      self.bearerToken = bearerToken
      self.sessionID = sessionID
      self.resumeID = resumeID
      self.forwirohInvitation = forwirohInvitation
    }
  }

  private var configuration: Configuration
  private var transport: (any JSONRPCTransport)?
  private var forwirohTunnel: ForwirohRemote.Tunnel?
  private let onUpdate: (@Sendable (JSONValue) async -> Void)?
  private let onQuestion: (@Sendable (UserQuestion) async throws -> UserQuestion.Answer)?
  private let onPermission: (@Sendable (JSONValue) async throws -> String?)?
  private let onPermissionResponse: (@Sendable (JSONValue) async throws -> ACPPermissionResponse?)?
  private let onDisconnect: (@Sendable () async -> Void)?
  private let onConnectionFailure: (@Sendable (any Error) async -> Void)?
  private var reader: Task<Void, Never>?
  private var peer: JSONRPCPeer?
  private var sessionID: String?
  private var sessionLoaded = false
  private var sessionOptions: [RemoteSessionOption] = []
  private var legacyModes = false
  private var legacyModels: [ModelDescriptor] = []
  public private(set) var contextUsage: ContextUsage?
  private var currentModel: String?
  private var toolCalls: [String: ToolCall] = [:]
  private var toolNames: [String: String] = [:]
  private var originalBudget: JSONValue?
  private var effortDefaults: [String: JSONValue] = [:]
  private var supportsLoad = false
  private var supportsList = false
  private var supportsFiles = false
  private var supportsTodos = false
  private var supportsGlobalTodos = false
  private var supportsTerminal = false
  private var supportsPrompts = false
  private var commandCatalog = PromptCatalog(builtins: [])
  private var supportsPermissionEditing = false
  private var supportsYolo = false
  private var supportsInjection = false
  private var supportsConversationFeed = false
  private var supportsAgentProfiles = false
  private var supportsAgentCatalog = false
  private var supportsAgents = false
  private var supportsVoice = false
  private var supportsPromptImages = false
  private var supportsHistoryRewind = false
  private var supportsPromptReplay = false
  public private(set) var supportsClientMessageID = false
  private var supportsMessageEditing = false
  private var supportsMessageRating = false
  private var supportsMessagePinning = false
  // A resumable client can reattach after a transport loss. The provider
  // still receives a policy error so the runtime never retries the prompt.
  package private(set) var promptConnectionLost = false
  private var busy = false
  private var internetAccess = InternetAccessPolicy()
  /// The delta sink for the prompt in flight; only one prompt runs at a time.
  private var activeSink: (@Sendable (ProviderEvent) async -> Void)?
  private var promptDirectory: URL?
  private var subagentJobs: ACPSubagentJobs?

  public func configureProcessScope(_ scope: ProviderProcessScope?) async {
    guard let scope, scope.context.pid != nil else { return }
    if let subagentJobs { await subagentJobs.configure(scope) }
    else { subagentJobs = ACPSubagentJobs(scope: scope) }
  }

  private func cancelSubagent(_ id: String) throws {
    guard let peer else { throw JSONRPCError.internalError("ACP disconnected") }
    try peer.notify(ACP.Method.sessionCancel, params: .object(["sessionId": .string(id)]))
  }

  public init(
    configuration: Configuration,
    onUpdate: (@Sendable (JSONValue) async -> Void)? = nil,
    onQuestion: (@Sendable (UserQuestion) async throws -> UserQuestion.Answer)? = nil,
    onPermission: (@Sendable (JSONValue) async throws -> String?)? = nil,
    onPermissionResponse: (@Sendable (JSONValue) async throws -> ACPPermissionResponse?)? = nil,
    onDisconnect: (@Sendable () async -> Void)? = nil,
    onConnectionFailure: (@Sendable (any Error) async -> Void)? = nil
  ) {
    self.configuration = configuration
    self.sessionID = configuration.sessionID
    self.onUpdate = onUpdate
    self.onQuestion = onQuestion
    self.onPermission = onPermission
    self.onPermissionResponse = onPermissionResponse
    self.onDisconnect = onDisconnect
    self.onConnectionFailure = onConnectionFailure
  }

  deinit {
    if let promptDirectory { try? FileManager.default.removeItem(at: promptDirectory) }
  }

  /// Connects and creates or restores a session; history arrives through onUpdate.
  public func connect() async throws -> String {
    guard !busy else { throw JSONRPCError.invalidParams("An ACP operation is already running") }
    busy = true
    defer { busy = false }
    return try await ensureSession(peer: connectedPeer())
  }

  /// Use a separate connection for reads so observing never displaces a writer.
  public func readConversation(id: String, cwd: String, checkpoint: String?, cursor: String?) async throws -> JSONValue? {
    let peer = try await connectedPeer()
    guard supportsConversationFeed else { return nil }
    let value = try await peer.request("_pmai/session/read", params: .object([
      "sessionId": .string(id), "cwd": .string(cwd),
      "checkpoint": checkpoint.map(JSONValue.string) ?? .null, "cursor": cursor.map(JSONValue.string) ?? .null,
    ]), timeout: 30)
    return value == .null ? nil : value
  }

  public var currentSessionID: String? { sessionID }

  public func historyRewindSupported() async -> Bool { supportsHistoryRewind }
  public func promptImagesSupported() async -> Bool { supportsPromptImages }
  public func promptReplaySupported() async -> Bool { supportsPromptReplay }
  public func messageEditingSupported() async -> Bool { supportsMessageEditing }
  public func messageRatingSupported() async -> Bool { supportsMessageRating }
  public func messagePinningSupported() async -> Bool { supportsMessagePinning }

  public func configurationOptions() async throws -> [RemoteSessionOption] {
    if !sessionLoaded { _ = try await connect() }
    return sessionOptions
  }

  public func promptCatalog() async throws -> PromptCatalog {
    let peer = try await connectedPeer()
    guard supportsPrompts else { return commandCatalog }
    let cwd = configuration.remoteWorkingDirectory
      ?? configuration.workingDirectory?.path ?? AgentExecutionScope.directory.path
    let result = try await peer.request(ACP.Method.workspacePrompts,
      params: .object(["cwd": .string(cwd)]), timeout: 30)
    return try JSONDecoder().decode(PromptCatalog.self, from: JSONEncoder().encode(result))
  }

  public func setConfigurationOption(id: String, value: JSONValue) async throws
    -> [RemoteSessionOption]
  {
    guard !busy, sessionLoaded, let sessionID, let peer,
      let option = sessionOptions.first(where: { $0.id == id }), option.accepts(value)
    else {
      throw JSONRPCError.invalidParams(
        "Connect to an idle session and choose an available setting.")
    }
    busy = true
    defer { busy = false }
    if legacyModes {
      _ = try await peer.request(
        "session/set_mode",
        params: .object([
          "sessionId": .string(sessionID), "modeId": value,
        ]), timeout: 30)
      if let index = sessionOptions.firstIndex(where: { $0.id == id }) {
        sessionOptions[index].currentValue = value
      }
    } else {
      var params: [String: JSONValue] = [
        "sessionId": .string(sessionID), "configId": .string(id), "value": value,
      ]
      if option.isBoolean { params["type"] = .string("boolean") }
      let result = try await peer.request(
        ACP.Method.sessionSetConfigOption, params: .object(params), timeout: 30)
      guard let options = result.objectValue?["configOptions"], options.arrayValue != nil else {
        throw JSONRPCError.invalidParams("The agent returned no session settings.")
      }
      sessionOptions = RemoteSessionOption.parse(options)
    }
    return sessionOptions
  }

  public func rewind(to messageID: String?) async throws {
    guard !busy, sessionLoaded, supportsHistoryRewind, let sessionID, let peer else {
      throw JSONRPCError.invalidParams(
        "Connect to an idle pmai session before changing its conversation history.")
    }
    busy = true
    defer { busy = false }
    var params: [String: JSONValue] = ["sessionId": .string(sessionID)]
    params["messageId"] = messageID.map(JSONValue.string) ?? .null
    _ = try await peer.request(ACP.Method.sessionRewind, params: .object(params), timeout: 60)
  }

  public func rateMessage(_ messageID: String, rating: MessageRating?) async throws {
    guard !busy, sessionLoaded, supportsMessageRating, let sessionID, let peer else {
      throw JSONRPCError.invalidParams("Connect to an idle host that supports message ratings.")
    }
    busy = true
    defer { busy = false }
    _ = try await peer.request(ACP.Method.sessionRateMessage, params: .object([
      "sessionId": .string(sessionID), "messageId": .string(messageID),
      "rating": rating.map { .string($0.rawValue) } ?? .null,
    ]), timeout: 60)
  }

  public func setMessagePinned(_ messageID: String, pinned: Bool) async throws {
    guard !busy, sessionLoaded, supportsMessagePinning, let sessionID, let peer else {
      throw JSONRPCError.invalidParams("Connect to an idle host that supports message pins.")
    }
    busy = true
    defer { busy = false }
    _ = try await peer.request(ACP.Method.sessionPinMessage, params: .object([
      "sessionId": .string(sessionID), "messageId": .string(messageID), "pinned": .bool(pinned),
    ]), timeout: 60)
  }

  public func editMessage(_ messageID: String, text: String?) async throws {
    guard !busy, sessionLoaded, supportsMessageEditing, let sessionID, let peer else {
      throw JSONRPCError.invalidParams("Connect to an idle pmai session before editing messages.")
    }
    busy = true
    defer { busy = false }
    _ = try await peer.request(ACP.Method.sessionEditMessage, params: .object([
      "sessionId": .string(sessionID), "messageId": .string(messageID),
      "text": text.map(JSONValue.string) ?? .null,
    ]), timeout: 60)
  }

  public func availableModels() async throws -> [ModelDescriptor] {
    let options = try await configurationOptions()
    if let model = options.first(where: { $0.category == "model" || $0.id == "model" }) {
      return model.choices.map { ModelDescriptor(id: $0.id, displayName: $0.name) }
    }
    return legacyModels
  }

  public func selectModel(_ id: String) async throws {
    let options = try await configurationOptions()
    if let option = options.first(where: { $0.category == "model" || $0.id == "model" }) {
      if option.currentValue != .string(id) {
        guard option.accepts(.string(id)) else {
          throw JSONRPCError.invalidParams("Unknown ACP model '\(id)'")
        }
        // Codex carries the current effort into the new model. Clear our
        // override first so it cannot become that model's saved auto value.
        try await selectReasoningEffort(nil)
        _ = try await setConfigurationOption(id: option.id, value: .string(id))
      }
    } else if !legacyModels.isEmpty {
      guard legacyModels.contains(where: { $0.id == id }), !busy, let peer, let sessionID else {
        throw JSONRPCError.invalidParams("Unknown ACP model '\(id)'")
      }
      if currentModel == id { return }
      try await selectReasoningEffort(nil)
      busy = true
      defer { busy = false }
      _ = try await peer.request(
        "session/set_model",
        params: .object([
          "sessionId": .string(sessionID), "modelId": .string(id),
        ]), timeout: 30)
      currentModel = id
    } else {
      throw JSONRPCError.invalidParams("This ACP agent does not expose model selection")
    }
  }

  /// Restore the original limit when the caller clears its override.
  public func selectThinkingBudget(_ tokens: Int?) async throws {
    guard tokens != nil || originalBudget != nil,
      let option = try await configurationOptions().first(where: { $0.isThinkingBudget }) else { return }
    if originalBudget == nil { originalBudget = option.currentValue }
    let value = tokens.map { JSONValue.string(String($0)) } ?? originalBudget ?? .string("default")
    if option.currentValue != value {
      _ = try await setConfigurationOption(id: option.id, value: value)
    }
    if tokens == nil { originalBudget = nil }
  }

  /// Select a supported effort and remember the initial value for reused sessions.
  public func selectReasoningEffort(_ value: String?) async throws {
    let options = try await configurationOptions()
    guard let option = options.first(where: {
      $0.category == "thought_level" || ["reasoning_effort", "effort"].contains($0.id)
    }), !option.isBoolean else { return }
    let model = options.first(where: { $0.category == "model" || $0.id == "model" })?
      .currentValue.stringValue ?? currentModel ?? "default"
    let key = model + "\u{0}" + option.id
    if effortDefaults[key] == nil { effortDefaults[key] = option.currentValue }
    let choices = option.choices.map(\.id)
    let effort = value.flatMap(ReasoningEffort.init(name:))
    let selected: String?
    if value == nil || effort == .automatic {
      selected = (value == nil && choices.contains("default") ? "default" : nil)
        ?? choices.first { ["auto", "automatic", "default"].contains($0) }
        ?? effortDefaults[key]?.stringValue.flatMap { choices.contains($0) ? $0 : nil }
    } else if let value, choices.contains(value) {
      selected = value
    } else if let effort {
      let supported = option.choices.compactMap { choice -> (String, Int)? in
        guard let level = ReasoningEffort(name: choice.id), level != .automatic,
          let rank = ReasoningEffort.allCases.firstIndex(of: level)
        else { return nil }
        return (choice.id, rank)
      }.sorted { $0.1 < $1.1 }
      let enabled = supported.filter { ReasoningEffort(name: $0.0) != .disabled }
      let levels = effort != .disabled && !enabled.isEmpty ? enabled : supported
      if effort == .max { selected = levels.last?.0 }
      else if let rank = ReasoningEffort.allCases.firstIndex(of: effort) {
        selected = levels.last(where: { $0.1 <= rank })?.0 ?? levels.first?.0
      } else { selected = nil }
    } else { selected = nil }
    if let selected, option.currentValue != .string(selected) {
      _ = try await setConfigurationOption(id: option.id, value: .string(selected))
    }
  }

  private func readSessionOptions(_ result: JSONValue) {
    if let models = result.objectValue?["models"]?.objectValue {
      currentModel = models["currentModelId"]?.stringValue
      legacyModels = (models["availableModels"]?.arrayValue ?? []).compactMap {
        guard let id = $0.objectValue?["modelId"]?.stringValue else { return nil }
        return ModelDescriptor(id: id, displayName: $0.objectValue?["name"]?.stringValue)
      }
    }
    legacyModes = result.objectValue?["configOptions"] == nil
    sessionOptions = RemoteSessionOption.parse(result.objectValue?["configOptions"])
    if legacyModes, let modes = result.objectValue?["modes"]?.objectValue,
      let current = modes["currentModeId"]?.stringValue
    {
      sessionOptions = [
        .init(
          id: "mode", name: "Mode", category: "mode", currentValue: .string(current),
          choices: (modes["availableModes"]?.arrayValue ?? []).compactMap {
            guard let id = $0.objectValue?["id"]?.stringValue else { return nil }
            return .init(id, $0.objectValue?["name"]?.stringValue ?? id)
          })
      ]
    }
  }
  public var isConnected: Bool { peer != nil && transport?.isRunning == true }

  public func configureInternetAccess(_ policy: InternetAccessPolicy) async {
    internetAccess = policy
    if policy.isOffline, configuration.webSocketURL != nil { await disconnect() }
  }

  /// Accesses host files without creating a chat or running an agent prompt.
  public func files(cwd: String, request: WorkspaceFileRequest) async throws
    -> WorkspaceFileResponse
  {
    let peer = try await connectedPeer()
    guard supportsFiles else {
      throw JSONRPCError.invalidParams("Update the remote pmai host to browse and transfer files.")
    }
    let body = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(request))
    let result = try await peer.request(
      ACP.Method.workspaceFiles,
      params: .object(["cwd": .string(cwd), "request": body]), timeout: 120)
    return try JSONDecoder().decode(WorkspaceFileResponse.self, from: JSONEncoder().encode(result))
  }

  public func workspaceTodos(
    cwd: String, request: ACPWorkspaceTodoRequest, inChat: Bool = false
  ) async throws -> ACPWorkspaceTodos {
    let peer = try await connectedPeer()
    guard supportsTodos, request.scope != .global || supportsGlobalTodos else {
      throw JSONRPCError.invalidParams("Update the remote pmai host to manage its todos")
    }
    let body = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(request))
    var fields: [String: JSONValue] = ["cwd": .string(cwd), "request": body]
    if inChat, sessionLoaded, let sessionID { fields["sessionId"] = .string(sessionID) }
    let result = try await peer.request(ACP.Method.workspaceTodos, params: .object(fields), timeout: 30)
    return try JSONDecoder().decode(ACPWorkspaceTodos.self, from: JSONEncoder().encode(result))
  }

  /// Newer pmai workers expose Git metadata and checkout actions by workspace.
  public func workspaceGit(cwd: String, action: WorkspaceGitAction = .inspect,
    name: String = "", base: String = "HEAD", path: String? = nil, includeConversations: Bool = false,
    includeWorktreeSizes: Bool = false)
    async throws -> WorkspaceGitContext?
  {
    let peer = try await connectedPeer()
    do {
      var fields: [String: JSONValue] = [
        "cwd": .string(cwd), "action": .string(action.rawValue),
        "name": .string(name), "base": .string(base), "includeConversations": .bool(includeConversations),
      ]
      if let path { fields["path"] = .string(path) }
      if includeWorktreeSizes { fields["includeWorktreeSizes"] = .bool(true) }
      let result = try await peer.request(ACP.Method.workspaceGit, params: .object(fields),
        timeout: MaiRunConfiguration.maximumTimeout + 10)
      return try JSONDecoder().decode(WorkspaceGitContext.self, from: JSONEncoder().encode(result))
    } catch let error as JSONRPCError where error.code == JSONRPCError.methodNotFound {
      return nil
    }
  }

  /// Runs one enabled host tool without opening an ACP chat session. The
  /// caller chooses `cwd`; the server validates it against its served roots.
  public func runTool(cwd: String, call: ToolCall) async throws -> ToolResult {
    let peer = try await connectedPeer()
    let result = try await peer.request(
      ACP.Method.sessionRunTool,
      params: .object([
        "cwd": .string(cwd),
        "tool": .object(["name": .string(call.name), "arguments": call.arguments]),
      ]), timeout: MaiRunConfiguration.maximumTimeout + 10)
    return try JSONDecoder().decode(ToolResult.self, from: JSONEncoder().encode(result))
  }

  /// No chat is created. Older servers and hosts without a battery return nil.
  public func batteryStatus() async throws -> BatteryStatus? {
    try await readBattery(connectedPeer())
  }

  /// Observe an existing transport without opening or reconnecting a session.
  public func monitorBattery(_ update: @MainActor @Sendable (BatteryStatus?) -> Void) async {
    while !Task.isCancelled {
      // The transport can be running while the initialize handshake is pending.
      guard !initializing, isConnected, let peer else {
        await update(nil)
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
        continue
      }
      do {
        let reading = try await readBattery(peer)
        guard !Task.isCancelled, self.peer === peer else { return }
        await update(reading)
        // Avoid polling unsupported hosts for the lifetime of the chat.
        if reading == nil { return }
      } catch {
        guard !Task.isCancelled else { return }
        await update(nil)
      }
      do { try await Task.sleep(for: .seconds(60)) } catch { return }
    }
  }

  private func readBattery(_ peer: JSONRPCPeer) async throws -> BatteryStatus? {
    do {
      let result = try await peer.request(ACP.Method.battery, params: .object([:]), timeout: 10)
      guard let data = result.objectValue, let level = data["percent"]?.intValue,
        let plugged = data["pluggedIn"]?.boolValue else { return nil }
      return BatteryStatus(percent: level, pluggedIn: plugged)
    } catch let error as JSONRPCError where error.code == JSONRPCError.methodNotFound {
      return nil
    }
  }

  /// The host's provider limits. The host owns the API key, so an agent that
  /// runs as an ACP provider reports its numbers this way. A host that
  /// publishes none, or is older than this call, reports nil.
  public func providerStatus(
    cwd: String, provider: String? = nil, model: String? = nil, refresh: Bool = false
  ) async throws -> MaiProviderStatus? {
    let peer = try await connectedPeer()
    var params: [String: JSONValue] = ["cwd": .string(cwd), "refresh": .bool(refresh)]
    if let provider, !provider.isEmpty { params["provider"] = .string(provider) }
    if let model, !model.isEmpty { params["model"] = .string(model) }
    let result: JSONValue
    do {
      result = try await peer.request(
        ACP.Method.providerStatus, params: .object(params), timeout: 30)
    } catch let error as JSONRPCError where error.code == JSONRPCError.methodNotFound {
      return nil
    }
    return MaiProviderStatus(payload: result)
  }

  /// Terminal traffic is independent of chat turns and reads may overlap input.
  public func terminalSupported() async throws -> Bool {
    _ = try await connectedPeer()
    return supportsTerminal
  }

  public func terminal(_ fields: [String: JSONValue]) async throws -> JSONValue {
    let peer = try await connectedPeer()
    guard supportsTerminal else {
      throw JSONRPCError.invalidParams("Update the remote pmai host to use interactive terminals")
    }
    return try await peer.request(ACP.Method.workspaceTerminal, params: .object(fields), timeout: 30)
  }

  /// A title renames a durable session; nil deletes it without creating a new session.
  public func manageSession(_ id: String, cwd: String, title: String?) async throws {
    _ = try await manageSession(id, cwd: cwd, action: title == nil ? .delete : .rename, title: title)
  }

  public func manageSession(_ id: String, cwd: String, action: ACPSessionAction,
    title: String? = nil) async throws -> ACPSessionInfo? {
    var fields: [String: JSONValue] = [
      "sessionId": .string(id), "cwd": .string(cwd), "action": .string(action.rawValue),
    ]
    // Older hosts interpret a null title as deletion. Omit it for new actions
    // so an unsupported operation fails without modifying the conversation.
    if action == .rename || action == .delete {
      if action == .rename, title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
        throw JSONRPCError.invalidParams("Provide a nonempty title")
      }
      fields["title"] = action == .delete ? .null : title.map(JSONValue.string)
    }
    return try await manageSession(fields: fields)
  }

  public func moveSession(_ id: String, cwd: String, destinationCwd: String) async throws -> ACPSessionInfo? {
    try await manageSession(fields: [
      "sessionId": .string(id), "cwd": .string(cwd), "action": .string("move"),
      "destinationCwd": .string(destinationCwd),
    ])
  }

  public func forkSession(_ id: String, cwd: String, destinationCwd: String) async throws -> ACPSessionInfo? {
    if cwd == destinationCwd { return try await manageSession(id, cwd: cwd, action: .fork, title: nil) }
    do {
      return try await manageSession(fields: [
        "sessionId": .string(id), "cwd": .string(cwd), "destinationCwd": .string(destinationCwd),
      ], method: ACP.Method.sessionForkWorkspace)
    } catch let error as JSONRPCError where error.code == JSONRPCError.methodNotFound {
      throw JSONRPCError.invalidParams("Update the remote pmai host to fork into another worktree.")
    }
  }

  private func manageSession(fields: [String: JSONValue], method: String = ACP.Method.sessionManage) async throws -> ACPSessionInfo? {
    guard !busy else { throw JSONRPCError.invalidParams("Session is busy") }
    busy = true
    defer { busy = false }
    let result = try await connectedPeer().request(
      method,
      params: .object(fields), timeout: 60)
    guard let info = result.objectValue, let sessionID = info["sessionId"]?.stringValue,
      let cwd = info["cwd"]?.stringValue, let title = info["title"]?.stringValue else { return nil }
    return .init(sessionID: sessionID, cwd: cwd, title: title, updatedAt: Self.parseDate(info["updatedAt"]),
      isPinned: info["isPinned"]?.boolValue, isArchived: info["isArchived"]?.boolValue,
      fork: Self.parseFork(info["fork"]))
  }

  private static func parseFork(_ value: JSONValue?) -> AgentChatFork? {
    guard let parent = value?.objectValue?["parentID"]?.stringValue.flatMap(UUID.init(uuidString:)),
      let root = value?.objectValue?["rootID"]?.stringValue.flatMap(UUID.init(uuidString:))
    else { return nil }
    return .init(parentID: parent, rootID: root)
  }

  /// Redeems a server's pairing invitation. Invitations cannot initialize ACP
  /// or access files/chats; the server operator must approve this request.
  public func requestPairing(clientID: String, name: String,
    onVerification: (@Sendable (String) async -> Void)? = nil
  ) async throws -> String {
    guard !busy, let url = configuration.webSocketURL else {
      throw JSONRPCError.invalidParams("Pairing requires an idle WebSocket client")
    }
    busy = true
    defer { busy = false }
    await disconnect()
    try Task.checkCancellation()
    guard !internetAccess.isOffline else { throw InternetAccessError.offline }
    if url.scheme == "forwiroh" {
      try await ForwirohRemote.shared.pair(
        url: url, invitation: configuration.forwirohInvitation, onVerification: onVerification)
    }
    let transport = try await remoteTransport(url: url)
    let peer = JSONRPCPeer(transport: transport)
    self.transport = transport
    self.peer = peer
    await peer.start()
    do {
      let result = try await peer.request(
        "_pmai/pair",
        params: .object([
          "clientID": .string(clientID), "name": .string(name),
        ]), timeout: 0)
      guard let token = result.objectValue?["token"]?.stringValue, !token.isEmpty else {
        throw JSONRPCError.invalidParams("The server did not approve pairing")
      }
      await disconnect()
      return token
    } catch {
      await disconnect()
      try Task.checkCancellation()
      if transport is NIOWebSocketTransport { throw error }
      if !(error is CancellationError), !transport.recentErrorOutput.isEmpty {
        throw ACPClientError.launchFailed(
          command: configuration.command, detail: transport.recentErrorOutput)
      }
      throw error
    }
  }

  /// Discovers host work without creating a conversation. Nil means the agent
  /// predates session discovery; callers can still use its configured workspace.
  public func workspace() async throws -> ACPWorkspaceSnapshot? {
    let peer = try await connectedPeer()
    guard supportsList else { return nil }
    var snapshot = ACPWorkspaceSnapshot()
    var cursor: String?
    var seenCursors = Set<String>()
    repeat {
      var params: [String: JSONValue] = [:]
      if let cursor { params["cursor"] = .string(cursor) }
      let result = try await peer.request(
        ACP.Method.sessionList, params: .object(params), timeout: 60)
      guard let fields = result.objectValue, let sessions = fields["sessions"]?.arrayValue else {
        throw JSONRPCError.invalidParams("Invalid session/list response")
      }
      snapshot.canManageSessions =
        fields["_meta"]?.objectValue?["pmai"]?
        .objectValue?["canManageSessions"]?.boolValue
      snapshot.canOrganizeSessions = fields["_meta"]?.objectValue?["pmai"]?
        .objectValue?["canOrganizeSessions"]?.boolValue
      snapshot.canMoveSessions = fields["_meta"]?.objectValue?["pmai"]?
        .objectValue?["canMoveSessions"]?.boolValue
      for value in sessions {
        guard let entry = value.objectValue,
          let id = entry["sessionId"]?.stringValue, !id.isEmpty,
          let cwd = entry["cwd"]?.stringValue, RemoteWorkspacePath.isAbsolute(cwd)
        else { continue }
        let date = Self.parseDate(entry["updatedAt"])
        if !snapshot.sessions.contains(where: { $0.sessionID == id }) {
          snapshot.sessions.append(
            .init(
              sessionID: id, cwd: cwd,
              title: entry["title"]?.stringValue ?? AgentChat.placeholderTitle, updatedAt: date,
              isPinned: entry["isPinned"]?.boolValue, isArchived: entry["isArchived"]?.boolValue,
              fork: Self.parseFork(entry["fork"])))
        }
      }
      let folders = fields["_meta"]?.objectValue?["pmai"]?.objectValue?["folders"]?.arrayValue ?? []
      for value in folders {
        guard let entry = value.objectValue, let cwd = entry["cwd"]?.stringValue,
          RemoteWorkspacePath.isAbsolute(cwd), !snapshot.folders.contains(where: { $0.cwd == cwd })
        else { continue }
        snapshot.folders.append(
          .init(
            cwd: cwd,
            name: entry["name"]?.stringValue ?? cwd, icon: entry["icon"]?.stringValue,
            tint: entry["tint"]?.stringValue, updatedAt: Self.parseDate(entry["updatedAt"])))
      }
      cursor = fields["nextCursor"]?.stringValue
      if let cursor, !seenCursors.insert(cursor).inserted {
        throw JSONRPCError.invalidParams("The agent repeated a session list cursor")
      }
    } while cursor != nil
    for session in snapshot.sessions
    where !snapshot.folders.contains(where: { $0.cwd == session.cwd }) {
      snapshot.folders.append(
        .init(
          cwd: session.cwd,
          name: AgentProject.defaultName(forWorkingDirectory: session.cwd) ?? session.cwd))
    }
    return snapshot
  }

  private static func parseDate(_ value: JSONValue?) -> Date? {
    value?.stringValue.flatMap {
      (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
        ?? (try? Date.ISO8601FormatStyle().parse($0))
    }
  }

  /// Runs one prompt to completion, streaming assistant and reasoning deltas
  /// through `emit`, and returns the agent's stop reason.
  public func prompt(
    _ text: String,
    emit: @escaping @Sendable (ProviderEvent) async -> Void
  ) async throws -> ProviderStopReason {
    try await prompt(RemotePromptRequest(text: text), emit: emit)
  }

  public func prompt(
    _ request: RemotePromptRequest,
    emit: @escaping @Sendable (ProviderEvent) async -> Void
  ) async throws -> ProviderStopReason {
    let blocks = try ACP.promptBlocks(text: request.draft, attachments: request.attachments)
    var fields: [String: JSONValue] = ["prompt": .array(blocks)]
    if supportsClientMessageID, let id = request.clientMessageID {
      fields["_meta"] = .object(["pmai": .object(["clientMessageId": .string(id.uuidString)])])
    }
    return try await sendPrompt(ACP.Method.sessionPrompt, fields: fields,
      requiresImages: request.attachments.contains { if case .image = $0 { true } else { false } }, emit: emit)
  }

  public func replayPrompt(_ messageID: String, restarting: Bool,
    emit: @escaping @Sendable (ProviderEvent) async -> Void) async throws -> ProviderStopReason {
    guard sessionLoaded, supportsPromptReplay else {
      throw JSONRPCError.invalidParams("Connect to a host that supports replaying saved prompts.")
    }
    return try await sendPrompt(ACP.Method.sessionReplayPrompt,
      fields: ["messageId": .string(messageID), "restart": .bool(restarting)], emit: emit)
  }

  private func sendPrompt(_ method: String, fields: [String: JSONValue], requiresImages: Bool = false,
    emit: @escaping @Sendable (ProviderEvent) async -> Void) async throws -> ProviderStopReason {
    guard !busy else { throw JSONRPCError.invalidParams("An ACP prompt is already running") }
    promptConnectionLost = false
    busy = true
    defer { busy = false }
    let peer = try await connectedPeer()
    let sessionID = try await ensureSession(peer: peer)
    if requiresImages, !supportsPromptImages {
      throw JSONRPCError.invalidParams("This host does not accept images. Update the pmai host to attach images.")
    }
    contextUsage = nil
    toolCalls.removeAll()
    toolNames.removeAll()
    activeSink = emit
    defer { activeSink = nil }
    var params = fields
    params["sessionId"] = .string(sessionID)
    do {
      let result = try await peer.request(
        method, params: .object(params), timeout: configuration.promptTimeout)
      let raw = result.objectValue?["stopReason"]?.stringValue ?? ACP.StopReason.endTurn.rawValue
      return (ACP.StopReason(rawValue: raw) ?? .endTurn).providerStopReason
    } catch is CancellationError {
      if configuration.resumeID == nil {
        try? peer.notify(
          ACP.Method.sessionCancel, params: .object(["sessionId": .string(sessionID)]))
      }
      await disconnect()
      throw CancellationError()
    } catch let error as JSONRPCError where method == ACP.Method.sessionReplayPrompt && error.code == JSONRPCError.invalidParams {
      throw error
    } catch {
      promptConnectionLost = !(error is JSONRPCError) && (error as? JSONRPCTransportError) != .timedOut(method)
        && RemoteConnectionRecovery.shouldRetry(error)
      await disconnect()
      let message: String
      if case JSONRPCTransportError.timedOut(let timedOutMethod) = error,
        timedOutMethod == method, let timeout = configuration.promptTimeout
      {
        message = "ACP turn exceeded the configured provider timeout (\(timeout.formatted()) seconds). "
          + "Increase the provider's timeout or set it to null for no turn limit. "
          + "The agent may already have executed tools."
      } else {
        message = error.localizedDescription
      }
      throw ProviderPolicyError(code: "acp_prompt_failed", message: message)
    }
  }

  public func injectionSupported() async -> Bool { supportsInjection }

  public func sendLocalREPLInput(_ text: String, promptID: String? = nil) async throws {
    guard let peer, let sessionID, sessionLoaded else { throw JSONRPCTransportError.closed }
    _ = try await peer.request(ACP.Method.localREPLInput, params: .object([
      "sessionId": .string(sessionID), "text": .string(text),
      "promptId": promptID.map(JSONValue.string) ?? .null,
    ]), timeout: 30)
  }

  public func inject(_ text: String) async throws {
    try await inject(text, messageID: UUID())
  }

  public func inject(_ text: String, messageID: UUID) async throws {
    guard supportsInjection, let peer, let sessionID, sessionLoaded else {
      throw JSONRPCError.invalidParams("This host does not support message injection")
    }
    _ = try await peer.request("_pmai/session/inject", params: .object([
      "sessionId": .string(sessionID), "text": .string(text), "clientMessageId": .string(messageID.uuidString),
    ]), timeout: 30)
  }

  public func agentProfilesSupported() -> Bool { supportsAgentProfiles }

  public func newChatOptions() async throws -> [RemoteSessionOption] {
    let peer = try await connectedPeer()
    let cwd = configuration.remoteWorkingDirectory ?? configuration.workingDirectory?.path ?? AgentExecutionScope.directory.path
    do {
      let result = try await peer.request(ACP.Method.newChatOptions, params: .object(["cwd": .string(cwd)]), timeout: 30)
      return RemoteSessionOption.parse(result.objectValue?["configOptions"])
    } catch let error as JSONRPCError where error.code == JSONRPCError.methodNotFound {
      return []
    }
  }

  public func newChatAgents() async throws -> [RemoteChatAgent] {
    let peer = try await connectedPeer()
    guard supportsAgentCatalog else { return [] }
    let cwd = configuration.remoteWorkingDirectory ?? configuration.workingDirectory?.path ?? AgentExecutionScope.directory.path
    let response = try await peer.request(ACP.Method.agentCatalog, params: .object(["cwd": .string(cwd)]), timeout: 30)
    return try JSONDecoder().decode([RemoteChatAgent].self, from: JSONEncoder().encode(response))
  }

  public func agentProfiles(saving agent: AgentDefinition? = nil, creating: Bool = false,
    deleting id: String? = nil) async throws -> ACPAgentProfiles {
    guard supportsAgentProfiles, sessionLoaded, let sessionID, let peer else {
      throw JSONRPCError.invalidParams("This host does not support editing agent profiles")
    }
    var fields: [String: JSONValue] = ["sessionId": .string(sessionID)]
    if let agent {
      fields["action"] = .string("save")
      fields["agent"] = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(agent))
      fields["creating"] = .bool(creating)
    } else if let id {
      fields["action"] = .string("delete")
      fields["agentId"] = .string(id)
    }
    return try await requestProfiles(peer, fields: fields)
  }

  public func setSessionInstructions(_ instructions: String, replacing agent: AgentDefinition) async throws -> ACPAgentProfiles {
    guard supportsAgentProfiles, sessionLoaded, let sessionID, let peer else {
      throw JSONRPCError.invalidParams("This host does not support editing agent profiles")
    }
    return try await requestProfiles(peer, fields: [
      "sessionId": .string(sessionID), "action": .string("instructions"), "agentId": .string(agent.id),
      "previous": .string(agent.instructions), "instructions": .string(instructions),
    ])
  }

  private func requestProfiles(_ peer: JSONRPCPeer, fields: [String: JSONValue]) async throws -> ACPAgentProfiles {
    let result = try await peer.request("_pmai/session/profiles", params: .object(fields), timeout: 30)
    sessionOptions = RemoteSessionOption.parse(result.objectValue?["configOptions"])
    return try JSONDecoder().decode(ACPAgentProfiles.self,
      from: JSONEncoder().encode(result.objectValue?["profiles"] ?? .null))
  }

  public func agentManagementSupported() -> Bool { supportsAgents }

  public func sessionAgents(task: String? = nil, stopping pid: AgentPID? = nil) async throws -> [AgentProcessRecord] {
    guard supportsAgents, sessionLoaded, let sessionID, let peer else {
      throw JSONRPCError.invalidParams("Update the pmai host to manage subagents")
    }
    var fields: [String: JSONValue] = ["sessionId": .string(sessionID)]
    if let task { fields["task"] = .string(task) }
    if let pid { fields["stop"] = .integer(pid.rawValue) }
    let result = try await peer.request("_pmai/session/agents", params: .object(fields), timeout: 30)
    return try JSONDecoder().decode([AgentProcessRecord].self, from: JSONEncoder().encode(result))
  }

  public func voiceSupported() -> Bool { supportsVoice }

  public func voicePrompt(_ text: String, turnID: UUID, language: String) async throws -> String {
    guard supportsVoice, sessionLoaded, let sessionID, let peer else {
      throw JSONRPCError.invalidParams("Update the pmai host to use a separate voice agent")
    }
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      let result = try await peer.request("_pmai/session/voice", params: .object([
        "sessionId": .string(sessionID), "turnId": .string(turnID.uuidString),
        "text": .string(text), "language": .string(language),
      ]), timeout: configuration.promptTimeout)
      return result.objectValue?["text"]?.stringValue ?? ""
    } onCancel: { Task { await self.cancelVoice(turnID: turnID) } }
  }

  public func cancelVoice(turnID: UUID) async {
    guard let peer, let sessionID else { return }
    try? peer.notify("_pmai/session/voice/cancel", params: .object(["sessionId": .string(sessionID), "turnId": .string(turnID.uuidString)]))
  }

  public func cancel() async {
    guard let peer, let sessionID else { return }
    try? peer.notify(ACP.Method.sessionCancel, params: .object(["sessionId": .string(sessionID)]))
  }

  public func close() async {
    await disconnect()
    sessionID = nil
  }

  public func disconnect() async {
    let previous = peer
    let transport = transport
    let tunnel = forwirohTunnel
    peer = nil
    self.transport = nil
    forwirohTunnel = nil
    reader?.cancel()
    reader = nil
    sessionLoaded = false
    await subagentJobs?.disconnected()
    originalBudget = nil
    effortDefaults.removeAll()
    supportsPermissionEditing = false
    supportsYolo = false
    supportsHistoryRewind = false
    supportsPromptReplay = false
    supportsClientMessageID = false
    supportsMessageEditing = false
    supportsMessageRating = false
    supportsMessagePinning = false
    supportsConversationFeed = false
    supportsAgentProfiles = false
    supportsAgentCatalog = false
    supportsAgents = false
    supportsVoice = false
    supportsPromptImages = false
    transport?.close()
    await previous?.close()
    await tunnel?.close()
    if let promptDirectory {
      try? FileManager.default.removeItem(at: promptDirectory)
      self.promptDirectory = nil
    }
  }

  private func connectionClosed(_ peer: JSONRPCPeer) async {
    guard self.peer === peer else { return }
    let transport = transport
    let tunnel = forwirohTunnel
    self.peer = nil
    transport?.close()
    self.transport = nil
    forwirohTunnel = nil
    reader = nil
    sessionLoaded = false
    await subagentJobs?.disconnected()
    let failure = await tunnel?.failure() ?? transport?.connectionError
    await tunnel?.close()
    if let failure, let onConnectionFailure {
      await onConnectionFailure(failure)
    } else {
      await onDisconnect?()
    }
  }

  private func remoteTransport(url: URL) async throws
    -> any JSONRPCTransport
  {
    if url.scheme != "forwiroh" {
      #if os(Android)
        // FoundationNetworking can stall after a successful WebSocket upgrade on Android.
        if url.scheme?.lowercased() == "ws" {
          let transport = try NIOWebSocketTransport(url: url, bearerToken: configuration.bearerToken, overForwiroh: false)
          try await transport.waitForUpgrade()
          return transport
        }
      #endif
      return try WebSocketJSONRPCTransport(url: url, bearerToken: configuration.bearerToken)
    }
    let tunnel = try await ForwirohRemote.shared.connect(url: url)
    do {
      try Task.checkCancellation()
      let transport = try NIOWebSocketTransport(
        url: tunnel.url, bearerToken: configuration.bearerToken)
      try await transport.waitForUpgrade()
      forwirohTunnel = tunnel
      return transport
    } catch {
      let failure: any Error = if !Task.isCancelled, RemoteConnectionRecovery.shouldRetry(error) {
        await tunnel.failure() ?? error
      } else {
        error
      }
      await tunnel.close()
      try Task.checkCancellation()
      if let failure = failure as? ForwirohConnectionError, failure.retryable,
        failure.stage == .peerDial || failure.stage == .streamSetup
      {
        await tunnel.recoverEndpointAfterDialFailure()
        try Task.checkCancellation()
      }
      throw failure
    }
  }

  // MARK: - Connection

  // Sessionless requests have independent JSON-RPC IDs. They may overlap after
  // initialization, but must never see a partially negotiated transport.
  private var initializing = false
  private var waitingForPeer: [UUID: CheckedContinuation<JSONRPCPeer, Error>] = [:]

  private func connectedPeer() async throws -> JSONRPCPeer {
    try Task.checkCancellation()
    if initializing {
      let id = UUID()
      do {
        let ready = try await withTaskCancellationHandler {
          try await withCheckedThrowingContinuation { waitingForPeer[id] = $0 }
        } onCancel: { Task { await self.cancelPeerWait(id) } }
        try Task.checkCancellation()
        return ready
      } catch is CancellationError {
        // A disappearing page may have owned initialization. No request has
        // been sent by this caller yet, so another live page can take over.
        try Task.checkCancellation()
        return try await connectedPeer()
      }
    }
    if let peer, transport?.isRunning == true { return peer }
    initializing = true
    defer { initializing = false; waitingForPeer.removeAll() }
    do {
      let ready = try await initializePeer()
      for waiter in waitingForPeer.values { waiter.resume(returning: ready) }
      return ready
    } catch {
      for waiter in waitingForPeer.values { waiter.resume(throwing: error) }
      throw error
    }
  }

  private func cancelPeerWait(_ id: UUID) {
    waitingForPeer.removeValue(forKey: id)?.resume(throwing: CancellationError())
  }

  private func initializePeer() async throws -> JSONRPCPeer {
    await disconnect()
    try Task.checkCancellation()
    guard configuration.webSocketURL == nil || !internetAccess.isOffline else {
      throw InternetAccessError.offline
    }
    #if os(macOS) || os(Linux)
    try configuration.restrictProjectBoxAccess()
    #endif
    let transport: any JSONRPCTransport
    var environment = configuration.environment ?? ProcessInfo.processInfo.environment
    let codexPrompt = configuration.systemPrompt != nil && configuration.usesCodexAdapter
    if codexPrompt {
      guard configuration.webSocketURL == nil,
        URL(fileURLWithPath: configuration.command).lastPathComponent != "ssh",
        configuration.remoteWorkingDirectory == nil
      else {
        throw JSONRPCError.invalidParams(
          "acp.prompt replace requires a locally launched codex-acp; remote Codex adapters do not support system prompt override."
        )
      }
      var config: [String: JSONValue] = [:]
      if let raw = environment["CODEX_CONFIG"] {
        guard
          let object = try JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8)).objectValue
        else {
          throw JSONRPCError.invalidParams("CODEX_CONFIG must be a JSON object.")
        }
        config = object
      }
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "pmai-acp-prompt-\(UUID())")
      try ACPStateFiles.createDirectory(directory)
      promptDirectory = directory
      let file = directory.appendingPathComponent("instructions.md")
      try Data((configuration.systemPrompt ?? "").utf8).write(to: file, options: .atomic)
      config["model_instructions_file"] = .string(file.path)
      environment["CODEX_CONFIG"] = String(
        decoding: try JSONEncoder().encode(config), as: UTF8.self)
    }
    if let url = configuration.webSocketURL {
      do {
        transport = try await remoteTransport(url: url)
      } catch {
        try Task.checkCancellation()
        if url.scheme == "forwiroh" { throw error }
        throw ACPClientError.launchFailed(command: configuration.command, detail: error.localizedDescription)
      }
    } else {
      #if os(macOS) || os(Linux) || os(Windows) || os(Android)
        transport = try StdioJSONRPCTransport.spawn(
          command: configuration.command,
          arguments: configuration.arguments,
          environment: environment,
          workingDirectory: configuration.workingDirectory)
      #else
        throw JSONRPCError.invalidParams("This platform requires an ACP WebSocket URL")
      #endif
    }
    let peer = JSONRPCPeer(
      transport: transport,
      onRequest: { [weak self] method, params in
        guard let self else { throw JSONRPCError.internalError("client is gone") }
        return try await self.handleAgentRequest(method: method, params: params)
      },
      onNotification: { [weak self] method, params in
        await self?.handleAgentNotification(method: method, params: params)
      })
    self.transport = transport
    self.peer = peer
    reader = Task { [weak self] in
      await peer.run()
      await self?.connectionClosed(peer)
    }
    do {
      let initialized = try await peer.request(
        ACP.Method.initialize,
        params: .object([
          "_meta": .object(["pmai": .object([
            "resumeId": configuration.resumeID.map(JSONValue.string) ?? .null,
            "localREPL": .bool(configuration.followsLocalREPL),
          ])]),
          "protocolVersion": .integer(ACP.protocolVersion),
          "clientInfo": .object([
            "name": .string("pmai"), "version": .string("1.0.0"),
          ]),
          "clientCapabilities": .object([
            "_meta": .object(["pmai": .object(["askUser": .bool(onQuestion != nil)])]),
            "subagents": subagentJobs == nil ? .null : .object([:]),
            "fs": .object([
              "readTextFile": .bool(configuration.readClientFiles), "writeTextFile": .bool(false),
            ]),
            "terminal": .bool(false),
            "session": .object(["configOptions": .object(["boolean": .object([:])])]),
          ]),
        ]),
        timeout: 30)
      supportsLoad =
        initialized.objectValue?["agentCapabilities"]?.objectValue?["loadSession"]?.boolValue
        == true
      supportsList =
        initialized.objectValue?["agentCapabilities"]?.objectValue?["sessionCapabilities"]?
        .objectValue?["list"]?.objectValue != nil
      let pmaiCapabilities = initialized.objectValue?["agentCapabilities"]?.objectValue?["_meta"]?
        .objectValue?["pmai"]?.objectValue
      if configuration.requiresIncognito, pmaiCapabilities?["incognito"]?.intValue != 1 {
        throw JSONRPCError.invalidParams("The worker did not confirm incognito mode.")
      }
      supportsInjection = pmaiCapabilities?["injection"]?.intValue == 1
      supportsConversationFeed = pmaiCapabilities?["conversationFeed"]?.intValue == 1
      supportsAgentProfiles = pmaiCapabilities?["agentProfiles"]?.intValue == 1
      supportsAgentCatalog = pmaiCapabilities?["agentCatalog"]?.intValue == 1
      supportsAgents = pmaiCapabilities?["agents"]?.intValue == 1
      supportsVoice = pmaiCapabilities?["voice"]?.intValue == 1
      supportsPromptImages = initialized.objectValue?["agentCapabilities"]?.objectValue?["promptCapabilities"]?
        .objectValue?["image"]?.boolValue == true
      supportsFiles = pmaiCapabilities?["workspaceFiles"]?.intValue == 1
      supportsGlobalTodos = pmaiCapabilities?["globalTodos"]?.intValue == 1
      supportsTodos = pmaiCapabilities?["workspaceTodos"]?.intValue == 1
      supportsTerminal = pmaiCapabilities?["workspaceTerminal"]?.intValue == 1
      supportsPrompts = pmaiCapabilities?["workspacePrompts"]?.intValue == 1
      supportsPermissionEditing = pmaiCapabilities?["permissionEditing"]?.intValue == 1
      supportsYolo = pmaiCapabilities?["yolo"]?.intValue == 1
      supportsHistoryRewind = pmaiCapabilities?["historyRewind"]?.intValue == 1
      // Version two lets the host resolve an assistant reply to its original prompt.
      supportsPromptReplay = (pmaiCapabilities?["promptReplay"]?.intValue ?? 0) >= 2
      supportsClientMessageID = pmaiCapabilities?["clientMessageId"]?.intValue == 1
      supportsMessageEditing = pmaiCapabilities?["messageEditing"]?.intValue == 1
      supportsMessageRating = pmaiCapabilities?["messageRating"]?.intValue == 1
      supportsMessagePinning = pmaiCapabilities?["messagePinning"]?.intValue == 1
      if configuration.systemPrompt != nil && !codexPrompt,
        initialized.objectValue?["agentCapabilities"]?.objectValue?["sessionCapabilities"]?
          .objectValue?["systemPrompt"]?.objectValue?["mode"]?.objectValue?["override"]?.objectValue
          == nil
      {
        throw JSONRPCError.invalidParams(
          "This ACP agent does not advertise system prompt override. Update its adapter or use /set acp.prompt agent."
        )
      }
      if configuration.mcpServers.contains(where: { $0.objectValue?["type"]?.stringValue == "http" }
      ),
        initialized.objectValue?["agentCapabilities"]?.objectValue?["mcpCapabilities"]?
          .objectValue?["http"]?.boolValue != true
      {
        throw JSONRPCError.invalidParams(
          "This ACP agent does not support HTTP MCP servers; update its adapter to use pmai tools")
      }
      guard initialized.objectValue?["protocolVersion"]?.intValue == ACP.protocolVersion else {
        throw JSONRPCError.invalidParams("The agent returned an unsupported ACP protocol version")
      }
    } catch {
      await disconnect()
      try Task.checkCancellation()
      if transport is NIOWebSocketTransport { throw error }
      throw ACPClientError.launchFailed(
        command: configuration.command,
        detail: transport.recentErrorOutput.isEmpty
          ? error.localizedDescription : transport.recentErrorOutput)
    }
    return peer
  }

  private func ensureSession(peer: JSONRPCPeer) async throws -> String {
    if let sessionID, sessionLoaded { return sessionID }
    let cwd =
      configuration.remoteWorkingDirectory
      ?? configuration.workingDirectory?.path ?? AgentExecutionScope.directory.path
    var params: [String: JSONValue] = [
      "cwd": .string(cwd), "mcpServers": .array(configuration.mcpServers),
    ]
    if let prompt = configuration.systemPrompt, !configuration.usesCodexAdapter {
      params["systemPrompt"] = .object([
        "mode": .string("override"), "content": .array([ACP.ContentBlock.text(prompt).json]),
      ])
    }
    if let sessionID, supportsLoad {
      params["sessionId"] = .string(sessionID)
      let result: JSONValue
      do {
        result = try await peer.request(ACP.Method.sessionLoad, params: .object(params), timeout: 60)
      } catch let error as JSONRPCError {
        throw ACPClientError.sessionRestoreFailed(error.localizedDescription)
      }
      readSessionOptions(result)
      sessionLoaded = true
      return sessionID
    }
    if sessionID != nil {
      throw ACPClientError.sessionRestoreFailed("This agent does not support restoring sessions.")
    }
    let result = try await peer.request(
      ACP.Method.sessionNew,
      params: .object(params),
      timeout: 60)
    guard let id = result.objectValue?["sessionId"]?.stringValue, !id.isEmpty else {
      throw ACPClientError.noSession(configuration.command)
    }
    sessionID = id
    readSessionOptions(result)
    sessionLoaded = true
    return id
  }

  // MARK: - Agent-initiated traffic

  private func handleAgentNotification(method: String, params: JSONValue?) async {
    guard method == ACP.Method.sessionUpdate, let sessionID,
      let target = params?.objectValue?["sessionId"]?.stringValue,
      let update = params?.objectValue?["update"]
    else { return }
    let knownChild = await subagentJobs?.contains(target) == true
    if let subagentJobs, target == sessionID || knownChild {
      await subagentJobs.apply(update, sessionID: target, rootID: sessionID) { [weak self] id in
        guard let self else { throw JSONRPCError.internalError("ACP disconnected") }
        try await self.cancelSubagent(id)
      }
    }
    guard target == sessionID else { return }
    if let update = params?.objectValue?["update"] {
      if update.objectValue?["sessionUpdate"]?.stringValue == "available_commands_update" {
        commandCatalog.entries = (update.objectValue?["availableCommands"]?.arrayValue ?? []).compactMap {
          guard let fields = $0.objectValue, let name = fields["name"]?.stringValue else { return nil }
          return PromptCatalog.Entry(kind: .user, name: name, commandName: name, text: "",
            description: fields["description"]?.stringValue, invocation: name)
        }
      }
      if update.objectValue?["sessionUpdate"]?.stringValue == "config_option_update" {
        readSessionOptions(update)
      } else if legacyModes,
        update.objectValue?["sessionUpdate"]?.stringValue == "current_mode_update",
        let mode = update.objectValue?["currentModeId"]?.stringValue,
        !sessionOptions.isEmpty
      {
        sessionOptions[0].currentValue = .string(mode)
        await onUpdate?(
          .object([
            "sessionUpdate": .string("config_option_update"),
            "configOptions": .array(sessionOptions.map(\.json)),
          ]))
      }
      await onUpdate?(update)
    }
    if let update = params?.objectValue?["update"], let usage = ContextUsage(acpUpdate: update) {
      contextUsage = usage
      await activeSink?(.contextUsage(usage))
      return
    }
    guard let sink = activeSink else { return }
    guard let update = params?.objectValue?["update"]?.objectValue,
      let kind = update["sessionUpdate"]?.stringValue.flatMap(ACP.Update.init)
    else { return }
    let text = ACP.ContentBlock.text(from: update["content"])
    switch kind {
    case .agentMessageChunk where !text.isEmpty:
      await sink(.textDelta(text))
    case .agentThoughtChunk where !text.isEmpty:
      await sink(.reasoningDelta(text))
    case .toolCall, .toolCallUpdate:
      guard let id = update["toolCallId"]?.stringValue else { return }
      let previous = toolCalls[id]
      if let name = update["name"]?.stringValue { toolNames[id] = name }
      // rawInput is a replacement snapshot, not a JSON merge or text delta.
      // Claude commonly starts with {} and sends its arguments in an update.
      let call = ToolCall(
        id: id, name: toolNames[id] ?? update["title"]?.stringValue ?? previous?.name ?? "ACP tool",
        arguments: update["rawInput"] ?? previous?.arguments ?? .object([:]))
      toolCalls[id] = call
      if previous == nil {
        await sink(.toolStarted(call))
      } else if previous != call {
        await sink(.toolUpdated(call))
      }
      if let status = update["status"]?.stringValue, ["completed", "failed"].contains(status) {
        await sink(
          .toolFinished(
            ToolResult(
              callID: id,
              text: ACP.ContentBlock.text(from: update["content"]), isError: status == "failed")))
      }
    default:
      break
    }
  }

  private func handleAgentRequest(method: String, params: JSONValue?) async throws -> JSONValue {
    switch method {
    case "_pmai/ask_user":
      guard let onQuestion, let sessionID, params?.objectValue?["sessionId"]?.stringValue == sessionID,
        let raw = params?.objectValue?["question"] else {
        throw JSONRPCError.invalidParams("No interactive session for this question")
      }
      let question = try JSONDecoder().decode(UserQuestion.self, from: JSONEncoder().encode(raw))
      try question.validate()
      do {
        let answer = try await onQuestion(question)
        _ = try question.result(answer)
        return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(answer))
      } catch is CancellationError {
        return .object(["cancelled": .bool(true)])
      }
    case ACP.Method.requestPermission:
      let target = params?.objectValue?["sessionId"]?.stringValue ?? ""
      let child = await subagentJobs?.contains(target) == true
      guard target == sessionID || child else {
        throw JSONRPCError.invalidParams("Permission requested for an unknown session")
      }
      if let onPermissionResponse, let params {
        var request = params
        if supportsPermissionEditing || supportsYolo, var object = request.objectValue {
          object["_pmai"] = .object([
            "permissionEditing": .bool(supportsPermissionEditing),
            "yolo": .bool(supportsYolo),
          ])
          request = .object(object)
        }
        let response = try await onPermissionResponse(request)
        let optionID = response?.optionID
        let options = params.objectValue?["options"]?.arrayValue ?? []
        guard let optionID,
          options.contains(where: { $0.objectValue?["optionId"]?.stringValue == optionID })
        else {
          return .object(["outcome": .object(["outcome": .string("cancelled")])])
        }
        var outcome: [String: JSONValue] = [
          "outcome": .string("selected"), "optionId": .string(optionID),
        ]
        if supportsPermissionEditing, let rawInput = response?.rawInput {
          outcome["rawInput"] = rawInput
        }
        return .object([
          "outcome": .object(outcome)
        ])
      }
      if let onPermission, let params {
        let optionID = try await onPermission(params)
        let options = params.objectValue?["options"]?.arrayValue ?? []
        guard let optionID,
          options.contains(where: { $0.objectValue?["optionId"]?.stringValue == optionID })
        else {
          return .object(["outcome": .object(["outcome": .string("cancelled")])])
        }
        return .object([
          "outcome": .object([
            "outcome": .string("selected"), "optionId": .string(optionID),
          ])
        ])
      }
      return permissionOutcome(params: params)
    case ACP.Method.readTextFile:
      guard configuration.readClientFiles else { throw JSONRPCError.methodNotFound(method) }
      return try readTextFile(params: params)
    default:
      throw JSONRPCError.methodNotFound(method)
    }
  }

  private func permissionOutcome(params: JSONValue?) -> JSONValue {
    let toolCall = params?.objectValue?["toolCall"]?.objectValue
    let kind = toolCall?["kind"]?.stringValue ?? ""
    let options = params?.objectValue?["options"]?.arrayValue ?? []
    guard ACP.RunLimitChoice.summary(from: params) == nil,
      let optionID = configuration.permission.optionID(from: options, kind: kind)
    else {
      return .object(["outcome": .object(["outcome": .string("cancelled")])])
    }
    return .object([
      "outcome": .object([
        "outcome": .string("selected"), "optionId": .string(optionID),
      ])
    ])
  }

  private func readTextFile(params: JSONValue?) throws -> JSONValue {
    guard let path = params?.objectValue?["path"]?.stringValue else {
      throw JSONRPCError.invalidParams("path is required")
    }
    let base =
      configuration.workingDirectory
      ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath, relativeTo: base)
    guard let text = try? String(contentsOf: url, encoding: .utf8) else {
      throw JSONRPCError.internalError("cannot read \(path)")
    }
    return .object(["content": .string(text)])
  }
}

public enum ACPClientError: LocalizedError, Equatable, Sendable {
  case launchFailed(command: String, detail: String)
  case noSession(String)
  case gatewayUnauthorized
  case sessionRestoreFailed(String)

  public var errorDescription: String? {
    switch self {
    case .launchFailed(let command, let detail):
      "The ACP agent '\(command)' did not start: \(detail)"
    case .noSession(let command):
      "The ACP agent '\(command)' did not open a session (it may need logging in with its own CLI first)."
    case .gatewayUnauthorized:
      "The host rejected the saved ACP authorization (HTTP 401). Scan a fresh host QR to request approval."
    case .sessionRestoreFailed(let detail):
      "Could not restore the ACP chat. \(detail) Start a new chat to continue."
    }
  }
}
