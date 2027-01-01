import Foundation
import MaiCore
import MaiStandardTools
import MaiVoice

/// Exposes a MaiCore `AgentRuntime` to any ACP client (Zed, JetBrains, …) over
/// stdio. It is deliberately thin: `session/prompt` becomes one
/// `AgentRuntime.run`, provider deltas become `session/update` notifications,
/// and a tool that needs approval becomes a `session/request_permission` the
/// editor answers. All the agent logic stays in the runtime.
public actor ACPServer {
  private struct SavedReplyFailure: Codable {
    let promptID: String
    let message: String
    let mayRetry: Bool
  }

  private struct SavedTurn: Codable {
    enum Outcome: String, Codable {
      case running, succeeded, failed, interrupted
    }

    let promptID: String
    let outcome: Outcome
    var replyID: String? = nil

    var json: JSONValue {
      .object([
        "promptId": .string(promptID), "outcome": .string(outcome.rawValue),
        "replyId": replyID.map(JSONValue.string) ?? .null,
      ])
    }

    func matches(_ transcript: [AgentMessage], previous: [AgentMessage]) -> Bool {
      guard let old = previous.lastIndex(where: { $0.id == promptID }),
        let current = transcript.lastIndex(where: { $0.id == promptID })
      else { return false }
      return previous[old...] == transcript[current...]
    }
  }

  private struct SavedSession: Codable {
    var id: String
    var agentID: String
    var workingDirectory: URL
    var transcript: [AgentMessage]
    var promptInFlight: Bool?
    var lastTurn: SavedTurn?
    var replyFailure: SavedReplyFailure?
    var title: String?
    var createdAt: Date?
    var updatedAt: Date?
    var definition: AgentDefinition?
    /// Keeps the chat's tool selection intact while tools are temporarily off.
    var toolInputs: [String: JSONValue]?
    var toolTimings: [String: ToolRunTiming]?
    var toolActivities: [String: String]?
    var reviewTools: Bool?
    var toolsEnabled: Bool?
    var providerSessionID: String?
    var indexed: Bool?
    var subagents: [AgentProcessRecord]?

    var displayTitle: String {
      title ?? transcript.first(where: { $0.role == .user })
        .flatMap { AgentChat.derivedTitle(from: $0.text) } ?? AgentChat.placeholderTitle
    }

    var isDisposable: Bool {
      AgentChat.isDisposable(
        title: displayTitle, hasConversation: transcript.contains { $0.role != .system },
        isBusy: promptInFlight == true, isKept: false)
    }

    var retryPromptID: String? {
      guard let replyFailure, replyFailure.mayRetry, transcript.last?.id == replyFailure.promptID else { return nil }
      return replyFailure.promptID
    }
  }

  private struct Session {
    var saved: SavedSession
    var task: Task<AgentResult, Error>?
    var lease: ACPFileLock?
    var processes: [AgentPID] = []
    var liveUpdates: [JSONValue] = []
    var injecting: Set<String> = []
    var busy = false
    var modelRetry: JSONValue?
    var promptStartedTools = false
    var children: [AgentPID: Task<AgentResult, Error>] = [:]
    var voicePID: AgentPID?
    var voiceBusy = false
    var voiceTurnID: String?
    var voiceCancelled = false
    var voiceHistory: [AgentMessage] = []
  }

  private var profileDocument: ConfigurationDocument?
  private var editingProfiles = false
  private let runtime: AgentRuntime
  private let agent: AgentDefinition
  private let bridge: ACPPermissionBridge
  private var peer: JSONRPCPeer?
  private var sessions: [String: Session] = [:]
  private var yoloSessionIDs = Set<String>()
  private var loadingSessions = Set<String>()
  private var localChats: [String: URL] = [:]
  private var localChatReaders: [String: Task<Void, Never>] = [:]
  private var wantsLocalREPL = false
  private var modelCatalogs: [ProviderID: [ModelDescriptor]] = [:]
  private var fileSystems: [String: MaiWorkspaceFiles] = [:]
  #if os(macOS) || os(Linux) || os(Android) || os(Windows)
  private var terminals: [String: RemotePTY] = [:]
  #endif
  private let sessionDirectory: URL?
  private let workspaceRoots: [URL]?
  private let workspace: (any ACPWorkspaceRepository)?
  private let incognito: Bool
  private let fileConfiguration: MaiFileWorkspaceConfiguration?
  private let todoHome: AgentHome?
  private let promptCatalog: @Sendable (URL) -> PromptCatalog
  private let authorize: @Sendable () throws -> Void
  private let localREPL: (@Sendable (String, JSONValue) async throws -> JSONValue)?
  private let terminalIdleTimeout: @Sendable () -> TimeInterval
  private let extensionHandler: @Sendable (String, JSONValue?) throws -> JSONValue?
  private var connected = false
  private var observedTurn: (id: String, cwd: URL, stamp: String, running: Bool, last: JSONValue)?
  private var initialized = false
  private var connectedAt = Date()

  private static let toolsEnabledOptionID = "tools.enabled"
  private static let toolOptionPrefix = "tools.tool."

  /// - Parameters:
  ///   - runtime: built with `bridge.approvalHandler` so tool approvals reach
  ///     the editor instead of being denied.
  ///   - agent: the definition each session runs.
  public init(
    runtime: AgentRuntime, agent: AgentDefinition, bridge: ACPPermissionBridge,
    sessionDirectory: URL? = nil, workspaceRoot: URL? = nil, workspaceRoots: [URL]? = nil,
    workspace: (any ACPWorkspaceRepository)? = nil,
    fileConfiguration: MaiFileWorkspaceConfiguration? = nil,
    todoHome: AgentHome? = nil,
    profileDocument: ConfigurationDocument? = nil,
    promptCatalog: @escaping @Sendable (URL) -> PromptCatalog = { _ in PromptCatalog() },
    authorize: @escaping @Sendable () throws -> Void = {},
    localREPL: (@Sendable (String, JSONValue) async throws -> JSONValue)? = nil,
    terminalIdleTimeout: @escaping @Sendable () -> TimeInterval = { 0 },
    extensionHandler: @escaping @Sendable (String, JSONValue?) throws -> JSONValue? = { _, _ in nil },
    incognito: Bool = false
  ) {
    self.profileDocument = profileDocument
    self.runtime = runtime
    if incognito {
      var inference = IncognitoChat.agent(provider: agent.provider, model: agent.model,
        instructions: agent.instructions,
        stream: agent.stream, reasoningEffort: agent.options.reasoningEffort,
        thinkingBudget: agent.options.thinkingBudget)
      inference.limits = agent.limits
      self.agent = inference
    } else {
      self.agent = agent
    }
    self.bridge = bridge
    self.sessionDirectory = incognito ? nil : sessionDirectory
    self.workspaceRoots = (workspaceRoots ?? workspaceRoot.map { [$0] })?.map {
      $0.resolvingSymlinksInPath().standardizedFileURL
    }
    self.workspace = incognito ? nil : workspace
    self.incognito = incognito
    self.fileConfiguration = fileConfiguration
    self.todoHome = todoHome
    self.promptCatalog = promptCatalog
    self.authorize = authorize
    self.localREPL = localREPL
    self.terminalIdleTimeout = terminalIdleTimeout
    self.extensionHandler = extensionHandler
  }

  /// Serves the client on the given transport (usually this process's stdio)
  /// until it disconnects.
  public func serve(on transport: any JSONRPCTransport) async {
    if !incognito {
      for tool in VoiceAgentTools.tools(supervisor: runtime.supervisor) {
        try? await runtime.register(tool: tool, replacingExisting: true)
      }
    }
    let peer = JSONRPCPeer(
      transport: transport,
      onRequest: { [weak self] method, params in
        guard let self else { throw JSONRPCError.internalError("server is gone") }
        return try await self.handle(method: method, params: params)
      },
      onNotification: { [weak self] method, params in
        await self?.handleNotification(method: method, params: params)
      })
    self.peer = peer
    connected = true
    connectedAt = Date()
    bridge.connect(to: self)
    // Revocation also closes idle connections and cancels in-flight work.
    let monitor = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
        await self?.checkAuthorization()
      }
    }
    await peer.run()
    connected = false
    monitor.cancel()
    for reader in localChatReaders.values { reader.cancel() }
    localChatReaders.removeAll()
    localChats.removeAll()
    #if os(macOS) || os(Linux) || os(Android) || os(Windows)
    let previousTerminals = terminals
    terminals.removeAll()
    for terminal in previousTerminals.values { await terminal.stop() }
    #endif
    for session in sessions.values {
      for pid in session.processes {
        await runtime.supervisor.stop(pid, reason: "ACP disconnected")
      }
    }
    let children = sessions.values.flatMap { $0.children.values }
    for task in children { task.cancel() }
    for task in children { _ = try? await task.value }
    let tasks = sessions.values.compactMap(\.task)
    for task in tasks { task.cancel() }
    for task in tasks { _ = try? await task.value }
    for id in sessions.keys {
      do { try await checkpointAgents(id) }
      catch { FileHandle.standardError.write(Data("Could not save ACP agents: \(error.localizedDescription)\n".utf8)) }
    }
    sessions.removeAll()
    yoloSessionIDs.removeAll()
    for fileSystem in fileSystems.values { await fileSystem.close() }
    fileSystems.removeAll()
    self.peer = nil
  }

  // MARK: - Requests

  private func handle(method: String, params: JSONValue?) async throws -> JSONValue {
    guard connected else { throw JSONRPCTransportError.closed }
    if !incognito, let result = try extensionHandler(method, params) { return result }
    try authorize()
    if method == ACP.Method.initialize {
      guard params?.objectValue?["protocolVersion"]?.intValue == ACP.protocolVersion else {
        throw JSONRPCError.invalidParams("Unsupported ACP protocol version.")
      }
      if !initialized, !incognito,
        params?.objectValue?["clientCapabilities"]?.objectValue?["_meta"]?.objectValue?["pmai"]?
          .objectValue?["askUser"]?.boolValue == true {
        try await runtime.register(tool: AskUserTool { [weak self] question, _ in
          guard let self, let id = AgentExecutionScope.current?.sessionID else { throw CancellationError() }
          return try await self.askUser(question, sessionID: id)
        })
      }
      initialized = true
      wantsLocalREPL = params?.objectValue?["_meta"]?.objectValue?["pmai"]?
        .objectValue?["localREPL"]?.boolValue == true
      return initializeResult()
    }
    guard initialized else { throw JSONRPCError.invalidParams("initialize is required") }
    if incognito {
      switch method {
      case ACP.Method.authenticate, ACP.Method.sessionNew, ACP.Method.sessionPrompt,
        ACP.Method.sessionReplayPrompt,
        ACP.Method.sessionSetConfigOption, ACP.Method.sessionRewind, ACP.Method.sessionEditMessage,
        ACP.Method.sessionPinMessage, ACP.Method.sessionRateMessage, "ping":
        break
      default:
        throw JSONRPCError.methodNotFound(method)
      }
    }
    switch method {
    case ACP.Method.authenticate:
      return .object([:])
    case ACP.Method.sessionNew:
      return try await newSession(params: params)
    case ACP.Method.sessionLoad:
      return try await loadSession(params: params)
    case "_pmai/session/read":
      return try await readConversation(params)
    case ACP.Method.localREPLInput:
      return try await sendLocalREPLInput(params: params)
    case ACP.Method.sessionList:
      return try await listSessions(params: params)
    case ACP.Method.newChatOptions:
      _ = try directory(params: params)
      let options = await configurationOptions(for: agent)
      return .object(["configOptions": .array(options.map(\.json))])
    case ACP.Method.agentCatalog:
      _ = try directory(params: params)
      let agents = await runtime.availableAgents(includingDisabled: false).map { agent in
        RemoteChatAgent(id: agent.id, name: agent.displayName,
          detail: agent.description.isEmpty ? agent.model : agent.description)
      }
      return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(agents))
    case ACP.Method.sessionManage:
      return try await manageSession(params: params)
    case ACP.Method.sessionForkWorkspace:
      return try await manageSession(params: params, forkInWorktree: true)
    case ACP.Method.sessionRewind:
      return try await rewindSession(params: params)
    case ACP.Method.sessionEditMessage:
      return try await editMessage(params: params)
    case ACP.Method.sessionRateMessage:
      return try await rateMessage(params: params)
    case ACP.Method.sessionPinMessage:
      return try await setMessagePinned(params: params)
    case ACP.Method.sessionRunTool:
      return try await runTool(params: params)
    case ACP.Method.workspaceFiles:
      return try await workspaceFiles(params: params)
    case ACP.Method.workspaceTodos:
      return try await workspaceTodos(params: params)
    case ACP.Method.workspaceGit:
      return try await workspaceGit(params: params)
    case ACP.Method.workspaceTerminal:
      return try await workspaceTerminal(params: params)
    case ACP.Method.workspacePrompts:
      let catalog = promptCatalog(try directory(params: params))
      return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(catalog))
    case "ping":
      return .object([:])
    case "_pmai/session/inject":
      return try await inject(params: params)
    case "_pmai/session/profiles":
      return try await agentProfiles(params: params)
    case "_pmai/session/agents":
      return try await sessionAgents(params: params)
    case "_pmai/session/voice":
      return try await voicePrompt(params: params)
    case ACP.Method.battery:
      guard let battery = await BatteryStatus.current() else { return .object([:]) }
      return .object(["percent": .number(Double(battery.percent)), "pluggedIn": .bool(battery.pluggedIn)])
    case ACP.Method.providerStatus:
      return try await providerStatus(params: params)
    case ACP.Method.sessionPrompt:
      return try await runPrompt(params: params)
    case ACP.Method.sessionReplayPrompt:
      return try await runPrompt(params: params, replay: true)
    case ACP.Method.sessionSetConfigOption:
      return try await setConfigurationOption(params: params)
    default:
      throw JSONRPCError.methodNotFound(method)
    }
  }

  private func handleNotification(method: String, params: JSONValue?) async {
    guard connected, (try? authorize()) != nil else { return }
    guard let id = params?.objectValue?["sessionId"]?.stringValue else { return }
    if method == "_pmai/session/voice/cancel" {
      guard params?.objectValue?["turnId"]?.stringValue == sessions[id]?.voiceTurnID else { return }
      sessions[id]?.voiceCancelled = true
      if let pid = sessions[id]?.voicePID {
        sessions[id]?.children[pid]?.cancel()
        await runtime.supervisor.stop(pid, reason: "Voice cancelled")
      }
      return
    }
    guard method == ACP.Method.sessionCancel else { return }
    if localChats[id] != nil {
      _ = try? await sendLocalREPLInput(params: .object(["sessionId": .string(id), "text": .string("/stop")]))
      return
    }
    sessions[id]?.task?.cancel()
    for task in sessions[id]?.children.values ?? Dictionary<AgentPID, Task<AgentResult, Error>>().values { task.cancel() }
    for pid in sessions[id]?.processes ?? [] {
      await runtime.supervisor.stop(pid, reason: "ACP cancelled")
    }
  }

  private func initializeResult() -> JSONValue {
    .object([
      "protocolVersion": .integer(ACP.protocolVersion),
      "agentInfo": .object([
        "name": .string(ACP.agentName), "version": .string("1.0.0"),
      ]),
      "agentCapabilities": .object([
        "_meta": .object(["pmai": .object([
          "incognito": .integer(incognito ? 1 : 0),
          "workspaceFiles": .integer(incognito ? 0 : 1), "permissionEditing": .integer(incognito ? 0 : 1),
          "globalTodos": .integer(incognito || todoHome == nil ? 0 : 1),
          "yolo": .integer(incognito ? 0 : 1), "workspaceTodos": .integer(incognito || todoHome == nil ? 0 : 1),
          "workspacePrompts": .integer(incognito ? 0 : 1),
          "workspaceTerminal": .integer(!incognito && Self.hasPTY ? 1 : 0),
          "historyRewind": .integer(1), "promptReplay": .integer(2), "injection": .integer(incognito ? 0 : 1),
          "clientMessageId": .integer(1),
          "conversationFeed": .integer(sessionDirectory == nil ? 0 : 1),
          "agents": .integer(incognito ? 0 : 1),
          "messageEditing": .integer(1),
          "messageRating": .integer(1),
          "messagePinning": .integer(1),
          "voice": .integer(incognito ? 0 : 1),
          "agentProfiles": .integer(incognito || profileDocument == nil ? 0 : 1),
          "agentCatalog": .integer(incognito ? 0 : 1),
        ])]),
        "loadSession": .bool(sessionDirectory != nil || workspace != nil),
        "sessionCapabilities": .object(
          sessionDirectory != nil || workspace != nil ? ["list": .object([:])] : [:]),
        "promptCapabilities": .object([
          "image": .bool(true), "audio": .bool(false), "embeddedContext": .bool(true),
        ]),
      ]),
      "authMethods": .array([]),
    ])
  }

  private func checkAuthorization() async {
    // A fresh, not-yet-paired connection must be able to redeem its invite.
    guard initialized else {
      if Date().timeIntervalSince(connectedAt) > 30 { await peer?.close() }
      return
    }
    do { try authorize() } catch { await peer?.close() }
    #if os(macOS) || os(Linux) || os(Android) || os(Windows)
    for (id, terminal) in terminals where terminal.isIdle(timeout: terminalIdleTimeout()) {
      terminals[id] = nil
      await terminal.stop()
      try? peer?.notify("_pmai/workspace/terminal_closed", params: .object(["id": .string(id)]))
    }
    if !terminals.isEmpty, (try? await runtime.isToolEnabled(MaiRunTool.name, for: agent)) != true {
      let previous = terminals
      terminals.removeAll()
      for (id, terminal) in previous {
        await terminal.stop()
        try? peer?.notify("_pmai/workspace/terminal_closed", params: .object(["id": .string(id)]))
      }
    }
    #endif
  }

  private static var hasPTY: Bool {
    #if os(Windows)
    RemotePTY.isSupported
    #elseif os(macOS) || os(Linux) || os(Android)
    true
    #else
    false
    #endif
  }

  private func workspaceTerminal(params: JSONValue?) async throws -> JSONValue {
    #if os(macOS) || os(Linux) || os(Android) || os(Windows)
    guard Self.hasPTY else { throw JSONRPCError.invalidParams("Interactive terminals require Windows 10 version 1809 or later") }
    guard let fields = params?.objectValue, let action = fields["action"]?.stringValue else {
      throw JSONRPCError.invalidParams("A terminal action is required")
    }
    if action == "close", let id = fields["id"]?.stringValue {
      let terminal = terminals.removeValue(forKey: id)
      await terminal?.stop()
      return .object([:])
    }
    if action == "close_all" {
      let previous = terminals
      terminals.removeAll()
      for terminal in previous.values { await terminal.stop() }
      return .object([:])
    }
    guard try await runtime.isToolEnabled(MaiRunTool.name, for: agent) else {
      throw JSONRPCError.invalidParams("Enable run_shell on this host to use its terminal")
    }
    // The runtime check suspends; revocation/disconnect may have happened meanwhile.
    try authorize()
    guard connected else { throw JSONRPCTransportError.closed }
    if action == "list" {
      return .object(["ids": .array(terminals.keys.sorted().map(JSONValue.string))])
    }
    if action == "attach", let id = fields["id"]?.stringValue {
      guard let terminal = terminals[id] else { return .object(["attached": .bool(false)]) }
      terminal.detachReader()
      return .object(["attached": .bool(true)])
    }
    if action == "open" || action == "resize" {
      guard let columns = fields["columns"]?.intValue, let rows = fields["rows"]?.intValue,
        (1...1000).contains(columns), (1...1000).contains(rows) else {
        throw JSONRPCError.invalidParams("Terminal dimensions must be between 1 and 1000")
      }
      if action == "open" {
        let cwd = try directory(params: params)
        guard terminals.count < 16 else { throw JSONRPCError.invalidParams("Too many open terminals") }
        let id = UUID().uuidString.lowercased()
        terminals[id] = try RemotePTY(cwd: cwd, columns: columns, rows: rows)
        return .object(["id": .string(id)])
      }
    }
    guard let id = fields["id"]?.stringValue, let terminal = terminals[id] else {
      throw JSONRPCError.invalidParams("Unknown terminal; open a new session")
    }
    switch action {
    case "read":
      let chunk = try await terminal.readOutput(after: fields["offset"]?.intValue)
      return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(chunk))
    case "write":
      guard let encoded = fields["data"]?.stringValue, encoded.count <= 24 * 1024,
        let data = Data(base64Encoded: encoded) else { throw JSONRPCError.invalidParams("Invalid terminal input") }
      try terminal.send(data)
    case "resize":
      #if os(Windows)
      try await terminal.resize(columns: fields["columns"]!.intValue!, rows: fields["rows"]!.intValue!)
      #else
      try terminal.resize(columns: fields["columns"]!.intValue!, rows: fields["rows"]!.intValue!)
      #endif
    default: throw JSONRPCError.invalidParams("Unknown terminal action")
    }
    return .object([:])
    #else
    throw JSONRPCError.invalidParams("Interactive terminals are unavailable on this host")
    #endif
  }

  private func directory(params: JSONValue?) throws -> URL {
    guard let path = params?.objectValue?["cwd"]?.stringValue, RemoteWorkspacePath.isLocalAbsolute(path) else {
      throw JSONRPCError.invalidParams("cwd must be an absolute directory on the worker")
    }
    let url = URL(fileURLWithPath: path, isDirectory: true)
      .resolvingSymlinksInPath().standardizedFileURL
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      throw JSONRPCError.invalidParams("cwd does not exist on the worker")
    }
    if !canAccess(url) {
      throw JSONRPCError.invalidParams("cwd is outside the served workspace")
    }
    // Do not silently accept client-supplied executables that were never installed.
    if let servers = params?.objectValue?["mcpServers"]?.arrayValue, !servers.isEmpty {
      throw JSONRPCError.invalidParams("Configure MCP servers in the worker's pmai config.")
    }
    return url
  }

  private func canAccess(_ url: URL) -> Bool {
    guard let roots = workspaceRoots else { return true }
    return roots.contains { root in
      url.path == root.path || url.path.hasPrefix(root.path.hasSuffix("/") ? root.path : root.path + "/")
    }
  }

  private func workspaceFiles(params: JSONValue?) async throws -> JSONValue {
    let cwd = try directory(params: params)
    guard let body = params?.objectValue?["request"] else {
      throw JSONRPCError.invalidParams("A filesystem request is required")
    }
    let request = try JSONDecoder().decode(
      WorkspaceFileRequest.self, from: JSONEncoder().encode(body))
    let files: MaiWorkspaceFiles
    if let existing = fileSystems[cwd.path] {
      files = existing
    } else {
      guard fileSystems.count < 16 else {
        throw JSONRPCError.invalidParams("Too many open workspaces")
      }
      var configuration = fileConfiguration ?? .init(rootURL: cwd)
      configuration.rootURL = cwd
      configuration.followsProcessWorkingDirectory = false
      configuration.additionalAllowedURLs = []
      files = MaiWorkspaceFiles(configuration: configuration)
      fileSystems[cwd.path] = files
    }
    var response = try await files.request(request)
    #if !os(iOS)
    if request.includeGitChanges == true, let listing = response.listing {
      let git = LocalGitWorkspace(directory: URL(fileURLWithPath: listing.path, isDirectory: true))
      response.listing?.gitChanges = await Task.detached(priority: .utility) {
        try? git.changes(for: Set(listing.entries.map(\.name)))
      }.value
    }
    #endif
    return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(response))
  }

  private func workspaceTodos(params: JSONValue?) async throws -> JSONValue {
    guard let todoHome else { throw JSONRPCError.methodNotFound(ACP.Method.workspaceTodos) }
    let cwd = try directory(params: params)
    guard let fields = params?.objectValue, let body = fields["request"] else {
      throw JSONRPCError.invalidParams("A todo request is required")
    }
    let request = try JSONDecoder().decode(ACPWorkspaceTodoRequest.self, from: JSONEncoder().encode(body))
    var definition = agent
    if let id = fields["sessionId"]?.stringValue {
      if let saved = sessions[id]?.saved, saved.workingDirectory == cwd {
        guard saved.toolsEnabled != false else {
          throw JSONRPCError.invalidParams("Enable the Todo tools for this chat to use its list")
        }
        definition = saved.definition ?? agent
      } else if localChats[id] != cwd {
        throw JSONRPCError.invalidParams("The chat is not open in this workspace")
      }
    }
    guard try await runtime.isToolEnabled(MaiTodoTools.listName, for: definition) else {
      throw JSONRPCError.invalidParams("Enable todo_list on the host to browse its todos")
    }
    let canAdd = try await runtime.isToolEnabled(MaiTodoTools.addName, for: definition)
    let canEdit = try await runtime.isToolEnabled(MaiTodoTools.doneName, for: definition)
    try authorize()
    guard connected else { throw JSONRPCTransportError.closed }
    let snapshot = try await ACPWorkspaceTodos.local(home: todoHome, cwd: cwd,
      request: request, canAdd: canAdd, canEdit: canEdit)
    return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(snapshot))
  }

  /// Executes the terminal's one explicit `run_shell` call. It deliberately
  /// does not create a session or add terminal history to a conversation.
  private func runTool(params: JSONValue?) async throws -> JSONValue {
    let cwd = try directory(params: params)
    guard let tool = params?.objectValue?["tool"]?.objectValue,
      tool["name"]?.stringValue == MaiRunTool.name,
      var arguments = tool["arguments"]?.objectValue
    else {
      throw JSONRPCError.invalidParams("Only an enabled run_shell tool call is supported.")
    }
    // The client selects a served project, rather than getting to replace the
    // run tool's starting directory inside its argument object.
    arguments["cwd"] = .string(cwd.path)
    let call = ToolCall(
      id: UUID().uuidString.lowercased(), name: MaiRunTool.name, arguments: .object(arguments))
    let result = try await workspaceTool(call, cwd: cwd)
    return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(result))
  }

  private func workspaceTool(_ call: ToolCall, cwd: URL) async throws -> ToolResult {
    let scope = AgentExecutionScope(sessionID: "terminal:\(call.id)", workingDirectory: cwd)
    return try await AgentExecutionScope.$current.withValue(scope) {
      try await runtime.runTool(call, for: agent)
    }
  }

  private func workspaceGit(params: JSONValue?) async throws -> JSONValue {
    #if !os(iOS)
    let cwd = try directory(params: params)
    let fields = params?.objectValue ?? [:]
    guard let action = WorkspaceGitAction(rawValue: fields["action"]?.stringValue ?? "inspect") else {
      throw JSONRPCError.invalidParams("Unknown workspace Git action")
    }
    let git = LocalGitWorkspace(directory: cwd)
    var repository = try await Task.detached { try git.repository() }.value
    var newCheckout: String?
    if action != .inspect {
      guard let current = repository, let root = current.root else {
        throw JSONRPCError.invalidParams("Choose a Git checkout.")
      }
      let name = fields["name"]?.stringValue ?? ""
      let arguments: [String]
      let lease: MaiFileLock?
      switch action {
      case .inspect: return .null
      case .switchBranch:
        guard let branch = current.branches.first(where: { $0.canSwitch && $0.name == name }) else {
          throw JSONRPCError.invalidParams("Choose a local branch.")
        }
        let activityError = "Stop running agents in this checkout before switching branches."
        guard !hasRunningSessions(under: root) else { throw JSONRPCError.invalidParams(activityError) }
        lease = try git.checkoutChangeLease(activityError: activityError)
        arguments = ["switch", "--no-guess", "--no-overwrite-ignore", "--", branch.name]
      case .createWorktree:
        lease = nil
        let parent = try git.defaultWorktreeParent(in: current).resolvingSymlinksInPath()
        let authorized = try canAccess(parent) ? parent : git.metadataWorktreeParent().resolvingSymlinksInPath()
        guard canAccess(authorized) else {
          throw JSONRPCError.invalidParams("This host does not serve a location for new worktrees.")
        }
        let plan = try git.worktreePlan(name: name, base: fields["base"]?.stringValue ?? "HEAD", parent: authorized)
        newCheckout = plan.checkout.path
        arguments = plan.arguments
      case .removeWorktree:
        guard let path = fields["path"]?.stringValue, RemoteWorkspacePath.isLocalAbsolute(path) else {
          throw JSONRPCError.invalidParams("Provide an absolute worktree path.")
        }
        let target = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        guard let worktree = removableWorktrees(in: current).first(where: {
          $0.path == path || URL(fileURLWithPath: $0.path, isDirectory: true).resolvingSymlinksInPath() == target
        }) else {
          throw JSONRPCError.invalidParams("Choose an unlocked linked worktree outside the current checkout.")
        }
        guard !hasRunningSessions(under: target.path) else {
          throw JSONRPCError.invalidParams(LocalGitWorkspace.worktreeRemovalActivityError)
        }
        lease = try git.worktreeRemovalLease(for: worktree)
        arguments = ["worktree", "remove", "--", worktree.path]
      case .deleteBranch:
        guard let branch = deletableBranches(in: current).first(where: { $0.name == name }) else {
          throw JSONRPCError.invalidParams("Choose a local branch that is not checked out in a worktree.")
        }
        lease = nil
        arguments = ["branch", "--delete", "--", branch.name]
      }
      defer { withExtendedLifetime(lease) {} }
      try authorize()
      guard connected else { throw JSONRPCTransportError.closed }
      let call = ToolCall(id: UUID().uuidString.lowercased(), name: MaiRunTool.name,
        arguments: .object([
          "args": .array((["git", "--no-pager"] + arguments).map(JSONValue.string)), "cwd": .string(cwd.path),
        ]))
      let result = try await workspaceTool(call, cwd: cwd)
      guard !result.isError else { throw WorkspaceFileError(result.text) }
      repository = try await Task.detached { try git.repository() }.value
      if let path = newCheckout {
        let target = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        newCheckout = repository?.worktrees.first {
          URL(fileURLWithPath: $0.path, isDirectory: true).resolvingSymlinksInPath() == target
        }?.path ?? path
      }
    }
    let removablePaths = repository.map { removableWorktrees(in: $0).map(\.path) } ?? []
    let deletableRefs = repository.map { deletableBranches(in: $0).map(\.ref) } ?? []
    if let current = repository {
      let served = current.worktrees.filter { canAccess(URL(fileURLWithPath: $0.path).resolvingSymlinksInPath()) }
      let sizes = if fields["includeWorktreeSizes"]?.boolValue == true {
        await Task.detached(priority: .utility) {
          LocalGitWorkspace.worktreeDiskUsage(for: served, in: current)
        }.value
      } else { [:] as [String: Int64] }
      let worktrees = served.map { worktree in
        var worktree = worktree
        worktree.diskBytes = sizes[worktree.path]
        return worktree
      }
      let github = await Task.detached { git.githubOrigin() }.value
      repository = .init(root: current.root, head: current.head, branches: current.branches,
        worktrees: worktrees, currentWorktree: current.currentWorktree, origin: .init(github: github))
    }
    let listings: [ACPSessionInfo]
    if fields["includeConversations"]?.boolValue == true, let repository, let workspace {
      let paths = repository.worktrees.filter(\.canBrowse).map {
        (worktree: $0.path, resolved: AgentProject.standardizedPath($0.path))
      }.sorted { $0.resolved.count > $1.resolved.count }
      listings = try await workspace.snapshot().sessions.compactMap { info in
        let cwd = AgentProject.standardizedPath(info.cwd)
        guard let (worktree, resolved) = paths.first(where: { cwd == $0.resolved || cwd.hasPrefix($0.resolved + "/") }),
          canAccess(URL(fileURLWithPath: cwd, isDirectory: true)) else { return nil }
        // Git and the project store can spell the same path differently (for example /private/var and /var).
        var listed = info
        listed.cwd = worktree + cwd.dropFirst(resolved.count)
        return listed
      }
    } else { listings = [] }
    let activeAgents: [WorkspaceGitActivity]?
    if fields["includeConversations"]?.boolValue == true, let repository {
      let worktrees = repository.worktrees.filter(\.canBrowse)
      activeAgents = await Task.detached(priority: .utility) {
        worktrees.flatMap { worktree in
          (try? LocalGitWorkspace(directory: URL(fileURLWithPath: worktree.path)).activeRuns()) ?? []
        }
      }.value
    } else { activeAgents = nil }
    let context = WorkspaceGitContext(repository: repository, boxID: git.environment["PMAI_BOX_ID"],
      conversations: listings, newCheckout: newCheckout, activeAgents: activeAgents,
      removableWorktreePaths: removablePaths, deletableBranchRefs: deletableRefs)
    return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(context))
    #else
    throw JSONRPCError.methodNotFound(ACP.Method.workspaceGit)
    #endif
  }

  #if !os(iOS)
  private func hasRunningSessions(under root: String) -> Bool {
    sessions.values.contains {
      let path = $0.saved.workingDirectory.path
      return ($0.busy || !$0.children.isEmpty || $0.voiceBusy)
        && (path == root || path.hasPrefix(root + "/"))
    }
  }

  private func removableWorktrees(in repository: WorkspaceGitRepository) -> [WorkspaceGitRepository.Worktree] {
    LocalGitWorkspace.removableWorktrees(in: repository) { canAccess($0) }
  }

  private func deletableBranches(in repository: WorkspaceGitRepository) -> [WorkspaceGitRepository.Branch] {
    guard repository.root != nil else { return [] }
    let checkedOut = Set(repository.worktrees.compactMap { $0.branch?.id })
    return repository.branches.filter { $0.canSwitch && !checkedOut.contains($0.id) }
  }
  #endif

  /// `_pmai/status`: the limits `/status` prints on this host, so a client
  /// shows them instead of calling the provider with the host's key.
  private func providerStatus(params: JSONValue?) async throws -> JSONValue {
    let fields = params?.objectValue ?? [:]
    let requested = fields["provider"]?.stringValue?.trimmingCharacters(in: .whitespaces) ?? ""
    let id = try await runtime.providerStatusDefaultID(
      requested, configuration: profileDocument?.configuration)
    guard let id else {
      return .object(["supported": .bool(false)])
    }
    do {
      guard let status = try await runtime.providerStatus(
        for: id, model: fields["model"]?.stringValue ?? fields["modelId"]?.stringValue,
        refresh: fields["refresh"]?.boolValue ?? false)
      else {
        return .object(["supported": .bool(false)])
      }
      return MaiProviderStatusTool.structured(status)
    } catch {
      return .object(["supported": .bool(true), "error": .string(error.localizedDescription)])
    }
  }

  private func listSessions(params: JSONValue?) async throws -> JSONValue {
    guard sessionDirectory != nil || workspace != nil else {
      throw JSONRPCError.methodNotFound(ACP.Method.sessionList)
    }
    let filter = params?.objectValue?["cwd"] == nil ? nil : try directory(params: params)
    func included(_ path: String) -> Bool {
      let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
      return canAccess(url) && (filter == nil || url == filter)
    }
    var snapshot = try await workspace?.snapshot() ?? ACPWorkspaceSnapshot()
    // Filter before returning any metadata, including names of empty projects.
    snapshot.folders = snapshot.folders.filter { included($0.cwd) }
    for root in workspaceRoots ?? [] where included(root.path) {
      let hasProject = snapshot.folders.contains {
        let path = URL(fileURLWithPath: $0.cwd).resolvingSymlinksInPath().standardizedFileURL.path
        return path == root.path
          || path.hasPrefix(root.path.hasSuffix("/") ? root.path : root.path + "/")
      }
      var isDirectory: ObjCBool = false
      if !hasProject, FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
        isDirectory.boolValue
      {
        snapshot.folders.append(
          .init(
            cwd: root.path,
            name: AgentProject.defaultName(forWorkingDirectory: root.path) ?? root.path))
      }
    }
    var byID = Dictionary(
      snapshot.sessions.filter { included($0.cwd) }
        .map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first })
    if let sessionDirectory,
      let files = try? FileManager.default.contentsOfDirectory(
        at: sessionDirectory, includingPropertiesForKeys: nil)
    {
      for file in files where file.pathExtension == "json" {
        // A newly opened session has a checkpoint for session/load even before
        // it has any history to show in session/list.
        guard let data = try? Data(contentsOf: file),
          let saved = try? JSONDecoder().decode(SavedSession.self, from: data),
          let uuid = UUID(uuidString: saved.id), uuid.uuidString.lowercased() == saved.id,
          file.lastPathComponent == saved.id + ".json",
          saved.agentID == agent.id, included(saved.workingDirectory.path),
          !saved.isDisposable
        else { continue }
        if workspace != nil {
          if saved.indexed == true {
            // Forgetting a project must not resurrect it from an ACP checkpoint.
            guard snapshot.folders.contains(where: { $0.cwd == saved.workingDirectory.path }) else {
              continue
            }
          } else if let migrationLease = try? lease(saved.id) {
            // Adopt pre-index sessions once without touching another client's
            // live transcript. Original session IDs and history are retained.
            if try await workspace?.load(sessionID: saved.id, cwd: saved.workingDirectory.path) != nil {
              var checkpoint = saved
              checkpoint.indexed = true
              try ACPStateFiles.write(checkpoint, to: file)
              guard snapshot.folders.contains(where: { $0.cwd == saved.workingDirectory.path }) else { continue }
            } else {
              try await save(saved)
            }
            withExtendedLifetime(migrationLease) {}
          }
        }
        let info = ACPSessionInfo(
          sessionID: saved.id, cwd: saved.workingDirectory.path,
          title: saved.displayTitle, updatedAt: saved.updatedAt,
          isPinned: false, isArchived: false)
        if byID[saved.id] == nil { byID[saved.id] = info }
      }
    }
    let infos = byID.values.sorted {
      if $0.updatedAt != $1.updatedAt {
        return ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast)
      }
      return $0.sessionID < $1.sessionID
    }
    for info in infos where !snapshot.folders.contains(where: { $0.cwd == info.cwd }) {
      snapshot.folders.append(
        .init(
          cwd: info.cwd,
          name: AgentProject.defaultName(forWorkingDirectory: info.cwd) ?? info.cwd))
    }
    return .object([
      "sessions": .array(infos.map(\.json)),
      "_meta": .object([
        "pmai": .object([
          "folders": .array(snapshot.folders.map(\.json)), "canManageSessions": .bool(true),
          "canOrganizeSessions": .bool(snapshot.canOrganizeSessions == true),
          "canMoveSessions": .bool(snapshot.canMoveSessions == true),
        ])
      ])
    ])
  }

  private func lease(_ id: String) throws -> ACPFileLock? {
    guard let sessionDirectory else { return nil }
    try ACPStateFiles.createDirectory(sessionDirectory)
    return try ACPFileLock(url: sessionDirectory.appendingPathComponent(id + ".lock"))
  }

  private func save(_ session: SavedSession) async throws {
    var checkpoint = session
    let title = session.displayTitle
    checkpoint.title = title
    if let workspace {
      try await workspace.save(
        .init(
          info: .init(
            sessionID: session.id, cwd: session.workingDirectory.path,
            title: title, updatedAt: session.updatedAt),
          agent: session.definition ?? agent, transcript: session.transcript,
          createdAt: session.createdAt ?? Date(),
          providerSessionID: session.providerSessionID ?? session.id, subagents: checkpoint.subagents))
      checkpoint.indexed = true
    }
    if let sessionDirectory {
      try ACPStateFiles.write(
        checkpoint, to: sessionDirectory.appendingPathComponent(session.id + ".json"))
    }
  }

  private func newSession(params: JSONValue?) async throws -> JSONValue {
    let cwd = incognito ? FileManager.default.temporaryDirectory : try directory(params: params)
    let id = UUID().uuidString.lowercased()
    let saved = SavedSession(
      id: id, agentID: agent.id, workingDirectory: cwd,
      transcript: AgentChat.initialHistory(for: agent), title: AgentChat.placeholderTitle,
      createdAt: Date(), updatedAt: Date())
    let lock = try lease(id)
    try await save(saved)
    guard connected else { throw JSONRPCTransportError.closed }
    sessions[id] = Session(saved: saved, lease: lock)
    await prepareSessionRoot(id)
    let options = await configurationOptions(for: agent)
    await messageSnapshot(session: id)
    return .object(["sessionId": .string(id), "configOptions": .array(options.map(\.json))])
  }

  private func manageSession(params: JSONValue?, forkInWorktree: Bool = false) async throws -> JSONValue {
    let title = params?.objectValue?["title"]
    let action: ACPSessionAction
    if forkInWorktree {
      action = .fork
    } else if let value = params?.objectValue?["action"] {
      guard let raw = value.stringValue, let parsed = ACPSessionAction(rawValue: raw) else {
        throw JSONRPCError.invalidParams("Unknown conversation action")
      }
      action = parsed
    } else {
      guard let title else { throw JSONRPCError.invalidParams("Provide a nonempty title, or null to delete") }
      action = title == .null ? .delete : .rename
    }
    if action == .rename, title?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
      throw JSONRPCError.invalidParams("Provide a nonempty title")
    }
    let destination: URL?
    if action == .move || forkInWorktree {
      destination = try directory(params: .object([
        "cwd": params?.objectValue?["destinationCwd"] ?? .null,
      ]))
    } else { destination = nil }
    let id = params?.objectValue?["sessionId"]?.stringValue ?? ""
    let wasLoaded = sessions[id] != nil
    guard sessions[id]?.busy != true else { throw JSONRPCError.invalidParams("Session is busy") }
    _ = try await loadSession(params: params, replay: false)
    sessions[id]?.busy = true
    defer {
      if wasLoaded { sessions[id]?.busy = false } else { sessions.removeValue(forKey: id) }
    }
    guard var saved = sessions[id]?.saved else {
      throw JSONRPCError.invalidParams("Unknown session")
    }
    if action == .move, let destination {
      guard let workspace else { throw JSONRPCError.methodNotFound(ACP.Method.sessionManage) }
      guard sessions[id]?.children.isEmpty != false else {
        throw JSONRPCError.invalidParams("Stop running subagents before moving this conversation")
      }
      let source = saved.workingDirectory
      // Write the checkpoint first, while holding the session lease. A failed
      // repository move restores it, leaving the original session usable.
      saved.workingDirectory = destination
      if let file = sessionDirectory?.appendingPathComponent(id + ".json") {
        try ACPStateFiles.write(saved, to: file)
      }
      let result: ACPSessionInfo
      do {
        result = try await workspace.move(sessionID: id, cwd: source.path, destinationCwd: destination.path)
      } catch {
        saved.workingDirectory = source
        if let file = sessionDirectory?.appendingPathComponent(id + ".json") {
          try ACPStateFiles.write(saved, to: file)
        }
        throw error
      }
      // Reopening in the destination must create a fresh runtime for its tools
      // and working directory instead of retaining the source's live session.
      sessions.removeValue(forKey: id)
      return result.json
    }
    if action != .rename && action != .delete {
      guard let workspace else { throw JSONRPCError.methodNotFound(ACP.Method.sessionManage) }
      let forkCwd = destination ?? saved.workingDirectory
      if forkInWorktree {
        #if !os(iOS)
        let git = LocalGitWorkspace(directory: saved.workingDirectory)
        let repository = try await Task.detached { try git.repository() }.value
        guard repository?.worktrees.contains(where: {
          $0.canBrowse && URL(fileURLWithPath: $0.path, isDirectory: true).resolvingSymlinksInPath() == forkCwd
        }) == true else { throw JSONRPCError.invalidParams("Choose a worktree of this repository.") }
        try authorize()
        #else
        throw JSONRPCError.methodNotFound(ACP.Method.sessionForkWorkspace)
        #endif
      }
      // The workspace omits untouched placeholders, but ACP can still fork an open one.
      if action == .fork, let chatID = UUID(uuidString: id),
        AgentChat.isDisposable(
          title: saved.title ?? AgentChat.placeholderTitle,
          hasConversation: saved.transcript.contains { $0.role != .system },
          isBusy: false, isKept: false),
        try await workspace.load(sessionID: id, cwd: saved.workingDirectory.path) == nil
      {
        let fork = AgentChat(
          id: chatID, title: saved.title ?? AgentChat.placeholderTitle,
          primaryAgent: saved.definition ?? agent,
          messages: saved.transcript, subagents: saved.subagents ?? []
        ).forked()
        let info = ACPSessionInfo(
          sessionID: fork.id.uuidString.lowercased(), cwd: forkCwd.path,
          title: fork.displayTitle, updatedAt: fork.updatedAt, fork: fork.fork)
        try await workspace.save(.init(
          info: info, agent: fork.primaryAgent, transcript: fork.messages, createdAt: fork.createdAt,
          providerSessionID: fork.sessionID, subagents: fork.subagents))
        return info.json
      }
      if action == .fork {
        return try await workspace.fork(sessionID: id, cwd: saved.workingDirectory.path, destinationCwd: forkCwd.path).json
      }
      return try await workspace.organize(sessionID: id, cwd: saved.workingDirectory.path, action: action).json
    }
    if action == .delete {
      if let file = sessionDirectory?.appendingPathComponent(id + ".json"),
        FileManager.default.fileExists(atPath: file.path)
      {
        try FileManager.default.removeItem(at: file)
      }
      try await workspace?.delete(sessionID: id, cwd: saved.workingDirectory.path)
      sessions.removeValue(forKey: id)
    } else {
      saved.title = title?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
      saved.updatedAt = Date()
      try await save(saved)
      sessions[id]?.saved = saved
    }
    return .object([:])
  }

  private func loadSession(params: JSONValue?, replay: Bool = true) async throws -> JSONValue {
    guard let id = params?.objectValue?["sessionId"]?.stringValue,
      let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id
    else {
      throw JSONRPCError.invalidParams("Unknown sessionId")
    }
    let cwd = try directory(params: params)
    guard loadingSessions.insert(id).inserted else {
      throw JSONRPCError.invalidParams("Session is busy")
    }
    defer { loadingSessions.remove(id) }
    if sessions[id] == nil, let localREPL, wantsLocalREPL {
      if let previous = localChats[id], previous != cwd {
        throw JSONRPCError.invalidParams("Session working directory differs")
      }
      localChatReaders.removeValue(forKey: id)?.cancel()
      var fields: [String: JSONValue] = ["sessionId": .string(id), "cwd": .string(cwd.path)]
      let initial = try await localREPL("read", .object(fields))
      if let cursor = initial.objectValue?["cursor"]?.intValue {
        guard connected else { throw JSONRPCTransportError.closed }
        try authorize()
        localChats[id] = cwd
        await forwardLocalREPL(initial, session: id)
        fields["cursor"] = .integer(cursor)
        localChatReaders[id] = Task { [weak self, fields] in
          var fields = fields
          do {
            while !Task.isCancelled {
              let result = try await localREPL("read", .object(fields))
              guard let cursor = result.objectValue?["cursor"]?.intValue else { break }
              try Task.checkCancellation()
              await self?.forwardLocalREPL(result, session: id)
              fields["cursor"] = .integer(cursor)
            }
          } catch {}
          if !Task.isCancelled { await self?.localREPLEnded(id) }
        }
        return .object([:])
      }
      localChats[id] = nil
    }
    if sessions[id] == nil {
      let lock = try lease(id)
      let file = sessionDirectory?.appendingPathComponent(id + ".json")
      let checkpoint = file.flatMap { try? Data(contentsOf: $0) }
        .flatMap { try? JSONDecoder().decode(SavedSession.self, from: $0) }
      var restored: SavedSession?
      if let conversation = try await workspace?.load(sessionID: id, cwd: cwd.path) {
        let lastTurn = checkpoint.flatMap { saved -> SavedTurn? in
          guard let turn = saved.lastTurn,
            turn.matches(conversation.transcript, previous: saved.transcript)
          else { return nil }
          return turn
        }
        let replyFailure = checkpoint.flatMap { saved -> SavedReplyFailure? in
          guard let failure = saved.replyFailure,
            let previous = saved.transcript.lastIndex(where: { $0.id == failure.promptID }),
            let current = conversation.transcript.lastIndex(where: { $0.id == failure.promptID }),
            saved.transcript[previous...] == conversation.transcript[current...]
          else { return nil }
          return failure
        }
        restored = SavedSession(
          id: id, agentID: agent.id, workingDirectory: cwd,
          transcript: conversation.transcript, promptInFlight: checkpoint?.promptInFlight,
          lastTurn: lastTurn, replyFailure: replyFailure,
          title: conversation.info.title, createdAt: conversation.createdAt,
          updatedAt: conversation.info.updatedAt, definition: conversation.agent,
          toolInputs: checkpoint?.toolInputs, toolTimings: checkpoint?.toolTimings, reviewTools: checkpoint?.reviewTools,
          toolsEnabled: checkpoint?.toolsEnabled,
          providerSessionID: conversation.providerSessionID, subagents: conversation.subagents)
      } else {
        restored = checkpoint
      }
      guard var saved = restored, saved.id == id, saved.agentID == agent.id,
        saved.workingDirectory == cwd
      else {
        throw JSONRPCError.invalidParams("Session does not belong to this agent and workspace")
      }
      saved.title = saved.title ?? saved.transcript.first(where: { $0.role == .user })
        .flatMap { AgentChat.derivedTitle(from: $0.text) }
      if saved.promptInFlight == true {
        saved.transcript.append(.assistant(Self.interruptedPromptNotice))
        saved.promptInFlight = false
        if let turn = saved.lastTurn {
          saved.lastTurn = SavedTurn(promptID: turn.promptID, outcome: .interrupted)
        }
        saved.replyFailure = nil
        try await save(saved)
      }
      guard connected else { throw JSONRPCTransportError.closed }
      sessions[id] = Session(saved: saved, lease: lock)
      await prepareSessionRoot(id)
    }
    guard let session = sessions[id], session.saved.workingDirectory == cwd else {
      throw JSONRPCError.invalidParams("Session working directory differs")
    }
    if !replay { return .object([:]) }
    if !wantsLocalREPL {
      for message in session.saved.transcript {
        switch message.role {
        case .user:
          await userMessage(message, session: id, remember: false)
        case .assistant:
          if !message.text.isEmpty {
            await update(session: id, kind: .agentMessageChunk, text: message.text, remember: false)
          }
          for call in message.toolCalls { await toolUpdate(session: id, call: call, remember: false) }
        case .tool:
          for result in message.toolResults { await toolFinished(session: id, result: result, remember: false) }
        default: break
        }
      }
    }
    await messageSnapshot(session: id)
    for update in sessions[id]?.liveUpdates ?? [] { await sendUpdate(session: id, update: update) }
    await sessionState(id)
    await replayReplyFailure(id)
    let options = await configurationOptions(
      for: session.saved.definition ?? agent, toolsEnabled: session.saved.toolsEnabled ?? true,
      reviewTools: session.saved.reviewTools ?? false)
    return .object(["configOptions": .array(options.map(\.json))])
  }

  private func forwardLocalREPL(_ result: JSONValue, session id: String) async {
    guard connected, (try? authorize()) != nil else { return }
    for update in result.objectValue?["updates"]?.arrayValue ?? [] {
      await sendUpdate(session: id, update: update)
    }
  }

  private func localREPLEnded(_ id: String) async {
    guard localChats.removeValue(forKey: id) != nil else { return }
    localChatReaders[id] = nil
    await peer?.close()
  }

  private func sendLocalREPLInput(params: JSONValue?) async throws -> JSONValue {
    guard let localREPL, var fields = params?.objectValue,
      let id = fields["sessionId"]?.stringValue, let cwd = localChats[id],
      canAccess(cwd), fields["text"]?.stringValue != nil else {
      throw JSONRPCError.invalidParams("The live REPL chat is unavailable")
    }
    fields["cwd"] = .string(cwd.path)
    return try await localREPL("input", .object(fields))
  }

  /// Removes the selected transcript entry and all later entries, leaving the
  /// agent's configured system/developer context and workspace unchanged.
  private func rewindSession(params: JSONValue?) async throws -> JSONValue {
    guard let fields = params?.objectValue, let id = fields["sessionId"]?.stringValue,
      var saved = sessions[id]?.saved
    else { throw JSONRPCError.invalidParams("Unknown session") }
    guard sessions[id]?.busy != true, sessions[id]?.voiceBusy != true,
      !loadingSessions.contains(id) else {
      throw JSONRPCError.invalidParams("A prompt is already running in this session")
    }
    let boundary = fields["messageId"]?.stringValue
    let end: Int
    if let boundary {
      guard let index = saved.transcript.firstIndex(where: { $0.id == boundary || boundary.hasPrefix($0.id + "/") }) else {
        throw JSONRPCError.invalidParams("This message is no longer in the conversation")
      }
      end = index
    } else {
      // A reset starts from the agent's initial instructions, not a blank
      // transcript, matching local PocketMai's "Reset Chat From Here" action.
      end = saved.transcript.prefix {
        $0.role == .system || $0.role == .developer
      }.count
    }
    saved.transcript = Array(saved.transcript.prefix(end))
    saved.promptInFlight = false
    saved.lastTurn = nil
    saved.replyFailure = nil
    saved.updatedAt = Date()
    do {
      sessions[id]?.busy = true
      defer { sessions[id]?.busy = false }
      try await save(saved)
      sessions[id]?.saved = saved
      await messageSnapshot(session: id)
    }
    await sessionState(id)
    return .object([:])
  }

  private func editMessage(params: JSONValue?) async throws -> JSONValue {
    guard let fields = params?.objectValue, let id = fields["sessionId"]?.stringValue,
      let messageID = fields["messageId"]?.stringValue, let text = fields["text"],
      text == .null || text.stringValue != nil, var saved = sessions[id]?.saved else {
      throw JSONRPCError.invalidParams("Provide a session, message ID and replacement text or null")
    }
    guard sessions[id]?.busy != true, sessions[id]?.voiceBusy != true,
      !loadingSessions.contains(id) else {
      throw JSONRPCError.invalidParams("A prompt is already running in this session")
    }
    var transcript = AgentTranscript(messages: saved.transcript)
    guard let index = transcript.index(ofMessageID: messageID),
      transcript[index].role == .user || transcript[index].role == .assistant else {
      throw JSONRPCError.invalidParams("This message is no longer editable")
    }
    if let replacement = text.stringValue {
      guard !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw JSONRPCError.invalidParams("Enter nonempty replacement text")
      }
      try transcript.editMessage(at: index, text: replacement)
    } else {
      try transcript.removeMessage(at: index)
    }
    saved.transcript = transcript.messages
    saved.lastTurn = nil
    saved.replyFailure = nil
    saved.updatedAt = Date()
    do {
      sessions[id]?.busy = true
      defer { sessions[id]?.busy = false }
      try await save(saved)
      sessions[id]?.saved = saved
      await messageSnapshot(session: id)
    }
    await sessionState(id)
    return .object([:])
  }

  private func rateMessage(params: JSONValue?) async throws -> JSONValue {
    guard let fields = params?.objectValue, let id = fields["sessionId"]?.stringValue,
      let messageID = fields["messageId"]?.stringValue, let value = fields["rating"],
      var saved = sessions[id]?.saved else {
      throw JSONRPCError.invalidParams("Provide a session, message ID, and rating")
    }
    let rating = value.stringValue.flatMap(MessageRating.init(rawValue:))
    guard rating != nil || value == .null else {
      throw JSONRPCError.invalidParams("Use good, bad, or null to clear a rating")
    }
    guard sessions[id]?.busy != true, sessions[id]?.voiceBusy != true, !loadingSessions.contains(id) else {
      throw JSONRPCError.invalidParams("Wait for the current response before rating messages")
    }
    guard let index = saved.transcript.firstIndex(where: { $0.id == messageID }),
      saved.transcript[index].role == .assistant, saved.transcript[index].toolCalls.isEmpty,
      !saved.transcript[index].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw JSONRPCError.invalidParams("Choose a completed assistant reply")
    }
    sessions[id]?.busy = true
    defer { sessions[id]?.busy = false }
    saved.transcript[index].rating = rating
    try await save(saved)
    sessions[id]?.saved.transcript = saved.transcript
    await messageSnapshot(session: id)
    return .object([:])
  }

  private func setMessagePinned(params: JSONValue?) async throws -> JSONValue {
    guard let fields = params?.objectValue, let id = fields["sessionId"]?.stringValue,
      let messageID = fields["messageId"]?.stringValue, let pinned = fields["pinned"]?.boolValue,
      var saved = sessions[id]?.saved else {
      throw JSONRPCError.invalidParams("Provide a session, message ID, and pin state")
    }
    guard sessions[id]?.busy != true, sessions[id]?.voiceBusy != true, !loadingSessions.contains(id) else {
      throw JSONRPCError.invalidParams("Wait for the current response before changing pins")
    }
    guard let message = saved.transcript.first(where: { $0.id == messageID }),
      message.role == .user || message.role == .assistant else {
      throw JSONRPCError.invalidParams("This message cannot be pinned")
    }
    sessions[id]?.busy = true
    defer { sessions[id]?.busy = false }
    if message.isPinned != pinned {
      saved.transcript.setMessagePinned(pinned, id: messageID)
      try await save(saved)
      sessions[id]?.saved.transcript = saved.transcript
    }
    await messageSnapshot(session: id)
    return .object([:])
  }

  private func agentProfiles(params: JSONValue?) async throws -> JSONValue {
    guard var document = profileDocument,
      let fields = params?.objectValue, let id = fields["sessionId"]?.stringValue,
      var saved = sessions[id]?.saved else {
      throw JSONRPCError.invalidParams("Agent profiles are unavailable on this host")
    }
    guard !editingProfiles, sessions[id]?.busy != true, !loadingSessions.contains(id) else {
      throw JSONRPCError.invalidParams("Session is busy")
    }
    editingProfiles = true
    sessions[id]?.busy = true
    defer { editingProfiles = false; sessions[id]?.busy = false }
    let action = fields["action"]?.stringValue ?? "list"
    if action == "list" {
      document = try ConfigurationDocument(url: document.url, initialData: document.configuration.encoded())
      profileDocument = document
    } else if action == "instructions" {
      var definition = saved.definition ?? agent
      guard fields["agentId"]?.stringValue == definition.id,
        fields["previous"]?.stringValue == definition.instructions,
        let instructions = fields["instructions"]?.stringValue else {
        throw JSONRPCError.invalidParams("The agent or prompt changed. Reopen chat settings.")
      }
      definition.instructions = instructions
      definition.systemPrompt = nil
      let history = saved.transcript.drop(while: { $0.role == .system || $0.role == .developer })
      saved.transcript = AgentChat.initialHistory(for: definition) + history
      saved.definition = definition
      saved.updatedAt = Date()
      try await save(saved)
      sessions[id]?.saved = saved
    } else {
      let previous = document.configuration
      var configuration = previous
      if action == "save" {
        guard let value = fields["agent"] else { throw JSONRPCError.invalidParams("Provide an agent") }
        let definition = try JSONDecoder().decode(AgentDefinition.self, from: JSONEncoder().encode(value))
        guard !definition.id.isEmpty, !definition.id.contains(where: \.isWhitespace),
          !definition.id.contains("::"),
          !definition.id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
          !definition.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw JSONRPCError.invalidParams("Enter an agent name and a valid identifier")
        }
        let exists = configuration.agents.contains { $0.id == definition.id }
        guard exists != (fields["creating"]?.boolValue == true) else {
          throw JSONRPCError.invalidParams(exists ? "An agent with this identifier already exists" : "This agent was removed; reload the editor")
        }
        guard definition.isEnabled else { throw JSONRPCError.invalidParams("Enable the agent before selecting it") }
        configuration.upsertAgent(definition)
        let history = saved.transcript.drop(while: { $0.role == .system || $0.role == .developer })
        saved.transcript = AgentChat.initialHistory(for: definition) + history
        saved.definition = definition
      } else if action == "delete", let removed = fields["agentId"]?.stringValue {
        guard configuration.agents.filter({ $0.isEnabled && $0.id != removed }).count > 0 else {
          throw JSONRPCError.invalidParams("Keep at least one enabled agent")
        }
        guard configuration.removeAgent(removed) else { throw JSONRPCError.invalidParams("Unknown agent") }
      } else { throw JSONRPCError.invalidParams("Unknown profile action") }
      try document.save(configuration)
      profileDocument = document
      // Only definitions affected by this edit are replaced in the runtime.
      for removed in previous.agents where !configuration.agents.contains(where: { $0.id == removed.id }) {
        await runtime.unregister(agentID: removed.id)
      }
      for definition in configuration.agents where !previous.agents.contains(definition) {
        try await runtime.register(agent: definition, replacingExisting: true)
      }
      await runtime.configureTaskAgents(configuration.taskAgents)
      if action == "save" {
        saved.updatedAt = Date()
        try await save(saved)
        sessions[id]?.saved = saved
      }
    }
    let snapshot = ACPAgentProfiles(agents: document.configuration.agents, current: saved.definition ?? agent,
      canEditSessionInstructions: true)
    let options = await configurationOptions(for: snapshot.current,
      toolsEnabled: saved.toolsEnabled ?? true, reviewTools: saved.reviewTools ?? false)
    return .object([
      "profiles": try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(snapshot)),
      "configOptions": .array(options.map(\.json)),
    ])
  }

  private func configurationOptions(
    for definition: AgentDefinition, toolsEnabled: Bool = true, reviewTools: Bool = false
  ) async -> [RemoteSessionOption] {
    let providers = await runtime.availableProviders()
    let displayNameCounts = Dictionary(grouping: providers, by: \.displayName).mapValues(\.count)
    var providerChoices = providers.map { provider in
      let name = provider.displayName
      // Several configured connections commonly share the factory's generic
      // label (for example, "OpenAI-compatible"). Include the configured ID
      // in that case so remote clients can tell those connections apart.
      let label = displayNameCounts[name, default: 0] > 1
        ? "\(provider.id.rawValue) · \(name)"
        : name
      return RemoteSessionOption.Choice(provider.id.rawValue, label)
    }
    if !providerChoices.contains(where: { $0.id == definition.provider.rawValue }) {
      providerChoices.append(.init(definition.provider.rawValue, definition.provider.rawValue))
    }
    if modelCatalogs[definition.provider] == nil,
      let models = try? await runtime.availableModels(provider: definition.provider)
    {
      modelCatalogs[definition.provider] = models
    }
    var models = (modelCatalogs[definition.provider] ?? []).map {
      RemoteSessionOption.Choice($0.id, $0.displayName)
    }
    for model in [
      providers.first(where: { $0.id == definition.provider })?.defaultModel, definition.model,
    ].compactMap({ $0 })
    where !models.contains(where: { $0.id == model }) {
      models.append(.init(model, model.isEmpty ? "Provider default" : model))
    }
    let effort = definition.options.reasoningEffort ?? "default"
    var efforts = [RemoteSessionOption.Choice("default", "Provider default")] + ReasoningEffort.allCases.map {
      RemoteSessionOption.Choice($0.rawValue, $0.displayName)
    }
    if !efforts.contains(where: { $0.id == effort }) { efforts.append(.init(effort, effort)) }
    var inferenceOptions: [RemoteSessionOption] = [
      .init(
        id: "provider", name: "Provider", category: "_provider",
        currentValue: .string(definition.provider.rawValue), choices: providerChoices),
      .init(
        id: "model", name: "Model", category: "model", currentValue: .string(definition.model),
        choices: models),
      .init(
        id: "reasoning", name: "Reasoning", category: "thought_level",
        currentValue: .string(effort), choices: efforts)
    ]
    let supportsBudget = providers.first { $0.id == definition.provider }?.capabilities.contains(.thinkingBudget) == true
    if supportsBudget || definition.options.thinkingBudget != nil {
      let current = definition.options.thinkingBudget.map(String.init) ?? "default"
      var choices = [RemoteSessionOption.Choice("default", "Provider default"), .init("0", "Off")]
      var counts = [1024, 4096, 8192, 16384]
      if let count = definition.options.thinkingBudget, count > 0, !counts.contains(count) {
        counts.append(count)
      }
      choices += counts.sorted().map { .init(String($0), "\($0) tokens") }
      inferenceOptions.append(.init(
        id: "thinking_budget", name: "Thinking budget", category: "_thinking_budget",
        description: supportsBudget ? "Zero requests thinking off. Clear to use the provider default."
          : "This provider ignores positive budgets. Reset to clear the saved value.",
        currentValue: .string(current), choices: choices))
    }
    if incognito { return inferenceOptions }
    let definitions = await runtime.availableTools()
    let groups = await runtime.availableToolGroups()
    let modes = definition.toolModes(in: groups, usage: await runtime.toolUsageSnapshot())
    var groupNamesByTool: [String: String] = [:]
    for group in groups.sorted(by: { $0.catalogID < $1.catalogID }) {
      for name in group.toolNames where groupNamesByTool[name] == nil {
        groupNamesByTool[name] = group.displayName
      }
    }
    let toolOptions = definitions.map { tool in
      return RemoteSessionOption(
        id: Self.toolOptionPrefix + tool.name, name: tool.name,
        category: "tools/\(groupNamesByTool[tool.name] ?? "Other")",
        description: tool.description,
        currentValue: .bool(toolsEnabled && modes[tool.name, default: .disabled] != .disabled))
    }
    let assignments = await runtime.taskAgentAssignments()
    var agentChoices = await runtime.availableAgents(includingDisabled: false).map { agent in
      let group: String
      if ["main", "plan", "bare"].contains(agent.id) { group = "Conversation agents" }
      else if [assignments.voice, assignments.voiceover].contains(agent.id) { group = "Voice agents" }
      else if AgentTask.allCases.contains(where: { assignments[$0] == agent.id }) { group = "Task agents" }
      else { group = "Your agents" }
      return RemoteSessionOption.Choice(agent.id, agent.displayName, group: group)
    }
    let order = ["Conversation agents", "Your agents", "Voice agents", "Task agents"]
    agentChoices.sort {
      let lhs = order.firstIndex(of: $0.group ?? "") ?? order.count
      let rhs = order.firstIndex(of: $1.group ?? "") ?? order.count
      if lhs != rhs { return lhs < rhs }
      let presets = ["main", "plan", "bare"]
      if lhs == 0 { return (presets.firstIndex(of: $0.id) ?? 3) < (presets.firstIndex(of: $1.id) ?? 3) }
      return $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
    if !agentChoices.contains(where: { $0.id == definition.id }) {
      agentChoices.append(.init(definition.id, definition.displayName, group: "This conversation"))
    }
    return inferenceOptions + [
      .init(id: "agent", name: "Agent", category: "agent",
        currentValue: .string(definition.id), choices: agentChoices),
      .init(
        id: "tools.review", name: "Review Tool Calls", category: "permissions",
        currentValue: .bool(reviewTools)),
      .init(
        id: Self.toolsEnabledOptionID, name: "Enable Tools", category: "tools",
        currentValue: .bool(toolsEnabled)),
    ] + toolOptions
  }

  private func setConfigurationOption(params: JSONValue?) async throws -> JSONValue {
    guard let fields = params?.objectValue, let id = fields["sessionId"]?.stringValue,
      let key = fields["configId"]?.stringValue, let value = fields["value"],
      var saved = sessions[id]?.saved
    else { throw JSONRPCError.invalidParams("Unknown session or setting") }
    if incognito, !["provider", "model", "reasoning", "thinking_budget"].contains(key) {
      throw JSONRPCError.invalidParams("Only inference settings are available in incognito chat")
    }
    if key == "tools.review" {
      guard let review = value.boolValue else { throw JSONRPCError.invalidParams("Use a boolean for tool review") }
      sessions[id]?.saved.reviewTools = review
      yoloSessionIDs.remove(id)
      if let saved = sessions[id]?.saved { try await save(saved) }
      let options = await configurationOptions(
        for: sessions[id]?.saved.definition ?? agent,
        toolsEnabled: sessions[id]?.saved.toolsEnabled ?? true, reviewTools: review)
      return .object(["configOptions": .array(options.map(\.json))])
    }
    guard sessions[id]?.busy != true, !loadingSessions.contains(id) else {
      throw JSONRPCError.invalidParams("Session is busy")
    }
    sessions[id]?.busy = true
    defer { sessions[id]?.busy = false }
    var definition = saved.definition ?? agent
    let toolsEnabled = saved.toolsEnabled ?? true
    let available = await configurationOptions(for: definition, toolsEnabled: toolsEnabled, reviewTools: saved.reviewTools ?? false)
    guard available.first(where: { $0.id == key })?.accepts(value) == true else {
      throw JSONRPCError.invalidParams("Choose an available setting")
    }
    switch key {
    case "agent":
      guard let value = value.stringValue,
        let selected = await runtime.availableAgents(includingDisabled: false).first(where: { $0.id == value })
      else { throw JSONRPCError.invalidParams("Choose an available agent") }
      definition = selected
      let history = saved.transcript.drop(while: { $0.role == .system || $0.role == .developer })
      saved.transcript = AgentChat.initialHistory(for: selected) + history
    case "provider":
      guard let value = value.stringValue else {
        throw JSONRPCError.invalidParams("Choose an available setting")
      }
      if definition.provider.rawValue != value {
        guard
          let provider = await runtime.availableProviders().first(where: { $0.id.rawValue == value }
          )
        else {
          throw JSONRPCError.invalidParams("Provider is unavailable")
        }
        definition.provider = provider.id
        if modelCatalogs[provider.id] == nil {
          modelCatalogs[provider.id] = try? await runtime.availableModels(provider: provider.id)
        }
        definition.model = provider.defaultModel ?? modelCatalogs[provider.id]?.first?.id ?? ""
      }
    case "model":
      guard let value = value.stringValue else {
        throw JSONRPCError.invalidParams("Choose an available setting")
      }
      definition.model = value
    case "reasoning":
      guard let value = value.stringValue else {
        throw JSONRPCError.invalidParams("Choose an available setting")
      }
      definition.options.reasoningEffort = value == "default" ? nil : value
    case "thinking_budget":
      guard let text = value.stringValue, let tokens = ThinkingBudgetSupport.parse(text) else {
        throw JSONRPCError.invalidParams("Enter a token count or default")
      }
      definition.options.thinkingBudget = tokens < 0 ? nil : tokens
    case Self.toolsEnabledOptionID:
      guard let enabled = value.boolValue else {
        throw JSONRPCError.invalidParams("Choose an available setting")
      }
      saved.toolsEnabled = enabled
    case let key where key.hasPrefix(Self.toolOptionPrefix):
      guard let enabled = value.boolValue else {
        throw JSONRPCError.invalidParams("Choose an available setting")
      }
      let name = String(key.dropFirst(Self.toolOptionPrefix.count))
      guard (await runtime.availableTools()).contains(where: { $0.name == name }) else {
        throw JSONRPCError.invalidParams("Choose an available tool")
      }
      definition.setToolMode(enabled ? .direct : .disabled, for: name)
    default: throw JSONRPCError.invalidParams("Unknown setting")
    }
    let options = await configurationOptions(
      for: definition, toolsEnabled: saved.toolsEnabled ?? true, reviewTools: saved.reviewTools ?? false)
    guard connected, sessions[id] != nil else { throw JSONRPCTransportError.closed }
    saved.definition = definition
    saved.updatedAt = Date()
    try await save(saved)
    sessions[id]?.saved = saved
    let json = JSONValue.array(options.map(\.json))
    try peer?.notify(
      ACP.Method.sessionUpdate,
      params: .object([
        "sessionId": .string(id),
        "update": .object([
          "sessionUpdate": .string("config_option_update"), "configOptions": json,
        ]),
      ]))
    return .object(["configOptions": json])
  }

  private func inject(params: JSONValue?) async throws -> JSONValue {
    guard let fields = params?.objectValue, let id = fields["sessionId"]?.stringValue,
      let text = fields["text"]?.stringValue,
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      sessions[id]?.busy == true, let pid = sessions[id]?.processes.last
    else { throw JSONRPCError.invalidParams("The agent is no longer running; send a new prompt") }
    var message = AgentMessage.user(text)
    if let value = fields["clientMessageId"] {
      guard let key = value.stringValue.flatMap(UUID.init(uuidString:))?.uuidString else {
        throw JSONRPCError.invalidParams("Invalid client message ID")
      }
      if sessions[id]?.saved.transcript.contains(where: { $0.id == key }) == true ||
        sessions[id]?.liveUpdates.contains(where: { $0.objectValue?["messageId"]?.stringValue == key }) == true {
        return .object([:])
      }
      guard sessions[id]?.injecting.insert(key).inserted == true else {
        throw JSONRPCError.invalidParams("Message submission in progress")
      }
      message.id = key
    }
    defer { sessions[id]?.injecting.remove(message.id) }
    guard await runtime.supervisor.postIfRunning(message, to: pid) != nil else {
      throw JSONRPCError.invalidParams("The agent is no longer running; send a new prompt")
    }
    await userMessage(message, session: id, remember: true)
    return .object([:])
  }

  private func userMessage(_ message: AgentMessage, session id: String, remember: Bool) async {
    await sendUpdate(session: id, update: .object([
      "sessionUpdate": .string(ACP.Update.userMessageChunk.rawValue),
      "messageId": .string(message.id), "content": ACP.ContentBlock.text(message.text).json,
    ]), remember: remember)
  }

  private func sessionState(_ id: String) async {
    let running = sessions[id]?.busy == true
    if !running { sessions[id]?.modelRetry = nil }
    let saved = sessions[id]?.saved
    let replyError: String? = running ? nil : saved?.replyFailure?.message
    let retryPromptID: String? = running ? nil : saved?.retryPromptID
    await sendUpdate(session: id, update: .object([
      "sessionUpdate": .string("_pmai/session_state"),
      "running": .bool(running), "retry": sessions[id]?.modelRetry ?? .null,
      "lastTurn": saved?.lastTurn?.json ?? .null,
      "replyError": replyError.map(JSONValue.string) ?? .null,
      "retryPromptId": retryPromptID.map(JSONValue.string) ?? .null,
    ]))
  }

  private func replayReplyFailure(_ id: String) async {
    guard let session = sessions[id], !session.busy, let failure = session.saved.replyFailure else { return }
    // Older ACP clients display the failure as a message chunk.
    await sendUpdate(session: id, update: .object([
      "sessionUpdate": .string(ACP.Update.agentMessageChunk.rawValue),
      "content": ACP.ContentBlock.text(failure.message).json,
      "_meta": .object(["pmai": .object([
        "replyError": .bool(true), "retryPromptId": session.saved.retryPromptID.map(JSONValue.string) ?? .null,
      ])]),
    ]))
  }

  private func sessionRequest(_ id: String) async throws -> AgentRequest {
    guard let saved = sessions[id]?.saved else { throw JSONRPCTransportError.closed }
    let agent = saved.definition ?? self.agent
    let toolsEnabled = saved.toolsEnabled != false
    return AgentRequest(
      agentID: agent.id,
      provider: agent.provider,
      model: agent.model,
      messages: saved.transcript,
      systemContext: agent.systemContext,
      toolNames: agent.toolNames,
      toolGroupNames: agent.toolGroupNames,
      subagentNames: agent.subagentNames,
      toolChoice: toolsEnabled ? agent.toolChoice : .none,
      responseFormat: agent.responseFormat,
      options: agent.options,
      limits: agent.limits,
      stream: true,
      toolCallingStrategy: toolsEnabled ? agent.toolCallingStrategy : .off,
      useToolProxy: toolsEnabled && agent.useToolProxy,
      proxyExposedTools: toolsEnabled ? agent.proxyExposedTools : nil,
      toolPolicy: toolsEnabled ? agent.toolPolicy : .init(),
      toolDelegation: toolsEnabled ? agent.toolDelegation : .inline,
      retry: agent.retry, autocompact: agent.autocompact, context: agent.context,
      sessionID: saved.providerSessionID ?? id)

  }

  private func prepareSessionRoot(_ id: String) async {
    let root = await runtime.allocateProcess(agentID: sessions[id]?.saved.definition?.id ?? agent.id)
    sessions[id]?.processes = [root]
    if let records = sessions[id]?.saved.subagents {
      await runtime.restoreConversations(records, under: root, sessionID: id)
    }
    await runtime.supervisor.complete(root)
  }

  /// Explicit user actions, scoped to one loaded conversation. These share
  /// inference settings, approvals and persistence with model-launched children.
  private func sessionAgents(params: JSONValue?) async throws -> JSONValue {
    guard let fields = params?.objectValue, let id = fields["sessionId"]?.stringValue,
      let saved = sessions[id]?.saved, let root = sessions[id]?.processes.first, !loadingSessions.contains(id)
    else { throw JSONRPCError.invalidParams("Unknown session") }
    guard sessions[id]?.busy != true || fields["task"] == nil else {
      throw JSONRPCError.invalidParams("Wait for the current response before starting a subagent")
    }
    if let number = fields["stop"]?.intValue {
      let pid = AgentPID(number)
      guard pid != root, await runtime.supervisor.tree().subtree(of: root).contains(where: { $0.pid == pid }) else {
        throw JSONRPCError.invalidParams("Agent does not belong to this session")
      }
      await runtime.supervisor.stop(pid, reason: "Stopped from pmai")
      sessions[id]?.children[pid]?.cancel()
      _ = try? await sessions[id]?.children[pid]?.value
    }
    if let task = fields["task"]?.stringValue {
      guard !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw JSONRPCError.invalidParams("Enter a task for the subagent")
      }
      #if !os(iOS)
      let activity = try LocalGitWorkspace(directory: saved.workingDirectory)
        .registerRun(agent: saved.definition?.id ?? agent.id, title: task, conversationID: id)
      #endif
      sessions[id]?.busy = true
      defer { sessions[id]?.busy = false }
      var request = try await sessionRequest(id)
      let active = await runtime.supervisor.tree().subtree(of: root).dropFirst().filter { !$0.state.isTerminal }.count
      guard active < request.limits.maxSubagents, request.limits.maxSubagentDepth > 0 else {
        throw JSONRPCError.invalidParams("This chat's subagent limit is reached")
      }
      request.messages = saved.transcript.filter { $0.role == .system || $0.role == .developer } + [.user(task)]
      guard let pid = await runtime.forkConversation(request, parent: root, title: String(task.prefix(80))) else {
        throw JSONRPCError.internalError("The parent conversation closed")
      }
      guard connected, sessions[id] != nil else { throw JSONRPCTransportError.closed }
      if AgentChat.isPlaceholderTitle(saved.title ?? "") {
        sessions[id]?.saved.title = AgentChat.derivedTitle(from: task)
      }
      let scope = AgentExecutionScope(sessionID: id, workingDirectory: saved.workingDirectory)
      let childRequest = request
      let childTask = Task { [runtime] in
        #if !os(iOS)
        defer { withExtendedLifetime(activity) {} }
        #endif
        return try await AgentExecutionScope.$current.withValue(scope) {
          try await runtime.run(childRequest, process: pid)
        }
      }
      sessions[id]?.children[pid] = childTask
      await runtime.supervisor.attach(childTask, to: pid)
      Task { [weak self] in
        // Runtime records failures in the supervisor, including cancellation.
        _ = try? await childTask.value
        await self?.childEnded(session: id, pid: pid)
      }
      try await checkpointAgents(id)
    }
    let records = await runtime.conversationRecords(under: root)
    return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(records))
  }

  /// A voice child has its own turns and history, so it can converse while the
  /// root's keyboard task is running. Audio capture/playback belongs to the client.
  private func voicePrompt(params: JSONValue?) async throws -> JSONValue {
    guard let fields = params?.objectValue, let id = fields["sessionId"]?.stringValue,
      let saved = sessions[id]?.saved, let root = sessions[id]?.processes.first,
      !loadingSessions.contains(id), let text = fields["text"]?.stringValue,
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      let turnID = fields["turnId"]?.stringValue else {
      throw JSONRPCError.invalidParams("Connect to a chat and supply a voice turn")
    }
    guard sessions[id]?.voiceBusy != true else {
      throw JSONRPCError.invalidParams("A voice turn is already running")
    }
    var settings = ConfiguredVoice()
    if let language = fields["language"]?.stringValue { settings.language = language }
    try settings.validate()
    #if !os(iOS)
    let activity = try LocalGitWorkspace(directory: saved.workingDirectory)
      .registerRun(agent: (saved.definition?.id ?? agent.id) + ".voice", title: saved.displayTitle, conversationID: id)
    defer { withExtendedLifetime(activity) {} }
    #endif
    sessions[id]?.voiceBusy = true
    sessions[id]?.voiceTurnID = turnID
    sessions[id]?.voiceCancelled = false
    defer { sessions[id]?.voiceBusy = false; sessions[id]?.voiceTurnID = nil }
    var request = try await sessionRequest(id)
    if sessions[id]?.busy == true, let live = await runtime.conversationRequest(for: root) {
      request.messages = live.messages
    }
    request.messages = AgentTranscriptEditor.answeringUnansweredToolCalls(
      in: request.messages, reason: "voice snapshot while the text conversation continues")
    request = try await runtime.taskRequest(.voice, from: request)
    request.agentID = (saved.definition?.id ?? agent.id) + ".voice"
    request.stream = true
    request.context = .cache
    request.responseFormat = .text
    request.toolNames.formUnion(VoiceAgentTools.names)
    for name in VoiceAgentTools.names { request.toolPolicy.tools[name] = .direct }
    if !request.messages.contains(where: { $0.role == .system && $0.text == VoicePrompt.instructions }) {
      request.messages.append(.system(VoicePrompt.instructions))
    }
    request.messages.append(.system("Voice language: " + settings.languageIdentifier))
    let pid: AgentPID
    let previousPID = sessions[id]?.voicePID
    if let existing = previousPID {
      pid = existing
      request.messages += await runtime.supervisor.drainInbox(pid)
    } else {
      let active = await runtime.supervisor.tree().subtree(of: root).dropFirst().filter { !$0.state.isTerminal }.count
      guard active < request.limits.maxSubagents, request.limits.maxSubagentDepth > 0 else {
        throw JSONRPCError.invalidParams("This chat's subagent limit is reached")
      }
      guard let child = await runtime.forkConversation(request, parent: root, title: "Voice agent") else {
        throw JSONRPCTransportError.closed
      }
      pid = child
      sessions[id]?.voicePID = pid
    }
    guard connected, sessions[id] != nil else {
      await runtime.supervisor.stop(pid, reason: "Chat closed")
      throw JSONRPCTransportError.closed
    }
    let contextCount = request.messages.count
    request.messages += sessions[id]?.voiceHistory ?? []
    request.messages.append(.user(text))
    guard sessions[id]?.voiceCancelled == false else { throw CancellationError() }
    let scope = AgentExecutionScope(sessionID: id, workingDirectory: saved.workingDirectory)
    let voiceRequest = request
    let task = Task { [weak self, runtime] in
      try await AgentExecutionScope.$current.withValue(scope) {
        try await runtime.run(voiceRequest, process: pid) { [weak self] event in
          if case .provider(let context, .textDelta(let delta)) = event, context.pid == pid {
            await self?.sendUpdate(session: id, update: .object([
              "sessionUpdate": .string("_pmai/voice"), "turnId": .string(turnID), "text": .string(delta),
            ]))
          }
        }
      }
    }
    sessions[id]?.children[pid] = task
    if previousPID != nil {
      await runtime.supervisor.attachForNextTurn(task, to: pid)
    } else {
      await runtime.supervisor.attach(task, to: pid)
    }
    defer { sessions[id]?.children[pid] = nil }
    do {
      let result = try await task.value
      sessions[id]?.voiceHistory = Array(result.transcript.dropFirst(contextCount))
      try await checkpointAgents(id)
      return .object(["text": .string(result.response.text), "pid": .integer(pid.rawValue)])
    } catch {
      // Retain interrupted voice turns in the same subagent store as the CLI.
      let transcript = await runtime.supervisor.transcript(pid)
      if transcript.count > contextCount {
        sessions[id]?.voiceHistory = Array(transcript.dropFirst(contextCount))
      }
      try? await checkpointAgents(id)
      throw error
    }
  }

  private func childEnded(session id: String, pid: AgentPID) async {
    sessions[id]?.children[pid] = nil
    do { try await checkpointAgents(id) }
    catch { await update(session: id, kind: .agentMessageChunk, text: "Could not save subagent: \(error.localizedDescription)") }
  }

  private func checkpointAgents(_ id: String) async throws {
    guard let root = sessions[id]?.processes.first else { return }
    let records = await runtime.conversationRecords(under: root)
    sessions[id]?.saved.subagents = records
    if let saved = sessions[id]?.saved { try await save(saved) }
  }

  // Coalesce streaming updates and publish only while another device is watching.
  private func publishTail(_ feed: ACPConversationFeed) async {
    var previous: [JSONValue] = []
    var checkpoint = ""
    while !Task.isCancelled {
      do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
      guard connected, let session = sessions[feed.id], session.busy else { return }
      guard feed.hasReaders else {
        if !checkpoint.isEmpty { feed.clear(); checkpoint = ""; previous = [] }
        continue
      }
      let stamp = ACPConversationFeed.stamp(feed.checkpoint)
      guard !stamp.isEmpty, checkpoint != stamp || previous != session.liveUpdates else { continue }
      let updates = session.liveUpdates.filter {
        $0.objectValue?["sessionUpdate"]?.stringValue != ACP.Update.agentThoughtChunk.rawValue
      }
      do {
        try ACPStateFiles.write(ACPConversationFeed.Tail(checkpoint: stamp, updates: updates), to: feed.live)
        previous = session.liveUpdates
        checkpoint = stamp
      } catch { feed.clear() }
    }
  }

  /// A bounded long poll. No session is loaded into this worker, so a reader
  /// cannot accidentally approve a tool, cancel a turn or checkpoint history.
  private func readConversation(_ params: JSONValue?) async throws -> JSONValue {
    guard let directory = sessionDirectory, let fields = params?.objectValue,
      let id = fields["sessionId"]?.stringValue, UUID(uuidString: id)?.uuidString.lowercased() == id
    else { throw JSONRPCError.invalidParams("Unknown sessionId") }
    let cwd = try self.directory(params: params)
    let feed = ACPConversationFeed(directory: directory, id: id)
    let previous = fields["checkpoint"]?.stringValue
    let cursor = fields["cursor"]?.stringValue
    if let localREPL, previous == nil || previous == "repl" {
      var read: [String: JSONValue] = ["sessionId": .string(id), "cwd": .string(cwd.path)]
      if previous == "repl", let cursor, let number = Int(cursor) { read["cursor"] = .integer(number) }
      let response = try await localREPL("read", .object(read))
      try authorize()
      if let next = response.objectValue?["cursor"]?.intValue {
        return .object(["checkpoint": .string("repl"), "cursor": .string(String(next)),
          "updates": response.objectValue?["updates"] ?? .array([])])
      }
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(12))
    guard FileManager.default.fileExists(atPath: feed.checkpoint.path) else { return .null }
    let interest = try MaiFileLock(url: feed.readers, shared: true)
    defer { withExtendedLifetime(interest) {} }
    while connected {
      try Task.checkCancellation()
      try authorize()
      let stamp = ACPConversationFeed.stamp(feed.checkpoint)
      guard !stamp.isEmpty else { return .null }
      let live = ACPConversationFeed.stamp(feed.live)
      if previous == stamp && cursor == live && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(250))
        continue
      }
      var result: [String: JSONValue] = ["checkpoint": .string(stamp), "cursor": .string(live)]
      if previous != stamp || observedTurn?.id != id || observedTurn?.cwd != cwd || observedTurn?.stamp != stamp {
        let saved = try JSONDecoder().decode(SavedSession.self, from: Data(contentsOf: feed.checkpoint))
        guard saved.id == id, saved.agentID == agent.id, saved.workingDirectory == cwd else {
          throw JSONRPCError.invalidParams("Session does not belong to this agent and workspace")
        }
        if saved.indexed == true, let workspace,
          try await workspace.load(sessionID: id, cwd: cwd.path) == nil {
          throw JSONRPCError.invalidParams("Conversation is no longer available")
        }
        try authorize()
        observedTurn = (id, cwd, stamp, saved.promptInFlight == true, saved.lastTurn?.json ?? .null)
        result["snapshot"] = ACPConversationTranscript.snapshot(saved.transcript,
          toolInputs: saved.toolInputs ?? [:], timings: saved.toolTimings ?? [:], activities: saved.toolActivities ?? [:])
      }
      result["running"] = .bool(observedTurn?.running == true)
      result["lastTurn"] = observedTurn?.last ?? .null
      if observedTurn?.running == true, !live.isEmpty, live != cursor,
        let data = try? Data(contentsOf: feed.live),
        let tail = try? JSONDecoder().decode(ACPConversationFeed.Tail.self, from: data),
        tail.checkpoint == stamp {
        result["tail"] = .array(tail.updates)
      }
      return .object(result)
    }
    throw JSONRPCTransportError.closed
  }

  private func runPrompt(params: JSONValue?, replay: Bool = false) async throws -> JSONValue {
    guard let fields = params?.objectValue, let id = fields["sessionId"]?.stringValue,
      var saved = sessions[id]?.saved else {
      throw JSONRPCError.invalidParams("unknown sessionId")
    }
    guard sessions[id]?.busy != true, !loadingSessions.contains(id) else {
      throw JSONRPCError.invalidParams("A prompt is already running in this session")
    }
    let text: String
    let promptID: String
    if replay {
      guard sessions[id]?.voiceBusy != true else {
        throw JSONRPCError.invalidParams("A voice prompt is already running in this session")
      }
      guard let messageID = fields["messageId"]?.stringValue,
        let selected = saved.transcript.firstIndex(where: { $0.id == messageID }) else {
        throw JSONRPCError.invalidParams("This prompt is no longer in the conversation")
      }
      let index: Int
      switch saved.transcript[selected].role {
      case .user: index = selected
      case .assistant:
        guard let preceding = saved.transcript[..<selected].lastIndex(where: { $0.role == .user }) else {
          throw JSONRPCError.invalidParams("This reply does not have a preceding prompt")
        }
        index = preceding
      default: throw JSONRPCError.invalidParams("Choose a prompt or reply to retry")
      }
      let prompt = saved.transcript[index]
      text = prompt.text
      promptID = prompt.id
      if fields["restart"]?.boolValue == true {
        saved.transcript = Array(saved.transcript.prefix { $0.role == .system || $0.role == .developer }) + [prompt]
      } else {
        saved.transcript = Array(saved.transcript.prefix(through: index))
      }
    } else {
      text = ACP.promptText(fields["prompt"])
      let content = try ACP.promptContent(fields["prompt"])
      guard content.contains(where: { part in
        if case .image = part { return true }
        return part.textValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
      }) else {
        throw JSONRPCError.invalidParams("prompt is empty")
      }
      let metadata = fields["_meta"]?.objectValue?["pmai"]?.objectValue
      let prompt: AgentMessage
      if let value = metadata?["clientMessageId"] {
        guard let id = value.stringValue.flatMap(UUID.init(uuidString:))?.uuidString else {
          throw JSONRPCError.invalidParams("Invalid client message ID")
        }
        guard !saved.transcript.contains(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else {
          throw JSONRPCError.invalidParams("This message was already submitted")
        }
        prompt = AgentMessage(id: id, role: .user, content: content)
      } else {
        prompt = AgentMessage(role: .user, content: content)
      }
      promptID = prompt.id
      saved.transcript.append(prompt)
    }
    #if !os(iOS)
    let activity = incognito ? nil : try LocalGitWorkspace(directory: saved.workingDirectory).registerRun(
      agent: saved.definition?.id ?? agent.id,
      title: AgentChat.isPlaceholderTitle(saved.displayTitle) ? AgentChat.derivedTitle(from: text) ?? saved.displayTitle : saved.displayTitle,
      conversationID: id)
    defer { withExtendedLifetime(activity) {} }
    #endif
    sessions[id]?.busy = true
    sessions[id]?.liveUpdates = []
    sessions[id]?.promptStartedTools = false
    if AgentChat.isPlaceholderTitle(saved.title ?? AgentChat.placeholderTitle) {
      saved.title = AgentChat.derivedTitle(from: text)
    }
    saved.updatedAt = Date()
    saved.promptInFlight = true
    saved.lastTurn = replay ? nil : SavedTurn(promptID: promptID, outcome: .running)
    saved.replyFailure = nil
    do { try await save(saved) } catch {
      sessions[id]?.busy = false
      await sessionState(id)
      throw error
    }
    guard connected, sessions[id] != nil else {
      sessions[id]?.busy = false
      throw JSONRPCTransportError.closed
    }
    sessions[id]?.saved.transcript = saved.transcript
    sessions[id]?.saved.title = saved.title
    sessions[id]?.saved.updatedAt = saved.updatedAt
    sessions[id]?.saved.promptInFlight = true
    sessions[id]?.saved.lastTurn = saved.lastTurn
    sessions[id]?.saved.replyFailure = nil
    let feed = sessionDirectory.map { ACPConversationFeed(directory: $0, id: id) }
    let publisher = feed.map { feed in Task { [weak self] in await self?.publishTail(feed) } }
    defer { publisher?.cancel(); feed?.clear() }
    if replay { await messageSnapshot(session: id) }
    await sessionState(id)

    let request = try await sessionRequest(id)
    guard connected, let process = sessions[id]?.processes.first else { throw JSONRPCTransportError.closed }

    let scope = AgentExecutionScope(
      sessionID: id, workingDirectory: sessions[id]!.saved.workingDirectory)
    let started = ContinuousClock.now
    let task = Task { [weak self] in
      guard let self else { throw JSONRPCTransportError.closed }
      return try await AgentExecutionScope.$current.withValue(scope) {
        try await IncognitoChat.$active.withValue(self.incognito) {
          try await self.completePrompt(request, process: process, session: id)
        }
      }
    }
    sessions[id]?.task = task

    do {
      let result = try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        task.cancel()
      }
      sessions[id]?.saved.transcript = result.transcript
      if result.interruption == nil, result.stopReason != .cancelled, let stats = result.modelStats,
        let index = result.transcript.lastIndex(where: { $0.id == result.response.id }) {
        sessions[id]?.saved.transcript[index].replyMetrics = ReplyMetrics(
          elapsedSeconds: started.duration(to: .now) / .seconds(1),
          tokensPerSecond: stats.tokensPerSecond, tokensEstimated: stats.tokensEstimated)
      }
      sessions[id]?.saved.promptInFlight = false
      sessions[id]?.saved.updatedAt = Date()
      if !replay {
        let succeeded = result.stopReason != .cancelled && result.interruption == nil
        var turn = SavedTurn(promptID: promptID, outcome: succeeded ? .succeeded : .interrupted)
        if succeeded, let index = result.transcript.lastIndex(where: { $0.id == promptID }) {
          turn.replyID = result.transcript[(index + 1)...].last(where: {
            $0.role == .assistant && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          })?.id
        }
        sessions[id]?.saved.lastTurn = turn
      }
      try await checkpointAgents(id)
      sessions[id]?.task = nil
      sessions[id]?.busy = false
      sessions[id]?.liveUpdates = []
      await messageSnapshot(session: id)
      await sessionState(id)
      if let interruption = result.interruption {
        await update(
          session: id, kind: .agentMessageChunk,
          text: "Stopped: \(interruption.summary). The work so far was saved.")
        let stopReason: ACP.StopReason =
          switch interruption {
          case .modelTurns: .maxTurnRequests
          case .totalTokens: .maxTokens
          case .time, .toolCalls: .endTurn
          }
        return .object(["stopReason": .string(stopReason.rawValue)])
      }
      return .object(["stopReason": .string(ACP.StopReason(result.stopReason).rawValue)])
    } catch is CancellationError {
      try? await finishInterruptedPrompt(id)
      sessions[id]?.task = nil
      sessions[id]?.busy = false
      sessions[id]?.liveUpdates = []
      await messageSnapshot(session: id)
      await sessionState(id)
      return .object(["stopReason": .string(ACP.StopReason.cancelled.rawValue)])
    } catch {
      let ranTools = sessions[id]?.promptStartedTools == true
      let streamedReply = sessions[id]?.liveUpdates.contains {
        $0.objectValue?["sessionUpdate"]?.stringValue == ACP.Update.agentMessageChunk.rawValue
      } == true
      let failure = SavedReplyFailure(promptID: promptID, message: error.localizedDescription,
        mayRetry: !ranTools && !streamedReply)
      try? await finishInterruptedPrompt(id, addNotice: ranTools, replyFailure: failure)
      sessions[id]?.task = nil
      sessions[id]?.busy = false
      sessions[id]?.liveUpdates = []
      await messageSnapshot(session: id)
      await sessionState(id)
      await replayReplyFailure(id)
      return .object(["stopReason": .string(ACP.StopReason.refusal.rawValue)])
    }
  }

  private func completePrompt(
    _ initial: AgentRequest, process: AgentPID, session id: String
  ) async throws -> AgentResult {
    var request = initial
    var previousStats: ModelCallStats?
    while true {
      var result = try await runtime.run(request, process: process, pauseOnToolLimit: true) { [weak self] event in
        await self?.forward(event, session: id)
      }
      if var stats = previousStats {
        if let latest = result.modelStats { stats.merge(latest) }
        result.modelStats = stats
      }
      guard let limit = result.interruption else { return result }
      previousStats = result.modelStats
      sessions[id]?.saved.transcript = result.transcript
      sessions[id]?.saved.updatedAt = Date()
      sessions[id]?.liveUpdates = []
      try await checkpointAgents(id)
      await messageSnapshot(session: id)

      let choice = try await requestRunLimitChoice(summary: limit.summary, session: id)
      request.messages = result.transcript
      switch choice {
      case .extend:
        limit.extend(&request.limits)
      case .yolo:
        limit.disable(&request.limits)
        if var saved = sessions[id]?.saved {
          var definition = saved.definition ?? agent
          limit.disable(&definition.limits)
          saved.definition = definition
          sessions[id]?.saved = saved
          try await save(saved)
        }
      case .answer:
        request.disableTools()
      case .stop:
        return result
      }
    }
  }

  private func requestRunLimitChoice(
    summary: String, session id: String
  ) async throws -> ACP.RunLimitChoice {
    guard connected, let peer else { return .stop }
    try authorize()
    let params: JSONValue = .object([
      "sessionId": .string(id),
      "toolCall": .object([
        "toolCallId": .string(UUID().uuidString), "title": .string(summary),
        "status": .string("pending"), "kind": .string("other"),
      ]),
      "options": .array(ACP.RunLimitChoice.offered.map(\.permissionOption)),
      "_meta": .object(["pmai": .object(["runLimit": .string(summary)])]),
    ])
    let response = try? await peer.request(ACP.Method.requestPermission, params: params, timeout: 0)
    try Task.checkCancellation()
    guard let outcome = response?.objectValue?["outcome"]?.objectValue,
      outcome["outcome"]?.stringValue == "selected",
      let raw = outcome["optionId"]?.stringValue
    else { return .stop }
    try authorize()
    return ACP.RunLimitChoice(rawValue: raw) ?? .stop
  }

  private static let interruptedPromptNotice =
    "The previous prompt was interrupted. Some tools may already have run and partial output may be missing. Verify the current state before repeating actions."

  private func finishInterruptedPrompt(_ id: String, addNotice: Bool = true, replyFailure: SavedReplyFailure? = nil) async throws {
    if let pid = sessions[id]?.processes.last {
      let transcript = await runtime.supervisor.transcript(pid)
      if !transcript.isEmpty { sessions[id]?.saved.transcript = transcript }
    }
    if addNotice { sessions[id]?.saved.transcript.append(.assistant(Self.interruptedPromptNotice)) }
    sessions[id]?.saved.promptInFlight = false
    if let turn = sessions[id]?.saved.lastTurn {
      sessions[id]?.saved.lastTurn = SavedTurn(
        promptID: turn.promptID, outcome: replyFailure == nil ? .interrupted : .failed)
    }
    sessions[id]?.saved.replyFailure = replyFailure
    sessions[id]?.saved.updatedAt = Date()
    if let saved = sessions[id]?.saved { try await save(saved) }
  }

  // MARK: - Streaming out

  private func forward(_ event: AgentEvent, session id: String) async {
    // Child agents report through the same handler; the editor gets the served
    // agent's own stream, and children stay behind the tool result they become.
    if case .provider(let context, _) = event, context.depth == 0, sessions[id]?.modelRetry != nil {
      sessions[id]?.modelRetry = nil
      await sessionState(id)
    }
    switch event {
    case .started(let context, _) where context.depth == 0:
      if let pid = context.pid, sessions[id]?.processes.contains(pid) == false { sessions[id]?.processes.append(pid) }
    case .retrying(let context, let attempt, let limit, let delay, let error) where context.depth == 0:
      sessions[id]?.modelRetry = .object([
        "attempt": .integer(attempt), "limit": .integer(limit), "delaySeconds": .number(delay), "error": .string(error),
      ])
      await sessionState(id)
    case .provider(let context, .textDelta(let text)) where context.depth == 0 && !text.isEmpty:
      await update(session: id, kind: .agentMessageChunk, text: text)
    case .provider(let context, .reasoningDelta(let text))
    where context.depth == 0 && !text.isEmpty:
      await update(session: id, kind: .agentThoughtChunk, text: text)
    case .provider(let context, .contextUsage(let usage)) where context.depth == 0:
      await contextUpdate(usage, session: id)
    case .finished(let context, _) where context.depth == 0:
      if let pid = context.pid, let size = await runtime.supervisor.info(pid)?.contextSize {
        await contextUpdate(size.usage ?? ContextUsage(usedTokens: size.estimatedTokens), session: id)
      }
    case .toolStarted(let context, let call):
      sessions[id]?.promptStartedTools = true
      if context.depth == 0 { await toolUpdate(session: id, call: call) }
    case .toolUpdated(let context, let call) where context.depth == 0:
      await toolUpdate(session: id, call: call, kind: .toolCallUpdate)
    case .toolFinished(let context, let result) where context.depth == 0:
      await toolFinished(session: id, result: result)
    case .childFinished:
      do { try await checkpointAgents(id) }
      catch { await update(session: id, kind: .agentMessageChunk, text: "Could not save subagent: \(error.localizedDescription)") }
    default:
      break
    }
  }

  private func contextUpdate(_ usage: ContextUsage, session id: String) async {
    guard let window = usage.windowTokens else { return }
    await sendUpdate(session: id, update: .object([
      "sessionUpdate": .string("usage_update"), "used": .integer(usage.usedTokens), "size": .integer(window),
      "_meta": .object(["pmai": .object(["estimated": .bool(usage.isEstimated)])]),
    ]))
  }

  private func update(session id: String, kind: ACP.Update, text: String, remember: Bool = true) async {
    await sendUpdate(session: id, update: .object([
      "sessionUpdate": .string(kind.rawValue), "content": ACP.ContentBlock.text(text).json,
    ]), remember: remember)
  }

  private func sendUpdate(session id: String, update: JSONValue, remember: Bool = false) async {
    if remember {
      let kind = update.objectValue?["sessionUpdate"]?.stringValue
      if (kind == ACP.Update.agentMessageChunk.rawValue || kind == ACP.Update.agentThoughtChunk.rawValue),
        let last = sessions[id]?.liveUpdates.last?.objectValue,
        last["sessionUpdate"]?.stringValue == kind {
        var merged = last
        merged["content"] = ACP.ContentBlock.text(
          ACP.ContentBlock.text(from: last["content"]) + ACP.ContentBlock.text(from: update.objectValue?["content"])
        ).json
        sessions[id]?.liveUpdates.removeLast()
        sessions[id]?.liveUpdates.append(.object(merged))
      } else { sessions[id]?.liveUpdates.append(update) }
    }
    try? peer?.notify(ACP.Method.sessionUpdate, params: .object([
      "sessionId": .string(id), "update": update,
    ]))
  }

  /// PocketMai consumes this extension to replace optimistic streaming rows
  /// with durable transcript entries. Standard ACP clients simply ignore it.
  private func messageSnapshot(session id: String) async {
    guard let saved = sessions[id]?.saved else { return }
    try? peer?.notify(
      ACP.Method.sessionUpdate,
      params: .object([
        "sessionId": .string(id),
        "update": ACPConversationTranscript.snapshot(saved.transcript, toolInputs: saved.toolInputs ?? [:],
          timings: saved.toolTimings ?? [:], activities: saved.toolActivities ?? [:]),
      ]))
  }

  private func toolUpdate(session id: String, call: ToolCall, kind: ACP.Update = .toolCall, remember: Bool = true) async {
    if remember {
      if sessions[id]?.saved.toolInputs == nil { sessions[id]?.saved.toolInputs = [:] }
      sessions[id]?.saved.toolInputs?[call.id] = call.arguments
      if sessions[id]?.saved.toolActivities == nil { sessions[id]?.saved.toolActivities = [:] }
      sessions[id]?.saved.toolActivities?[call.id] = call.activityLabel
      if sessions[id]?.saved.toolTimings == nil { sessions[id]?.saved.toolTimings = [:] }
      if sessions[id]?.saved.toolTimings?[call.id] == nil {
        sessions[id]?.saved.toolTimings?[call.id] = ToolRunTiming()
      }
    }
    let timing = sessions[id]?.saved.toolTimings?[call.id]
    await sendUpdate(session: id, update: ACPConversationTranscript.toolUpdate(call, kind: kind, timing: timing),
      remember: remember)
  }

  private func toolFinished(session id: String, result: ToolResult, remember: Bool = true) async {
    if remember { sessions[id]?.saved.toolTimings?[result.callID]?.finishedAt = Date() }
    let timing = sessions[id]?.saved.toolTimings?[result.callID]
    await sendUpdate(session: id, update: ACPConversationTranscript.toolFinished(result, timing: timing),
      remember: remember)
  }

  func approvalMode(sessionID: String?) -> ToolApprovalMode? {
    guard let sessionID, sessions[sessionID]?.saved.reviewTools == true else { return nil }
    return yoloSessionIDs.contains(sessionID) ? .yolo : .ask
  }

  private func askUser(_ question: UserQuestion, sessionID: String) async throws -> UserQuestion.Answer {
    guard connected, let peer, sessions[sessionID]?.task != nil else { throw CancellationError() }
    try authorize()
    let encoded = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(question))
    let response = try await peer.request("_pmai/ask_user", params: .object([
      "sessionId": .string(sessionID), "question": encoded,
    ]), timeout: 0)
    try authorize()
    if response.objectValue?["cancelled"]?.boolValue == true { throw CancellationError() }
    return try JSONDecoder().decode(UserQuestion.Answer.self, from: JSONEncoder().encode(response))
  }

  // MARK: - Permission bridge

  /// Asks the editor to approve a tool call, mapping its answer to a decision.
  /// Called by `ACPPermissionBridge` on the runtime's approval path.
  func requestPermission(_ request: ApprovalRequest, sessionID: String?) async -> ApprovalDecision {
    guard let peer, let sessionID, let session = sessions[sessionID], connected,
      session.task != nil || !session.children.isEmpty else {
      return .deny(reason: "no ACP client is connected")
    }
    do { try authorize() } catch { return .deny(reason: "Peer authorization was revoked") }
    if let summary = request.runLimitSummary {
      do {
        let choice = try await requestRunLimitChoice(summary: summary, session: sessionID)
        return .approve(arguments: .string(choice.rawValue))
      } catch is CancellationError {
        return .cancelRun
      } catch {
        return .deny(reason: error.localizedDescription)
      }
    }
    if yoloSessionIDs.contains(sessionID) {
      return .approve(arguments: request.call.arguments)
    }
    let toolCall: JSONValue = .object([
      "toolCallId": .string(request.call.id),
      "rawInput": request.call.arguments,
      "status": .string("pending"),
      "title": .string(request.tool.annotations.title ?? request.tool.name),
      "kind": .string(request.tool.annotations.readOnly ? "read" : "edit"),
    ])
    let options: JSONValue = .array([
      .object([
        "optionId": .string("allow_once"), "name": .string("Allow once"),
        "kind": .string("allow_once"),
      ]),
      .object([
        "optionId": .string("allow_always"), "name": .string("Enable YOLO mode"),
        "kind": .string("allow_always"),
      ]),
      .object([
        "optionId": .string("reject_once"), "name": .string("Reject"),
        "kind": .string("reject_once"),
      ]),
    ])
    let params: JSONValue = .object([
      "sessionId": .string(sessionID), "toolCall": toolCall, "options": options,
      "_meta": .object(["pmai": .object([
        "voiceTurnId": request.run.pid == session.voicePID ? session.voiceTurnID.map(JSONValue.string) ?? .null : .null,
      ])]),
    ])
    guard
      let outcome = try? await peer.request(
        ACP.Method.requestPermission, params: params, timeout: 0
      )
      .objectValue?["outcome"]?.objectValue
    else {
      return .deny(reason: "the editor did not answer the permission request")
    }
    guard outcome["outcome"]?.stringValue == "selected" else {
      return .deny(reason: "the editor rejected the tool call")
    }
    let arguments = outcome["rawInput"] ?? request.call.arguments
    switch outcome["optionId"]?.stringValue {
    case "allow_once":
      return .approve(arguments: arguments)
    case "allow_always":
      yoloSessionIDs.insert(sessionID)
      return .approve(arguments: arguments)
    default:
      return .deny(reason: "the editor rejected the tool call")
    }
  }
}

/// Breaks the cycle between the runtime (which needs an approval handler at
/// construction) and the server (which needs the runtime). The runtime is built
/// with `approvalHandler`; the server calls `connect` once it exists.
public final class ACPPermissionBridge: @unchecked Sendable {
  private let lock = NSLock()
  private weak var server: ACPServer?

  public init() {}

  public var approvalHandler: any ApprovalHandler { Handler(bridge: self) }

  func connect(to server: ACPServer) { lock.withLock { self.server = server } }

  fileprivate func decide(_ request: ApprovalRequest) async -> ApprovalDecision {
    guard let server = lock.withLock({ server }) else {
      return .deny(reason: "no ACP server is connected")
    }
    return await server.requestPermission(
      request, sessionID: AgentExecutionScope.current?.sessionID)
  }

  private struct Handler: ApprovalHandler {
    let bridge: ACPPermissionBridge
    func toolApprovalMode() async -> ToolApprovalMode? {
      let server = bridge.lock.withLock { bridge.server }
      return await server?.approvalMode(sessionID: AgentExecutionScope.current?.sessionID)
    }
    func decide(_ request: ApprovalRequest) async throws -> ApprovalDecision {
      await bridge.decide(request)
    }
  }
}
