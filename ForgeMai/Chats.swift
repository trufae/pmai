import MaiACP
import MaiCoding
import SwiftUI

struct Chats: View {
  let project: Project
  @Environment(Desk.self) private var desk
  @State private var sessions: [ACPSessionInfo] = []
  @State private var query = ""
  @State private var composing = false
  @State private var loading = false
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
      if loading { ProgressView("Checking pmai history…") }
      if !failure.isEmpty { Text(failure).foregroundStyle(.secondary) }
      if !local.isEmpty {
        Section("ForgeMai") {
          ForEach(local.filter { matches($0.record.title) }) { run in
            NavigationLink {
              RunDetail(project: project, run: run).workspaceSwipes(.chats)
                .task { await resume(run) }
            } label: { row(run.record.title, run.record.updated) }
          }
        }
      }
      if !remote.isEmpty {
        Section(project.hostName) {
          ForEach(remote.filter { matches($0.title) }) { session in
            NavigationLink(value: session.id) {
              row(session.title, session.updatedAt)
            }
          }
        }
      }
      if !loading && local.isEmpty && remote.isEmpty {
        ContentUnavailableView("No conversations", systemImage: "bubble.left.and.bubble.right",
          description: Text(project.hostName.isEmpty ? "Link a machine in Settings to chat with pmai." : "Start a chat in this project."))
      }
    }
    .navigationDestination(for: String.self) { id in
      if let session = sessions.first(where: { $0.id == id }) {
        SavedChat(project: project, session: session)
      }
    }
    .navigationTitle(project.cwd.isEmpty ? project.title : (project.cwd as NSString).lastPathComponent).navigationBarTitleDisplayMode(.inline)
    .workspaceSwipes(.chats)
    .bottomSearch(text: $query, prompt: "Search conversations")
    .toolbar {
      if !project.hostName.isEmpty {
        Button("New chat", systemImage: "square.and.pencil") { composing = true }
      }
    }
    .sheet(isPresented: $composing) { TaskComposer(project: project, title: "", chat: true) }
    .task { await load() }
    .refreshable { await load() }
  }

  private func matches(_ title: String) -> Bool {
    query.isEmpty || title.localizedCaseInsensitiveContains(query)
  }

  private func row(_ title: String, _ date: Date?) -> some View {
    HStack {
      Text(title).font(.headline).lineLimit(2)
      Spacer()
      if let date { RelativeTime(date: date).font(.caption).foregroundStyle(.secondary) }
    }
  }

  private func resume(_ run: CodingRun) async {
    guard !run.busy, run.transcript.isEmpty, run.record.sessionID != nil else { return }
    do {
      let host = try await desk.host(project)
      try Task.checkCancellation()
      run.run(on: host, prompt: nil)
    } catch { if !Task.isCancelled { desk.failure = error.localizedDescription } }
  }

  private func load() async {
    guard !loading, !project.hostName.isEmpty else { return }
    loading = true
    defer { loading = false }
    do {
      let connection = try await desk.host(project).workspace()
      defer { Task { await connection.close() } }
      if let git = try await connection.gitContext(includeConversations: true), git.repository != nil {
        sessions = git.conversations.filter { sameFolder($0.cwd) }
      } else if case .remote(let client, _) = connection {
        sessions = try await client.workspace()?.sessions.filter { sameFolder($0.cwd) } ?? []
      }
      failure = ""
    } catch { if !Task.isCancelled { failure = error.localizedDescription } }
  }
}

private struct SavedChat: View {
  let project: Project
  let session: ACPSessionInfo
  @Environment(Desk.self) private var desk
  @State private var active: CodingRun?
  @State private var failure = ""

  var body: some View {
    Group {
      if let active { RunDetail(project: project, run: active).workspaceSwipes(.chats) }
      else if failure.isEmpty { ProgressView("Loading conversation…") }
      else { Text(failure).foregroundStyle(.red) }
    }
    .task {
      guard active == nil else { return }
      do {
        let host = try await desk.host(project)
        try Task.checkCancellation()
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
        run.run(on: host, prompt: nil)
      } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
  }
}
