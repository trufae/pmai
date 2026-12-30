import MaiACP
import MaiCore
import SwiftUI

struct HostPanelHeader: View {
  let title: String
  let backTitle: String?
  let action: () -> Void

  var body: some View {
    ZStack(alignment: .leading) {
      Text(title)
        .font(.headline)
        .lineLimit(1)
        .padding(.horizontal, 60)
        .frame(maxWidth: .infinity, minHeight: 48)
        .accessibilityAddTraits(.isHeader)
      if let backTitle {
        FloatingActionIcon(
          systemImage: "chevron.left", accessibilityLabel: "Back to \(backTitle)",
          compact: true, action: action)
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 6)
  }
}

struct HostsView: View, Equatable {
  @EnvironmentObject private var appStore: AppStore
  let hosts: HostNavigationStore
  let onSelectHost: (UUID?) -> Void
  @State private var keyboardSelection: String?
  @State private var adding = false
  @State private var editing: RemoteAgentBookmark?
  @State private var renaming: RemoteAgentBookmark?
  @State private var deleting: RemoteAgentBookmark?
  @State private var terminalLocation: RemoteTerminalLocation?

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.hosts === rhs.hosts
  }

  var body: some View {
    let pinned = hosts.remotes.connections.filter { $0.isPinned == true }
    let online = hosts.remotes.connections.filter {
      $0.isPinned != true && connectionState($0.id) == .connected
    }
    let offline = hosts.remotes.connections.filter {
      $0.isPinned != true && connectionState($0.id) != .connected
    }
    SidebarPanel(title: "Hosts") {
      SidebarGroupedRows(items: pinned, groupTitle: { _ in "Pinned" }, row: remoteRow)
      SidebarGroupHeader(title: "Online")
      row(title: "Local", subtitle: "This PocketMai", image: "iphone", id: nil)
      if !online.isEmpty {
        ForEach(online) { host in remoteRow(host) }
      }
      SidebarGroupedRows(items: offline, groupTitle: { _ in "Offline" }, row: remoteRow)
      if !hosts.remotes.isLoaded { ProgressView("Loading hosts…").sidebarRow() }
    } actions: { _ in
      Button("Add Host") {
        adding = true
      }
      .font(.headline)
      .controlSize(.large)
      .adaptiveGlassButtonStyle()
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .modifier(SidebarKeyboardNavigation(
      items: pinned.map { $0.id.uuidString } + ["local"] + (online + offline).map { $0.id.uuidString },
      selection: $keyboardSelection
    ) {
      onSelectHost(UUID(uuidString: $0))
    })
    .sheet(isPresented: $adding) {
      RemoteAgentConnectionView(
        onAdded: { id in
          adding = false
          onSelectHost(id)
        })
    }
    .sheet(item: $editing) { host in RemoteAgentConnectionView(initialHost: host) }
    .fullScreenCover(item: $terminalLocation) { RemoteTerminalView(location: $0).environmentObject(appStore) }
    .modifier(RemoteHostRenameModifier(host: $renaming))
    .modifier(RemoteHostDeletionModifier(host: $deleting, store: hosts.remotes))
  }

  private func connectionState(_ id: UUID) -> HostConnectionState {
    hosts.connectionState(id, isOffline: appStore.settings.isOffline)
  }

  private func remoteRow(_ host: RemoteAgentBookmark) -> some View {
    row(
      title: host.name, subtitle: host.url.host ?? host.url.absoluteString,
      image: "network", id: host.id
    )
    .contextMenu {
      RemoteHostMenu(
        host: host, store: hosts.remotes, isOffline: appStore.settings.isOffline,
        rename: { renaming = host },
        connect: { hosts.reconnect(host.id, isOffline: appStore.settings.isOffline) },
        terminal: { if let cwd = host.terminalWorkingDirectory { terminalLocation = .init(host: host, cwd: cwd) } },
        edit: { editing = host },
        delete: { deleting = host })
    }
  }

  private func row(title: String, subtitle: String, image: String, id: UUID?) -> some View {
    let selected = hosts.selectedHostID == id
    let state = id.map { connectionState($0) }
    let iconColor: Color = state == .connected ? .green : state == .failed ? .red : .primary
    return SidebarFolderRow(
      title: title, subtitle: subtitle, systemImage: image,
      iconColor: iconColor,
      isSelected: selected,
      connectionStatus: state,
      isPinned: id.map { hosts.isHostPinned($0) } ?? false
    ) {
      onSelectHost(id)
    }
    .sidebarRow(isSelected: selected)
    .keyboardSidebarRow(id?.uuidString ?? "local", selection: keyboardSelection)
  }
}

struct RemoteFoldersView: View, Equatable {
  let hosts: HostNavigationStore
  let isOffline: Bool
  let onShowHosts: () -> Void
  let onSelectFolder: (String) -> Void
  let onChooseFolder: () -> Void
  var isVisible = true
  var onBrowseFiles: (String) -> Void = { _ in }
  var onOpenTerminal: (String) -> Void = { _ in }
  @State private var keyboardSelection: String?
  @State private var filter = ""
  @AppStorage("remoteFolderSortOrder") private var sortOrder: RemoteFolderSortOrder = .updated
  @State private var showingSortOptions = false
  @FocusState private var filterFocused: Bool
  @State private var preparedRows: (hostID: UUID, rows: [FolderRow])?

  private struct FolderRow: Identifiable, Sendable {
    let folder: ACPWorkspaceFolder
    let count: Int
    let isPinned: Bool
    var id: String { folder.cwd }
  }

  private struct Request: Equatable {
    let hostID: UUID
    let revision: Int
    let filter: String
    let sortOrder: RemoteFolderSortOrder
  }

  private var request: Request? {
    guard let hostID = hosts.selectedHostID, isVisible else { return nil }
    return .init(hostID: hostID, revision: hosts.remotes.cacheRevision,
      filter: filter, sortOrder: sortOrder)
  }

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.hosts === rhs.hosts && lhs.isOffline == rhs.isOffline && lhs.isVisible == rhs.isVisible
  }

  var body: some View {
    let request = request
    let rows = preparedRows?.hostID == hosts.selectedHostID ? preparedRows?.rows ?? [] : []
    SidebarPanel(
      title: hosts.selectedHost?.name ?? "Folders", backTitle: "Hosts", onBack: onShowHosts
    ) {
      SidebarGroupedRows(items: rows, groupTitle: { $0.isPinned ? "Pinned" : "Folders" }) { row in
        let folder = row.folder
        let count = row.count
        let selected = hosts.selectedFolderID == folder.cwd
        let pinned = row.isPinned
        SidebarFolderRow(
          title: folder.name,
          subtitle: "\(count) conversation\(count == 1 ? "" : "s") · \(folder.cwd)",
          systemImage: folder.icon ?? "folder", iconColor: folderColor(folder),
          isSelected: selected,
          isPinned: pinned, updatedAt: folder.updatedAt
        ) {
          filterFocused = false
          onSelectFolder(folder.cwd)
        }
        .sidebarRow(isSelected: selected)
        .keyboardSidebarRow(folder.cwd, selection: keyboardSelection)
        .contextMenu {
          SidebarFolderActions(
            isPinned: pinned,
            togglePin: { hosts.toggleFolderPin(folder.cwd) },
            browseFiles: { onBrowseFiles(folder.cwd) },
            browseFilesDisabled: hosts.selectedHost?.requiresApproval == true
              || isOffline,
            openTerminal: { onOpenTerminal(folder.cwd) },
            terminalDisabled: hosts.selectedHost?.requiresApproval == true
              || isOffline,
            path: folder.cwd)
        }
      }
      if hosts.loading || (request != nil && preparedRows?.hostID != request?.hostID) {
        ProgressView(hosts.waitingApproval ? "Waiting for server approval…"
          : hosts.loading ? "Connecting…" : "Loading folders…")
          .sidebarRow()
      }
      if hosts.waitingApproval {
        VStack(alignment: .leading, spacing: 6) {
          if let emoji = hosts.pairingEmoji {
            Text(emoji)
            Text("Use /remote accept only if the host shows the same emoji in order.")
              .font(.footnote)
          } else {
            Text("Accept this PocketMai client in the serving REPL with /remote accept.").font(.footnote)
          }
        }.sidebarRow()
      }
      if let error = hosts.error { Text(error).foregroundStyle(.red).font(.callout).sidebarRow() }
      if !hosts.supportsDiscovery {
        Text(
          "This agent shares its configured workspace. Update the remote pmai to browse all folders and chats."
        )
        .font(.footnote).foregroundStyle(.secondary)
        .sidebarRow()
      }
    } actions: { compact in
      HStack(spacing: compact ? 6 : 10) {
        FloatingSearchField(text: $filter, isFocused: $filterFocused, placeholder: "Filter folders")
        {
          filter = ""
          filterFocused = false
        }
        FloatingActionIcon(
          systemImage: "arrow.up.arrow.down", accessibilityLabel: "Sort folders", compact: true
        ) {
          filterFocused = false
          showingSortOptions = true
        }
        .accessibilityValue(sortOrder.title)
        .confirmationDialog(
          "Sort folders", isPresented: $showingSortOptions, titleVisibility: .visible
        ) {
          ForEach(RemoteFolderSortOrder.allCases) { order in
            Button(order.title) { sortOrder = order }
          }
        }
        FloatingActionIcon(
          systemImage: "plus", accessibilityLabel: "Choose remote folder", compact: true
        ) {
          filterFocused = false
          onChooseFolder()
        }.disabled(isOffline || hosts.selectedHost?.requiresApproval == true)
      }
    }
    .modifier(SidebarKeyboardNavigation(
      items: rows.map(\.id),
      selection: $keyboardSelection, activate: onSelectFolder))
    .refreshable { hosts.refresh(isOffline: isOffline) }
    .onChange(of: isVisible) { _, visible in if !visible { filterFocused = false } }
    .task(id: request) { await prepareRows(for: request) }
  }

  private func prepareRows(for request: Request?) async {
    guard let request, request == self.request, let host = hosts.selectedHost else { return }
    let filter = request.filter
    let order = request.sortOrder
    let remotes = hosts.remotes
    let rows = await SidebarSearch.prepare {
      let pins = host.pinnedFolderPaths ?? []
      let pinnedPaths = Set(pins)
      let counts = (host.conversations ?? []).reduce(into: [String: Int]()) {
        $0[$1.cwd, default: 0] += 1
      }
      return HostNavigationStore.filterFolders(
        remotes.folders(for: host), matching: filter, sortedBy: order, pins: pins
      ).map {
        FolderRow(folder: $0, count: counts[$0.cwd, default: 0], isPinned: pinnedPaths.contains($0.cwd))
      }
    }
    guard !Task.isCancelled, self.request == request else { return }
    preparedRows = (host.id, rows)
  }

  private func folderColor(_ folder: ACPWorkspaceFolder) -> Color? {
    guard let raw = folder.tint, let tint = AgentProjectTint(rawValue: raw) else { return nil }
    let rgb = tint.rgb
    return Color(
      red: Double(rgb.red) / 255, green: Double(rgb.green) / 255, blue: Double(rgb.blue) / 255)
  }
}

struct RemoteConversationsView: View, Equatable {
  @EnvironmentObject private var appStore: AppStore
  @StateObject private var exportCoordinator = ConversationExportCoordinator()
  let hosts: HostNavigationStore
  let onShowFolders: () -> Void
  let onSelectConversation: (UUID) -> Void
  let onNewChat: () -> Void
  let onShowSettings: () -> Void
  var isVisible = true
  @State private var keyboardSelection: UUID?
  @State private var search = ""
  @FocusState private var searchFocused: Bool
  @State private var preparedRows: (request: Request, rows: [ChatRow])?

  private struct ChatRow: Identifiable, Sendable {
    let chat: RemoteAgentConversation
    let summary: ConversationSummary
    let displayPreview: String
    var id: UUID { chat.id }
  }

  private struct Request: Equatable {
    let hostID: UUID
    let cwd: String
    let revision: Int
    let draftID: UUID?
    let search: String
  }

  private var request: Request? {
    guard let id = hosts.selectedHostID, let cwd = hosts.selectedFolderID, isVisible else { return nil }
    return .init(hostID: id, cwd: cwd, revision: hosts.remotes.cacheRevision,
      draftID: hosts.draftConversationForSidebar?.id, search: search)
  }

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.hosts === rhs.hosts && lhs.isVisible == rhs.isVisible
  }

  var body: some View {
    let request = request
    let previous = preparedRows?.request
    let sameFolder = previous?.hostID == hosts.selectedHostID && previous?.cwd == hosts.selectedFolderID
    let rows = sameFolder ? preparedRows?.rows ?? [] : []
    let folderName = hosts.selectedFolderID.flatMap { hosts.selectedHost?.folderLabel(for: $0) }
    let searchControlsExpanded = searchFocused || !search.isEmpty
    SidebarPanel(
      title: folderName ?? "Conversations",
      backTitle: "Folders", onBack: onShowFolders
    ) {
      conversationList(rows, isPreparing: request != nil && previous != request)
    } actions: { compact in
      HStack(spacing: compact ? 6 : 10) {
        ConversationSearchControls(
          text: $search, isFocused: $searchFocused, compact: compact,
          onShowSettings: onShowSettings)
        if !searchControlsExpanded {
          FloatingActionIcon(
            systemImage: "square.and.pencil",
            accessibilityLabel: folderName.map { "New Chat in \($0)" } ?? "New Chat",
            compact: compact, action: onNewChat)
          .disabled(hosts.selectedHost?.requiresApproval == true)
        }
      }
      .animation(.easeInOut(duration: 0.2), value: searchControlsExpanded)
    }
    .modifier(SidebarKeyboardNavigation(
      items: hosts.selectedHost?.requiresApproval == true || hosts.selectedFolderID == nil
        ? [] : rows.map(\.id),
      selection: $keyboardSelection, activate: onSelectConversation))
    .onChange(of: isVisible) { _, visible in if !visible { searchFocused = false } }
    .task(id: request) { await prepareRows(for: request) }
  }

  private func prepareRows(for request: Request?) async {
    guard let request, request == self.request, let host = hosts.selectedHost else { return }
    let remotes = hosts.remotes
    let draft = hosts.draftConversationForSidebar
    let cwd = request.cwd
    let query = request.search.trimmingCharacters(in: .whitespacesAndNewlines)
    if !query.isEmpty {
      do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
    }
    let rows = await SidebarSearch.prepare {
      let pinned = Set(host.pinnedConversationIDs ?? [])
      let chats = remotes.conversations(for: host, including: draft) { chat in
        guard !Task.isCancelled, chat.cwd == cwd else { return false }
        func matches(_ text: String) -> Bool {
          text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        if query.isEmpty || matches(chat.title) { return true }
        for message in chat.messages {
          guard !Task.isCancelled else { return false }
          if matches(message.text) { return true }
        }
        return false
      }
      var rows: [ChatRow] = []
      for chat in chats {
        guard !Task.isCancelled else { break }
        var summary = chat.summary
        summary.isPinned = pinned.contains(chat.id)
        rows.append(ChatRow(chat: chat, summary: summary, displayPreview: summary.displayPreview))
      }
      return rows
    }
    guard !Task.isCancelled, self.request == request else { return }
    preparedRows = (request, rows)
  }

  private func conversationList(_ rows: [ChatRow], isPreparing: Bool) -> some View {
    Group {
      SidebarGroupedRows(items: rows, groupTitle: {
        $0.summary.isPinned ? "Pinned" : ConversationDatePresentation.sidebarGroupTitle(for: $0.chat.updatedAt)
      }) { row in
        let chat = row.chat
        let selected = hosts.selectedConversationID == chat.id
        let summary = row.summary
        ConversationRow(
          conversation: summary, isSelected: selected,
          isResponding: selected && hosts.activeChat?.busy == true, preparedPreview: row.displayPreview
        ) {
          searchFocused = false
          onSelectConversation(chat.id)
        }
        .disabled(hosts.selectedHost?.requiresApproval == true || hosts.selectedFolderID == nil)
        .sidebarRow(isSelected: selected)
        .keyboardSidebarRow(chat.id, selection: keyboardSelection)
        .modifier(
          ConversationSummaryActionsModifier(
            store: appStore,
            conversation: summary,
            isEnabled: !chat.isDisposable || chat.sessionID != nil || summary.isPinned,
            exportCoordinator: exportCoordinator,
            onSelectForBatch: nil, allowsLocalActions: false,
            exportConversation: {
              if let active = hosts.activeChat, active.conversation.id == chat.id,
                active.bookmark.id == hosts.selectedHostID {
                return await active.presentationForExport()
              }
              return await chat.presentationForExport()
            },
            canManage: hosts.selectedHost?.requiresApproval != true
              && (chat.sessionID == nil
                || (!appStore.settings.isOffline
                  && hosts.selectedHost?.workspace?.canManageSessions == true))
              && !(selected && hosts.activeChat?.busy == true),
            onRename: {
              await hosts.manageConversation(
                chat, title: $0, isOffline: { appStore.settings.isOffline })
            },
            onDelete: { _ in
              Task {
                await hosts.manageConversation(
                  chat, title: nil, isOffline: { appStore.settings.isOffline })
              }
            },
            onTogglePin: { hosts.toggleConversationPin(chat.id) }))
      }
      if rows.isEmpty {
        Text(
          hosts.loading || isPreparing
            ? "Loading conversations…"
            : (search.isEmpty
              ? "No conversations in this folder yet." : "No matching conversations.")
        )
        .font(.callout).foregroundStyle(.secondary)
        .sidebarRow()
      }
      if let error = hosts.error { Text(error).foregroundStyle(.red).font(.callout).sidebarRow() }
    }
  }
}
