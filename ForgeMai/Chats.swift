import MaiACP
import MaiCoding
import SwiftUI

struct ChatWorkspace: View {
  let project: Project
  let folder: Project
  private enum Page: String, CaseIterable { case conversations = "Conversations", tasks = "Tasks" }
  @State private var searching = false
  @State private var addingTodo = false
  @State private var todos: ACPWorkspaceTodos?
  @State private var page = Page.conversations

  var body: some View {
    VStack {
      Picker("Chats", selection: $page) {
        ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }
      .pickerStyle(.segmented).padding(.horizontal)
      .subtabSwipes($page, in: Page.allCases)
      TabView(selection: $page) {
        Chats(project: folder, searching: $searching).tag(Page.conversations)
        Tasks(project: project, todos: $todos, adding: $addingTodo).tag(Page.tasks)
      }
      .tabViewStyle(.page(indexDisplayMode: .never))
    }
    .toolbar {
      let chat = page == .conversations
      if chat || todos?.canAdd == true {
        ToolbarItem(placement: .topBarTrailing) {
          Button(chat ? "Search conversations" : "Add to-do", systemImage: chat ? "magnifyingglass" : "plus") {
            if chat { searching.toggle() } else { addingTodo = true }
          }.transaction { $0.animation = nil }
        }
      }
    }
    .onChange(of: page) { searching = false }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      NewChatBar(project: folder, visible: page == .conversations && !searching)
    }
    .navigationTitle(project.shortTitle)
    .navigationBarTitleDisplayMode(.inline)
    #if DEBUG && targetEnvironment(simulator)
    .onAppear { if SimulatorPreview.screen == "tasks" { page = .tasks } }
    #endif
  }
}

private struct Chats: View {
  @State private var emojiPicker: PrivateEmojiPicker?
  let project: Project
  @Binding var searching: Bool
  @Environment(Desk.self) private var desk
  @State private var sessions: [ACPSessionInfo] = []
  @State private var activeIDs: Set<String>?
  @State private var query = ""
  @State private var loading = false
  @State private var checking = false
  @State private var offline = false
  @State private var failure = ""

  private func sameFolder(_ path: String) -> Bool {
    if path == project.cwd { return true }
    guard let folder = RemoteWorkspacePath.resolve(project.cwd, relativeTo: project.cwd) else { return false }
    return RemoteWorkspacePath.resolve(path, relativeTo: path) == folder
  }

  private var local: [CodingRun] {
    desk.runs.filter {
      $0.record.project == project.id && sameFolder($0.record.cwd) && ($0.record.sessionID != nil || !$0.record.prompt.isEmpty || $0.busy || !$0.outbox.isEmpty)
    }
      .sorted { $0.record.updated > $1.record.updated }
  }

  private struct Conversation: Identifiable {
    let run: CodingRun?
    let info: ACPSessionInfo
    var id: String { info.id.lowercased() }
    var pinned: Bool { info.isPinned == true }
    @MainActor var onHost: Bool {
      guard let run else { return true }
      return run.record.sessionID != nil
    }
  }

  @State private var renaming: Conversation?
  @State private var newTitle = ""
  @State private var deletion: Conversation?
  @State private var managing: String?
  @State private var revision = UUID()

  private func markKey(_ chat: Conversation) -> String {
    // A queued chat can acquire a different session ID after the first send.
    if let run = chat.run {
      let key = "chat/" + run.id.uuidString.lowercased()
      if desk.marks(for: project)[key] != nil { return key }
    }
    return "chat/" + chat.id
  }

  private var conversations: [Conversation] {
    var seen = Set<String>()
    let pinned = Set(sessions.filter { $0.isPinned == true }.map { $0.id.lowercased() })
    var rows = [Conversation]()
    for run in local {
      let record = run.record
      let id = record.sessionID ?? record.id.uuidString
      guard seen.insert(id.lowercased()).inserted else { continue }
      let info = ACPSessionInfo(sessionID: id, cwd: record.cwd, title: record.title,
        updatedAt: record.updated, isPinned: pinned.contains(id.lowercased()))
      rows.append(Conversation(run: run, info: info))
    }
    for info in sessions where seen.insert(info.id.lowercased()).inserted {
      rows.append(Conversation(run: nil, info: info))
    }
    let marks = desk.marks(for: project)
    return rows.sorted { ($0.info.updatedAt ?? .distantPast) > ($1.info.updatedAt ?? .distantPast) }
      .pinnedFirst { $0.pinned || marks[markKey($0)]?.pinned == true }
  }

  var body: some View {
    let all = conversations
    List {
      if !failure.isEmpty { Text(failure).foregroundStyle(.secondary) }
      let visible = all.filter { matches($0.info.title) }
      if !query.isEmpty && visible.isEmpty && !loading && failure.isEmpty {
        ContentUnavailableView.search(text: query).listRowSeparator(.hidden)
      }
      ForEach(visible) { chat in
        let mark = desk.marks(for: project)[markKey(chat)]
        let lastOpened = chat.run.map { desk.lastOpenedChat[project.id]?[$0.record.cwd] == $0.record.id } ?? false
        NavigationLink {
          if let run = chat.run {
            RunDetail(project: project, run: run).workspaceSwipes(.chats)
          } else {
            SavedChat(project: project, session: chat.info)
          }
        } label: {
          row(chat, mark: mark)
        }
        .listRowBackground(ZStack {
          if lastOpened { Color.gray.opacity(0.16) }
          ItemMarkBackground(tint: mark?.tint)
        })
        .accessibilityValue(mark?.tint?.rawValue.capitalized ?? "")
        .accessibilityAddTraits(lastOpened ? .isSelected : [])
        .contextMenu { actions(chat) }
      }
      if query.isEmpty && !offline && !loading && failure.isEmpty && all.isEmpty {
        ContentUnavailableView {
          Label("Project chats", systemImage: "bubble.left.and.bubble.right")
        } description: {
          if project.hostName.isEmpty { Text("Link a project folder to chat with pmai.") }
        } actions: {
          if project.hostName.isEmpty { LinkMachine(project: project) }
        }
        .listRowSeparator(.hidden)
      }
    }
    .listStyle(.plain)
    .sheet(item: $emojiPicker) { $0 }
    .alert("Rename conversation", isPresented: Binding(
      get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { chat in
        TextField("Title", text: $newTitle)
        Button("Cancel", role: .cancel) {}
        Button("Save") { manage(chat, .rename, title: newTitle) }
          .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    .confirmationDialog("Delete conversation?", isPresented: Binding(
      get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
      titleVisibility: .visible, presenting: deletion) { chat in
        Button("Delete conversation", role: .destructive) { manage(chat, .delete) }
      } message: { chat in
        Text(project.hostName.isEmpty || !chat.onHost
          ? "Remove “\(chat.info.title)” and its local task from this device?"
          : "Delete “\(chat.info.title)” from \(project.hostName) for all devices and remove its local task?")
      }
    .syncing(loading && !offline)
    .offlineIndicator(offline) { await load(silent: true) }
    .bottomSearch(text: $query, prompt: "Search conversations", presented: $searching)
    .onChange(of: searching) { if !searching { query = "" } }
    .scrollDismissesKeyboard(.interactively)
    .task {
      await load(silent: !sessions.isEmpty || !local.isEmpty)
      while !Task.isCancelled && (activeIDs != nil || offline) {
        do { try await Task.sleep(for: .seconds(30)) } catch { return }
        if !offline { await load(silent: true) }
      }
    }
    .refreshable { await load() }
  }

  private func matches(_ title: String) -> Bool {
    query.isEmpty || title.localizedCaseInsensitiveContains(query)
  }

  private func remoteStatus(_ id: String) -> CodingTask.State? {
    guard let activeIDs else { return nil }
    return activeIDs.contains(id.lowercased()) ? .running : .done
  }

  private func status(_ run: CodingRun) -> CodingTask.State {
    if run.permission != nil || desk.pending(run).waiting { return .waiting }
    if run.busy || (run.following && run.remoteActive) { return .running }
    if !run.outbox.isEmpty { return .failed }
    if let id = run.record.sessionID, remoteStatus(id) == .running { return .running }
    return run.record.state
  }

  private func row(_ chat: Conversation, mark: ItemMark?) -> some View {
    let state = chat.run.map(status) ?? remoteStatus(chat.id)
    return VStack(alignment: .leading, spacing: 5) {
      HStack {
        if let emoji = mark?.emoji { Text(verbatim: emoji).fixedSize() }
        if chat.pinned || mark?.pinned == true { Image(systemName: "pin.fill").font(.caption).accessibilityLabel("Pinned") }
        Text(chat.info.title).font(.headline).lineLimit(2)
      }
      HStack {
        RunStatus(state: state, chat: true)
        Spacer()
        if let date = chat.info.updatedAt { RelativeTime(date: date) }
      }.font(.caption).foregroundStyle(.secondary)
    }
  }

  private func inUse(_ chat: Conversation) -> Bool {
    remoteStatus(chat.id) == .running || local.contains {
      ($0.id == chat.run?.id || $0.record.sessionID?.lowercased() == chat.id) &&
        ($0.busy || $0.remoteActive || $0.permission != nil || desk.pending($0).waiting)
    }
  }

  @ViewBuilder private func actions(_ chat: Conversation) -> some View {
    let unavailable = managing != nil || inUse(chat)
    let remote = !project.hostName.isEmpty && chat.onHost
    let key = markKey(chat)
    let localPin = !remote || (!chat.pinned && desk.marks(for: project)[key]?.pinned == true)
    ItemMarkMenu(project: project, key: key, emojiPicker: $emojiPicker, allowsPin: localPin)
    Button("Rename", systemImage: "pencil") {
      newTitle = chat.info.title
      renaming = chat
    }.disabled(unavailable)
    if remote {
      Button("Duplicate (fork)", systemImage: "arrow.triangle.branch") {
        manage(chat, .fork)
      }.disabled(unavailable)
    }
    if !localPin {
      Button(chat.pinned ? "Unpin" : "Pin", systemImage: chat.pinned ? "pin.slash" : "pin") {
        manage(chat, chat.pinned ? .unpin : .pin)
      }.disabled(unavailable)
    }
    if let run = chat.run, !run.record.prompt.isEmpty {
      Button("Copy prompt", systemImage: "doc.on.doc") { UIPasteboard.general.string = run.record.prompt }
      if run.busy { Button("Stop", systemImage: "stop.circle", role: .destructive) { run.stop() } }
    }
    Button("Copy title", systemImage: "doc.on.doc") { UIPasteboard.general.string = chat.info.title }
    if let run = chat.run, !run.record.result.isEmpty {
      Button("Copy result", systemImage: "doc.on.clipboard") { UIPasteboard.general.string = run.record.result }
    }
    Divider()
    Button("Delete conversation", systemImage: "trash", role: .destructive) {
      deletion = chat
    }.disabled(unavailable)
  }

  private func manage(_ chat: Conversation, _ action: ACPSessionAction, title: String? = nil) {
    guard managing == nil, !inUse(chat) else { return }
    managing = chat.id
    revision = UUID()
    Task {
      defer { managing = nil }
      do {
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !project.hostName.isEmpty && chat.onHost {
          let connection = try await desk.host(project).workspace()
          defer { Task { await connection.close() } }
          guard case .remote(let client, _) = connection else { throw JSONRPCError.invalidParams("Requires a pmai host.") }
          let updated = try await client.manageSession(chat.info.id, cwd: chat.info.cwd, action: action, title: name)
          if action == .fork {
            guard let copy = updated, copy.id.lowercased() != chat.id else {
              throw JSONRPCError.invalidParams("The host did not return a new conversation.")
            }
            sessions.insert(copy, at: 0)
            query = ""
          } else if action == .rename, let name {
            // pmai acknowledges a rename without returning a session.
            if let index = sessions.firstIndex(where: { $0.id.lowercased() == chat.id }) {
              sessions[index].title = name
            }
          } else {
            sessions.removeAll { $0.id.lowercased() == chat.id }
            if let updated, action != .delete { sessions.append(updated) }
          }
        }
        if action == .rename, let name { chat.run?.rename(name) }
        if action == .delete || action == .unpin {
          let key = markKey(chat)
          if var mark = desk.marks(for: project)[key] {
            mark.pinned = false
            desk.setMark(action == .delete ? ItemMark() : mark, for: key, in: project)
          }
        }
        if action == .delete {
          for run in local where run.id == chat.run?.id || run.record.sessionID?.lowercased() == chat.id {
            desk.forget(run)
          }
        }
        failure = ""
      } catch { desk.failure = error.localizedDescription }
    }
  }

  private func load(silent: Bool = false) async {
    guard !checking, managing == nil, !project.hostName.isEmpty else { return }
    let request = revision
    checking = true
    loading = !silent
    defer { loading = false; checking = false }
    do {
      let connection = try await desk.host(project).workspace()
      defer { Task { await connection.close() } }
      if let git = try await connection.gitContext(includeConversations: true), git.repository != nil {
        guard request == revision else { return }
        activeIDs = git.activeAgents.map { Set($0.map { $0.conversationID.lowercased() }) }
        sessions = git.conversations.filter { sameFolder($0.cwd) }
      } else if case .remote(let client, _) = connection {
        let result = try await client.workspace()?.sessions ?? []
        guard request == revision else { return }
        activeIDs = nil
        sessions = result.filter { sameFolder($0.cwd) }
      }
      failure = ""
      offline = false
    } catch {
      guard !Task.isCancelled, request == revision else { return }
      offline = connectionLost(error)
      if !offline { activeIDs = nil }
      failure = offline ? "" : error.localizedDescription
    }
  }
}

private struct SavedChat: View {
  let project: Project
  let session: ACPSessionInfo
  @Environment(Desk.self) private var desk
  @State private var active: CodingRun?

  var body: some View {
    Group {
      if let active { RunDetail(project: project, run: active).workspaceSwipes(.chats) }
      else { Color.clear.syncing(true) }
    }
    .onAppear {
      guard active == nil else { return }
      if let known = desk.runs.first(where: { $0.record.project == project.id && $0.record.sessionID == session.id }) {
        active = known
        return
      }
      var task = CodingTask(project: project.id, title: session.title, cwd: session.cwd, prompt: "")
      task.sessionID = session.id
      task.updated = session.updatedAt ?? Date()
      task.state = .done
      let run = desk.makeRun(task)
      desk.runs.insert(run, at: 0)
      active = run
    }
  }
}
