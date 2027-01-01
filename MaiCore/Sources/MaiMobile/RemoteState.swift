import Foundation
import MaiACP
import MaiCore
import MaiDocuments
import MaiStandardTools
import Observation

private struct RemoteBookmark: Codable, Identifiable, Sendable {
  var id = UUID().uuidString
  var profile: RemoteHostConnection
  var pinned = false
  var folders: [ACPWorkspaceFolder] = []
  var sessions: [RemoteConversation] = []
  var canManageSessions: Bool?
  var canOrganizeSessions: Bool?

  mutating func recordCapabilities(_ snapshot: ACPWorkspaceSnapshot?) {
    canManageSessions = snapshot?.canManageSessions == true
    canOrganizeSessions = snapshot?.canOrganizeSessions == true
  }
}

private struct RemoteConversation: Codable, Identifiable, Sendable {
  var id = UUID().uuidString
  var sessionID: String?
  var cwd: String
  var title = "New chat"
  var updatedAt = Date()
  var messages: [RemoteMessage] = []
  var isPinned: Bool?
  var isArchived: Bool?
  var pendingAgentID: String?

  var hasSavedHistory: Bool {
    !AgentChat.isPlaceholderTitle(title) || !messages.isEmpty || isPinned != nil || isArchived != nil
  }

  mutating func applyOrganization(_ session: ACPSessionInfo) {
    if let pinned = session.isPinned { isPinned = pinned }
    if let archived = session.isArchived { isArchived = archived }
  }
}

private typealias RemoteMessage = ACPConversationMessage

/// Host → workspace → conversation mirrors iOS navigation. ACP owns all
/// transport, Forwiroh pairing, streaming and session protocol behavior.
@MainActor @Observable final class RemoteState {
  private var bookmarks: [RemoteBookmark] = []
  @ObservationIgnored private var bookmarksLoad: Task<[RemoteBookmark], Error>?
  var selectedHostID = ""
  var selectedFolder = ""
  var conversationID = ""
  @ObservationIgnored private var batteryTask: Task<Void, Never>?
  deinit { batteryTask?.cancel() }
  private(set) var battery: BatteryStatus?
  var connected = false {
    didSet {
      batteryTask?.cancel()
      battery = nil
      guard connected, let host = client as? ACPClient else { return }
      batteryTask = Task { [weak self] in
        await host.monitorBattery { [weak self] reading in self?.battery = reading }
      }
    }
  }
  var busy = false
  private(set) var discovering = false
  var status = ""
  var error = ""
  private var modelRetry: MobileModelRetry?
  private var replyFailure: (conversationID: String, message: String, retryRemoteID: String?)?
  private var completedReply: (id: UUID, hostID: String, chatID: String, messageID: UUID)?
  private var admittedOpenCodePrompt: (id: UUID, precedingPromptID: String?, text: String)?
  private var pendingACPPrompt: UUID?
  private var deliveredPrompt: (id: UUID, hostID: String, chatID: String)?
  private var activeReplyID: UUID?
  private var responding = false
  let workspace: RemoteWorkspaceState
  let terminal = MobileTerminal()
  private var options: [RemoteSessionOption] = []
  private var canRewind = false
  private var canPinMessages = false
  private var canAttachImages = false
  private var canReplayPrompt = false
  private var canInspectAgents = false
  private var newChatAgents: [RemoteChatAgent] = []
  private var loadingNewChatAgents = false
  private var newChatAgentsError = ""
  @ObservationIgnored private var newChatAgentsTask: Task<Void, Never>?
  private var messages: [RemoteMessage] = []
  private var cachedHistory: [RemoteMessage]?
  private var permission: (id: UUID, request: JSONValue)?
  let question = MobileQuestion()
  private var permissionReply: CheckedContinuation<String?, Never>?
  private let directory: URL
  private let clientName: String
  private var client: (any RemoteSessionClient)?
  private var operation: Task<Void, Never>?
  private var capabilityLookup: Task<Void, Never>?
  private var preparation: Task<Void, Error>?
  private var connectingConversation = false
  private var reconnectTask: Task<Void, Never>?
  private var reconnectDelay: Int? = 1
  private var shouldReconnect = false
  private var connectionFailure: (any Error)?
  private var generation = 0

  init(directory: URL, clientName: String = "PocketMai") {
    workspace = RemoteWorkspaceState(directory: directory)
    self.directory = directory
    self.clientName = clientName
    let file = directory.appendingPathComponent("bookmarks.json")
    bookmarksLoad = Task {
      try await MobileRemoteDisk.run {
        do {
          return try JSONDecoder().decode([RemoteBookmark].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
      }
    }
    Task { [weak self] in await self?.loadBookmarks() }
  }

  func loadBookmarks() async {
    guard let load = bookmarksLoad else { return }
    let result = await load.result
    guard bookmarksLoad != nil else { return }
    bookmarksLoad = nil
    switch result {
    case .success(let bookmarks): self.bookmarks = bookmarks
    case .failure(let error): self.error = error.localizedDescription
    }
  }

  func configure(identity: Data?) {
    preparation = Task {
      guard let identity, identity.count == 32 else { throw CocoaError(.coderInvalidValue) }
      try await ForwirohRemote.shared.configure(
        directory: directory.appendingPathComponent("forwiroh"), identity: identity)
    }
  }

  private var index: Int? { bookmarks.firstIndex { $0.id == selectedHostID } }

  func exportDocument(hostID: String, chatID: UUID) throws -> ExportDocument {
    guard selectedHostID == hostID, conversationID == chatID.uuidString, let index,
      let session = bookmarks[index].sessions.first(where: { $0.id == conversationID })
    else { throw JSONRPCError.invalidParams("Open the remote conversation before sharing it.") }
    let history = cachedHistory ?? messages
    let entries = history.compactMap { message -> ExportEntry? in
      guard message.role == "user" || message.role == "assistant",
        let role = ExportRole(rawValue: message.role) else { return nil }
      return ExportEntry(role: role, body: MessageContentFilter.render(message.text).visibleText)
    }
    return ExportDocument(identifier: chatID, title: session.title,
      createdAt: history.lazy.compactMap(\.createdAt).first ?? session.updatedAt, updatedAt: session.updatedAt,
      generator: "PocketMai Android", entries: entries)
  }

  func pair(_ invitation: String, name: String) {
    guard !busy else { return }
    disconnect()
    run {
      var profile: RemoteHostConnection
      if let link = try? OpenCodePairingLink.parse(invitation) {
        profile = .init(try await link.redeem())
      } else { profile = .init(try ACPRemoteConnection.parse(invitation)) }
      if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { profile.name = name }
      if profile.requiresApproval == true {
        self.status = "Approve this device, then chat access, on the remote host."
        let client = self.makeACPClient(try ACPRemoteConnection.parse(invitation), generation: self.generation)
        self.client = client
        profile.token = try await client.requestPairing(
          clientID: UUID().uuidString, name: self.clientName)
        profile.requiresApproval = false
        await client.disconnect()
      }
      try Task.checkCancellation()
      if let found = self.bookmarks.firstIndex(where: { $0.profile.url == profile.url }) {
        self.bookmarks[found].profile = profile
        self.selectedHostID = self.bookmarks[found].id
      } else {
        let host = RemoteBookmark(profile: profile)
        self.bookmarks.append(host)
        self.selectedHostID = host.id
      }
      self.selectedFolder = profile.cwd
      try await self.persist()
      try await self.discover()
    }
  }

  func selectHost(_ id: String) {
    disconnect()
    selectedHostID = id
    conversationID = ""
    messages = []
    guard let index else { return }
    selectedFolder = bookmarks[index].profile.cwd
    run(discovery: true) { try await self.discover() }
  }

  private func discover() async throws {
    guard let index else { return }
    let bookmark = bookmarks[index]
    let profile = bookmark.profile
    let attempt = generation
    let client = try makeClient(profile, generation: attempt)
    self.client = client
    status = "Connecting to \(profile.name)…"
    let workspace = try await client.workspace()
    if let workspace {
      let sessions = await Task.detached(priority: .userInitiated) {
        var sessions = bookmark.sessions
        var indices = Dictionary(sessions.enumerated().compactMap { index, session in
          session.sessionID.map { ($0, index) }
        }, uniquingKeysWith: { first, _ in first })
        for session in workspace.sessions {
          if let index = indices[session.sessionID] {
            sessions[index].title = session.title
            sessions[index].cwd = session.cwd
            sessions[index].applyOrganization(session)
          } else {
            indices[session.sessionID] = sessions.count
            sessions.append(.init(sessionID: session.sessionID, cwd: session.cwd, title: session.title,
              updatedAt: session.updatedAt ?? .distantPast, isPinned: session.isPinned, isArchived: session.isArchived))
          }
        }
        return sessions
      }.value
      try Task.checkCancellation()
      guard generation == attempt, let current = self.index, bookmarks[current].id == bookmark.id else { return }
      bookmarks[current].folders = workspace.folders
      bookmarks[current].sessions = sessions
      if selectedFolder.isEmpty { selectedFolder = workspace.folders.first?.cwd ?? "" }
    }
    try Task.checkCancellation()
    guard generation == attempt, let index = self.index else { return }
    bookmarks[index].recordCapabilities(workspace)
    connected = true
    status = "Connected"
    try await persist()
  }

  @discardableResult func open(_ id: String, cwd: String, hostID: String? = nil, agentID: String? = nil) -> Bool {
    let targetHost = hostID ?? selectedHostID
    guard !busy, let index = bookmarks.firstIndex(where: { $0.id == targetHost }),
      id.isEmpty || bookmarks[index].sessions.contains(where: { $0.id == id })
    else { return false }
    if let agentID {
      guard id.isEmpty, targetHost == selectedHostID, cwd == selectedFolder,
        newChatAgents.contains(where: { $0.id == agentID })
      else {
        error = "Reopen New chat to choose an available agent on this host."
        return false
      }
    }
    disconnect()
    selectedHostID = targetHost
    if id.isEmpty {
      let conversation = RemoteConversation(cwd: cwd.isEmpty ? selectedFolder : cwd, pendingAgentID: agentID)
      bookmarks[index].sessions.append(conversation)
      conversationID = conversation.id
    } else { conversationID = id }
    guard let session = bookmarks[index].sessions.first(where: { $0.id == conversationID }) else { return false }
    messages = session.messages
    selectedFolder = session.cwd
    connectConversation(session, profile: bookmarks[index].profile, hostID: targetHost)
    return true
  }

  private func connectConversation(_ session: RemoteConversation, profile: RemoteHostConnection,
    hostID: String, reconnecting: Bool = false
  ) {
    let previousClient = client
    client = nil
    connectionFailure = nil
    shouldReconnect = false
    status = reconnecting ? "Reconnecting…" : "Opening chat…"
    let attempt = generation
    connectingConversation = true
    run(onFinish: {
      if self.generation == attempt { self.connectingConversation = false }
    }) {
      await previousClient?.disconnect()
      try Task.checkCancellation()
      guard self.generation == attempt else { return }
      let client = try self.makeClient(profile,
        cwd: session.cwd, session: session.sessionID, resumeID: session.id, updates: true, generation: attempt)
      self.client = client
      if profile.backend != .openCode, session.sessionID != nil {
        // ACP replays the transcript on load. Keep the saved copy visible while reducing the replay.
        self.cachedHistory = self.messages
        self.messages = []
      }
      let sessionID = try await client.connect()
      try Task.checkCancellation()
      guard self.generation == attempt, let index = self.index,
        let current = self.bookmarks[index].sessions.firstIndex(where: { $0.id == session.id }) else { return }
      self.bookmarks[index].sessions[current].sessionID = sessionID
      let agentOptions: [RemoteSessionOption]?
      if let agentID = session.pendingAgentID {
        // Keep the new session's ID before applying the profile so retrying the
        // setup after a disconnect reopens the same empty conversation.
        try await self.persist()
        try Task.checkCancellation()
        guard self.generation == attempt else { return }
        let updated = try await client.setConfigurationOption(id: "agent", value: .string(agentID))
        try Task.checkCancellation()
        guard self.generation == attempt, let index = self.index,
          let current = self.bookmarks[index].sessions.firstIndex(where: { $0.id == session.id }) else { return }
        guard updated.contains(where: { $0.id == "agent" && $0.currentValue == .string(agentID) }) else {
          throw JSONRPCError.invalidParams("The host did not confirm the selected agent.")
        }
        self.bookmarks[index].sessions[current].pendingAgentID = nil
        agentOptions = updated
      } else {
        agentOptions = nil
      }
      if session.sessionID != nil { try await client.resumeUpdates() }
      try Task.checkCancellation()
      guard self.generation == attempt else { return }
      self.finishHistoryReplay()
      let canRewind = await client.historyRewindSupported()
      let canPinMessages = await client.messagePinningSupported()
      let canAttachImages = await client.promptImagesSupported()
      let canReplayPrompt = await client.promptReplaySupported()
      let canInspectAgents = await client.workspaceAgentsSupported()
      let options: [RemoteSessionOption]
      if let agentOptions { options = agentOptions }
      else { options = try await client.configurationOptions() }
      let isConnected = await client.isConnected
      try Task.checkCancellation()
      guard self.generation == attempt else { return }
      if let failure = self.connectionFailure { throw failure }
      guard isConnected else { throw JSONRPCTransportError.closed }
      self.connected = true
      self.canRewind = canRewind
      self.canPinMessages = canPinMessages
      self.canAttachImages = canAttachImages
      self.canReplayPrompt = canReplayPrompt
      self.canInspectAgents = canInspectAgents
      self.options = options
      self.status = self.responding ? "Replying…" : "Connected"
      try await self.persistConversation()
      guard self.generation == attempt, self.connected else { return }
      self.reconnectDelay = 1
      self.refreshLegacyCapabilities(hostID: hostID, profile: profile, generation: attempt)
    }
  }

  func loadNewChatAgents(hostID: String, cwd: String) {
    guard hostID == selectedHostID, cwd == selectedFolder,
      newChatAgentsTask == nil, let index else { return }
    let profile = bookmarks[index].profile
    let fallback = profile.backend == .openCode ? [] : options.first { $0.id == "agent" }?.choices.map {
      RemoteChatAgent(id: $0.id, name: $0.name, detail: "")
    } ?? []
    let attempt = generation
    loadingNewChatAgents = true
    newChatAgents = []
    newChatAgentsError = ""
    newChatAgentsTask = Task {
      defer {
        if !Task.isCancelled {
          self.loadingNewChatAgents = false
          self.newChatAgentsTask = nil
        }
      }
      do {
        let client = try profile.makeSession(cwd: cwd)
        let result: Result<[RemoteChatAgent], any Error>
        do { result = .success(try await client.newChatAgents()) }
        catch { result = .failure(error) }
        await client.disconnect()
        try Task.checkCancellation()
        guard self.generation == attempt, self.selectedFolder == cwd else { return }
        let agents = try result.get()
        self.newChatAgents = agents.isEmpty ? fallback : agents
      } catch {
        if !Task.isCancelled, self.generation == attempt, self.selectedFolder == cwd {
          self.newChatAgentsError = error.localizedDescription
        }
      }
    }
  }

  private func clearNewChatAgents() {
    newChatAgentsTask?.cancel()
    newChatAgentsTask = nil
    loadingNewChatAgents = false
    newChatAgentsError = ""
    newChatAgents = []
  }

  func workspaceAgentRequest(hostID: String, chatID: String, agentID: String?) async throws -> String {
    guard !chatID.isEmpty, chatID == conversationID, hostID == selectedHostID, connected,
      canInspectAgents, let client else {
      throw JSONRPCTransportError.closed
    }
    let attempt = generation
    let agents = try await client.workspaceAgents()
    try Task.checkCancellation()
    guard attempt == generation, connected else { throw JSONRPCTransportError.closed }
    let selected = agents.first { $0.id == agentID }
    let transcript: [ACPConversationMessage]
    if let selected {
      transcript = try await client.workspaceAgentTranscript(selected)
      try Task.checkCancellation()
      guard attempt == generation, connected else { throw JSONRPCTransportError.closed }
    } else {
      transcript = []
    }
    let response = await Task.detached(priority: .userInitiated) {
      JSONValue.object([
        "agents": .array(agents.map { agent in .object([
          "id": .string(agent.id), "name": .string(agent.name), "detail": .string(agent.detail ?? ""),
          "state": .string(agent.state?.rawValue ?? ""), "nesting": .integer(agent.nesting),
          "active": .bool(agent.state?.isTerminal == false),
        ]) }),
        "messages": .array(transcript.compactMap { message in
          let text = message.text.isEmpty ? message.status ?? "" : message.text
          guard !text.isEmpty else { return nil }
          return .object(["label": .string(message.toolName ?? message.role.capitalized), "text": .string(text)])
        }),
      ]).compactJSONString
    }.value
    try Task.checkCancellation()
    guard attempt == generation, connected else { throw JSONRPCTransportError.closed }
    return response
  }

  func hostSavedPrompts(hostID: String, chatID: String) async throws -> String {
    guard !chatID.isEmpty, chatID == conversationID, hostID == selectedHostID, connected,
      let client = client as? ACPClient else { throw JSONRPCTransportError.closed }
    let attempt = generation
    let catalog = try await client.promptCatalog()
    try Task.checkCancellation()
    guard generation == attempt, connected else { throw JSONRPCTransportError.closed }
    var seen = Set<String>()
    let prompts = catalog.entries(of: .user).compactMap { entry -> JSONValue? in
      let id = entry.promptID?.uuidString ?? entry.id
      guard entry.invocation == nil, !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        seen.insert(id).inserted else { return nil }
      return .object(["id": .string(id), "name": .string(entry.name), "text": .string(entry.text)])
    }
    return JSONValue.object(["prompts": .array(prompts)]).compactJSONString
  }

  private func scheduleReconnect() {
    guard shouldReconnect, reconnectTask == nil, !connected, operation == nil, let index, let delay = reconnectDelay,
      bookmarks[index].sessions.contains(where: { $0.id == conversationID && $0.sessionID != nil }) else { return }
    let next = RemoteConnectionRecovery.nextReconnectDelay(after: delay, for: bookmarks[index].profile.url)
    reconnectDelay = next == delay ? nil : next
    error = ""
    status = "Reconnecting…"
    let attempt = generation
    reconnectTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      await self?.operation?.value
      guard let self, self.generation == attempt, !Task.isCancelled else { return }
      self.reconnectTask = nil
      guard self.shouldReconnect else { return }
      self.retryConversation()
    }
  }

  private func retryConversation(resetDelay: Bool = false) {
    guard !connected, operation == nil, let index,
      let session = bookmarks[index].sessions.first(where: { $0.id == conversationID }) else { return }
    reconnectTask?.cancel()
    reconnectTask = nil
    if resetDelay { reconnectDelay = 1 }
    capabilityLookup?.cancel()
    capabilityLookup = nil
    generation += 1
    connectConversation(session, profile: bookmarks[index].profile, hostID: selectedHostID, reconnecting: true)
  }

  func reconnectConversation(hostID: String, chatID: String) {
    guard hostID == selectedHostID, chatID == conversationID else { return }
    retryConversation(resetDelay: true)
  }

  func cancelConversationConnection(hostID: String, chatID: String) {
    guard hostID == selectedHostID, chatID == conversationID, !connected,
      connectingConversation || reconnectTask != nil else { return }
    reconnectTask?.cancel()
    reconnectTask = nil
    shouldReconnect = false
    if connectingConversation { operation?.cancel() }
    status = "Disconnected"
  }

  func resumeConnectionOnForeground() {
    guard shouldReconnect, !connected, operation == nil, reconnectTask == nil, reconnectDelay == nil else { return }
    reconnectDelay = 1
    scheduleReconnect()
  }

  func resumeConnectionOnNetworkAvailability(hostID: String, chatID: String) async {
    guard hostID == selectedHostID, chatID == conversationID, let index,
      bookmarks[index].sessions.contains(where: { $0.id == chatID && $0.sessionID != nil }) else { return }
    let attempt = generation
    if bookmarks[index].profile.url.scheme == "forwiroh" {
      await ForwirohRemote.shared.networkChanged()
    }
    guard generation == attempt, !connected else { return }
    if shouldReconnect, operation == nil {
      retryConversation(resetDelay: true)
    } else if operation?.isCancelled == false {
      // Give a connection already in flight a fresh retry budget if it fails.
      reconnectDelay = 1
    }
  }

  func openWorktreeChat(in location: MobileWorkspaceLocation, path: String, sessionID: String) throws {
    guard workspace.location == location, matchesWorkspaceLocation(location), let index,
      let chats = workspace.review.chatsInOpenWorktree(path) else {
      throw WorkspaceFileError("The workspace changed. Open the worktree again.")
    }
    guard !busy, !discovering else {
      throw WorkspaceFileError("Wait for the current host operation to finish.")
    }
    if sessionID.isEmpty {
      open("", cwd: path)
      return
    }
    guard let info = chats.first(where: { $0.sessionID == sessionID }) else {
      throw WorkspaceFileError("This chat is no longer listed in the worktree.")
    }
    let existing = bookmarks[index].sessions.firstIndex { $0.sessionID == info.sessionID }
    var session = existing.map { bookmarks[index].sessions[$0] }
      ?? RemoteConversation(sessionID: info.sessionID, cwd: info.cwd)
    session.title = info.title
    session.cwd = info.cwd
    session.applyOrganization(info)
    if let updatedAt = info.updatedAt { session.updatedAt = updatedAt }
    if let existing { bookmarks[index].sessions[existing] = session }
    else { bookmarks[index].sessions.append(session) }
    if conversationID != session.id || selectedFolder != session.cwd || !connected {
      open(session.id, cwd: session.cwd)
    }
  }

  enum WorktreeDestination {
    case existing(String)
    case new(name: String, base: String)
  }

  func prepareWorktreeChat(in location: MobileWorkspaceLocation, destination: WorktreeDestination,
    fork: Bool, onFinish: @escaping (_ error: String, _ created: Bool) -> Void
  ) throws {
    let source = location.cwd, chatID = location.chatID
    guard workspace.location == location, matchesWorkspaceLocation(location), let index,
      bookmarks[index].profile.backend != .openCode else {
      throw WorkspaceFileError("The conversation or worktree changed. Open the worktree again.")
    }
    switch destination {
    case .existing(let path):
      guard fork, workspace.review.chatsInOpenWorktree(path) != nil else {
        throw WorkspaceFileError("The worktree changed. Open it again.")
      }
    case .new:
      guard workspace.review.canCreateWorktree else {
        throw WorkspaceFileError("Open Git in a host checkout before creating a worktree.")
      }
    }
    guard !busy, !discovering, operation == nil else {
      throw WorkspaceFileError("Wait for the current host operation to finish.")
    }
    let forkSource: (client: any RemoteSessionClient, sessionID: String)?
    if fork {
      guard connected, let client,
        let session = bookmarks[index].sessions.first(where: { $0.id == chatID && $0.cwd == source && $0.hasSavedHistory }),
        let sessionID = session.sessionID else {
        throw WorkspaceFileError("Open a saved chat on the paired pmai host before forking.")
      }
      forkSource = (client, sessionID)
    } else {
      forkSource = nil
    }
    let profile = bookmarks[index].profile
    let attempt = generation
    let previousStatus = status
    var createdName: String?
    var result: (path: String, conversation: RemoteConversation?)?
    var failure = "The request was interrupted. Check Worktrees before trying again."
    run(disconnectOnFailure: false, onFinish: {
      guard let result, self.generation == attempt, self.matchesWorkspaceLocation(location),
        let index = self.index else {
        if let createdName {
          onFinish("The worktree was created. Open \(createdName) from Worktrees to continue. \(failure)", true)
        } else {
          onFinish(failure, false)
        }
        return
      }
      if let conversation = result.conversation {
        self.bookmarks[index].sessions.append(conversation)
      }
      self.open(result.conversation?.id ?? "", cwd: result.path)
      onFinish("", createdName != nil)
    }) {
      defer {
        if self.generation == attempt, ["Creating worktree…", "Forking chat…"].contains(self.status) {
          self.status = previousStatus
        }
      }
      do {
        let path: String
        switch destination {
        case .existing(let checkout): path = checkout
        case .new(let name, let base):
          self.status = "Creating worktree…"
          path = try await self.createWorktree(profile: profile, source: source, name: name, base: base)
          createdName = name.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : name
        }
        try Task.checkCancellation()
        guard self.generation == attempt, self.matchesWorkspaceLocation(location) else { return }
        guard let forkSource else {
          result = (path, nil)
          return
        }
        self.status = "Forking chat…"
        let info = try await forkSource.client.forkSession(forkSource.sessionID, cwd: source, destinationCwd: path)
        try Task.checkCancellation()
        guard self.generation == attempt, let index = self.index else { return }
        guard let info, !info.sessionID.isEmpty, info.sessionID != forkSource.sessionID,
          self.bookmarks[index].sessions.allSatisfy({ $0.sessionID != info.sessionID }) else {
          throw WorkspaceFileError("The host did not return a new chat.")
        }
        result = (path, RemoteConversation(sessionID: info.sessionID, cwd: path, title: info.title,
          updatedAt: info.updatedAt ?? Date()))
      } catch {
        if !(error is CancellationError) && !Task.isCancelled { failure = error.localizedDescription }
      }
    }
  }

  private func createWorktree(profile: RemoteHostConnection, source: String, name: String, base: String) async throws -> String {
    let connection = try profile.workspace(cwd: source)
    let path: String
    do { path = try await connection.createWorktree(name: name, base: base) }
    catch {
      await connection.close()
      throw error
    }
    await connection.close()
    guard RemoteWorkspacePath.isAbsolute(path) else {
      throw WorkspaceFileError("The host did not return a worktree path. Check Worktrees before trying again.")
    }
    return path
  }

  func organizeChat(_ id: String, hostID: String, action: ACPSessionAction, title: String?,
    onDelete: (() -> Void)? = nil
  ) throws {
    guard hostID == selectedHostID, let index,
      let session = bookmarks[index].sessions.first(where: { $0.id == id }), let sessionID = session.sessionID
    else { throw JSONRPCError.invalidParams("This remote chat is no longer available.") }
    guard !busy, operation == nil else { throw JSONRPCError.invalidParams("Wait for the current host operation to finish.") }
    switch action {
    case .rename:
      guard bookmarks[index].canManageSessions == true else {
        throw JSONRPCError.invalidParams("This host does not support renaming chats.")
      }
      guard let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw JSONRPCError.invalidParams("Enter a title for the chat.")
      }
    case .pin, .unpin, .archive, .restore:
      guard bookmarks[index].canOrganizeSessions == true, session.hasSavedHistory else {
        throw JSONRPCError.invalidParams("This host does not support organizing this chat.")
      }
    case .delete:
      guard bookmarks[index].canManageSessions == true else {
        throw JSONRPCError.invalidParams("This host does not support deleting chats.")
      }
      guard conversationID != id || !responding else {
        throw JSONRPCError.invalidParams("Stop the current reply before deleting this chat.")
      }
    case .fork, .move:
      throw JSONRPCError.invalidParams("Unsupported chat history action.")
    }
    let profile = bookmarks[index].profile
    run(disconnectOnFailure: false) {
      let attempt = self.generation
      let previousStatus = self.status
      let actionStatus = action == .delete ? "Deleting chat…" : "Updating chat…"
      self.status = actionStatus
      defer {
        if self.generation == attempt, self.status == actionStatus { self.status = previousStatus }
      }
      let result = try await self.withHostClient(profile, existing: self.connected ? self.client : nil) { client in
        try await client.manageSession(sessionID, cwd: session.cwd, action: action, title: title)
      }
      if let result, result.sessionID != sessionID {
        throw JSONRPCError.invalidParams("The host returned a different chat.")
      }
      if action == .delete {
        if let index = self.bookmarks.firstIndex(where: { $0.id == hostID }) {
          self.bookmarks[index].sessions.removeAll { $0.id == id && $0.sessionID == sessionID }
        }
        if self.selectedHostID == hostID, self.conversationID == id {
          self.disconnect()
          self.conversationID = ""
          self.messages = []
          self.status = ""
        }
        let deletionGeneration = self.generation
        do { try await self.persist() } catch {
          if self.generation == deletionGeneration { self.error = error.localizedDescription }
        }
        onDelete?()
        return
      }
      try Task.checkCancellation()
      guard self.generation == attempt, self.selectedHostID == hostID, let index = self.index,
        let current = self.bookmarks[index].sessions.firstIndex(where: { $0.id == id && $0.sessionID == sessionID })
      else { return }
      var updated = self.bookmarks[index].sessions[current]
      if let result { updated.applyOrganization(result) }
      switch action {
      case .rename: updated.title = result?.title ?? title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? updated.title
      case .pin, .unpin: updated.isPinned = result?.isPinned ?? (action == .pin)
      case .archive, .restore: updated.isArchived = result?.isArchived ?? (action == .archive)
      case .delete, .fork, .move: return
      }
      updated.updatedAt = result?.updatedAt ?? Date()
      self.bookmarks[index].sessions[current] = updated
      try await self.persist()
    }
  }

  private func withHostClient<T: Sendable>(_ profile: RemoteHostConnection, existing: (any RemoteSessionClient)? = nil,
    perform: (any RemoteSessionClient) async throws -> T) async throws -> T {
    if let existing { return try await perform(existing) }
    let client = try profile.makeSession()
    let outcome: Result<T, Error>
    do { outcome = .success(try await perform(client)) }
    catch { outcome = .failure(error) }
    await client.disconnect()
    return try outcome.get()
  }

  private func refreshLegacyCapabilities(hostID: String, profile: RemoteHostConnection, generation attempt: Int) {
    guard generation == attempt, selectedHostID == hostID, let index,
      bookmarks[index].canManageSessions == nil, capabilityLookup == nil else { return }
    capabilityLookup = Task {
      defer { if generation == attempt { capabilityLookup = nil } }
      do {
        let snapshot = try await withHostClient(profile) { try await $0.workspace() }
        try Task.checkCancellation()
        guard generation == attempt, selectedHostID == hostID, let index = self.index,
          bookmarks[index].canManageSessions == nil else { return }
        bookmarks[index].recordCapabilities(snapshot)
        let metadata = Dictionary((snapshot?.sessions ?? []).map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first })
        for i in bookmarks[index].sessions.indices {
          if let id = bookmarks[index].sessions[i].sessionID, let session = metadata[id] {
            bookmarks[index].sessions[i].applyOrganization(session)
          }
        }
        try await persist()
      } catch {
        if generation == attempt, !(error is CancellationError) {
          self.error = "Could not check which chat actions the host supports: \(error.localizedDescription)"
        }
      }
    }
  }

  func send(_ prompt: RemotePromptRequest, messageID: UUID = UUID(), onAcceptance: ((Bool) -> Void)? = nil) throws {
    guard operation == nil, !busy, connected, !conversationID.isEmpty, let client else {
      onAcceptance?(false)
      return
    }
    let text: String
    if prompt.attachments.isEmpty {
      text = prompt.text
    } else {
      if !canAttachImages, prompt.attachments.contains(where: { if case .image = $0 { true } else { false } }) {
        throw JSONRPCError.invalidParams("This host does not accept image attachments.")
      }
      // Check the combined payload before saving the turn and acknowledging the Android draft.
      let blocks = try ACP.promptBlocks(text: prompt.draft, attachments: prompt.attachments)
      if client is ACPClient {
        text = blocks.compactMap { $0.objectValue?["text"]?.stringValue }.joined(separator: "\n")
      } else {
        text = try prompt.textIncludingAttachments()
      }
    }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      onAcceptance?(false)
      return
    }
    var prompt = prompt
    prompt.clientMessageID = messageID
    var accepted = false
    let delivery = (id: messageID, hostID: selectedHostID, chatID: conversationID)
    run(onFinish: { if !accepted { onAcceptance?(false) } }) {
      let attempt = self.generation
      let previousMessages = self.messages
      let conversation = self.index.flatMap { index in
        self.bookmarks[index].sessions.first(where: { $0.id == self.conversationID })
      }
      self.messages.append(RemoteMessage(id: messageID, role: "user", text: text))
      if let index = self.index, let c = self.bookmarks[index].sessions.firstIndex(where: { $0.id == self.conversationID }),
        self.bookmarks[index].sessions[c].title == "New chat" {
        self.bookmarks[index].sessions[c].title = String(text.prefix(80))
      }
      self.status = "Replying…"
      do { try await self.persistConversation() } catch {
        if self.generation == attempt {
          self.messages = previousMessages
          if let conversation, let index = self.index,
            let c = self.bookmarks[index].sessions.firstIndex(where: { $0.id == conversation.id }) {
            self.bookmarks[index].sessions[c] = conversation
          }
        }
        throw error
      }
      accepted = true
      onAcceptance?(true)
      try Task.checkCancellation()
      try await self.promptAndSave(displayText: text, after: messageID) {
        if client is ACPClient { self.pendingACPPrompt = messageID }
        do {
          let reason = try await client.prompt(prompt) { _ in }
          if self.pendingACPPrompt == messageID { self.pendingACPPrompt = nil }
          self.deliveredPrompt = delivery
          return reason
        } catch let failure as OpenCodeClient.SessionFailure {
          // A provider error still confirms that the host received the prompt.
          self.deliveredPrompt = delivery
          throw failure
        }
      }
    }
  }

  func stop() {
    question.cancel()
    answer(nil)
    if connected, responding || activeReplyID != nil, let client {
      status = "Stopping…"
      Task { await client.cancel() }
    } else {
      operation?.cancel()
    }
  }

  func setMessagePinned(_ id: String, hostID: String, conversationID: String, pinned: Bool) throws {
    guard connected, operation == nil, canPinMessages, let client,
      selectedHostID == hostID, self.conversationID == conversationID,
      let remoteID = messages.first(where: { $0.id.uuidString == id })?.remoteID else {
      throw JSONRPCError.invalidParams("This remote message is unavailable for pinning.")
    }
    run(disconnectOnFailure: false) {
      let attempt = self.generation
      try await client.setMessagePinned(remoteID, pinned: pinned)
      try Task.checkCancellation()
      guard self.generation == attempt else { return }
      if let position = self.messages.firstIndex(where: { $0.remoteID == remoteID }) {
        self.messages[position].isPinned = pinned
      }
      try await self.persistConversation(touch: false)
    }
  }

  func retryMessage(_ id: String, restarting: Bool = false) {
    guard !busy, connected, let client,
      let selected = messages.first(where: { $0.id.uuidString == id }) else { return }
    if canReplayPrompt, let remoteID = selected.remoteID {
      run {
        let attempt = self.generation
        do {
          try await self.promptAndSave {
            try await client.replayPrompt(remoteID, restarting: restarting) { _ in }
          }
        } catch let failure as JSONRPCError where failure.code == JSONRPCError.invalidParams {
          if self.generation == attempt { self.error = failure.localizedDescription }
        }
      }
    } else if selected.role == "user" {
      changeMessage(id, text: selected.text, restarting: restarting)
    }
  }

  private var retryPromptID: String? {
    guard connected, operation == nil, canReplayPrompt, replyFailure?.conversationID == conversationID,
      let remoteID = replyFailure?.retryRemoteID, let message = messages.last,
      message.role == "user", message.remoteID == remoteID else { return nil }
    return message.id.uuidString
  }

  func retryFailedReply(_ id: String, hostID: String, conversationID: String) {
    guard selectedHostID == hostID, self.conversationID == conversationID, id == retryPromptID else { return }
    retryMessage(id)
  }

  func changeMessage(_ id: String, text: String?, restarting: Bool = false) {
    guard !busy, connected, canRewind, let client,
      let position = messages.firstIndex(where: { $0.id.uuidString == id }),
      let remoteID = messages[position].remoteID,
      text == nil || messages[position].role == "user" else { return }
    let prefix = restarting ? [] : Array(messages.prefix(position))
    run {
      try await client.rewind(to: restarting ? nil : remoteID)
      try Task.checkCancellation()
      self.messages = prefix
      if let text {
        let message = RemoteMessage(role: "user", text: text)
        self.messages.append(message)
        try await self.promptAndSave(displayText: text, after: message.id) {
          try await client.prompt(RemotePromptRequest(text: text)) { _ in }
        }
      } else {
        if self.replyFailure?.conversationID == self.conversationID { self.replyFailure = nil }
        try await self.persistConversation()
      }
    }
  }

  private func promptAndSave(displayText: String = "", after messageID: UUID? = nil,
    _ prompt: () async throws -> ProviderStopReason) async throws {
    let attempt = generation
    let replyID = messageID ?? UUID()
    admittedOpenCodePrompt = nil
    activeReplyID = replyID
    // Replay can use a host prompt that has no visible text in the cache.
    let previousReplies = messageID == nil ? Set(messages.filter { $0.role == "assistant" }.map(\.id)) : []
    if replyFailure?.conversationID == conversationID { replyFailure = nil }
    defer {
      if generation == attempt {
        modelRetry = nil
        activeReplyID = nil
      }
    }
    let reason: ProviderStopReason
    do {
      reason = try await prompt()
    } catch let failure as OpenCodeClient.SessionFailure {
      try Task.checkCancellation()
      guard generation == attempt else { return }
      if admittedOpenCodePrompt?.id == replyID { admittedOpenCodePrompt = nil }
      replyFailure = (conversationID, failure.errorDescription ?? "OpenCode session failed.", nil)
      status = "Connected"
      try await persistConversation()
      return
    }
    try Task.checkCancellation()
    guard generation == attempt else { return }
    if admittedOpenCodePrompt?.id == replyID { admittedOpenCodePrompt = nil }
    status = "Connected"
    try await persistConversation()
    guard generation == attempt, !Task.isCancelled, reason != .cancelled,
      replyFailure?.conversationID != conversationID else { return }
    let replies: ArraySlice<RemoteMessage>
    if let messageID {
      guard let promptIndex = messages.lastIndex(where: {
        $0.role == "user" && ($0.id == messageID || $0.text == displayText)
      }) else { return }
      replies = messages.dropFirst(promptIndex + 1)
    } else {
      replies = messages[...]
    }
    guard let reply = replies.last(where: {
      $0.role == "assistant" && !previousReplies.contains($0.id)
        && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }) else { return }
    completedReply = (replyID, selectedHostID, conversationID, reply.id)
  }

  func setOption(_ id: String, value: String) {
    guard !busy, connected, let client else { return }
    run(disconnectOnFailure: false) {
      let attempt = self.generation
      let value = try JSONDecoder().decode(JSONValue.self, from: Data(value.utf8))
      let updated = try await client.setConfigurationOption(id: id, value: value)
      guard self.generation == attempt, !Task.isCancelled else { return }
      self.options = updated
    }
  }

  func matchesWorkspaceLocation(_ location: MobileWorkspaceLocation) -> Bool {
    guard let index, location.hostID == selectedHostID, !location.cwd.isEmpty else { return false }
    if location.chatID.isEmpty { return location.cwd == selectedFolder }
    return location.chatID == conversationID && bookmarks[index].sessions.contains {
      $0.id == location.chatID && $0.cwd == location.cwd
    }
  }

  func prepareWorkspace(_ location: MobileWorkspaceLocation? = nil) throws {
    let target = location ?? .init(hostID: selectedHostID, cwd: selectedFolder, chatID: "")
    guard let index, matchesWorkspaceLocation(target) else {
      throw WorkspaceFileError("The remote project changed. Open the workspace again.")
    }
    workspace.configure(target, profile: bookmarks[index].profile, preparation: preparation)
  }

  func workspaceTodos(in location: MobileWorkspaceLocation,
    request: ACPWorkspaceTodoRequest, requestID: String
  ) throws {
    try prepareWorkspace(location)
    let chatID = location.chatID
    let chatClient = chatID.isEmpty ? nil : client as? ACPClient
    guard chatID.isEmpty || (connected && chatClient != nil) else {
      workspace.review.showTodoError("Reconnect this chat to manage its to-dos.")
      return
    }
    workspace.updateTodos(request, requestID: requestID, chatID: chatID, client: chatClient)
  }

  func shell(id: String, hostID: String, cwd: String, remoteID: String, offset: Int) throws -> MobileShell {
    guard let profile = bookmarks.first(where: { $0.id == hostID })?.profile, !cwd.isEmpty else {
      throw WorkspaceFileError("Choose an approved host and project first.")
    }
    return MobileShell(id: id, cwd: cwd, profile: profile, preparation: preparation,
      remoteID: remoteID, offset: offset)
  }

  func runTerminal(id: String, hostID: String, cwd: String, script: String) {
    let profile = bookmarks.first { $0.id == hostID }?.profile
    terminal.run(id: id) {
      guard let profile, !cwd.isEmpty,
        !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { throw JSONRPCError.invalidParams("Choose an approved remote host and project folder first.") }
      if profile.backend != .openCode { try await self.preparation?.value }
      try Task.checkCancellation()
      let connection = try profile.workspace(cwd: cwd)
      do {
        let result = try await connection.run(script) { output in
          await self.terminal.update(id: id, output: output)
        }
        await connection.close()
        return result
      } catch {
        await connection.close()
        throw error
      }
    }
  }

  func selectFolder(_ cwd: String) {
    guard selectedFolder != cwd else { return }
    if workspace.location?.chatID.isEmpty == true { workspace.close() }
    clearNewChatAgents()
    selectedFolder = cwd
  }

  func disconnect() {
    question.cancel()
    workspace.close()
    clearNewChatAgents()
    finishHistoryReplay(discard: true)
    generation += 1
    connectingConversation = false
    reconnectTask?.cancel()
    reconnectTask = nil
    reconnectDelay = 1
    shouldReconnect = false
    connectionFailure = nil
    capabilityLookup?.cancel()
    capabilityLookup = nil
    operation?.cancel()
    operation = nil
    answer(nil)
    let old = client
    client = nil
    busy = false
    discovering = false
    connected = false
    modelRetry = nil
    activeReplyID = nil
    admittedOpenCodePrompt = nil
    pendingACPPrompt = nil
    responding = false
    options = []
    canRewind = false
    canPinMessages = false
    canAttachImages = false
    canReplayPrompt = false
    canInspectAgents = false
    status = "Disconnected"
    Task { await old?.disconnect() }
  }

  func editHost(_ id: String, name: String?, remove: Bool = false, pin: Bool = false) {
    guard let i = bookmarks.firstIndex(where: { $0.id == id }) else { return }
    if remove {
      if selectedHostID == id { disconnect(); selectedHostID = ""; conversationID = ""; messages = [] }
      bookmarks.remove(at: i)
    } else if pin { bookmarks[i].pinned.toggle() }
    else if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      bookmarks[i].profile.name = name
    }
    let bookmarks = bookmarks
    let file = directory.appendingPathComponent("bookmarks.json")
    MobileRemoteDisk.queue.async { [weak self] in
      do { try ACPStateFiles.write(bookmarks, to: file) } catch {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in self?.error = message }
      }
    }
  }

  func answer(_ option: String?, id: UUID? = nil) {
    guard id == nil || permission?.id == id else { return }
    permission = nil
    let reply = permissionReply
    permissionReply = nil
    reply?.resume(returning: option)
  }

  private func ask(_ request: JSONValue, generation attempt: Int) async -> String? {
    guard generation == attempt, !Task.isCancelled, permissionReply == nil else { return nil }
    let id = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled { continuation.resume(returning: nil); return }
        permission = (id, request)
        permissionReply = continuation
      }
    } onCancel: { Task { @MainActor [weak self] in self?.answer(nil, id: id) } }
  }

  private func makeClient(_ profile: RemoteHostConnection, cwd: String? = nil,
    session: String? = nil, resumeID: String? = nil, updates: Bool = false,
    generation attempt: Int = 0) throws -> any RemoteSessionClient {
    let onUpdate: (@Sendable (JSONValue) async -> Void)?
    if updates { onUpdate = { [weak self] update in await self?.receive(update, generation: attempt) } }
    else { onUpdate = nil }
    return try profile.makeSession(cwd: cwd, sessionID: session, resumeID: resumeID, onUpdate: onUpdate,
      onQuestion: { [weak self] question in
        guard let self, await self.generation == attempt else { throw CancellationError() }
        return try await self.question.ask(question)
      },
      onPermission: { [weak self] request in await self?.ask(request, generation: attempt) },
      onDisconnect: { [weak self] in await self?.connectionClosed(generation: attempt) },
      onConnectionFailure: { [weak self] error in await self?.connectionClosed(generation: attempt, failure: error) })
  }

  private func makeACPClient(_ profile: ACPRemoteConnection, generation attempt: Int) -> ACPClient {
    ACPClient(configuration: .init(command: profile.name, permission: .reject,
      remoteWorkingDirectory: profile.cwd, readClientFiles: false, webSocketURL: profile.url,
      bearerToken: profile.token, forwirohInvitation: profile.forwirohInvitation),
      onDisconnect: { [weak self] in await self?.connectionClosed(generation: attempt) })
  }

  private func connectionClosed(generation attempt: Int, failure: any Error = JSONRPCTransportError.closed) async {
    guard generation == attempt, client != nil, operation?.isCancelled != true else { return }
    connectionFailure = failure
    question.cancel()
    shouldReconnect = RemoteConnectionRecovery.shouldRetry(failure)
    let saveReply = responding && operation == nil
    connected = false
    responding = false
    modelRetry = nil
    status = "Disconnected"
    answer(nil)
    if operation == nil { busy = false }
    if saveReply { await saveObservedReply(generation: attempt) }
    if generation == attempt, operation == nil {
      if shouldReconnect { scheduleReconnect() }
      else { error = failure.localizedDescription }
    }
  }

  private func receive(_ value: JSONValue, generation attempt: Int) async {
    guard generation == attempt, let fields = value.objectValue,
      let kind = fields["sessionUpdate"]?.stringValue else { return }
    if kind == "config_option_update" {
      options = RemoteSessionOption.parse(fields["configOptions"])
    } else if kind == "_pmai/prompt_admitted", client is OpenCodeClient,
      let id = fields["clientPromptId"]?.stringValue.flatMap(UUID.init(uuidString:)),
      id == activeReplyID, let message = messages.last(where: { $0.id == id && $0.role == "user" }) {
      admittedOpenCodePrompt = (id, fields["precedingPromptId"]?.stringValue, message.text)
      deliveredPrompt = (id, selectedHostID, conversationID)
    } else if kind == "_pmai/session_state" {
      modelRetry = MobileModelRetry.decode(fields["retry"])
      if let turn = fields["lastTurn"]?.objectValue { observeACPTurn(turn) }
      if let error = fields["replyError"] {
        if let message = error.stringValue, !message.isEmpty {
          replyFailure = (conversationID, message, fields["retryPromptId"]?.stringValue)
        } else if replyFailure?.conversationID == conversationID {
          replyFailure = nil
        }
      }
      if let running = fields["running"]?.boolValue {
        let finished = responding && !running
        responding = running
        if !running, let turn = fields["completedTurn"]?.objectValue { finishObservedOpenCodeReply(turn) }
        if connected, operation == nil {
          busy = running
          status = running ? "Replying…" : "Connected"
          if finished {
            answer(nil)
            await saveObservedReply(generation: attempt)
          }
        }
      }
    } else if kind == ACP.Update.agentMessageChunk.rawValue,
      let metadata = fields["_meta"]?.objectValue?["pmai"]?.objectValue, metadata["replyError"]?.boolValue == true {
      replyFailure = (conversationID, ACP.ContentBlock.text(from: fields["content"]), metadata["retryPromptId"]?.stringValue)
    } else if kind == "_pmai/message_snapshot" {
      let previous = cachedHistory ?? messages
      let restored = await Task.detached(priority: .userInitiated) {
        var messages = previous
        ACPConversationTranscript.apply(value, to: &messages)
        return messages
      }.value
      guard generation == attempt, !Task.isCancelled else { return }
      messages = restored
      cachedHistory = nil
    } else {
      ACPConversationTranscript.apply(value, to: &messages)
    }
  }

  private func observeACPTurn(_ turn: [String: JSONValue]) {
    guard client is ACPClient, let pending = pendingACPPrompt,
      turn["promptId"]?.stringValue.flatMap(UUID.init(uuidString:)) == pending,
      let outcome = turn["outcome"]?.stringValue
    else { return }
    deliveredPrompt = (pending, selectedHostID, conversationID)
    // Let the original request finish normally when its connection is open.
    guard pending != activeReplyID, outcome != "running" else { return }
    pendingACPPrompt = nil
    guard outcome == "succeeded", let replyID = turn["replyId"]?.stringValue,
      let reply = messages.last(where: { $0.role == "assistant" && $0.remoteID == replyID })
    else { return }
    completedReply = (pending, selectedHostID, conversationID, reply.id)
  }

  private func finishObservedOpenCodeReply(_ turn: [String: JSONValue]) {
    guard client is OpenCodeClient, let pending = admittedOpenCodePrompt, let remoteID = turn["promptId"]?.stringValue,
      let index = messages.lastIndex(where: { $0.role == "user" && $0.remoteID == remoteID }),
      messages[..<index].last(where: { $0.role == "user" })?.remoteID == pending.precedingPromptID,
      turn["precedingPromptId"]?.stringValue == pending.precedingPromptID,
      messages[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        == pending.text.trimmingCharacters(in: .whitespacesAndNewlines)
    else { return }
    admittedOpenCodePrompt = nil
    guard turn["outcome"]?.stringValue == "succeeded",
      let reply = messages[(index + 1)...].last(where: {
        $0.role == "assistant" && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      })
    else { return }
    completedReply = (pending.id, selectedHostID, conversationID, reply.id)
  }

  private func finishHistoryReplay(discard: Bool = false) {
    guard let cachedHistory else { return }
    if discard || messages.isEmpty { messages = cachedHistory }
    self.cachedHistory = nil
  }

  private func saveObservedReply(generation attempt: Int) async {
    do { try await persistConversation() } catch {
      if generation == attempt { self.error = error.localizedDescription }
    }
  }

  private func run(
    discovery: Bool = false, disconnectOnFailure: Bool = true,
    onFinish: (() -> Void)? = nil, _ body: @escaping @MainActor () async throws -> Void
  ) {
    guard operation == nil else { return }
    busy = !discovery
    discovering = discovery
    error = ""
    let attempt = generation
    let startedConnected = connected
    operation = Task {
      defer { onFinish?() }
      var reconnect: Bool? = nil
      do {
        await loadBookmarks()
        try await preparation?.value
        try Task.checkCancellation()
        try await body()
      } catch {
        guard generation == attempt else { return }
        let cancelled = Task.isCancelled || error is CancellationError
        self.error = cancelled ? "" : error.localizedDescription
        if disconnectOnFailure {
          let failure = (startedConnected ? connectionFailure : nil) ?? error
          // ACP wraps prompt errors after closing the client. Recovery opens the chat only.
          reconnect = RemoteConnectionRecovery.shouldRetry(failure)
            || (startedConnected && (failure as? ProviderPolicyError)?.code == "acp_prompt_failed")
          finishHistoryReplay(discard: true)
          connected = false
          responding = false
          modelRetry = nil
          status = cancelled ? (connectingConversation ? "Disconnected" : "Stopped") : "Connection failed"
          let old = client
          client = nil
          await old?.disconnect()
          guard generation == attempt else { return }
          do { try await persistConversation() } catch {
            if generation == attempt { self.error = error.localizedDescription }
          }
        }
      }
      guard generation == attempt else { return }
      if !responding { answer(nil) }
      busy = connected && responding
      discovering = false
      operation = nil
      if !connected {
        if let reconnect { shouldReconnect = reconnect }
        if Task.isCancelled { shouldReconnect = false }
        scheduleReconnect()
      }
    }
  }

  private func persistConversation(touch: Bool = true) async throws {
    if let index, let c = bookmarks[index].sessions.firstIndex(where: { $0.id == conversationID }) {
      bookmarks[index].sessions[c].messages = messages
      if touch { bookmarks[index].sessions[c].updatedAt = Date() }
    }
    try await persist()
  }

  private func persist() async throws {
    let bookmarks = bookmarks
    let directory = directory
    let file = directory.appendingPathComponent("bookmarks.json")
    try await MobileRemoteDisk.run {
      try ACPStateFiles.createDirectory(directory)
      try ACPStateFiles.write(bookmarks, to: file)
    }
  }

  func snapshotBuilder() -> @Sendable () -> [String: Any] {
    let selected = index.map { bookmarks[$0] }
    let bookmarks = bookmarks
    let selectedHostID = selectedHostID
    let connected = connected
    let permission = permission
    let options = options
    let messages = cachedHistory ?? messages
    let state = MobileSnapshotFields(values: workspace.snapshot.merging([
      "selectedHostID": selectedHostID, "selectedFolder": selectedFolder,
      "batteryPercent": battery?.percent ?? -1, "pluggedIn": battery?.pluggedIn ?? false,
      "selectedBackend": (selected?.profile.backend ?? .acp).rawValue,
      "conversationID": conversationID, "connected": connected, "busy": busy, "discovering": discovering,
      "connectingConversation": connectingConversation, "reconnectScheduled": reconnectTask != nil,
      "activeReplyID": activeReplyID?.uuidString ?? "",
      "canRewind": canRewind, "canReplayPrompt": canReplayPrompt, "canAttachImages": canAttachImages,
      "canPinMessages": canPinMessages, "canInspectAgents": canInspectAgents,
      "newChatAgents": newChatAgents.map { ["id": $0.id, "name": $0.name, "detail": $0.detail] },
      "loadingNewChatAgents": loadingNewChatAgents, "newChatAgentsError": newChatAgentsError,
      "canForkWorktreeChat": connected && selected?.profile.backend != .openCode
        && selected?.sessions.contains(where: {
          $0.id == conversationID && $0.sessionID != nil && $0.hasSavedHistory
        }) == true,
      "terminal": terminal.snapshot,
      "canOrganizeSessions": selected?.canOrganizeSessions == true,
      "status": status, "error": error,
      "replyError": replyFailure?.conversationID == conversationID ? replyFailure?.message ?? "" : "",
      "replyRetry": modelRetry?.snapshot as Any? ?? NSNull(),
      "retryPromptID": retryPromptID ?? "",
      "completedReply": completedReply.map {
        ["id": $0.id.uuidString, "hostID": $0.hostID, "chatID": $0.chatID, "messageID": $0.messageID.uuidString]
      } as Any? ?? NSNull(),
      "deliveredPrompt": deliveredPrompt.map { ["id": $0.id.uuidString, "hostID": $0.hostID, "chatID": $0.chatID] } as Any? ?? NSNull(),
    ]) { _, value in value })
    return {
      var folders = selected?.folders ?? []
      var knownPaths = Set(folders.map(\.cwd))
      for cwd in (selected?.sessions.map(\.cwd) ?? []) + [selected?.profile.cwd ?? ""]
        where !cwd.isEmpty && knownPaths.insert(cwd).inserted
      {
        folders.append(.init(cwd: cwd, name: URL(fileURLWithPath: cwd).lastPathComponent))
      }
      var result = state.values
      result["permission"] = permission?.request.jsonObject ?? NSNull()
      result["permissionID"] = permission?.id.uuidString ?? ""
      result["options"] = options.map { $0.json.jsonObject }
      result["hosts"] = bookmarks.sorted { $0.pinned && !$1.pinned }.map { host -> [String: Any] in
        ["id": host.id, "name": host.profile.name, "address": host.profile.url.absoluteString,
          "pinned": host.pinned, "connected": host.id == selectedHostID && connected]
      }
      result["folders"] = folders.map { ["cwd": $0.cwd, "name": $0.name] }
      let sessions = (selected?.sessions ?? []).sorted { $0.updatedAt > $1.updatedAt }
      result["sessions"] = sessions.map { session -> [String: Any] in
        ["id": session.id, "title": session.title, "cwd": session.cwd,
          "updatedAt": session.updatedAt.timeIntervalSince1970,
          "pinned": session.isPinned == true, "archived": session.isArchived == true,
          "canManage": selected?.canManageSessions == true && session.sessionID != nil,
          "canOrganize": selected?.canOrganizeSessions == true && session.sessionID != nil && session.hasSavedHistory]
      }
      result["messages"] = messages.map { message -> [String: Any] in
        ["id": message.id.uuidString, "role": message.role, "text": message.text,
          "pinned": message.isPinned, "status": message.status ?? "", "remoteID": message.remoteID ?? ""]
      }
      return result
    }
  }
}
