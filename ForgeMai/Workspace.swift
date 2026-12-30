import MaiACP
import MaiCoding
import MaiStandardTools
import MaiUI
import MaiTerminalUI
import MaiWorkspaceUI
import SwiftUI

struct Workspace: View {
  let project: Project
  var checkout: String? = nil
  @Environment(Desk.self) private var desk
  @State private var connection: WorkspaceConnection?
  @State private var failure = ""
  @State private var retry = UUID()
  @State private var page = 0
  @State private var tree: String?
  @State private var repo: WorkspaceGitRepository?
  @State private var terminal = false
  @State private var newBranch = ""
  @State private var creating = false

  private var cwd: String { tree ?? checkout ?? project.cwd }

  private var scoped: Project {
    var copy = project
    copy.cwd = cwd
    return copy
  }

  var body: some View {
    VStack {
      if project.hostName.isEmpty {
        ContentUnavailableView("Connect a pmai host", systemImage: "desktopcomputer",
          description: Text("Add a machine in Projects, then edit this project to select its folder."))
      } else if let connection {
        Picker("Workspace", selection: $page) {
          Text("Files").tag(0)
          Text("Changes").tag(1)
          Text("Commits").tag(2)
        }.pickerStyle(.segmented).padding(.horizontal)
        Group {
          switch page {
          case 0: Files(connection: connection, project: scoped, path: cwd)
          case 1: Changes(connection: connection, project: scoped)
          default: Commits(connection: connection, project: scoped, head: repo?.currentWorktree?.commit)
          }
        }.id(cwd)
      } else if !failure.isEmpty {
        ContentUnavailableView {
          Label("Host unavailable", systemImage: "wifi.exclamationmark")
        } description: { Text(failure) } actions: { Button("Reconnect") { retry = UUID() } }
      } else { ProgressView("Opening checkout…") }
    }
    .navigationTitle((cwd as NSString).lastPathComponent).navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if let connection {
        Button("Terminal", systemImage: "terminal") { terminal = true }
          .fullScreenCover(isPresented: $terminal) {
            if case .remote = connection {
              TerminalHost(project: scoped)
            }
          }
        Menu {
          ForEach(repo?.worktrees ?? []) { entry in
            if entry.canBrowse {
              Button(entry.branchLabel) { tree = entry.path }
            }
          }
          Button("New worktree", systemImage: "plus") { creating = true }
          Button("Reconnect", systemImage: "arrow.clockwise") { retry = UUID() }
        } label: { Label(repo?.currentWorktree?.branchLabel ?? "Checkout", systemImage: "arrow.triangle.branch")
            .labelStyle(.titleAndIcon) }
        .alert("New worktree from HEAD", isPresented: $creating) {
          TextField("Branch name", text: $newBranch).textInputAutocapitalization(.never).autocorrectionDisabled()
          Button("Create") {
            Task {
              do { tree = try await connection.createWorktree(name: newBranch); newBranch = "" }
              catch { desk.failure = error.localizedDescription }
            }
          }
          Button("Cancel", role: .cancel) {}
        }
      }
    }
    .task(id: "\(cwd)-\(retry)") {
      guard !project.hostName.isEmpty else { return }
      let previous = connection
      connection = nil
      repo = nil
      failure = ""
      await previous?.close()
      do {
        let host = try await desk.host(project)
        try Task.checkCancellation()
        let next = try host.workspace(cwd: cwd)
        connection = next
        let git = try? await WorkspaceGitRepository.load(on: next)
        if !Task.isCancelled { repo = git }
      } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
  }
}

private struct Files: View {
  let connection: WorkspaceConnection
  let project: Project
  let path: String
  @State private var files: [WorkspaceFileEntry] = []
  @State private var offset: Int?
  @State private var query = ""
  @State private var hidden = false
  @State private var failure = ""
  @State private var writable = false
  @State private var loading = false

  var body: some View {
    List {
      ForEach(files.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { entry in
        NavigationLink {
          if entry.isDirectory {
            Files(connection: connection, project: project, path: entry.path).navigationTitle(entry.name)
          } else {
            Editor(connection: connection, project: project, path: entry.path, writable: writable)
          }
        } label: {
          Label(entry.name, systemImage: entry.isDirectory ? "folder.fill" : "doc.text")
            .font(.system(.subheadline, design: .monospaced))
        }
      }
      if let offset, !loading { Button("Load more") { Task { await load(offset) } } }
      if loading { ProgressView() }
      if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      Toggle("Show hidden files", isOn: $hidden)
    }
    .searchable(text: $query, prompt: "Filter files")
    .task(id: hidden) { await load(0) }
    .refreshable { await load(0) }
  }

  private func load(_ start: Int) async {
    loading = true
    defer { loading = false }
    do {
      guard let response = try await connection.request(.init(.list, path: path, offset: start,
        limit: 200, showHidden: hidden)).listing else { throw WorkspaceFileError("No directory listing.") }
      try Task.checkCancellation()
      writable = response.writeEnabled
      files = start == 0 ? response.entries : files + response.entries
      offset = response.nextOffset
      failure = ""
    } catch { if !Task.isCancelled { failure = error.localizedDescription } }
  }
}

struct Editor: View {
  let connection: WorkspaceConnection
  let project: Project
  let path: String
  let writable: Bool
  var line: Int? = nil
  @Environment(\.dismiss) private var dismiss
  @State private var original = ""
  @State private var text = ""
  @State private var version: String?
  @State private var editing = false
  @State private var saving = false
  @State private var failure = ""
  @State private var discard = false
  @State private var asking = false
  @State private var size = 14.0
  @FocusState private var focused: Bool
  private var dirty: Bool { !text.utf8.elementsEqual(original.utf8) }
  private var language: String { (path as NSString).pathExtension }

  var body: some View {
    VStack(spacing: 0) {
      if !failure.isEmpty { Text(failure).foregroundStyle(.red).padding().textSelection(.enabled) }
      if version != nil || dirty {
        if editing {
          TextEditor(text: $text).font(.system(size: size, design: .monospaced))
            .autocorrectionDisabled().textInputAutocapitalization(.never)
            .focused($focused).disabled(saving)
        } else { source }
        HStack {
          Button("Ask pmai", systemImage: "sparkles") { asking = true }
          Spacer()
          Stepper("Size", value: $size, in: 10...24).labelsHidden()
          if writable && version != nil {
            Button(editing ? "Preview" : "Edit") { editing.toggle(); focused = editing }
          }
        }.padding(.horizontal).padding(.vertical, 6)
      } else if failure.isEmpty { ProgressView("Loading file…") }
    }
    .navigationTitle((path as NSString).lastPathComponent).navigationBarTitleDisplayMode(.inline)
    .navigationBarBackButtonHidden(dirty || saving)
    .toolbar {
      if dirty {
        ToolbarItem(placement: .cancellationAction) {
          Button("Discard") { discard = true }.disabled(saving)
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(saving ? "Saving…" : "Save") { save() }.disabled(saving || version == nil)
        }
      }
    }
    .confirmationDialog("Discard edits?", isPresented: $discard) {
      Button("Discard changes", role: .destructive) { dismiss() }
    }
    .sheet(isPresented: $asking) { TaskComposer(project: project, title: path, source: path + "\n" + text) }
    .task {
      guard version == nil && !dirty else { return }
      do {
        let loaded = try await CodingWorkspace.open(path, on: connection)
        original = loaded.0
        text = loaded.0
        version = loaded.1
      } catch { failure = error.localizedDescription }
    }
  }

  private var source: some View {
    let rows = text.components(separatedBy: "\n")
    return ScrollViewReader { reader in
      ScrollView([.vertical, .horizontal]) {
        LazyVStack(alignment: .leading, spacing: 0) {
          ForEach(rows.indices, id: \.self) { i in
            HStack(alignment: .firstTextBaseline, spacing: 12) {
              Text("\(i + 1)").foregroundStyle(.secondary).frame(minWidth: 36, alignment: .trailing)
              Text(SyntaxHighlighter.highlight(rows[i], language: language)).textSelection(.enabled)
            }
            .fixedSize().padding(.vertical, 2).background(i + 1 == line ? Color.yellow.opacity(0.2) : .clear).id(i)
          }
        }.font(.system(size: size, design: .monospaced)).padding(.trailing)
      }
      .defaultScrollAnchor(.topLeading)
      .onAppear {
        if let line { reader.scrollTo(line - 1, anchor: UnitPoint(x: 0, y: 0.5)) }
      }
    }
  }

  private func save() {
    guard let version, !saving else { return }
    saving = true
    let snapshot = text
    Task {
      defer { saving = false }
      do {
        self.version = try await connection.write(path, data: Data(snapshot.utf8), expectedVersion: version)
        original = snapshot
        failure = self.version == nil ? "Saved. Reopen to edit again." : ""
        editing = false
      } catch { failure = error.localizedDescription }
    }
  }
}

private struct Changes: View {
  let connection: WorkspaceConnection
  let project: Project
  var commit: WorkspaceGitCommit? = nil
  @State private var changes: WorkspaceChanges?
  @State private var failure = ""
  @State private var version = UUID()
  @State private var task = false
  @State private var selected: String?
  @State private var line: Int?

  var body: some View {
    VStack {
      if let changes {
        if changes.files.isEmpty { ContentUnavailableView("No unstaged changes", systemImage: "checkmark.circle") }
        else {
          CodeDiff(changes) { file, row in
            guard commit == nil, let path = file.newPath, let number = row.newNumber else { return }
            line = number
            selected = RemoteWorkspacePath.resolve(path, relativeTo: changes.root)
          }
          Button("Review with pmai", systemImage: "sparkles") { task = true }.buttonStyle(.bordered)
        }
      } else if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      else { ProgressView("Loading changes…") }
    }
    .toolbar { Button("Refresh", systemImage: "arrow.clockwise") { version = UUID() } }
    .navigationDestination(item: $selected) { path in
      Editor(connection: connection, project: project, path: path, writable: true, line: line)
    }
    .sheet(isPresented: $task) {
      TaskComposer(project: project, title: commit?.subject ?? "Review changes", source: changes?.patch ?? "", initial: .review)
    }
    .task(id: version) {
      changes = nil
      failure = ""
      do { changes = try await WorkspaceChanges.load(on: connection, commit: commit, contextLines: 5) }
      catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
  }
}

private struct Commits: View {
  let connection: WorkspaceConnection
  let project: Project
  let head: String?
  @State private var commits: [WorkspaceGitCommit] = []
  @State private var more = false
  @State private var errorText = ""
  var body: some View {
    List {
      ForEach(commits) { commit in
        NavigationLink {
          Changes(connection: connection, project: project, commit: commit).navigationTitle(commit.subject)
        } label: {
          VStack(alignment: .leading) {
            Text(commit.subject)
            Text("\(commit.id.prefix(8)) · \(commit.author)").font(.caption.monospaced()).foregroundStyle(.secondary)
          }
        }
      }
      if more { Button("Load more") { Task { await load() } } }
      if !errorText.isEmpty { Text(errorText) }
    }.task(id: head) { commits = []; await load() }
  }

  private func load() async {
    guard let head else { errorText = "No checked-out commit."; return }
    do {
      let result = try await WorkspaceGitCommit.loadPage(head: head, offset: commits.count, on: connection)
      commits += result.commits
      more = result.hasMore
      errorText = ""
    } catch { errorText = error.localizedDescription }
  }
}

private struct TerminalHost: View {
  let project: Project
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var host: RemoteHostConnection?
  @State private var failure = ""

  var body: some View {
    Group {
      if let host {
        WorkspaceTerminal(hostID: project.id, endpoint: host.url, name: host.name, cwd: project.cwd) { id in
          try host.workspace(cwd: project.cwd, resumeID: id)
        }
      } else if !failure.isEmpty {
        Text(failure)
        Button("Done") { dismiss() }
      } else { ProgressView() }
    }.task {
      do { host = try await desk.host(project) }
      catch { failure = error.localizedDescription }
    }
  }
}
