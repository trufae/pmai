import MaiACP
import MaiCoding
import SwiftUI

struct Chats: View {
  let project: Project
  @Environment(Desk.self) private var desk
  @State private var sessions: [ACPSessionInfo] = []
  @State private var activeIDs: Set<String>?
  @State private var query = ""
  @State private var composing = false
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
      $0.record.project == project.id && sameFolder($0.record.cwd) && ($0.record.sessionID != nil || $0.busy)
    }
      .sorted { $0.record.updated > $1.record.updated }
  }

  private var remote: [ACPSessionInfo] {
    let known = Set(local.compactMap { $0.record.sessionID?.lowercased() })
    return sessions.filter { !known.contains($0.id.lowercased()) }
      .sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
  }

  var body: some View {
    List {
      if !failure.isEmpty { Text(failure).foregroundStyle(.secondary) }
      if !local.isEmpty {
        Section("ForgeMai") {
          ForEach(local.filter { matches($0.record.title) }) { run in
            NavigationLink {
              RunDetail(project: project, run: run).workspaceSwipes(.chats)
            } label: { row(run.record.title, run.record.updated, status(run)) }
          }
        }
      }
      if !remote.isEmpty {
        Section(project.hostName) {
          ForEach(remote.filter { matches($0.title) }) { session in
            NavigationLink(value: session.id) {
              row(session.title, session.updatedAt, remoteStatus(session.id))
            }
          }
        }
      }
      if !offline && !loading && failure.isEmpty && local.isEmpty && remote.isEmpty {
        ContentUnavailableView {
          Label("Project chats", systemImage: "bubble.left.and.bubble.right")
        } description: {
          if project.hostName.isEmpty { Text("Link a project folder to chat with pmai.") }
        } actions: {
          if project.hostName.isEmpty { LinkMachine(project: project) }
          else { Button("Start a chat") { composing = true }.buttonStyle(.borderedProminent) }
        }
        .listRowSeparator(.hidden)
      }
    }
    .listStyle(.plain)
    .navigationDestination(for: String.self) { id in
      if let session = sessions.first(where: { $0.id == id }) {
        SavedChat(project: project, session: session)
      }
    }
    .navigationTitle(project.cwd.isEmpty ? project.title : (project.cwd as NSString).lastPathComponent).navigationBarTitleDisplayMode(.inline)
    .workspaceSwipes(.chats)
    .syncing(loading && !offline)
    .offlineIndicator(offline) { await load(silent: true) }
    .bottomSearch(text: $query, prompt: "Search conversations")
    .toolbar {
      if !project.hostName.isEmpty {
        Button("New chat", systemImage: "square.and.pencil") { composing = true }
      }
    }
    .sheet(isPresented: $composing) { TaskComposer(project: project, title: "", chat: true) }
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
    if let id = run.record.sessionID, remoteStatus(id) == .running { return .running }
    return run.record.state
  }

  private func row(_ title: String, _ date: Date?, _ state: CodingTask.State?) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(title).font(.headline).lineLimit(2)
      HStack {
        switch state {
        case .running: Label("Active", systemImage: "waveform").foregroundStyle(.green)
        case .waiting: Label("Needs input", systemImage: "hand.raised.fill").foregroundStyle(.orange)
        case .stopped: Label("Stopped", systemImage: "stop.circle")
        case .failed: Label("Failed", systemImage: "exclamationmark.circle").foregroundStyle(.red)
        case .interrupted: Label("Interrupted", systemImage: "pause.circle")
        case .done, .draft: Label("Idle", systemImage: "circle")
        case nil: Label("Status unavailable", systemImage: "questionmark.circle")
        }
        Spacer()
        if let date { RelativeTime(date: date) }
      }.font(.caption).foregroundStyle(.secondary)
    }
  }

  private func load(silent: Bool = false) async {
    guard !checking, !project.hostName.isEmpty else { return }
    checking = true
    loading = !silent
    defer { loading = false; checking = false }
    do {
      let connection = try await desk.host(project).workspace()
      defer { Task { await connection.close() } }
      if let git = try await connection.gitContext(includeConversations: true), git.repository != nil {
        activeIDs = git.activeAgents.map { Set($0.map { $0.conversationID.lowercased() }) }
        sessions = git.conversations.filter { sameFolder($0.cwd) }
      } else if case .remote(let client, _) = connection {
        activeIDs = nil
        sessions = try await client.workspace()?.sessions.filter { sameFolder($0.cwd) } ?? []
      }
      failure = ""
      offline = false
    } catch {
      guard !Task.isCancelled else { return }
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
