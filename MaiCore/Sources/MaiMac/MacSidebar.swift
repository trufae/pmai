import MaiWorkspaceUI
import AppKit
import MaiACP
import MaiUI
import SwiftUI

struct MacSidebar: View {
  @Bindable var workspace: MacWorkspace
  @State private var rename: SidebarRename?
  @State private var confirmation: SidebarConfirmation?
  @State private var selectedSessionIDs = Set<String>()
  @FocusState private var searchFocused: Bool
  typealias PreparedSessions = (request: SessionRequest, results: SessionResults)
  @State private var prepared: PreparedSessions?

  struct SessionScope: Equatable, Sendable {
    let host: UUID?
    let cwd: String
    let archived: Bool
  }

  struct SessionRequest: Equatable, Sendable {
    let scope: SessionScope
    let search: String
    let revision: Int
  }

  struct SessionResults: Sendable {
    let listed: Set<String>
    let visible: [ACPSessionInfo]
    let visibleIDs: [String]
    let indices: [String: Int]
  }

  private var scope: SessionScope {
    .init(host: workspace.hostID, cwd: workspace.cwd, archived: workspace.showArchived)
  }

  private var request: SessionRequest? {
    guard workspace.sidebarSection == .conversations, !workspace.cwd.isEmpty else { return nil }
    return .init(scope: scope, search: workspace.search, revision: workspace.backend.snapshotRevision)
  }

  private var results: SessionResults? {
    prepared?.request.scope == scope ? prepared?.results : nil
  }
  private var sessions: [ACPSessionInfo] { results?.visible ?? [] }

  var body: some View {
    let request = request
    VStack(spacing: 0) {
      List(selection: conversationSelection) {
        section(.hosts, subtitle: workspace.hostName) { hosts.selectionDisabled() }
        section(.folders, subtitle: folderName) { folders.selectionDisabled() }
        section(.conversations, subtitle: workspace.showArchived ? "Archived" : nil) { conversations }
      }
      .listStyle(.sidebar)
      .listScrollBounce()
      .buttonStyle(.plain)
      .disabled(workspace.busy)
      .contextMenu(forSelectionType: String.self) { ids in
        let sessions = self.sessions.filter { ids.contains($0.sessionID) }
        if sessions.count == 1, let session = sessions.first {
          sessionActions(session, chat: workspace.conversation(for: session))
        } else if !sessions.isEmpty {
          batchActions(sessions)
        }
      }
      if selectedSessions.count > 1 {
        HStack {
          Text("\(selectedSessions.count) selected").font(.caption)
          Spacer()
          Menu { batchActions(selectedSessions) } label: {
            Label("Actions", systemImage: "ellipsis.circle")
          }
          .menuStyle(.borderlessButton).fixedSize()
        }.padding(12)
          .disabled(workspace.busy)
      }
      Divider()
      HStack {
        Label(workspace.hostName, systemImage: workspace.hostID == nil ? "desktopcomputer" : "network")
          .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        Spacer()
        if workspace.busy || workspace.isRefreshing { ProgressView().controlSize(.small) }
        SettingsLink { Image(systemName: "gearshape") }.help("Settings (⌘,)")
      }.padding(12)
    }
    .sheet(item: $rename) { SidebarRenameSheet(edit: $0) }
    .alert(confirmation?.title ?? "", isPresented: Binding(
      get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
    )) {
      if let confirmation {
        Button(confirmation.button, role: .destructive, action: confirmation.action)
      }
      Button("Cancel", role: .cancel) { confirmation = nil }
    } message: { Text(confirmation?.message ?? "") }
    .onChange(of: workspace.selectedID) { _, _ in
      if !workspace.busy {
        if selectedSessionIDs.count > 1, let id = workspace.selected?.sessionID,
          selectedSessionIDs.contains(id) { return }
        syncSelection()
      }
    }
    .onChange(of: results?.visibleIDs ?? []) { _, ids in
      selectedSessionIDs.formIntersection(ids)
      if selectedSessionIDs.isEmpty { syncSelection() }
    }
    .task(id: request) { await prepareSessions(for: request) }
    .onChange(of: selectionContext) { _, _ in syncSelection() }
    .onAppear { syncSelection() }
    .onChange(of: workspace.focusConversationSearch, initial: true) { _, requested in
      guard requested else { return }
      DispatchQueue.main.async {
        searchFocused = true
        workspace.focusConversationSearch = false
      }
    }
  }

  private func prepareSessions(for request: SessionRequest?) async {
    guard let request, self.request == request, prepared?.request != request else { return }
    // Mount the native list before inserting cached rows. Supplying the whole
    // history in its initial layout can reenter the AppKit table delegate.
    if let cached = workspace.backend.sidebarCache, cached.request == request {
      prepared = cached
      return
    }
    let snapshot = workspace.snapshot
    if !request.search.isEmpty {
      do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
    }
    let worker = Task.detached(priority: .userInitiated) {
      var listed: Set<String> = []
      var visible: [ACPSessionInfo] = []
      for session in snapshot.sessions where session.cwd == request.scope.cwd {
        if Task.isCancelled { break }
        listed.insert(session.sessionID)
        if (session.isArchived == true) == request.scope.archived,
          request.search.isEmpty || session.title.localizedCaseInsensitiveContains(request.search)
        {
          visible.append(session)
        }
      }
      visible.sort {
        if ($0.isPinned == true) != ($1.isPinned == true) { return $0.isPinned == true }
        return ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast)
      }
      let ids = visible.map(\.sessionID)
      let indices = Dictionary(zip(ids, ids.indices), uniquingKeysWith: { first, _ in first })
      return SessionResults(listed: listed, visible: visible, visibleIDs: ids, indices: indices)
    }
    let results = await withTaskCancellationHandler {
      await worker.value
    } onCancel: { worker.cancel() }
    guard !Task.isCancelled, self.request == request else { return }
    prepared = (request, results)
    // New tabs usually inherit the same folder. Share only the last unfiltered list.
    if request.search.isEmpty { workspace.backend.sidebarCache = prepared }
  }

  private var selectedSessions: [ACPSessionInfo] {
    guard selectedSessionIDs.count > 1, let results else { return [] }
    return selectedSessionIDs.compactMap { results.indices[$0] }.sorted().map { results.visible[$0] }
  }

  private var selectionContext: [String] {
    [workspace.hostID?.uuidString ?? "", workspace.cwd, workspace.search,
      String(workspace.showArchived), workspace.sidebarSection?.rawValue ?? ""]
  }

  private var conversationSelection: Binding<Set<String>> {
    Binding(get: { selectedSessionIDs }, set: { ids in
      selectedSessionIDs = ids
      if ids.count == 1, let id = ids.first, let results, let index = results.indices[id] {
        workspace.open(results.visible[index])
      }
    })
  }

  private func syncSelection() {
    if workspace.sidebarSection == .conversations, let chat = workspace.selected,
      chat.hostID == workspace.hostID, chat.cwd == workspace.cwd, let id = chat.sessionID,
      results?.indices[id] != nil {
      selectedSessionIDs = [id]
    } else { selectedSessionIDs = [] }
  }

  private var folderName: String? {
    workspace.snapshot.folders.first { $0.cwd == workspace.cwd }?.name
  }

  private func section<Content: View>(_ section: MacSidebarSection, subtitle: String?,
    @ViewBuilder content: () -> Content) -> some View {
    Section {
      if workspace.sidebarSection == section { content() }
    } header: {
      Button {
        workspace.sidebarSection = workspace.sidebarSection == section ? nil : section
      } label: {
        HStack(spacing: 6) {
          Image(systemName: workspace.sidebarSection == section ? "chevron.down" : "chevron.right")
            .font(.caption2)
          Text(section.rawValue)
          Spacer(minLength: 4)
          if let subtitle { Text(subtitle).fontWeight(.regular).lineLimit(1).truncationMode(.middle) }
        }
        .contentShape(Rectangle())
      }
      .accessibilityLabel(section.rawValue)
      .accessibilityValue(workspace.sidebarSection == section ? "Expanded" : "Collapsed")
      .selectionDisabled()
      .messageScrollBounce()
    }
  }

  private var hosts: some View {
    Group {
      Button { workspace.selectHost(nil) } label: {
        row("This Mac", icon: "desktopcomputer", selected: workspace.hostID == nil)
      }
      .contextMenu {
        Button("Show Folders", systemImage: "folder") { workspace.selectHost(nil) }
        Button("Open Folder…", systemImage: "folder.badge.plus", action: workspace.chooseFolder)
        Button("Refresh", systemImage: "arrow.clockwise") { Task { await workspace.refresh() } }
      }
      .messageScrollBounce()
      ForEach(workspace.hosts) { host in
        Button { workspace.selectHost(host.id) } label: {
          HStack {
            row(host.name, icon: "network", selected: workspace.hostID == host.id)
            if let chat = workspace.selected, chat.hostID == host.id, let client = chat.client as? ACPClient {
              HostBatteryBadge(host.name, client: client)
            }
          }
        }
        .contextMenu {
          Button("Show Folders", systemImage: "folder") { workspace.selectHost(host.id) }
          Button("Rename…", systemImage: "pencil") {
            rename = .init(title: "Rename Host", name: host.name) { workspace.renameHost(host, to: $0) }
          }
          Button("Copy Address", systemImage: "doc.on.doc") { copy(host.url.absoluteString) }
          Divider()
          Button("Remove Host…", systemImage: "trash", role: .destructive) {
            confirmation = .init(title: "Remove \(host.name)?", button: "Remove Host",
              message: "Disconnect open conversations and remove this Mac’s saved connection. Remote conversations and files are kept.") {
                workspace.removeHost(host)
              }
          }
        }
        .messageScrollBounce()
      }
      Button { workspace.showConnection = true } label: { Label("Connect Host…", systemImage: "plus") }
        .messageScrollBounce()
    }
  }

  private var folders: some View {
    Group {
      ForEach(workspace.snapshot.folders) { folder in
        Button { workspace.selectFolder(folder.cwd) } label: {
          row(folder.name, icon: workspace.hostID == nil && workspace.box(for: folder)?.enabled == true ? "shippingbox" : (folder.icon ?? "folder"), selected: workspace.cwd == folder.cwd)
        }
        .help(folder.cwd)
        .contextMenu {
          Button("Show Conversations", systemImage: "bubble.left.and.bubble.right") { workspace.selectFolder(folder.cwd) }
          Button("New Chat", systemImage: "square.and.pencil") {
            workspace.selectFolder(folder.cwd)
            workspace.newChat()
          }
          if workspace.hostID == nil {
            Menu("Project Box", systemImage: "shippingbox") {
              if let box = workspace.box(for: folder) {
                Text(box.enabled ? "Enabled · \(box.engine)" : "Disabled")
                Button(box.enabled ? "Disable Box" : "Enable Box") {
                  workspace.manageBox(box.enabled ? "off" : "on", folder: folder)
                }
                Button("Start") { workspace.manageBox("start", folder: folder) }
                if box.enabled { Button("Configure in Terminal") { workspace.openTerminal(in: folder) } }
                Button("Stop All Box Processes") { workspace.manageBox("stop", folder: folder) }
                Button("Export Diff…") { workspace.manageBox("diff", folder: folder) }
                Button("Apply Changes…") {
                  confirmation = .init(title: "Apply boxed changes?", button: "Apply",
                    message: "Apply the box's changes to the original checkout. Conflicting local edits will stop the import.") {
                      workspace.manageBox("apply", folder: folder)
                    }
                }
                Button("Show Box Workspace") {
                  NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath:
                    ProjectBoxes(home: workspace.home).workspace(box).path)
                }
                Button("Remove Container…", role: .destructive) {
                  confirmation = .init(title: "Remove this container?", button: "Remove",
                    message: "Stop all processes, remove installed packages and disable boxing. The separate checkout and chats are kept.") {
                      workspace.manageBox("destroy", folder: folder)
                    }
                }
              } else {
                Button("Create Box with Configuration…") { workspace.chooseBoxConfiguration(for: folder) }
                Button("Create Box…") {
                  confirmation = .init(title: "Box this project?", button: "Create Box",
                    message: "Download the matching Linux pmai release and build a Docker environment from committed HEAD. Future chats run there automatically. Configure providers inside the box; host credentials and uncommitted edits are not copied.") {
                      workspace.manageBox("create", folder: folder)
                    }
                }
              }
            }
            Button("Rename…", systemImage: "pencil") {
              rename = .init(title: "Rename Folder", name: folder.name) { workspace.renameFolder(folder, to: $0) }
            }
            Button("Show in Finder", systemImage: "folder") {
              NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.cwd)
            }
            Button("Open in Terminal", systemImage: "terminal") { workspace.openTerminal(in: folder) }
          }
          Button("Copy Path", systemImage: "doc.on.doc") { copy(folder.cwd) }
          if workspace.hostID == nil {
            Divider()
            Button("Remove from Sidebar…", systemImage: "minus.circle", role: .destructive) {
              confirmation = .init(title: "Remove \(folder.name) from the sidebar?", button: "Remove Folder",
                message: "Open conversations in this folder will close. Files and saved chats are kept; open the folder again to restore it.") {
                  workspace.forgetFolder(folder)
                }
            }
          }
        }
        .messageScrollBounce()
      }
      if workspace.hostID == nil {
        Button(action: workspace.chooseFolder) { Label("Open Folder…", systemImage: "folder.badge.plus") }
          .messageScrollBounce()
      } else if workspace.snapshot.folders.isEmpty {
        Text("No folders available on this host.").foregroundStyle(.secondary)
          .messageScrollBounce()
      }
    }
  }

  private var openConversations: [String: MacConversation] {
    var result: [String: MacConversation] = [:]
    for chat in workspace.conversations where chat.hostID == workspace.hostID && chat.cwd == workspace.cwd {
      if let id = chat.sessionID { result[id] = chat }
    }
    return result
  }

  private var conversations: some View {
    Group {
      if workspace.cwd.isEmpty {
        Button("Choose a Folder…") { workspace.sidebarSection = .folders }.selectionDisabled()
          .messageScrollBounce()
      } else {
        let unlisted = results.map { workspace.unlistedConversations(listed: $0.listed) } ?? []
        HStack(spacing: 8) {
          TextField("Find a conversation", text: $workspace.search)
            .textFieldStyle(.roundedBorder).frame(maxWidth: .infinity)
            .focused($searchFocused)
          if workspace.snapshot.canOrganizeSessions == true {
            Toggle("Show archived conversations", isOn: $workspace.showArchived)
              .toggleStyle(.switch).controlSize(.mini).labelsHidden().fixedSize()
              .accessibilityValue(workspace.showArchived ? "Archived" : "Active")
              .help(workspace.showArchived ? "Showing archived conversations. Switch to active." : "Showing active conversations. Switch to archived.")
          }
        }.selectionDisabled().messageScrollBounce()
        ForEach(unlisted) { chat in
          Button { selectedSessionIDs = []; workspace.select(chat) } label: {
            SidebarChatRow(title: chat.title, chat: chat, workspace: workspace).equatable()
          }
          .contextMenu { openChatActions(chat) }
          .selectionDisabled()
        }
        let openChats = openConversations
        ForEach(sessions) { session in
          let chat = openChats[session.sessionID]
          SidebarChatRow(title: session.title, chat: chat, workspace: workspace,
            pinned: session.isPinned == true, date: session.updatedAt)
            .equatable()
            .tag(session.sessionID)
        }
        if sessions.isEmpty && unlisted.isEmpty,
          prepared != nil || workspace.backend.sidebarCache?.request != request {
          Text(workspace.isRefreshing || prepared?.request != request ? "Loading conversations…"
            : workspace.search.isEmpty ? "No \(workspace.showArchived ? "archived" : "active") conversations." : "No matching conversations.")
            .foregroundStyle(.secondary)
            .selectionDisabled()
            .messageScrollBounce()
        }
      }
    }
  }

  private func row(_ title: String, icon: String, selected: Bool) -> some View {
    HStack {
      Label(title, systemImage: icon).lineLimit(1)
      Spacer()
      if selected { Image(systemName: "checkmark").accessibilityLabel("Selected") }
    }.contentShape(Rectangle())
  }

  @ViewBuilder
  private func sessionActions(_ session: ACPSessionInfo, chat: MacConversation?) -> some View {
    Button("Open", systemImage: "bubble.left") { workspace.open(session) }
    if workspace.snapshot.canManageSessions == true {
      Group {
        Button("Rename…", systemImage: "pencil") {
          rename = .init(title: "Rename Conversation", name: session.title) { workspace.manage(session, action: .rename, title: $0) }
        }
        if workspace.snapshot.canOrganizeSessions == true {
          Button("Fork", systemImage: "arrow.triangle.branch") { workspace.manage(session, action: .fork) }
          Button(session.isPinned == true ? "Unpin" : "Pin to Top", systemImage: session.isPinned == true ? "pin.slash" : "pin") {
            workspace.manage(session, action: session.isPinned == true ? .unpin : .pin)
          }
          Button(session.isArchived == true ? "Restore" : "Archive", systemImage: "archivebox") {
            workspace.manage(session, action: session.isArchived == true ? .restore : .archive)
          }
        }
        Divider()
        moveMenu([session])
        Button("Delete…", systemImage: "trash", role: .destructive) {
          confirmDelete([session])
        }
      }.disabled(chat?.busy == true)
    }
    Divider()
    if workspace.hostID == nil {
      Button("Open in Terminal", systemImage: "terminal") { workspace.openTerminal(session) }
    }
    Button("Copy Conversation ID", systemImage: "doc.on.doc") { copy(session.sessionID) }
    if let chat { openChatActions(chat) }
  }

  private func batchActions(_ sessions: [ACPSessionInfo]) -> some View {
    Group {
      moveMenu(sessions)
      Button("Delete \(sessions.count) Conversations…", systemImage: "trash", role: .destructive) {
        confirmDelete(sessions)
      }
    }
    .disabled(workspace.busy || workspace.snapshot.canManageSessions != true
      || sessions.contains { workspace.conversation(for: $0)?.busy == true })
  }

  @ViewBuilder
  private func moveMenu(_ sessions: [ACPSessionInfo]) -> some View {
    if workspace.snapshot.canMoveSessions == true {
      Menu("Move to Folder", systemImage: "folder") {
        ForEach(workspace.snapshot.folders.filter { $0.cwd != workspace.cwd }) { folder in
          Button(folder.name, systemImage: folder.icon ?? "folder") {
            workspace.manage(sessions, action: .move, destinationCwd: folder.cwd)
          }
          .help(folder.cwd)
        }
      }
      .disabled(!workspace.snapshot.folders.contains { $0.cwd != workspace.cwd })
    }
  }

  private func confirmDelete(_ sessions: [ACPSessionInfo]) {
    let hostID = workspace.hostID
    let title = sessions.count == 1 ? "Delete \(sessions[0].title)?" : "Delete \(sessions.count) conversations?"
    confirmation = .init(title: title,
      button: sessions.count == 1 ? "Delete Conversation" : "Delete Conversations",
      message: "This permanently deletes the selected saved conversations.") {
        guard workspace.hostID == hostID else { return }
        workspace.manage(sessions, action: .delete)
      }
  }

  @ViewBuilder
  private func openChatActions(_ chat: MacConversation) -> some View {
    if chat.busy { Button("Stop Response", systemImage: "stop", action: chat.stop) }
    Button("Close Conversation", systemImage: "xmark") { workspace.closeConversation(chat) }
  }

  private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}

// Keep each List element a single view. Working and permission indicators
// subscribe to their own chat without invalidating the entire session list.
private struct SidebarChatRow: View, @MainActor Equatable {
  let title: String
  let chat: MacConversation?
  let workspace: MacWorkspace
  var pinned = false
  var date: Date?

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.title == rhs.title && lhs.chat === rhs.chat && lhs.workspace === rhs.workspace
      && lhs.pinned == rhs.pinned && lhs.date == rhs.date
  }

  var body: some View {
    HStack {
      Image(systemName: (chat?.permission != nil || chat?.questions.waiting == true) ? "hand.raised" : pinned ? "pin.fill" : "bubble.left")
      VStack(alignment: .leading, spacing: 3) {
        Text(title).lineLimit(2)
        if let date { Text(.currentDate, format: .reference(to: date)).font(.caption).foregroundStyle(.secondary) }
      }
      Spacer()
      if chat?.busy == true { ProgressView().controlSize(.mini).accessibilityLabel("Working") }
      if let chat, workspace.selectedID == chat.id { Image(systemName: "checkmark").accessibilityLabel("Selected") }
    }.contentShape(Rectangle())
    .messageScrollBounce()
  }
}

private struct SidebarConfirmation {
  var title: String
  var button: String
  var message: String
  var action: () -> Void
}

private struct SidebarRename: Identifiable {
  let id = UUID()
  var title: String
  var name: String
  var save: (String) -> Void
}

private struct SidebarRenameSheet: View {
  let edit: SidebarRename
  @State private var name = ""
  @Environment(\.dismiss) private var dismiss
  @FocusState private var focused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(edit.title).font(.headline)
      TextField("Name", text: $name).textFieldStyle(.roundedBorder).focused($focused)
      HStack {
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        Button("Save") { edit.save(name.trimmingCharacters(in: .whitespacesAndNewlines)); dismiss() }
          .keyboardShortcut(.defaultAction)
          .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }.padding(24).frame(width: 400)
      .onAppear { name = edit.name; focused = true }
  }
}
