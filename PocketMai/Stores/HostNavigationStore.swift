import Foundation
import MaiACP
import Observation
import UIKit

enum RemoteFolderSortOrder: String, CaseIterable, Identifiable {
  case updated
  case name

  var id: String { rawValue }
  var title: String { self == .updated ? "Last Updated" : "Name" }
}

enum HostConnectionState: String {
  case connected = "Connected"
  case connecting = "Connecting…"
  case failed = "Connection broken"
  case disconnected = "Not connected"
}

/// Navigation owns host selection. Local chat state stays in AppStore and
/// remote state stays in the host repository, so switching never mixes them.
@MainActor @Observable
final class HostNavigationStore {
  let remotes: RemoteAgentStore
  private(set) var selectedHostID: UUID?
  private var selectedHostRevision: UUID?
  var selectedFolderID: String? {
    didSet { preferences?.set(selectedFolderID, forKey: "remote.selectedFolder") }
  }
  var selectedConversationID: UUID? {
    didSet {
      remotes.selectDraft(selectedConversationID, hostID: selectedHostID, owner: draftSelectionID)
      preferences?.set(selectedConversationID?.uuidString, forKey: "remote.selectedConversation")
    }
  }
  private let draftSelectionID = UUID()
  private var draftConversation: RemoteAgentConversation?
  private var initialPrompt: (conversationID: UUID, text: String)?
  private(set) var loading = false
  private(set) var waitingApproval = false {
    didSet { if !waitingApproval { pairingEmoji = nil } }
  }
  private(set) var pairingEmoji: String?
  private(set) var error: String?
  private(set) var supportsDiscovery = true
  private var operation: Task<Void, Never>?
  private var client: (any RemoteSessionClient)?
  private var generation = 0
  private(set) var connectedHostID: UUID?
  var activeChat: RemoteAgentChat?
  private var worktreeStatus: (locationID: String, worktree: WorkspaceGitRepository.Worktree?)?
  private var worktreeStatusRevision = 0
  private var managementChat: RemoteAgentChat?
  private let preferences: UserDefaults?
  private let httpConfiguration: URLSessionConfiguration
  private var reconnectTask: Task<Void, Never>?
  private var reconnectDelay: Int? = 1
  private var suspended = false
  private var networkOffline = false
  private var didRestoreSelection = false

  init(
    remotes: RemoteAgentStore = .shared, preferences: UserDefaults? = nil,
    httpConfiguration: URLSessionConfiguration = .ephemeral
  ) {
    self.remotes = remotes
    self.preferences = preferences
    self.httpConfiguration = httpConfiguration
    if remotes.isLoaded { restoreSavedSelection() }
  }

  func restoreSelection() async {
    await remotes.load()
    guard !Task.isCancelled else { return }
    restoreSavedSelection()
    await remotes.pruneStoredDrafts()
  }

  private func restoreSavedSelection() {
    guard !didRestoreSelection else { return }
    didRestoreSelection = true
    if let saved = preferences?.string(forKey: "remote.selectedHost"),
      let id = UUID(uuidString: saved), let host = remotes.host(id)
    {
      selectedHostID = id
      selectedHostRevision = host.revision
      selectedFolderID = preferences?.string(forKey: "remote.selectedFolder") ?? host.cwd
      if let saved = preferences?.string(forKey: "remote.selectedConversation"),
        let chat = host.conversations?.first(where: { $0.id.uuidString == saved })
      {
        selectedConversationID = chat.id
        selectedFolderID = chat.cwd
      }
      if selectedConversationID == nil { newConversation() }
    }
    remotes.selectDraft(selectedConversationID, hostID: selectedHostID, owner: draftSelectionID)
  }

  deinit {
    Task { @MainActor [remotes, draftSelectionID] in
      remotes.selectDraft(nil, hostID: nil, owner: draftSelectionID)
    }
  }

  func isConnected(_ id: UUID) -> Bool {
    connectedHostID == id || (activeChat?.bookmark.id == id && activeChat?.connected == true)
  }

  func connectionState(_ id: UUID, isOffline: Bool) -> HostConnectionState {
    guard !isOffline else { return .disconnected }
    if isConnected(id) { return .connected }
    if (selectedHostID == id && loading)
      || (activeChat?.bookmark.id == id && activeChat?.isConnecting == true)
    {
      return .connecting
    }
    return remotes.failedHostIDs.contains(id) ? .failed : .disconnected
  }

  func disconnect(_ id: UUID) {
    if activeChat?.bookmark.id == id {
      activeChat?.disconnect()
      activeChat = nil
    }
    if selectedHostID == id { selectHost(nil, isOffline: false) }
    remotes.setConnectionFailed(false, for: id)
  }

  func suspendConnections() {
    suspended = true
    stopDiscovery()
    activeChat?.disconnect()
    managementChat?.disconnect()
  }

  func resumeConnections(isOffline: Bool) {
    networkOffline = isOffline
    guard !isOffline else { return }
    suspended = false
    if let id = selectedHostID, !isConnected(id), !loading { refresh(isOffline: false) }
    if let activeChat, activeChat.conversation.id == selectedConversationID,
      activeChat.conversation.sessionID != nil || !activeChat.messages.isEmpty
    {
      activeChat.connect()
    }
  }

  func manageConversation(
    _ conversation: RemoteAgentConversation, title: String?, isOffline: @escaping () -> Bool
  ) async {
    guard let host = selectedHost else { return }
    guard !isOffline() || conversation.sessionID == nil else {
      error = "Turn off Airplane Mode in Settings to manage remote conversations."
      return
    }
    stopDiscovery()
    error = nil
    let chat: RemoteAgentChat
    if let activeChat, activeChat.conversation.id == conversation.id,
      activeChat.bookmark.id == host.id
    {
      chat = activeChat
    } else {
      chat = RemoteAgentChat(
        bookmark: host, conversation: conversation, store: remotes, isOffline: isOffline)
    }
    managementChat = chat
    defer {
      if managementChat === chat { managementChat = nil }
      if !suspended { resumeConnections(isOffline: isOffline()) }
    }
    do {
      try await chat.manage(title: title)
      if title == nil, selectedHostID == host.id, selectedConversationID == conversation.id {
        newConversation()
      }
    } catch is CancellationError {
    } catch {
      if selectedHostID == host.id { self.error = error.localizedDescription }
    }
  }

  var selectedHost: RemoteAgentBookmark? { remotes.host(selectedHostID) }
  var folders: [ACPWorkspaceFolder] {
    selectedHost.map { remotes.folders(for: $0) } ?? []
  }

  func folders(matching query: String, sortedBy order: RemoteFolderSortOrder)
    -> [ACPWorkspaceFolder]
  {
    Self.filterFolders(folders, matching: query, sortedBy: order,
      pins: selectedHost?.pinnedFolderPaths ?? [])
  }

  nonisolated static func filterFolders(
    _ folders: [ACPWorkspaceFolder], matching query: String,
    sortedBy order: RemoteFolderSortOrder, pins: [String]
  ) -> [ACPWorkspaceFolder] {
    let pins = Set(pins)
    let matching = folders.filter { !Task.isCancelled && SidebarSearch.matches(query, in: [$0.name]) }
    let pinned = matching.filter { pins.contains($0.cwd) }
    let unpinned = matching.filter { !pins.contains($0.cwd) }.sorted { left, right in
      if order == .updated, left.updatedAt != right.updatedAt {
        return (left.updatedAt ?? .distantPast) > (right.updatedAt ?? .distantPast)
      }
      let comparison = left.name.localizedStandardCompare(right.name)
      return comparison == .orderedSame ? left.cwd < right.cwd : comparison == .orderedAscending
    }
    return pinned + unpinned
  }
  var conversations: [RemoteAgentConversation] {
    guard let host = selectedHost, let selectedFolderID else { return [] }
    return remotes.conversations(for: host, including: draftConversationForSidebar) {
      $0.cwd == selectedFolderID
    }
  }
  var draftConversationForSidebar: RemoteAgentConversation? {
    draftConversation?.id == selectedConversationID ? draftConversation : nil
  }
  var selectedConversation: RemoteAgentConversation? {
    guard let host = selectedHost else { return nil }
    return host.conversations?.first { $0.id == selectedConversationID }
      ?? draftConversationForSidebar
  }

  func selectHost(_ id: UUID?, isOffline: Bool) {
    if !didRestoreSelection {
      didRestoreSelection = true
      preferences?.set(id?.uuidString, forKey: "remote.selectedHost")
    }
    let host = remotes.host(id)
    guard selectedHostID != id || selectedHostRevision != host?.revision else {
      resumeConnections(isOffline: isOffline)
      return
    }
    suspendConnections()
    activeChat = nil
    selectedHostRevision = host?.revision
    if selectedHostID != id {
      selectedHostID = id
      preferences?.set(id?.uuidString, forKey: "remote.selectedHost")
      selectedFolderID = host?.cwd
      draftConversation = nil
      selectedConversationID = nil
      if host != nil { newConversation() }
      error = nil
    }
    if id != nil { refresh(isOffline: isOffline) }
  }

  func selectFolder(_ cwd: String, preservingDraft: Bool = false) {
    selectedFolderID = cwd
    if preservingDraft, let draftConversation, draftConversation.id == selectedConversationID {
      self.draftConversation?.cwd = cwd
    } else {
      newConversation()
    }
  }

  var selectedWorkspaceLocation: FileBrowserLocation? {
    guard let host = selectedHost else { return nil }
    let cwd = selectedConversation?.cwd ?? selectedFolderID ?? host.cwd
    return cwd.isEmpty ? nil : .remote(host, cwd: cwd)
  }

  var currentWorktree: WorkspaceGitRepository.Worktree? {
    guard worktreeStatus?.locationID == selectedWorkspaceLocation?.id else { return nil }
    return worktreeStatus?.worktree
  }

  func updateWorktree(_ worktree: WorkspaceGitRepository.Worktree?, for location: FileBrowserLocation) {
    guard location.id == selectedWorkspaceLocation?.id else { return }
    worktreeStatusRevision += 1
    worktreeStatus = (location.id, worktree)
  }

  func refreshWorktree(for location: FileBrowserLocation) async {
    guard case .remote(let host, _) = location, host.requiresApproval != true else { return }
    let revision = worktreeStatusRevision
    var connection: FileBrowserConnection?
    do {
      let opened = try await location.connection()
      connection = opened
      let repository = if host.backend == .openCode {
        try await WorkspaceGitRepository.load(on: opened)
      } else {
        try await opened.gitContext()?.repository
      }
      if !Task.isCancelled, revision == worktreeStatusRevision {
        updateWorktree(repository?.currentWorktree, for: location)
      }
    } catch {
      // The chat still shows its working folder when Git status is unavailable.
    }
    await connection?.close()
  }

  func selectConversation(_ id: UUID) {
    guard let chat = selectedHost?.conversations?.first(where: { $0.id == id }) else { return }
    selectedFolderID = chat.cwd
    selectedConversationID = chat.id
  }

  var recentConversations: [RemoteAgentConversation] {
    guard let host = selectedHost else { return [] }
    return Self.recentConversations(for: host, excluding: selectedConversationID)
  }

  nonisolated static func recentConversations(
    for host: RemoteAgentBookmark, excluding selectedID: UUID?
  ) -> [RemoteAgentConversation] {
    let listed = Set(host.workspace?.sessions.map(\.sessionID) ?? [])
    let pinned = Set(host.pinnedConversationIDs ?? [])
    return Array((host.conversations ?? [])
      .filter {
        $0.id != selectedID && (!$0.isDisposable || pinned.contains($0.id)
          || $0.sessionID.map { listed.contains($0) } == true)
      }
      .sorted { $0.updatedAt > $1.updatedAt }
      .prefix(ConversationSummary.recentCacheLimit).reversed())
  }

  func isFolderPinned(_ cwd: String) -> Bool {
    selectedHost?.pinnedFolderPaths?.contains(cwd) == true
  }

  func isHostPinned(_ id: UUID) -> Bool {
    remotes.isHostPinned(id)
  }

  func toggleHostPin(_ id: UUID) {
    remotes.toggleHostPin(id)
  }

  func toggleFolderPin(_ cwd: String) {
    guard let selectedHostID else { return }
    remotes.toggleFolderPin(hostID: selectedHostID, cwd: cwd)
  }

  func isConversationPinned(_ id: UUID) -> Bool {
    selectedHost?.pinnedConversationIDs?.contains(id) == true
  }

  func toggleConversationPin(_ id: UUID) {
    guard let selectedHostID else { return }
    remotes.toggleConversationPin(hostID: selectedHostID, conversationID: id)
  }

  func reconnect(_ id: UUID, isOffline: Bool) {
    guard !isOffline else { return }
    remotes.reconnect(id)
    selectHost(id, isOffline: isOffline)
  }

  @discardableResult
  func newConversation() -> RemoteAgentConversation? {
    guard let host = selectedHost else { return nil }
    let chat = RemoteAgentConversation(cwd: selectedFolderID ?? host.cwd)
    draftConversation = chat
    initialPrompt = nil
    selectedConversationID = chat.id
    return chat
  }

  func startConversation(from messageID: UUID, in source: RemoteAgentChat) {
    guard source.bookmark.id == selectedHostID, source.conversation.id == selectedConversationID,
      source.canResubmit(messageID), !source.busy, let prompt = source.originalPrompt(messageID)
    else { return }
    selectedFolderID = source.conversation.cwd
    guard let draft = newConversation() else { return }
    initialPrompt = (draft.id, prompt)
  }

  func openWorkspaceConversation(_ info: ACPSessionInfo, hostID: UUID) {
    guard let host = selectedHost, host.id == hostID else { return }
    if let cached = host.conversations?.first(where: { $0.sessionID == info.sessionID && $0.cwd == info.cwd }) {
      selectConversation(cached.id)
    } else {
      let chat = RemoteAgentConversation(id: UUID(uuidString: info.sessionID) ?? UUID(),
        cwd: info.cwd, sessionID: info.sessionID, title: info.title, updatedAt: info.updatedAt ?? Date())
      remotes.update(hostID, conversation: chat)
      selectConversation(chat.id)
    }
  }

  func forkConversation(from source: RemoteAgentChat, prompt: String, attachments: [ChatAttachment],
    destinationCwd: String? = nil)
    async -> Bool
  {
    let sourceID = source.conversation.id
    let hostID = source.bookmark.id
    guard sourceID == selectedConversationID, hostID == selectedHostID,
      let fork = await source.fork(destinationCwd: destinationCwd) else { return false }
    guard sourceID == selectedConversationID, hostID == selectedHostID else { return true }
    let text = await SidebarSearch.prepare {
      [prompt, PromptComposer.attachmentPromptText(from: attachments)]
        .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
    guard sourceID == selectedConversationID, hostID == selectedHostID else { return true }
    if !text.isEmpty {
      let message = [fork.systemPrompt?.text ?? "", text].filter { !$0.isEmpty }.joined(separator: "\n\n")
      initialPrompt = (fork.id, message)
    }
    selectConversation(fork.id)
    return true
  }

  func takeInitialPrompt(for conversationID: UUID) -> String? {
    guard let initialPrompt, initialPrompt.conversationID == conversationID else { return nil }
    self.initialPrompt = nil
    return initialPrompt.text
  }

  func refresh(isOffline: Bool) {
    refresh(isOffline: isOffline, automatically: false)
  }

  private func refresh(isOffline: Bool, automatically: Bool) {
    networkOffline = isOffline
    guard let host = selectedHost, !loading else { return }
    guard !isOffline else {
      error = "Turn off Airplane Mode in Settings to refresh this host."
      return
    }
    stopDiscovery()
    suspended = false
    loading = true
    error = nil
    if !automatically { reconnectDelay = 1 }
    generation += 1
    let attempt = generation
    operation = Task { [weak self] in
      guard let self else { return }
      do {
        var token = try await remotes.connectionToken(for: host.id)
        guard generation == attempt, !Task.isCancelled else { return }
        if remotes.host(host.id)?.requiresApproval == true {
          waitingApproval = true
          let pairingClient = ACPClient(
            configuration: .init(
              command: host.name,
              webSocketURL: host.url, bearerToken: token,
              forwirohInvitation: host.forwirohInvitation))
          self.client = pairingClient
          token = try await pairingClient.requestPairing(
            clientID: host.id.uuidString.lowercased(),
            name: UIDevice.current.name + " · PocketMai"
          ) { @MainActor [weak self] emoji in
            guard let self, generation == attempt, !Task.isCancelled else { return }
            pairingEmoji = emoji
          }
          guard generation == attempt, !Task.isCancelled else { return }
          try await remotes.acceptPairing(host, token: token)
          guard generation == attempt, !Task.isCancelled else { return }
          waitingApproval = false
        }
        let client = try host.makeClient(
          token: token, cwd: host.cwd,
          httpConfiguration: httpConfiguration,
          onDisconnect: { [weak self] in await self?.connectionClosed(attempt: attempt) },
          onConnectionFailure: { [weak self] error in
            await self?.connectionClosed(attempt: attempt, failure: error)
          })
        self.client = client
        let snapshot = try await client.workspace()
        guard generation == attempt, !Task.isCancelled else { return }
        let connected = await client.isConnected
        guard generation == attempt, !Task.isCancelled else { return }
        connectedHostID = connected ? host.id : nil
        if connected { reconnectDelay = 1 }
        remotes.setConnectionFailed(!connected, for: host.id)
        supportsDiscovery = snapshot != nil
        if let snapshot {
          await remotes.updateWorkspace(host.id, snapshot: snapshot)
          guard generation == attempt, !Task.isCancelled else { return }
        }
        // A selected folder can be valid before it appears in the project inventory.
        if selectedFolderID?.isEmpty != false, let current = selectedHost {
          let remotes = remotes
          let cwd = await SidebarSearch.prepare { remotes.folders(for: current).first?.cwd }
          guard generation == attempt, !Task.isCancelled else { return }
          if selectedFolderID?.isEmpty != false, let cwd {
            selectFolder(cwd, preservingDraft: true)
          }
        }
        if !connected { scheduleReconnect() }
      } catch {
        guard generation == attempt else { return }
        self.error = error.localizedDescription
        if !(error is CancellationError) { remotes.setConnectionFailed(true, for: host.id) }
        let previous = client
        client = nil
        await previous?.disconnect()
        guard generation == attempt else { return }
        loading = false
        if RemoteConnectionRecovery.shouldRetry(error) { scheduleReconnect() }
      }
      guard generation == attempt else { return }
      operation = nil
      loading = false
      waitingApproval = false
    }
  }

  func stopDiscovery() {
    reconnectTask?.cancel()
    reconnectTask = nil
    generation += 1
    operation?.cancel()
    operation = nil
    let previous = client
    client = nil
    connectedHostID = nil
    Task { await previous?.disconnect() }
    loading = false
    waitingApproval = false
  }

  private func connectionClosed(attempt: Int, failure: (any Error)? = nil) {
    // Discovery reports its own handshake failure before a host is connected.
    guard generation == attempt, connectedHostID != nil else { return }
    if let selectedHostID { remotes.setConnectionFailed(true, for: selectedHostID) }
    connectedHostID = nil
    error = failure?.localizedDescription ?? "Connection lost."
    // Invalidate callbacks before closing the failed client.
    stopDiscovery()
    if failure.map(RemoteConnectionRecovery.shouldRetry) != false { scheduleReconnect() }
  }

  private func scheduleReconnect() {
    guard !suspended, !networkOffline, let host = selectedHost, reconnectTask == nil,
      let delay = reconnectDelay else { return }
    reconnectDelay = RemoteConnectionRecovery.nextReconnectDelay(after: delay, for: host.url)
    reconnectTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      guard let self, !Task.isCancelled, !suspended else { return }
      reconnectTask = nil
      guard !networkOffline else { return }
      refresh(isOffline: false, automatically: true)
    }
  }
}
