import Foundation
import MaiACP
import MaiCore
import MaiUI
import Observation
import Security
import Synchronization

struct RemoteAgentBookmark: Codable, Identifiable, Sendable {
  var id = UUID()
  var name: String
  var url: URL
  var cwd: String
  var sessionID: String?
  var messages: [RemoteAgentMessage] = []
  var conversations: [RemoteAgentConversation]?
  var workspace: ACPWorkspaceSnapshot?
  var accentColor: String?
  var requiresApproval: Bool?
  var forwirohInvitation: String?
  var connectionProtocol: ACPRemoteProtocol?
  var revision: UUID?
  var backend: RemoteAgentBackend?
  var isPinned: Bool?
  var pinnedFolderPaths: [String]?
  var addedFolderPaths: [String]?
  var pinnedConversationIDs: [UUID]?
  var agentAccess: Bool?
  var terminalWorkingDirectory: String? {
    if !cwd.isEmpty { return cwd }
    return workspace?.folders.first?.cwd
  }

  func folderLabel(for cwd: String) -> String? {
    guard !cwd.isEmpty else { return nil }
    let folders = workspace?.folders ?? []
    let name = ACPWorkspaceFolder.displayName(
      for: cwd, name: folders.first(where: { $0.cwd == cwd })?.name)
    return folders.contains {
      $0.cwd != cwd && ACPWorkspaceFolder.displayName(for: $0.cwd, name: $0.name) == name
    } ? cwd : name
  }

  func connection(token: String, cwd: String) throws -> RemoteHostConnection {
    var connection: RemoteHostConnection
    if backend == .openCode {
      connection = .init(try OpenCodeConnection(name: name, url: url, token: token, cwd: cwd))
    } else {
      connection = .init(try ACPRemoteConnection(name: name, url: url, token: token, cwd: cwd,
        connectionProtocol: connectionProtocol ?? (url.scheme == "forwiroh" ? .forwiroh : nil)))
      connection.forwirohInvitation = forwirohInvitation
    }
    connection.requiresApproval = requiresApproval
    return connection
  }

  @MainActor func workspaceConnection(cwd: String, resumeID: String? = nil,
    browsingFolders: Bool = false) async throws -> WorkspaceConnection
  {
    let token = try await RemoteAgentStore.shared.connectionToken(for: id)
    return try connection(token: token, cwd: cwd)
      .workspace(resumeID: resumeID, browsingFolders: browsingFolders)
  }

  func makeClient(
    token: String, cwd: String, sessionID: String? = nil, resumeID: String? = nil,
    httpConfiguration: URLSessionConfiguration = .ephemeral,
    onUpdate: (@Sendable (JSONValue) async -> Void)? = nil,
    onQuestion: (@Sendable (UserQuestion) async throws -> UserQuestion.Answer)? = nil,
    onPermission: (@Sendable (JSONValue) async throws -> String?)? = nil,
    onPermissionResponse: (@Sendable (JSONValue) async throws -> ACPPermissionResponse?)? = nil,
    onDisconnect: (@Sendable () async -> Void)? = nil,
    onConnectionFailure: (@Sendable (any Error) async -> Void)? = nil
  ) throws -> any RemoteSessionClient {
    try connection(token: token, cwd: cwd).makeSession(sessionID: sessionID, resumeID: resumeID,
      followsLocalREPL: onUpdate != nil && resumeID != nil,
      configuration: httpConfiguration, onUpdate: onUpdate, onQuestion: onQuestion, onPermission: onPermission,
      onPermissionResponse: onPermissionResponse, onDisconnect: onDisconnect,
      onConnectionFailure: onConnectionFailure)
  }
}

struct RemoteAgentConversation: Codable, Identifiable, Equatable, Sendable {
  var id = UUID()
  var cwd: String
  var sessionID: String?
  var title = AgentChat.placeholderTitle
  var updatedAt = Date()
  var createdAt: Date? = Date()
  var messages: [RemoteAgentMessage] = []
  var systemPrompt: SystemPrompt?
  var unsentMessages: [RemoteUnsentMessage]?

  var isDisposable: Bool {
    AgentChat.isDisposable(
      title: title, hasConversation: !messages.isEmpty || unsentMessages?.isEmpty == false,
      isBusy: false, isKept: systemPrompt != nil)
  }

  private var displayMessages: some BidirectionalCollection<ChatMessage> {
    let createdAt = createdAt ?? updatedAt
    let pending = (unsentMessages ?? []).map(\.displayMessage)
    let source = pending.isEmpty ? messages : messages + pending
    return source.lazy.map {
      $0.presentation(createdAt: createdAt)
    }
  }

  var summary: ConversationSummary {
    .init(id: id, title: title, createdAt: createdAt ?? updatedAt, updatedAt: updatedAt,
      messages: displayMessages)
  }

  var presentation: Conversation {
    var result = presentationMetadata
    result.messages = Array(displayMessages)
    return result
  }

  var presentationMetadata: Conversation {
    var result = Conversation()
    result.id = self.id
    result.title = self.title
    result.createdAt = self.createdAt ?? self.updatedAt
    result.updatedAt = self.updatedAt
    return result
  }

  nonisolated func presentationForExport() async -> Conversation {
    await Task.detached(priority: .userInitiated) { presentation }.value
  }
}

private extension ACPWorkspaceSnapshot {
  var historySessions: [ACPSessionInfo] {
    guard canOrganizeSessions == true else { return sessions }
    // Older pmai hosts listed bare reconnect checkpoints alongside project chats.
    // Project listings include pin and archive metadata even when both are false.
    return sessions.filter {
      $0.isPinned != nil || $0.isArchived != nil || !AgentChat.isPlaceholderTitle($0.title)
    }
  }
}

private final class RemoteCacheWrites: Sendable {
  struct Write: Sendable {
    var bookmarks: [RemoteAgentBookmark]
    var completions: [CheckedContinuation<Void, any Error>] = []
    var reportsBackgroundFailure = false
  }

  let pending = Mutex<Write?>(nil)
}

private extension ACPConversationMessage {
  func presentation(createdAt fallback: Date) -> ChatMessage {
    var text = text
    if role == "thought" { text = "<think>\n\(text)\n</think>" }
    if role == "tool" || role == "plan" {
      if let name = toolName {
        if text == name {
          text = ""
        } else if text.hasPrefix(name + "\n") {
          text = String(text.dropFirst(name.count + 1))
        }
      }
      let failed = status == "error" || status == "failed"
      text = AgentTooling.makeRunBlock(
        toolName: toolName ?? (role == "plan" ? "Plan" : "Remote"),
        argumentsJSON: toolInput?.compactJSONString ?? "",
        result: failed ? "Error: \(text)"
          : [status, text].compactMap { $0 }.joined(separator: "\n"), timing: toolTiming,
        activity: toolActivity)
    }
    return ChatMessage(
      id: id, role: ChatRole(rawValue: role) ?? .assistant, text: text,
      createdAt: createdAt ?? fallback)
  }
}

typealias RemoteAgentMessage = ACPConversationMessage

struct RemoteUnsentMessage: Codable, Identifiable, Equatable, Sendable {
  var message: RemoteAgentMessage
  var command: String?
  var skillID: String?
  var id: UUID { message.id }
  var request: RemotePromptRequest {
    RemotePromptRequest(text: message.text, command: command, skillID: skillID)
  }
  var displayMessage: RemoteAgentMessage {
    var result = message
    result.text = request.draft
    return result
  }
}

@MainActor @Observable
final class RemoteAgentStore {
  static let shared = RemoteAgentStore(cacheFile: nil)
  private(set) var connections: [RemoteAgentBookmark] = [] {
    didSet { cacheRevision += 1 }
  }
  private(set) var failedHostIDs: Set<UUID> = []
  var error: String?
  @ObservationIgnored private var draftSelections: [UUID: (hostID: UUID, conversationID: UUID)] = [:]
  @ObservationIgnored private var draftRevision = 0
  @ObservationIgnored private var didPruneStoredDrafts = false
  @ObservationIgnored private var loadTask: Task<[RemoteAgentBookmark], Error>?
  private(set) var isLoaded = false
  private(set) var cacheRevision = 0
  private let cacheWrites = RemoteCacheWrites()
  private let file: URL
  private let persistenceQueue = DispatchQueue(label: "io.github.trufae.mai.remote-cache", qos: .utility)
  @ObservationIgnored private var changingCredentials = false
  @ObservationIgnored private var credentialWaiters: [CheckedContinuation<Void, Never>] = []
  nonisolated private static let keychainQueue = DispatchQueue(
    label: "io.github.trufae.mai.remote-keychain", qos: .userInitiated)
  nonisolated private static let keychainService = "io.github.trufae.mai.acp-gateway"

  convenience init(file: URL) async {
    self.init(cacheFile: file)
    await load()
  }

  private init(cacheFile file: URL?) {
    let directory =
      file?.deletingLastPathComponent()
      ?? FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("RemoteAgents", isDirectory: true)
    self.file = file ?? directory.appendingPathComponent("connections.json")
  }

  func load() async {
    guard !isLoaded else { return }
    let task: Task<[RemoteAgentBookmark], Error>
    if let loadTask {
      task = loadTask
    } else {
      let file = file
      let queue = persistenceQueue
      task = Task {
        try await withCheckedThrowingContinuation { continuation in
          queue.async {
            continuation.resume(with: Result { try Self.read(file) })
          }
        }
      }
      loadTask = task
    }
    let result = await task.result
    guard !isLoaded else { return }
    switch result {
    case .success(let bookmarks): connections = bookmarks
    case .failure(let error): self.error = error.localizedDescription
    }
    isLoaded = true
    loadTask = nil
  }

  @discardableResult
  func add(
    _ profile: ACPRemoteConnection, replacing hostID: UUID? = nil, accentColor: String? = nil
  ) async throws -> UUID {
    try profile.validate()
    return try await add(
      name: profile.name, url: profile.url, token: profile.token, cwd: profile.cwd,
      backend: .acp, requiresApproval: profile.requiresApproval,
      connectionProtocol: profile.connectionProtocol, replacing: hostID, accentColor: accentColor,
      forwirohInvitation: profile.forwirohInvitation)
  }

  @discardableResult
  func add(
    _ profile: OpenCodeConnection, replacing hostID: UUID? = nil, accentColor: String? = nil
  ) async throws -> UUID {
    let validated = try OpenCodeConnection(
      name: profile.name, url: profile.url, token: profile.token, cwd: profile.cwd)
    return try await add(
      name: validated.name, url: validated.url, token: validated.token, cwd: validated.cwd,
      backend: .openCode, requiresApproval: false, connectionProtocol: nil,
      replacing: hostID, accentColor: accentColor)
  }

  private func add(
    name: String, url: URL, token: String, cwd: String, backend: RemoteAgentBackend,
    requiresApproval: Bool?, connectionProtocol: ACPRemoteProtocol?,
    replacing hostID: UUID?, accentColor: String?, forwirohInvitation: String? = nil
  ) async throws -> UUID {
    try await changeCredentials {
      // Reimporting the same endpoint updates its token without losing the chat.
      let existing = connections.firstIndex {
        hostID != nil ? $0.id == hostID : $0.url == url
      }
      guard hostID == nil || existing != nil else {
        throw JSONRPCError.invalidParams("This host changed while editing. Open it and try again.")
      }
      if let existing, connections[existing].url != url,
        connections.contains(where: { $0.url == url })
      {
        throw JSONRPCError.invalidParams("A host with this gateway URL already exists.")
      }
      let id = existing.map { connections[$0].id } ?? UUID()
      try await Self.keychain {
        try Self.writeToken(token, for: id, allowsAdding: true)
      }
      if let existing {
        connections[existing].name = name
        connections[existing].cwd = cwd
        connections[existing].url = url
        connections[existing].accentColor = accentColor
        connections[existing].requiresApproval = requiresApproval
        connections[existing].forwirohInvitation = forwirohInvitation
        connections[existing].connectionProtocol = connectionProtocol
        connections[existing].backend = backend
        connections[existing].revision = UUID()
      } else {
        connections.append(
          RemoteAgentBookmark(
            id: id, name: name, url: url, cwd: cwd, accentColor: accentColor,
            requiresApproval: requiresApproval, forwirohInvitation: forwirohInvitation,
            connectionProtocol: connectionProtocol,
            backend: backend))
      }
      setConnectionFailed(false, for: id)
      try await save()
      Task { await PocketMaiRemoteTools.shared.revoke(host: id.uuidString.lowercased()) }
      return id
    }
  }

  /// Credential writes and their bookmark updates are one transaction. Other host edits
  /// may proceed while Keychain IPC or the cache write is in flight.
  private func changeCredentials<T>(_ change: () async throws -> T) async throws -> T {
    await load()
    if changingCredentials {
      await withCheckedContinuation { credentialWaiters.append($0) }
    } else {
      changingCredentials = true
    }
    defer {
      if credentialWaiters.isEmpty { changingCredentials = false }
      else { credentialWaiters.removeFirst().resume() }
    }
    try Task.checkCancellation()
    return try await change()
  }

  /// Keychain IPC may wait on the security daemon; reconnects must not wait on the UI thread.
  func connectionToken(for id: UUID) async throws -> String {
    let token = try await Self.loadToken(for: id)
    try Task.checkCancellation()
    guard let token else {
      throw JSONRPCError.invalidParams("Reimport this connection's gateway token")
    }
    return token
  }

  nonisolated private static func loadToken(for id: UUID) async throws -> String? {
    try await keychain { try savedToken(for: id) }
  }

  nonisolated private static func keychain<T: Sendable>(
    _ operation: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      keychainQueue.async {
        continuation.resume(with: Result(catching: operation))
      }
    }
  }

  nonisolated private static func savedToken(for id: UUID) throws -> String? {
    var query = keychainQuery(id)
    query[kSecReturnData] = true
    query[kSecMatchLimit] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    try check(status)
    return (result as? Data).flatMap { String(data: $0, encoding: .utf8) }
  }

  nonisolated private static func writeToken(_ token: String, for id: UUID, allowsAdding: Bool) throws {
    let query = keychainQuery(id)
    let data = Data(token.utf8)
    let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
    guard status == errSecItemNotFound, allowsAdding else { try check(status); return }
    var item = query
    item[kSecValueData] = data
    item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    try check(SecItemAdd(item as CFDictionary, nil))
  }

  func forwirohRepairTarget(
    for profile: ACPRemoteConnection, editing host: RemoteAgentBookmark?
  ) throws -> RemoteAgentBookmark? {
    guard profile.connectionProtocol == .forwiroh, profile.forwirohInvitation != nil else { return nil }
    if let current = self.host(host?.id), current.url == profile.url { return current }
    if let matching = connections.first(where: { $0.url == profile.url }) { return matching }
    if let host, host.url.scheme == "forwiroh", host.url != profile.url {
      throw JSONRPCError.invalidParams("This QR belongs to a different Forwiroh host. Add it as a new host.")
    }
    return nil
  }

  func authorizeForwirohRepair(
    _ profile: ACPRemoteConnection, for host: RemoteAgentBookmark, clientName: String
  ) async throws -> ACPRemoteConnection {
    let previousToken = host.requiresApproval == true ? nil : try await Self.loadToken(for: host.id)
    try Task.checkCancellation()
    var approved = profile
    approved.requiresApproval = false
    approved.forwirohInvitation = nil
    if let previousToken {
      let client = ACPClient(configuration: .init(
        command: host.name, webSocketURL: host.url, bearerToken: previousToken))
      do {
        _ = try await client.workspace()
        await client.disconnect()
        approved.token = previousToken
        return approved
      } catch {
        await client.disconnect()
        if (error as? ACPClientError) != .gatewayUnauthorized { throw error }
      }
    }
    guard profile.requiresApproval == true else { return approved }
    try Task.checkCancellation()
    let client = ACPClient(configuration: .init(
      command: host.name, webSocketURL: host.url, bearerToken: profile.token))
    approved.token = try await client.requestPairing(
      clientID: host.id.uuidString.lowercased(), name: clientName)
    return approved
  }

  func acceptPairing(_ host: RemoteAgentBookmark, token: String) async throws {
    try await changeCredentials {
      guard let index = connections.firstIndex(where: { $0.id == host.id }),
        connections[index].revision == host.revision else { throw CancellationError() }
      try await Self.keychain { try Self.writeToken(token, for: host.id, allowsAdding: false) }
      connections[index].requiresApproval = false
      connections[index].forwirohInvitation = nil
      try await save()
    }
  }

  func update(_ hostID: UUID, conversation: RemoteAgentConversation) {
    guard let index = connections.firstIndex(where: { $0.id == hostID }) else { return }
    let host = connections[index]
    guard shouldKeep(conversation, in: host) else { return }
    var chats = host.conversations ?? []
    if let chatIndex = chats.firstIndex(where: { $0.id == conversation.id }) {
      guard chats[chatIndex] != conversation else { return }
      chats[chatIndex] = conversation
    } else {
      guard !conversation.isDisposable || conversation.sessionID != nil else { return }
      chats.append(conversation)
    }
    connections[index].conversations = chats
    saveInBackground()
  }

  func updateWorkspace(_ hostID: UUID, snapshot: ACPWorkspaceSnapshot) async {
    let hostRevision = host(hostID)?.revision
    while !Task.isCancelled,
      let index = connections.firstIndex(where: { $0.id == hostID }),
      connections[index].revision == hostRevision
    {
      let host = connections[index]
      let revision = cacheRevision
      let selected = selectedDrafts(in: hostID)
      let merged = await SidebarSearch.prepare {
        Self.mergeWorkspace(snapshot, into: host, keeping: selected)
      }
      guard !Task.isCancelled else { return }
      // Rebase discovery on intervening chat edits, pins and draft selections.
      guard cacheRevision == revision, selectedDrafts(in: hostID) == selected else { continue }
      if let merged {
        connections[index] = merged
        saveInBackground()
      }
      return
    }
  }

  nonisolated private static func mergeWorkspace(
    _ snapshot: ACPWorkspaceSnapshot, into host: RemoteAgentBookmark, keeping selected: Set<UUID>
  ) -> RemoteAgentBookmark? {
    var snapshot = snapshot
    snapshot.sessions = snapshot.historySessions
    var host = host
    var changed = host.workspace != snapshot
    host.workspace = snapshot
    let discoveredPaths = Set(snapshot.folders.map(\.cwd))
    let added = host.addedFolderPaths?.filter { !discoveredPaths.contains($0) }
    if added != host.addedFolderPaths {
      host.addedFolderPaths = added?.isEmpty == true ? nil : added
      changed = true
    }
    var chats = host.conversations ?? []
    var sessionIndices = Dictionary(chats.enumerated().compactMap { index, chat in
      chat.sessionID.map { ($0, index) }
    }, uniquingKeysWith: { first, _ in first })
    for session in snapshot.sessions {
      if Task.isCancelled { return nil }
      if let chatIndex = sessionIndices[session.sessionID] {
        if (chats[chatIndex].messages.isEmpty
          || (session.updatedAt ?? .distantPast) >= chats[chatIndex].updatedAt
        ), chats[chatIndex].title != session.title
          || (session.updatedAt != nil && chats[chatIndex].updatedAt != session.updatedAt) {
          chats[chatIndex].title = session.title
          chats[chatIndex].updatedAt = session.updatedAt ?? chats[chatIndex].updatedAt
          changed = true
        }
      } else {
        sessionIndices[session.sessionID] = chats.count
        chats.append(
          .init(
            id: UUID(uuidString: session.sessionID) ?? UUID(), cwd: session.cwd,
            sessionID: session.sessionID, title: session.title,
            updatedAt: session.updatedAt ?? .distantPast))
        changed = true
      }
    }
    let kept = prunedConversations(chats, in: host, keeping: selected)
    guard changed || kept.count != chats.count else { return nil }
    host.conversations = kept
    return host
  }

  func deleteConversation(_ id: UUID, hostID: UUID) {
    guard let index = connections.firstIndex(where: { $0.id == hostID }) else { return }
    let sessionID = connections[index].conversations?.first { $0.id == id }?.sessionID
    connections[index].conversations?.removeAll { $0.id == id }
    connections[index].workspace?.sessions.removeAll { $0.sessionID == sessionID }
    connections[index].pinnedConversationIDs?.removeAll { $0 == id }
    if connections[index].pinnedConversationIDs?.isEmpty == true {
      connections[index].pinnedConversationIDs = nil
    }
    saveInBackground()
  }

  func host(_ id: UUID?) -> RemoteAgentBookmark? {
    connections.first { $0.id == id }
  }

  func isHostPinned(_ id: UUID) -> Bool {
    host(id)?.isPinned == true
  }

  func toggleHostPin(_ id: UUID) {
    guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
    connections[index].isPinned = connections[index].isPinned == true ? nil : true
    saveInBackground()
  }

  func setConnectionFailed(_ failed: Bool, for id: UUID) {
    guard failedHostIDs.contains(id) != failed else { return }
    if failed {
      failedHostIDs.insert(id)
    } else {
      failedHostIDs.remove(id)
    }
  }

  func reconnect(_ id: UUID) {
    guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
    setConnectionFailed(false, for: id)
    connections[index].revision = UUID()
    saveInBackground()
  }

  func rename(_ id: UUID, to name: String) async throws {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.count <= 200 else {
      throw JSONRPCError.invalidParams("Enter a host name of 1 to 200 characters.")
    }
    guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
    connections[index].name = name
    try await save()
  }

  func setAgentAccess(_ enabled: Bool, for id: UUID) async throws {
    guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
    connections[index].agentAccess = enabled
    if !enabled {
      Task { await PocketMaiRemoteTools.shared.revoke(host: id.uuidString.lowercased()) }
    }
    try await save()
  }

  func addFolder(hostID: UUID, cwd: String) {
    guard RemoteWorkspacePath.isAbsolute(cwd),
      let index = connections.firstIndex(where: { $0.id == hostID }),
      connections[index].workspace?.folders.contains(where: { $0.cwd == cwd }) != true,
      connections[index].addedFolderPaths?.contains(cwd) != true else { return }
    // A chosen folder may not be in the host's inventory until its first chat starts.
    connections[index].addedFolderPaths = (connections[index].addedFolderPaths ?? []) + [cwd]
    saveInBackground()
  }

  nonisolated func folders(for host: RemoteAgentBookmark) -> [ACPWorkspaceFolder] {
    var folders = host.workspace?.folders ?? []
    var knownPaths = Set(folders.map(\.cwd))
    var paths = host.addedFolderPaths ?? []
    if host.workspace == nil { paths += [host.cwd] + (host.conversations ?? []).map(\.cwd) }
    for cwd in paths where !cwd.isEmpty && knownPaths.insert(cwd).inserted {
      folders.append(.init(cwd: cwd, name: ""))
    }
    var latest: [String: Date] = [:]
    func record(_ cwd: String, _ date: Date?) {
      guard let date, date > .distantPast else { return }
      latest[cwd] = max(latest[cwd] ?? date, date)
    }
    for session in host.workspace?.sessions ?? [] { record(session.cwd, session.updatedAt) }
    for chat in host.conversations ?? [] { record(chat.cwd, chat.updatedAt) }
    for index in folders.indices {
      let folder = folders[index]
      folders[index].name = ACPWorkspaceFolder.displayName(for: folder.cwd, name: folder.name)
      folders[index].updatedAt = [folder.updatedAt, latest[folder.cwd]]
        .compactMap { $0 }.max()
    }
    return FolderPinning.ordered(folders, pins: host.pinnedFolderPaths ?? [], id: \.cwd)
  }

  func toggleFolderPin(hostID: UUID, cwd: String) {
    guard let index = connections.firstIndex(where: { $0.id == hostID }),
      folders(for: connections[index]).contains(where: { $0.cwd == cwd })
    else { return }
    var pins = connections[index].pinnedFolderPaths ?? []
    FolderPinning.toggle(cwd, in: &pins)
    connections[index].pinnedFolderPaths = pins.isEmpty ? nil : pins
    saveInBackground()
  }

  nonisolated func conversations(
    for host: RemoteAgentBookmark, including selected: RemoteAgentConversation? = nil,
    matching matches: (RemoteAgentConversation) -> Bool = { _ in true }
  ) -> [RemoteAgentConversation] {
    let pins = Set(host.pinnedConversationIDs ?? [])
    var chats = host.conversations ?? []
    if let selected, !chats.contains(where: { $0.id == selected.id }) {
      chats.append(selected)
    }
    return chats.filter(matches).sorted {
      if pins.contains($0.id) != pins.contains($1.id) { return pins.contains($0.id) }
      if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
      return $0.id.uuidString < $1.id.uuidString
    }
  }

  func selectDraft(_ conversationID: UUID?, hostID: UUID?, owner: UUID) {
    let previous = draftSelections[owner]
    guard previous?.hostID != hostID || previous?.conversationID != conversationID else { return }
    draftRevision += 1
    draftSelections[owner] = if let hostID, let conversationID { (hostID, conversationID) } else { nil }
    guard let previous,
      let index = connections.firstIndex(where: { $0.id == previous.hostID })
    else { return }
    let host = connections[index]
    guard let chats = host.conversations,
      let chatIndex = chats.firstIndex(where: { $0.id == previous.conversationID }),
      !shouldKeep(chats[chatIndex], in: host)
    else { return }
    connections[index].conversations?.remove(at: chatIndex)
    saveInBackground()
  }

  func pruneStoredDrafts() async {
    while !didPruneStoredDrafts, !Task.isCancelled {
      let snapshot = connections
      let revision = cacheRevision
      let selectionRevision = draftRevision
      var selectedByHost: [UUID: Set<UUID>] = [:]
      for (hostID, conversationID) in draftSelections.values {
        selectedByHost[hostID, default: []].insert(conversationID)
      }
      let selected = selectedByHost
      let pruned = await Task.detached(priority: .utility) {
        Self.pruneStoredDrafts(in: snapshot, keeping: selected)
      }.value
      guard !didPruneStoredDrafts, !Task.isCancelled else { return }
      guard cacheRevision == revision, draftRevision == selectionRevision else { continue }
      didPruneStoredDrafts = true
      if let pruned {
        connections = pruned
        saveInBackground()
      }
    }
  }

  nonisolated private static func pruneStoredDrafts(
    in bookmarks: [RemoteAgentBookmark], keeping selected: [UUID: Set<UUID>]
  ) -> [RemoteAgentBookmark]? {
    var bookmarks = bookmarks
    var changed = false
    for index in bookmarks.indices {
      var host = bookmarks[index]
      let oldSnapshot = host.workspace
      let oldCount = host.conversations?.count
      host.workspace?.sessions = oldSnapshot?.historySessions ?? []
      if let chats = host.conversations {
        let kept = prunedConversations(chats, in: host, keeping: selected[host.id] ?? [])
        if kept.count != chats.count, host.workspace == nil {
          // Older offline caches also use chat paths as their folder inventory.
          var known: Set<String> = [""]
          let paths = ((host.addedFolderPaths ?? []) + [host.cwd] + chats.map(\.cwd))
            .filter { known.insert($0).inserted }
          host.addedFolderPaths = paths.isEmpty ? nil : paths
        }
        host.conversations = kept
      }
      guard host.workspace != oldSnapshot || host.conversations?.count != oldCount else { continue }
      bookmarks[index] = host
      changed = true
    }
    return changed ? bookmarks : nil
  }

  private func selectedDrafts(in hostID: UUID) -> Set<UUID> {
    Set(draftSelections.values.lazy.filter { $0.hostID == hostID }.map(\.conversationID))
  }

  nonisolated private static func prunedConversations(
    _ chats: [RemoteAgentConversation], in host: RemoteAgentBookmark, keeping selected: Set<UUID>
  ) -> [RemoteAgentConversation]
  {
    let listed = Set(host.workspace?.sessions.map(\.sessionID) ?? [])
    let pinned = Set(host.pinnedConversationIDs ?? [])
    return chats.filter { chat in
      !chat.isDisposable || selected.contains(chat.id) || pinned.contains(chat.id)
        || chat.sessionID.map { listed.contains($0) } == true
    }
  }

  private func shouldKeep(_ chat: RemoteAgentConversation, in host: RemoteAgentBookmark) -> Bool {
    if !chat.isDisposable || host.pinnedConversationIDs?.contains(chat.id) == true { return true }
    if draftSelections.values.contains(where: { $0.hostID == host.id && $0.conversationID == chat.id }) {
      return true
    }
    guard let sessionID = chat.sessionID else { return false }
    return host.workspace?.sessions.contains { $0.sessionID == sessionID } == true
  }

  func toggleConversationPin(hostID: UUID, conversationID: UUID) {
    guard let index = connections.firstIndex(where: { $0.id == hostID }),
      connections[index].conversations?.contains(where: { $0.id == conversationID }) == true
    else { return }
    // Keep device-local pins outside chat snapshots so streaming updates cannot overwrite them.
    var pins = connections[index].pinnedConversationIDs ?? []
    if pins.contains(conversationID) {
      pins.removeAll { $0 == conversationID }
    } else {
      pins.append(conversationID)
    }
    connections[index].pinnedConversationIDs = pins.isEmpty ? nil : pins
    let host = connections[index]
    if let chats = host.conversations, let chat = chats.first(where: { $0.id == conversationID }),
      !shouldKeep(chat, in: host)
    {
      connections[index].conversations?.removeAll { $0.id == conversationID }
    }
    saveInBackground()
  }

  nonisolated private static func read(_ file: URL) throws -> [RemoteAgentBookmark] {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data: Data
    do { data = try Data(contentsOf: file) }
    catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    return migrateConnections(try JSONDecoder().decode([RemoteAgentBookmark].self, from: data))
  }

  nonisolated private static func migrateConnections(_ bookmarks: [RemoteAgentBookmark])
    -> [RemoteAgentBookmark]
  {
    var hosts: [RemoteAgentBookmark] = []
    var indices: [URL: Int] = [:]
    for var connection in bookmarks {
      if connection.conversations == nil {
        connection.conversations = []
        if connection.sessionID != nil || !connection.messages.isEmpty {
          connection.conversations = [
            .init(
              id: connection.id, cwd: connection.cwd,
              sessionID: connection.sessionID,
              title: connection.messages.first(where: { $0.role == "user" })
                .flatMap { AgentChat.derivedTitle(from: $0.text) } ?? AgentChat.placeholderTitle,
              messages: connection.messages)
          ]
        }
        connection.sessionID = nil
        connection.messages = []
      }
      if let index = indices[connection.url] {
        if connection.isPinned == true { hosts[index].isPinned = true }
        hosts[index].conversations =
          (hosts[index].conversations ?? []) + (connection.conversations ?? [])
        for path in connection.pinnedFolderPaths ?? []
        where hosts[index].pinnedFolderPaths?.contains(path) != true {
          hosts[index].pinnedFolderPaths = (hosts[index].pinnedFolderPaths ?? []) + [path]
        }
        for id in connection.pinnedConversationIDs ?? []
        where hosts[index].pinnedConversationIDs?.contains(id) != true {
          hosts[index].pinnedConversationIDs = (hosts[index].pinnedConversationIDs ?? []) + [id]
        }
      } else {
        indices[connection.url] = hosts.count
        hosts.append(connection)
      }
    }
    return hosts
  }

  @discardableResult
  func remove(_ id: UUID) async -> Bool {
    do {
      try await changeCredentials {
        try await Self.keychain {
          let status = SecItemDelete(Self.keychainQuery(id) as CFDictionary)
          if status != errSecItemNotFound { try Self.check(status) }
        }
        Task { await PocketMaiRemoteTools.shared.revoke(host: id.uuidString.lowercased()) }
        connections.removeAll { $0.id == id }
        failedHostIDs.remove(id)
        try await save()
      }
      return true
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }

  private func save() async throws {
    try await withCheckedThrowingContinuation {
      enqueueCacheWrite(completion: $0)
    }
  }

  private func saveInBackground() {
    enqueueCacheWrite(completion: nil)
  }

  private func enqueueCacheWrite(completion: CheckedContinuation<Void, any Error>?) {
    let snapshot = connections
    let file = file
    let cacheWrites = cacheWrites
    // Keep only the newest queued snapshot while the disk is busy. Explicit
    // saves still wait for a write that contains their edit or a newer state.
    let needsWorker = cacheWrites.pending.withLock { pending in
      let needsWorker = pending == nil
      var write = pending ?? RemoteCacheWrites.Write(bookmarks: snapshot)
      write.bookmarks = snapshot
      if let completion { write.completions.append(completion) }
      else { write.reportsBackgroundFailure = true }
      pending = write
      return needsWorker
    }
    guard needsWorker else { return }
    persistenceQueue.async { [weak self] in
      let write = cacheWrites.pending.withLock { pending in
        let write = pending
        pending = nil
        return write
      }
      guard let write else { return }
      let result = Result { try Self.write(write.bookmarks, to: file) }
      for completion in write.completions { completion.resume(with: result) }
      if write.reportsBackgroundFailure, case .failure(let error) = result {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in self?.error = message }
      }
    }
  }

  func flushPersistence() async {
    await withCheckedContinuation { continuation in
      persistenceQueue.async { continuation.resume() }
    }
  }

  nonisolated private static func write(_ snapshot: [RemoteAgentBookmark], to file: URL) throws {
    try JSONEncoder().encode(snapshot).write(
      to: file, options: [.atomic, .completeFileProtectionUnlessOpen])
    // Device-local credentials and chats are not an iCloud settings export.
    var url = file
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try url.setResourceValues(values)
  }

  nonisolated private static func keychainQuery(_ id: UUID) -> [CFString: Any] {
    [
      kSecClass: kSecClassGenericPassword, kSecAttrService: keychainService,
      kSecAttrAccount: id.uuidString,
    ]
  }

  nonisolated private static func check(_ status: OSStatus) throws {
    guard status == errSecSuccess else {
      throw JSONRPCError.internalError(
        SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)")
    }
  }
}

struct RemoteAgentPermission: Identifiable, Sendable {
  let id: UUID
  let title: String
  let details: String
  let kind: String
  let rawInput: JSONValue?
  let supportsEditing: Bool
  let supportsYolo: Bool
  let isRunLimit: Bool
  let options: [Option]
  var localPromptID: String? = nil
  struct Option: Identifiable, Sendable {
    let id: String
    let name: String
    let kind: String
  }
}

private struct RemoteChatTimeline: Sendable {
  let revision: Int
  let source: [RemoteAgentMessage]
  let messages: [ChatMessage]
  let messageIDs: [UUID]
  let userMessageIDs: [UUID]
  let renderWindow: MessageRenderCache.RemoteWindow

  init(_ snapshot: RemoteAgentConversation, revision: Int, reusing previous: Self?) {
    self.revision = revision
    let pending = (snapshot.unsentMessages ?? []).map(\.displayMessage)
    let source = pending.isEmpty ? snapshot.messages : snapshot.messages + pending
    self.source = source
    let createdAt = snapshot.createdAt ?? snapshot.updatedAt
    let unchanged = previous.map { previous in
      zip(previous.source, source).prefix(while: { !Task.isCancelled && $0.0 == $0.1 }).count
    } ?? 0
    var rendered = previous.map { Array($0.messages.prefix(unchanged)) } ?? []
    rendered.reserveCapacity(source.count)
    for message in source.dropFirst(unchanged) {
      if Task.isCancelled { break }
      rendered.append(message.presentation(createdAt: createdAt))
    }
    messages = rendered
    renderWindow = MessageRenderCache.prepareRemoteWindow(rendered, reusing: previous?.renderWindow)
    if let previous, !Task.isCancelled, previous.source.count == source.count,
      zip(previous.source.dropFirst(unchanged), source.dropFirst(unchanged))
        .allSatisfy({ $0.0.id == $0.1.id && $0.0.role == $0.1.role })
    {
      messageIDs = previous.messageIDs
      userMessageIDs = previous.userMessageIDs
    } else {
      messageIDs = rendered.map(\.id)
      userMessageIDs = Array(rendered.lazy.filter { $0.role == .user }.map(\.id))
    }
  }
}

@MainActor @Observable
final class RemoteAgentChat {
  let bookmark: RemoteAgentBookmark
  private(set) var conversation: RemoteAgentConversation {
    didSet {
      if oldValue.unsentMessages != conversation.unsentMessages { timelineNeedsUpdate() }
    }
  }
  var messages: [RemoteAgentMessage] {
    didSet { timelineNeedsUpdate() }
  }
  private var timeline: RemoteChatTimeline?
  @ObservationIgnored private var presenting = false
  @ObservationIgnored private var timelineRevision = 0
  @ObservationIgnored private var timelineTask: Task<Void, Never>?
  var contextUsage: ContextUsage?
  var status = "Disconnected"
  var error: String?
  var busy = false
  var connected = false
  private(set) var isConnecting = false
  private(set) var responding = false
  private(set) var localREPL = false
  private(set) var localPromptID: String?
  private(set) var localPromptQuestion: String?
  let questions = UserQuestions()
  var waitingForInput: Bool { questions.waiting || localPromptID != nil || !permissions.isEmpty }
  private(set) var injecting = false
  var unsentPrompt: String?
  private var supportsInjection = false
  private var reconnectTask: Task<Void, Never>?
  private var reconnectDelay: Int? = 1
  private var shouldReconnect = false
  private(set) var configurationOptions: [RemoteSessionOption] = []
  private var settingsRefreshing = false
  private(set) var settingsSaving = false
  var settingsLoading: Bool { settingsRefreshing || settingsSaving }
  private(set) var settingsError: String?
  private var configurationLoaded = false
  var permissions: [RemoteAgentPermission] = []
  private var sessionID: String?
  var batteryClient: ACPClient? { connected ? client as? ACPClient : nil }
  private var client: (any RemoteSessionClient)?
  private var operation: Task<Void, Never>?
  private var pendingPrompt: UUID?
  private var pendingInjection: String?
  private var permissionReplies: [UUID: CheckedContinuation<ACPPermissionResponse?, Never>] = [:]
  private var generation = 0
  private var historyRewindSupported = false
  private var messageEditingSupported = false
  private var deleted = false
  private var connectingHistory: [RemoteAgentMessage]?
  @ObservationIgnored private var loadingMessages: [RemoteAgentMessage]?
  @ObservationIgnored private var pendingMessages: [RemoteAgentMessage]?
  @ObservationIgnored private var messagePublishTask: Task<Void, Never>?
  private(set) var promptCatalog = PromptCatalog(builtins: [])
  private var catalogTask: Task<Void, Never>?
  @ObservationIgnored private var catalogRequest: Task<PromptCatalog, Error>?
  private var catalogLoaded = false
  private let store: RemoteAgentStore
  private let isOffline: () -> Bool
  private let httpConfiguration: URLSessionConfiguration

  init(
    bookmark: RemoteAgentBookmark, conversation: RemoteAgentConversation,
    store: RemoteAgentStore = .shared, isOffline: @escaping () -> Bool = { false },
    httpConfiguration: URLSessionConfiguration = .ephemeral
  ) {
    self.bookmark = bookmark
    self.conversation = conversation
    self.store = store
    self.isOffline = isOffline
    self.httpConfiguration = httpConfiguration
    messages = conversation.messages
    sessionID = conversation.sessionID
    self.conversation.createdAt = conversation.createdAt ?? conversation.updatedAt
  }

  var presentation: Conversation {
    var result = conversation.presentationMetadata
    result.messages = timeline?.messages ?? []
    return result
  }

  var isPreparingPresentation: Bool {
    timeline == nil && (!messages.isEmpty || conversation.unsentMessages?.isEmpty == false)
  }

  var presentedMessageIDs: [UUID] { timeline?.messageIDs ?? [] }
  var presentedUserMessageIDs: [UUID] { timeline?.userMessageIDs ?? [] }
  var presentedTimelineRevision: Int? { timeline?.revision }

  func preparePresentation() async {
    if !presenting {
      presenting = true
      timelineNeedsUpdate()
    }
    await timelineTask?.value
  }

  func stopPreparingPresentation() {
    presenting = false
    timelineTask?.cancel()
    timelineTask = nil
  }

  func presentationForExport() async -> Conversation {
    await presentationSnapshot.presentationForExport()
  }

  private var presentationSnapshot: RemoteAgentConversation {
    var snapshot = conversation
    snapshot.messages = messages
    return snapshot
  }

  private func timelineNeedsUpdate() {
    timelineRevision += 1
    guard presenting, timelineTask == nil else { return }
    timelineTask = Task { [weak self] in
      var previous = self?.timeline
      while !Task.isCancelled, let snapshot = self?.presentationSnapshot,
        let revision = self?.timelineRevision
      {
        let base = previous
        let worker = Task.detached(priority: .userInitiated) {
          RemoteChatTimeline(snapshot, revision: revision, reusing: base)
        }
        let prepared = await withTaskCancellationHandler {
          await worker.value
        } onCancel: { worker.cancel() }
        guard !Task.isCancelled, let self else { return }
        if timelineRevision == revision {
          MessageRenderCache.install(prepared.renderWindow)
          timeline = prepared
          timelineTask = nil
          return
        }
        previous = prepared
      }
    }
  }

  func setSystemPrompt(_ prompt: SystemPrompt) {
    conversation.systemPrompt = prompt
    persist()
  }

  func refreshPromptCatalog() async {
    guard !catalogLoaded, !isOffline(), bookmark.requiresApproval != true,
      !conversation.cwd.isEmpty else { return }
    let attempt = generation
    let request: Task<PromptCatalog, Error>
    if let catalogRequest {
      request = catalogRequest
    } else {
      request = Task { [bookmark, store, httpConfiguration, cwd = conversation.cwd, existingClient = client] in
        let temporary = existingClient == nil
        let client: any RemoteSessionClient
        if let existingClient { client = existingClient }
        else {
          let token = try await store.connectionToken(for: bookmark.id)
          client = try bookmark.makeClient(token: token, cwd: cwd,
            resumeID: UUID().uuidString, httpConfiguration: httpConfiguration)
        }
        defer { if temporary { Task { await client.disconnect() } } }
        return try await client.promptCatalog()
      }
      catalogRequest = request
    }
    defer { if generation == attempt { catalogRequest = nil } }
    do {
      let catalog = try await request.value
      guard generation == attempt, !Task.isCancelled else { return }
      catalogLoaded = true
      if promptCatalog != catalog { promptCatalog = catalog }
    } catch {
      // Older hosts may not expose a catalog. Local shortcuts remain usable.
    }
  }

  var canManage: Bool {
    !localREPL && (conversation.sessionID == nil
      || store.host(bookmark.id)?.workspace?.canManageSessions == true)
  }

  var supportsFork: Bool { !localREPL && bookmark.backend != .openCode }

  func workspaceAgents() async throws -> [RemoteWorkspaceAgent] {
    guard !isOffline() else { throw InternetAccessError.offline }
    return try await client?.workspaceAgents() ?? []
  }

  func workspaceTodos(_ request: ACPWorkspaceTodoRequest) async throws -> ACPWorkspaceTodos {
    guard !isOffline() else { throw InternetAccessError.offline }
    guard connected, let client = client as? ACPClient else { throw JSONRPCTransportError.closed }
    return try await client.workspaceTodos(cwd: conversation.cwd, request: request, inChat: true)
  }

  func workspaceAgentTranscript(_ agent: RemoteWorkspaceAgent) async throws -> [ACPConversationMessage] {
    switch agent {
    case .pmai(let record):
      return await Task.detached(priority: .userInitiated) {
        ACPConversationTranscript.saved(record.messages)
      }.value
    case .openCode:
      guard !isOffline() else { throw InternetAccessError.offline }
      guard let client else { throw JSONRPCTransportError.closed }
      return try await client.workspaceAgentTranscript(agent)
    }
  }

  var canSend: Bool { connected && !busy && !waitingForInput && !isOffline() }

  var providerModelLabel: String {
    let provider = configurationOptions.first { $0.id == "provider" }
    let model = configurationOptions.first { $0.category == "model" || $0.id == "model" }
    return [provider, model].compactMap { option -> String? in
      guard let option, let value = AgentTooling.firstNonEmpty(option.currentValue.stringValue)
      else { return nil }
      return AgentTooling.firstNonEmpty(option.choices.first { $0.id == value }?.name, value)
    }.joined(separator: " · ")
  }

  /// A disconnected remote can reconnect when the person submits a draft.
  /// The actual prompt remains pending until that connection completes.
  var canSubmit: Bool {
    !isOffline() && store.host(bookmark.id)?.requiresApproval != true
      && (bookmark.backend != .openCode || !conversation.cwd.isEmpty)
      && (!busy || (connected && (localREPL || (responding && supportsInjection)) && !injecting))
      && permissions.isEmpty && !injecting
  }

  var remoteToolOptions: [RemoteSessionOption] {
    configurationOptions.filter {
      $0.id == "tools.enabled" || $0.id.hasPrefix("tools.tool.")
    }
  }

  var remoteToolsEnabled: Bool? {
    remoteToolOptions.first(where: { $0.id == "tools.enabled" })?.currentValue.boolValue
  }

  var enabledRemoteToolCount: Int {
    remoteToolOptions.filter { $0.id != "tools.enabled" }.reduce(into: 0) { count, option in
      if option.currentValue.boolValue == true { count += 1 }
    }
  }

  var supportsHistoryRewind: Bool { historyRewindSupported && !localREPL }

  func canResubmit(_ messageID: UUID) -> Bool {
    canSubmit && sourceMessage(messageID) != nil
  }

  func canRetry(_ messageID: UUID) -> Bool {
    canSend && supportsHistoryRewind
      && retrySourceMessage(messageID)?.remoteID != nil
  }

  func resubmit(_ messageID: UUID) {
    guard canResubmit(messageID), let message = sourceMessage(messageID) else { return }
    send(message.text)
  }

  func isUnsent(_ messageID: UUID) -> Bool {
    conversation.unsentMessages?.contains { $0.id == messageID } == true
  }

  func isSendingUnsent(_ messageID: UUID) -> Bool {
    pendingPrompt == messageID
  }

  func retryUnsent(_ messageID: UUID) {
    guard canSubmit, !busy,
      let unsent = conversation.unsentMessages?.first(where: { $0.id == messageID })
    else { return }
    guard connected else {
      pendingPrompt = messageID
      connect()
      return
    }
    conversation.unsentMessages?.removeAll { $0.id == messageID }
    if localREPL {
      sendLocalInput(unsent.message.text, promptID: localPromptID)
      return
    }
    submit(unsent.message.text, command: unsent.command, skillID: unsent.skillID,
      messageID: messageID)
  }

  func retry(_ messageID: UUID) {
    guard canSend, supportsHistoryRewind, let message = retrySourceMessage(messageID),
      let remoteID = message.remoteID else { return }
    submit(message.text, rewind: true, boundary: remoteID)
  }

  func canEdit(_ message: ChatMessage) -> Bool {
    guard canSend, !localREPL, message.role == .user || message.role == .assistant else { return false }
    if messageEditingSupported { return editableMessage(message.id) != nil }
    return supportsHistoryRewind && message.role == .user
      && sourceMessage(message.id)?.remoteID != nil
  }

  var editsMessagesInPlace: Bool { messageEditingSupported }

  func edit(_ message: ChatMessage, text: String, inPlace: Bool) async throws {
    guard canEdit(message), inPlace == editsMessagesInPlace else {
      throw JSONRPCError.invalidParams("Connect to an idle session to edit this message.")
    }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw JSONRPCError.invalidParams("Enter nonempty replacement text.")
    }
    if inPlace, let remoteID = editableMessage(message.id)?.remoteID {
      try await mutateHistory { try await $0.editMessage(remoteID, text: text) }
    } else if let remoteID = sourceMessage(message.id)?.remoteID {
      submit(text, rewind: true, boundary: remoteID, keepDraftOnRewindFailure: true)
    }
  }

  func canDelete(_ messageID: UUID) -> Bool {
    if isUnsent(messageID) { return !isSendingUnsent(messageID) }
    guard !localREPL else { return false }
    if messageEditingSupported, editableMessage(messageID) != nil { return canSend }
    return canSend && supportsHistoryRewind && messages.contains {
      $0.id == messageID && $0.remoteID != nil
    }
  }

  func deletesThroughEnd(_ messageID: UUID) -> Bool {
    !isUnsent(messageID) && (!messageEditingSupported || editableMessage(messageID) == nil)
  }

  func delete(_ messageID: UUID, throughEnd: Bool) async throws {
    guard canDelete(messageID), throughEnd == deletesThroughEnd(messageID) else {
      throw JSONRPCError.invalidParams("This message can no longer be deleted with this action.")
    }
    if isUnsent(messageID) {
      conversation.unsentMessages?.removeAll { $0.id == messageID }
      persist()
      return
    }
    guard let message = messages.first(where: { $0.id == messageID }),
      let remoteID = message.remoteID
    else { throw JSONRPCError.invalidParams("This message is no longer in the conversation.") }
    try await mutateHistory { client in
      if throughEnd { try await client.rewind(to: remoteID) }
      else { try await client.editMessage(remoteID, text: nil) }
    }
  }

  private func mutateHistory(
    _ mutation: (any RemoteSessionClient) async throws -> Void
  ) async throws {
    guard let client, connected, !isOffline() else {
      throw JSONRPCError.invalidParams("Connect to the host to change its history.")
    }
    busy = true
    error = nil
    let attempt = generation
    defer {
      if generation == attempt {
        flushMessages()
        busy = false
        status = "Connected"
        persist()
      }
    }
    try await mutation(client)
    guard generation == attempt else { throw CancellationError() }
    conversation.updatedAt = Date()
  }

  private func editableMessage(_ id: UUID) -> RemoteAgentMessage? {
    messages.first {
      $0.id == id && $0.remoteID != nil && ($0.role == "user" || $0.role == "assistant")
    }
  }

  private func retrySourceMessage(_ id: UUID) -> RemoteAgentMessage? {
    guard let index = messages.firstIndex(where: { $0.id == id }) else { return nil }
    let message = messages[index]
    switch message.role {
    case "user":
      return message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : message
    case "assistant":
      guard let prompt = messages[..<index].last(where: { $0.role == "user" }),
        !prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
      return prompt
    default:
      return nil
    }
  }

  func originalPrompt(_ id: UUID) -> String? { sourceMessage(id)?.text }

  private func sourceMessage(_ id: UUID) -> RemoteAgentMessage? {
    messages.first {
      $0.id == id && $0.role == "user"
        && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  func refreshConfiguration(force: Bool = false) async {
    guard force || !configurationLoaded else { return }
    guard connected, !localREPL, !settingsLoading, !isOffline(), let client else { return }
    settingsRefreshing = true
    settingsError = nil
    let attempt = generation
    defer { if generation == attempt { settingsRefreshing = false } }
    do {
      let options = try await client.configurationOptions()
      guard generation == attempt, connected, !Task.isCancelled else { return }
      configurationOptions = options
      configurationLoaded = true
    } catch {
      if generation == attempt, !(error is CancellationError) {
        settingsError = error.localizedDescription
      }
    }
  }

  func setConfigurationOption(id: String, value: JSONValue) {
    setConfigurationOptions([(id: id, value: value)])
  }

  /// Group selections update every option in order while keeping the picker busy.
  func setConfigurationOptions(_ updates: [(id: String, value: JSONValue)]) {
    guard !updates.isEmpty else { return }
    let reviewOnly = updates.allSatisfy { $0.id == "tools.review" }
    guard connected, (!busy || reviewOnly), !settingsLoading, !isOffline(), let client else { return }
    if !reviewOnly { busy = true }
    settingsSaving = true
    settingsError = nil
    let attempt = generation
    let task = Task {
      do {
        for update in updates {
          guard generation == attempt else { return }
          guard connected, !Task.isCancelled else { throw CancellationError() }
          let options = try await client.setConfigurationOption(id: update.id, value: update.value)
          guard generation == attempt else { return }
          configurationOptions = options
          contextUsage = nil
        }
      } catch {
        if generation == attempt, !(error is CancellationError) {
          settingsError = error.localizedDescription
        }
      }
      guard generation == attempt else { return }
      if !reviewOnly { busy = false; operation = nil }
      settingsSaving = false
    }
    if !reviewOnly { operation = task }
  }

  func manage(title: String?) async throws {
    guard !busy, canManage else {
      throw JSONRPCError.invalidParams("Update the remote pmai to manage chats")
    }
    let title = title?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard title?.isEmpty != true else { return }
    busy = true
    defer { busy = false }
    let attempt = generation
    if let sessionID {
      guard !isOffline() else { throw InternetAccessError.offline }
      let temporary = client == nil
      let managementClient: any RemoteSessionClient
      if let client { managementClient = client }
      else { managementClient = try await makeClient() }
      if temporary { client = managementClient }
      do {
        try await managementClient.manageSession(sessionID, cwd: conversation.cwd, title: title)
        if temporary {
          if client === managementClient { client = nil }
          await managementClient.disconnect()
        }
      } catch {
        if temporary {
          if client === managementClient { client = nil }
          await managementClient.disconnect()
        }
        throw error
      }
      guard generation == attempt, !isOffline() else { throw CancellationError() }
    }
    if let title {
      conversation.title = title
      conversation.updatedAt = Date()
      persist()
    } else {
      deleted = true
      disconnect()
      store.deleteConversation(conversation.id, hostID: bookmark.id)
    }
  }

  func fork(destinationCwd: String? = nil) async -> RemoteAgentConversation? {
    guard supportsFork else {
      error = "This host does not support forking conversations."
      return nil
    }
    guard canSubmit, !busy else { return nil }
    if !connected {
      connect()
      await operation?.value
    }
    guard !Task.isCancelled, connected, !busy, let client, let sessionID else { return nil }
    let attempt = generation
    busy = true
    error = nil
    defer { if generation == attempt { busy = false } }
    do {
      guard let result = try await client.forkSession(
        sessionID, cwd: conversation.cwd, destinationCwd: destinationCwd ?? conversation.cwd),
        result.sessionID != sessionID else {
        throw JSONRPCError.invalidParams("The host did not return a new conversation.")
      }
      let copy = RemoteAgentConversation(
        id: UUID(uuidString: result.sessionID) ?? UUID(), cwd: result.cwd,
        sessionID: result.sessionID, title: result.title, updatedAt: result.updatedAt ?? Date(),
        messages: messages, systemPrompt: conversation.systemPrompt)
      store.update(bookmark.id, conversation: copy)
      return copy
    } catch {
      if generation == attempt, !Task.isCancelled { self.error = error.localizedDescription }
      return nil
    }
  }

  private func makeClient() async throws -> any RemoteSessionClient {
    guard !isOffline() else { throw InternetAccessError.offline }
    let generation = generation
    let token = try await store.connectionToken(for: bookmark.id)
    guard self.generation == generation else { throw CancellationError() }
    try Task.checkCancellation()
    guard !isOffline() else { throw InternetAccessError.offline }
    return try bookmark.makeClient(
      token: token, cwd: conversation.cwd, sessionID: sessionID, resumeID: conversation.id.uuidString,
      httpConfiguration: httpConfiguration,
      onUpdate: { [weak self] update in await self?.receive(update, generation: generation) },
      onQuestion: { [weak self] question in
        guard let self, await self.generation == generation else { throw CancellationError() }
        return try await self.questions.ask(question)
      },
      onPermissionResponse: { [weak self] request in
        await self?.requestPermission(request, generation: generation)
      },
      onDisconnect: { [weak self] in
        await self?.connectionClosed(generation: generation)
      },
      onConnectionFailure: { [weak self] error in
        await self?.connectionClosed(generation: generation, failure: error)
      })
  }

  func connect() {
    connect(automatically: false)
  }

  private func connect(automatically: Bool) {
    guard !busy, !connected else { return }
    guard !isOffline() else {
      error = "Turn off Airplane Mode in Settings to connect to this host."
      return
    }
    if !automatically { reconnectDelay = 1 }
    shouldReconnect = true
    reconnectTask?.cancel()
    reconnectTask = nil
    busy = true
    responding = false
    localREPL = false
    localPromptID = nil
    localPromptQuestion = nil
    error = nil
    isConnecting = true
    status = "Connecting…"
    historyRewindSupported = false
    messageEditingSupported = false
    configurationLoaded = false
    catalogRequest?.cancel()
    catalogRequest = nil
    catalogLoaded = false
    generation += 1
    let attempt = generation
    operation = Task { [self] in
      let previous = messages
      do {
        await client?.disconnect()
        guard generation == attempt, !Task.isCancelled else { return }
        let client = try await makeClient()
        self.client = client
        connectingHistory = previous
        loadingMessages = bookmark.backend == .openCode ? previous : []
        let id = try await client.connect()
        try await client.resumeUpdates()
        guard generation == attempt else { return }
        sessionID = id
        connected = await client.isConnected
        guard generation == attempt else { return }
        historyRewindSupported = await client.historyRewindSupported()
        messageEditingSupported = await client.messageEditingSupported()
        supportsInjection = await client.injectionSupported()
        guard generation == attempt, !Task.isCancelled else { return }
        let restored = loadingMessages ?? previous
        if messages != restored { messages = restored }
        loadingMessages = nil
        if connected { reconnectDelay = 1 }
        store.setConnectionFailed(!connected, for: bookmark.id)
        connectingHistory = nil
        isConnecting = false
        status = connected ? (waitingForInput ? "Waiting for input" : responding ? "Responding…" : "Connected")
          : "Disconnected"
        if connected {
          catalogTask = Task { [weak self] in await self?.refreshPromptCatalog() }
        }
        persist()
      } catch {
        guard generation == attempt else { return }
        if messages != previous { messages = previous }
        connectingHistory = nil
        loadingMessages = nil
        pendingPrompt = nil
        historyRewindSupported = false
        messageEditingSupported = false
        self.error = error.localizedDescription
        connected = false
        isConnecting = false
        if !RemoteConnectionRecovery.shouldRetry(error) { shouldReconnect = false }
        if !(error is CancellationError) { store.setConnectionFailed(true, for: bookmark.id) }
        status = "Disconnected"
        await client?.disconnect()
      }
      if generation == attempt {
        busy = responding
        operation = nil
        if !connected { scheduleReconnect() }
        if let pendingPrompt {
          self.pendingPrompt = nil
          if connected { retryUnsent(pendingPrompt) }
        }
      }
    }
  }

  @discardableResult
  func send(_ text: String, command: String? = nil, skillID: String? = nil) -> Bool {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty || command != nil || skillID != nil, canSubmit else { return false }
    guard !connected else {
      if localREPL { sendLocalInput(RemotePromptRequest(text: text, command: command, skillID: skillID).draft,
        promptID: localPromptID) }
      else if responding { inject(text) }
      else { submit(text, command: command, skillID: skillID) }
      return true
    }
    let unsent = RemoteUnsentMessage(
      message: .init(role: "user", text: text), command: command, skillID: skillID)
    conversation.unsentMessages = (conversation.unsentMessages ?? []) + [unsent]
    conversation.updatedAt = Date()
    if AgentChat.isPlaceholderTitle(conversation.title) {
      conversation.title = AgentChat.derivedTitle(from: unsent.request.draft) ?? conversation.title
    }
    persist()
    pendingPrompt = unsent.id
    connect()
    return true
  }

  private func sendLocalInput(_ text: String, promptID: String?) {
    guard let client = client as? ACPClient, !injecting else { return }
    injecting = true
    pendingInjection = text
    error = nil
    let attempt = generation
    Task {
      defer {
        if generation == attempt { injecting = false; pendingInjection = nil }
      }
      do {
        try await client.sendLocalREPLInput(text, promptID: promptID)
      } catch {
        guard generation == attempt else { return }
        if promptID == nil { unsentPrompt = text }
        self.error = error.localizedDescription
      }
    }
  }

  private func inject(_ text: String) {
    guard let client, supportsInjection, !injecting else { return }
    injecting = true
    pendingInjection = text
    let attempt = generation
    Task {
      defer {
        if generation == attempt { injecting = false; pendingInjection = nil }
      }
      do {
        try await client.inject(text)
        guard generation == attempt else { return }
        persist()
      } catch {
        guard generation == attempt else { return }
        unsentPrompt = text
        self.error = error.localizedDescription
      }
    }
  }

  func cancel() {
    guard responding, connected, let client else { return }
    status = "Stopping…"
    Task { await client.cancel() }
  }

  private func scheduleReconnect() {
    guard reconnectTask == nil else { return }
    status = "Disconnected"
    guard shouldReconnect, !isOffline(), let delay = reconnectDelay else { return }
    status = "Reconnecting…"
    reconnectDelay = RemoteConnectionRecovery.nextReconnectDelay(after: delay, for: bookmark.url)
    reconnectTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      guard let self, !Task.isCancelled else { return }
      reconnectTask = nil
      connect(automatically: true)
    }
  }

  private func submit(_ text: String, rewind: Bool = false, boundary: String? = nil,
    command: String? = nil, skillID: String? = nil, messageID: UUID = UUID(),
    keepDraftOnRewindFailure: Bool = false) {
    guard canSend, let client else { return }
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty || command != nil || skillID != nil else { return }
    busy = true
    error = nil
    responding = true
    status = rewind ? "Rewinding…" : "Responding…"
    if !rewind {
      appendPrompt(RemotePromptRequest(text: text, command: command).draft, id: messageID)
    }
    let attempt = generation
    operation = Task {
      var rewound = false
      do {
        if rewind {
          try await client.rewind(to: boundary)
          rewound = true
          guard generation == attempt else { return }
          try Task.checkCancellation()
          guard !isOffline(), connected else { throw CancellationError() }
          appendPrompt(text)
          status = "Responding…"
        }
        let reason = try await client.prompt(RemotePromptRequest(text: text, command: command, skillID: skillID)) { _ in }
        guard generation == attempt else { return }
        status = reason == .cancelled ? "Cancelled" : "Connected"
      } catch {
        guard generation == attempt else { return }
        let stillConnected = await client.isConnected
        guard generation == attempt else { return }
        self.error = error is CancellationError ? nil : error.localizedDescription
        if keepDraftOnRewindFailure, !rewound, !(error is CancellationError) {
          unsentPrompt = text
        }
        connected = stillConnected
        if !connected, !(error is CancellationError) {
          store.setConnectionFailed(true, for: bookmark.id)
        }
        status = connected ? "Session failed" : "Disconnected"
      }
      guard generation == attempt else { return }
      flushMessages()
      cancelPermissions()
      responding = false
      busy = false
      operation = nil
      if !connected { scheduleReconnect() }
      conversation.updatedAt = Date()
      persist()
    }
  }

  private func appendPrompt(_ text: String, id: UUID = UUID()) {
    flushMessages()
    messages.append(RemoteAgentMessage(id: id, role: "user", text: text))
    conversation.updatedAt = Date()
    if AgentChat.isPlaceholderTitle(conversation.title) {
      conversation.title = AgentChat.derivedTitle(from: text) ?? conversation.title
    }
    persist()
  }

  func disconnect() {
    flushMessages()
    catalogTask?.cancel()
    catalogTask = nil
    catalogRequest?.cancel()
    catalogRequest = nil
    catalogLoaded = false
    shouldReconnect = false
    loadingMessages = nil
    reconnectTask?.cancel()
    reconnectTask = nil
    generation += 1
    let pendingOperation = operation
    if bookmark.backend != .openCode { pendingOperation?.cancel() }
    operation = nil
    pendingPrompt = nil
    cancelPermissions()
    let client = client
    self.client = nil
    Task {
      await client?.disconnect()
      pendingOperation?.cancel()
    }
    connected = false
    isConnecting = false
    historyRewindSupported = false
    messageEditingSupported = false
    configurationOptions = []
    settingsRefreshing = false
    settingsSaving = false
    settingsError = nil
    busy = false
    responding = false
    localREPL = false
    localPromptID = nil
    localPromptQuestion = nil
    injecting = false
    supportsInjection = false
    status = "Disconnected"
    if let connectingHistory {
      if messages != connectingHistory { messages = connectingHistory }
      self.connectingHistory = nil
    }
    persist()
  }

  private func connectionClosed(generation: Int, failure: (any Error)? = nil) {
    // The connection attempt reports its own handshake failure.
    guard self.generation == generation, connected else { return }
    flushMessages()
    catalogTask?.cancel()
    catalogTask = nil
    catalogRequest?.cancel()
    catalogRequest = nil
    catalogLoaded = false
    self.generation += 1
    loadingMessages = nil
    operation?.cancel()
    operation = nil
    client = nil
    if let pendingInjection {
      unsentPrompt = pendingInjection
      self.pendingInjection = nil
      error = "Connection lost while sending. Check the restored conversation before resending."
    } else if let failure {
      error = failure.localizedDescription
    }
    if let failure, !RemoteConnectionRecovery.shouldRetry(failure) { shouldReconnect = false }
    settingsRefreshing = false
    settingsSaving = false
    configurationLoaded = false
    pendingPrompt = nil
    connected = false
    isConnecting = false
    busy = false
    responding = false
    localREPL = false
    localPromptID = nil
    localPromptQuestion = nil
    injecting = false
    historyRewindSupported = false
    messageEditingSupported = false
    if let connectingHistory {
      if messages != connectingHistory { messages = connectingHistory }
      self.connectingHistory = nil
    }
    store.setConnectionFailed(true, for: bookmark.id)
    cancelPermissions()
    persist()
    scheduleReconnect()
  }

  func answer(_ id: UUID, optionID: String?, rawInput: JSONValue? = nil) {
    if let promptID = permissions.first(where: { $0.id == id })?.localPromptID {
      sendLocalInput(optionID ?? "stop", promptID: promptID)
      return
    }
    permissions.removeAll { $0.id == id }
    permissionReplies.removeValue(forKey: id)?.resume(
      returning: optionID.map { ACPPermissionResponse(optionID: $0, rawInput: rawInput) })
    if connected, !waitingForInput { status = responding ? "Responding…" : "Connected" }
  }

  private func cancelPermissions() {
    questions.cancelAll()
    permissions.removeAll { $0.localPromptID != nil }
    for id in Array(permissionReplies.keys) { answer(id, optionID: nil) }
  }

  private func requestPermission(_ request: JSONValue, generation: Int) async -> ACPPermissionResponse? {
    guard self.generation == generation, !Task.isCancelled else { return nil }
    let permission = await SidebarSearch.prepare { Self.formatPermission(request) }
    guard self.generation == generation, !Task.isCancelled else { return nil }
    flushMessages()
    let id = permission.id
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !Task.isCancelled else {
          continuation.resume(returning: nil)
          return
        }
        permissionReplies[id] = continuation
        permissions.append(permission)
        if connected { status = "Waiting for input" }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.answer(id, optionID: nil) }
    }
  }

  nonisolated private static func formatPermission(_ request: JSONValue) -> RemoteAgentPermission {
    let tool = request.objectValue?["toolCall"]
    let pmai = request.objectValue?["_pmai"]?.objectValue
    let options = (request.objectValue?["options"]?.arrayValue ?? []).compactMap {
      value -> RemoteAgentPermission.Option? in
      guard let object = value.objectValue, let id = object["optionId"]?.stringValue else {
        return nil
      }
      return .init(
        id: id, name: object["name"]?.stringValue ?? id, kind: object["kind"]?.stringValue ?? "")
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let details = (try? tool.map { String(decoding: try encoder.encode($0), as: UTF8.self) }) ?? ""
    return .init(
      id: UUID(), title: tool?.objectValue?["title"]?.stringValue ?? "Tool permission",
      details: details, kind: tool?.objectValue?["kind"]?.stringValue ?? "",
      rawInput: tool?.objectValue?["rawInput"],
      supportsEditing: pmai?["permissionEditing"]?.boolValue == true,
      supportsYolo: pmai?["yolo"]?.boolValue == true,
      isRunLimit: ACP.RunLimitChoice.summary(from: request) != nil,
      options: options)
  }

  private func receive(_ update: JSONValue, generation: Int) async {
    guard self.generation == generation, let object = update.objectValue,
      let kind = object["sessionUpdate"]?.stringValue
    else { return }
    if kind == "usage_update" {
      contextUsage = ContextUsage(acpUpdate: update)
    } else if kind == "_pmai/session_state", let running = object["running"]?.boolValue {
      responding = running
      localREPL = object["localREPL"]?.boolValue == true
      localPromptID = object["modal"]?.objectValue?["id"]?.stringValue
      localPromptQuestion = object["modal"]?.objectValue?["question"]?.stringValue
      if !running || waitingForInput { flushMessages() }
      permissions.removeAll { $0.localPromptID != nil }
      if !running { cancelPermissions(); persist() }
      if let limit = object["limit"]?.objectValue,
        let promptID = limit["id"]?.stringValue, promptID == localPromptID,
        let id = UUID(uuidString: String(promptID.dropFirst("limit-".count))),
        let summary = limit["summary"]?.stringValue {
        permissions.append(.init(id: id, title: summary, details: "", kind: "", rawInput: nil,
          supportsEditing: false, supportsYolo: false, isRunLimit: true,
          options: ACP.RunLimitChoice.offered.map { choice in
            .init(id: choice.rawValue, name: choice.permissionOption.objectValue?["name"]?.stringValue ?? choice.rawValue,
              kind: "")
          }, localPromptID: promptID))
      }
      busy = running || operation != nil
      status = waitingForInput ? "Waiting for input" : running ? "Responding…" : "Connected"
    } else if kind == "config_option_update" {
      contextUsage = nil
      configurationOptions = RemoteSessionOption.parse(object["configOptions"])
    } else if kind == "available_commands_update" {
      catalogLoaded = false
      catalogTask?.cancel()
      catalogTask = Task { [weak self] in await self?.refreshPromptCatalog() }
    } else {
      guard kind == "_pmai/message_snapshot" || ACP.Update(rawValue: kind) != nil else { return }
      var snapshot: [RemoteAgentMessage]?
      if kind == "_pmai/message_snapshot" {
        // Reconnect snapshots can contain the entire chat. Keep both their reduction
        // and ID reconciliation off the UI executor, including the previous cache's IDs.
        let current = loadingMessages ?? pendingMessages ?? messages
        let previous = object["preserveHistory"]?.boolValue == true
          ? current : (connectingHistory ?? []) + current
        snapshot = await Task.detached(priority: .userInitiated) {
          var messages = previous
          ACPConversationTranscript.apply(update, to: &messages)
          return messages
        }.value
        guard self.generation == generation, !Task.isCancelled else { return }
      }
      if loadingMessages != nil {
        if let snapshot { loadingMessages = snapshot }
        else { ACPConversationTranscript.apply(update, to: &loadingMessages!) }
      } else {
        if let snapshot { pendingMessages = snapshot }
        else {
          if pendingMessages == nil { pendingMessages = messages }
          ACPConversationTranscript.apply(update, to: &pendingMessages!)
        }
        guard messagePublishTask == nil else { return }
        messagePublishTask = Task { [weak self] in
          do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
          self?.flushMessages()
        }
      }
    }
  }

  private func flushMessages() {
    messagePublishTask?.cancel()
    messagePublishTask = nil
    guard let pending = pendingMessages else { return }
    pendingMessages = nil
    if messages != pending { messages = pending }
  }

  private func persist() {
    guard !deleted else { return }
    if conversation.sessionID != sessionID { conversation.sessionID = sessionID }
    if conversation.messages != messages { conversation.messages = messages }
    store.update(bookmark.id, conversation: conversation)
  }
}
