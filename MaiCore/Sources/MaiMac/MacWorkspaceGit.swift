import MaiACP
import SwiftUI

struct MacWorkspaceChanges: View {
  let location: MacWorkspaceLocation
  var commit: WorkspaceGitCommit? = nil
  var insert: ((String) -> Void)? = nil
  var showFile: ((String, String) -> Void)? = nil
  @State private var changes: WorkspaceChanges?
  @State private var selection: WorkspaceChanges.File?
  @State private var error: String?
  @State private var refresh = 0

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        if let changes, !changes.files.isEmpty {
          Button("Copy Patch", systemImage: "doc.on.doc") { macCopyWorkspaceText(changes.patch) }
            .labelStyle(.iconOnly).buttonStyle(.borderless).help("Copy Patch")
        }
        Spacer()
        MacWorkspaceRefresh(title: "Refresh Changes") { refresh += 1 }
      }
      .padding(12)
      if let error { MacWorkspaceError(message: error) }
      if let changes {
        if changes.files.isEmpty {
          ContentUnavailableView(commit == nil ? "No Unstaged Changes" : "No File Changes",
            systemImage: "doc.badge.ellipsis")
        } else {
          List(changes.files) { file in
            Button {
              selection = file
            } label: {
              Label(file.path ?? "Patch", systemImage: "doc.text")
                .lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .help(file.path ?? "Show Patch")
            .contextMenu {
              if let path = file.path {
                Button("Copy Path") { macCopyWorkspaceText(path) }
                if let insert, let fullPath = RemoteWorkspacePath.resolve(path, relativeTo: changes.root) {
                  Button("Insert Path in Chat") { insert(fullPath) }
                }
              }
              if let showFile, let path = file.newPath {
                Button("Show in Files") { showFile(changes.root, path) }
              }
            }
          }
          .listStyle(.plain)
        }
      } else if error == nil {
        ProgressView("Loading changes…").frame(maxHeight: .infinity)
      }
    }
    .task(id: refresh) {
      do {
        let changes = try await location.use { try await WorkspaceChanges.load(on: $0, commit: commit) }
        try Task.checkCancellation()
        self.changes = changes
        error = nil
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
    .sheet(item: $selection) { file in
      MacWorkspaceSheet(title: file.path ?? "Patch") {
        ScrollView([.vertical, .horizontal]) {
          LazyVStack(alignment: .leading, spacing: 1) {
            ForEach(file.lines) { line in
              Text(verbatim: line.raw)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(line.kind == .addition ? Color.green : line.kind == .deletion ? Color.red : Color.primary)
                .textSelection(.enabled)
            }
          }
          .padding(12)
        }
      }
    }
  }
}

struct MacWorkspaceUntracked: View {
  let location: MacWorkspaceLocation
  let showFile: (String) -> Void
  @State private var paths: [String]?
  @State private var error: String?
  @State private var refresh = 0

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Spacer()
        MacWorkspaceRefresh(title: "Refresh Untracked Files") { refresh += 1 }
      }
      .padding(12)
      if let error { MacWorkspaceError(message: error) }
      if let paths {
        if paths.isEmpty {
          ContentUnavailableView("No Untracked Files", systemImage: "doc.badge.plus")
        } else {
          List(paths, id: \.self) { path in
            Button { showFile(path) } label: {
              Label(path, systemImage: "doc").lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.plain).help(path)
            .contextMenu { Button("Copy Path") { macCopyWorkspaceText(path) } }
          }
          .listStyle(.plain)
        }
      } else if error == nil {
        ProgressView("Loading untracked files…").frame(maxHeight: .infinity)
      }
    }
    .task(id: refresh) {
      do {
        let paths = try await location.use { try await WorkspaceUntrackedFiles.load(on: $0) }
        try Task.checkCancellation()
        self.paths = paths
        error = nil
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
  }
}

struct MacWorkspaceGit: View {
  let location: MacWorkspaceLocation
  let browse: (String) -> Void
  let openWorktree: (String) -> Void
  let forkWorktree: ((String) -> Void)?
  let openConversation: (ACPSessionInfo) -> Void
  @State private var repository: WorkspaceGitRepository?
  @State private var context: WorkspaceGitContext?
  @State private var section = SectionChoice.branches
  @State private var loaded = false
  @State private var updating = false
  @State private var refresh = Refresh()
  @State private var pendingBranch: WorkspaceGitRepository.Branch?
  @State private var error: String?
  @State private var newWorktree = false
  @State private var worktreeName = ""
  @State private var base = ""

  private enum SectionChoice: String, CaseIterable {
    case branches = "Branches", worktrees = "Worktrees", history = "History"
  }

  private struct Refresh: Identifiable {
    var branch: WorkspaceGitRepository.Branch? = nil
    var creation: (name: String, base: String, fork: Bool)? = nil
    let id = UUID()
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Picker("Git View", selection: $section) {
          ForEach(SectionChoice.allCases, id: \.self) { choice in
            Text(choice.rawValue).tag(choice)
          }
        }
        .pickerStyle(.segmented).labelsHidden().accessibilityLabel("Git View")
        if section == .worktrees, context?.repository?.root != nil {
          Button("New Worktree", systemImage: "plus") {
            worktreeName = ""
            base = ""
            newWorktree = true
          }
          .labelStyle(.iconOnly).disabled(updating).help("New Worktree")
        }
        MacWorkspaceRefresh(title: "Refresh Repository") { refresh = Refresh() }.disabled(updating)
      }
      .padding(12)
      if let current = repository?.currentWorktree {
        let box = context?.boxID.map { " · Box \($0.prefix(8).lowercased())" } ?? ""
        Label(current.branchLabel + box, systemImage: "arrow.triangle.branch")
          .font(.caption).foregroundStyle(.secondary).lineLimit(1).padding(.bottom, 8)
      }
      if let error { MacWorkspaceError(message: error) }
      if let repository {
        repositoryContent(repository)
          .disabled(updating)
      } else if loaded {
        ContentUnavailableView("No Git Repository", systemImage: "arrow.triangle.branch",
          description: Text("Choose a folder inside a Git repository."))
      } else if error == nil {
        ProgressView("Loading repository…").frame(maxHeight: .infinity)
      }
    }
    .task(id: refresh.id) { await update(refresh) }
    .alert("New Worktree", isPresented: $newWorktree) {
      TextField("Name (optional)", text: $worktreeName)
      TextField("Base branch or commit (HEAD)", text: $base)
      Button("Start New Chat") { create(fork: false) }
      if forkWorktree != nil { Button("Fork Current Chat") { create(fork: true) } }
      Button("Cancel", role: .cancel) {}
    }
    .confirmationDialog("Switch Git branch?", isPresented: Binding(
      get: { pendingBranch != nil }, set: { if !$0 { pendingBranch = nil } }
    ), titleVisibility: .visible, presenting: pendingBranch) { branch in
      Button("Switch to \(branch.name)") { refresh = Refresh(branch: branch) }
    } message: { branch in
      Text("Switch this worktree to “\(branch.name)” on \(location.host?.name ?? "this Mac")?")
    }
  }

  @ViewBuilder private func repositoryContent(_ repository: WorkspaceGitRepository) -> some View {
    switch section {
    case .branches:
      List {
        let local = repository.branches.filter { !$0.isRemote }
        let remote = repository.branches.filter(\.isRemote)
        Section("Local Branches") {
          if let current = repository.currentWorktree, current.branch == nil, let commit = current.commit {
            Text("Detached HEAD · \(commit.prefix(7))").foregroundStyle(.secondary)
          }
          ForEach(local) { branch in
            let current = repository.currentWorktree?.branch?.id == branch.id
            let checkout = repository.worktrees.first { $0.branch?.id == branch.id && !$0.isPrunable }
            HStack {
              Text(verbatim: branch.name).lineLimit(1).truncationMode(.middle)
              Spacer()
              if current {
                Image(systemName: "checkmark").foregroundStyle(.secondary).accessibilityLabel("Current Branch")
              } else if let checkout, checkout.canBrowse {
                Button("Browse Worktree", systemImage: "folder") { browse(checkout.path) }
                  .labelStyle(.iconOnly).buttonStyle(.borderless).help("Browse Worktree")
              } else if checkout == nil, repository.root != nil, branch.canSwitch {
                Button("Switch Branch", systemImage: "arrow.triangle.branch") { pendingBranch = branch }
                  .labelStyle(.iconOnly).buttonStyle(.borderless).help("Switch to \(branch.name)")
              }
            }
            .help(branch.name)
            .contextMenu { Button("Copy Branch Name") { macCopyWorkspaceText(branch.name) } }
          }
        }
        if !remote.isEmpty {
          Section("Remote-Tracking Branches") {
            ForEach(remote) { branch in
              Text(verbatim: branch.name).lineLimit(1).truncationMode(.middle)
                .contextMenu { Button("Copy Branch Name") { macCopyWorkspaceText(branch.name) } }
            }
          }
        }
      }
      .listStyle(.plain)
    case .worktrees:
      List {
        ForEach(repository.worktrees) { worktree in
          Section {
            worktreeRow(worktree)
            ForEach(context?.agents(in: worktree) ?? []) { activity in
              Label("Running · \(activity.agent) · \(activity.title)", systemImage: "bolt.circle")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            ForEach(context?.conversations(in: worktree).filter { $0.isArchived != true } ?? []) { chat in
              Button { openConversation(chat) } label: {
                Label(chat.title, systemImage: chat.fork == nil ? "bubble.left" : "arrow.branch")
                  .lineLimit(1)
              }
              .buttonStyle(.plain)
            }
          }
        }
      }
      .listStyle(.plain)
    case .history:
      if let head = repository.head {
        MacWorkspaceGitHistory(location: location, head: head).id(head)
      } else {
        ContentUnavailableView("No Commits", systemImage: "clock.arrow.circlepath")
      }
    }
  }

  private func worktreeRow(_ worktree: WorkspaceGitRepository.Worktree) -> some View {
        HStack {
          VStack(alignment: .leading, spacing: 3) {
            Text(ACPWorkspaceFolder.displayName(for: worktree.path)).lineLimit(1)
            Text(worktree.branchLabel)
              .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
          }
          Spacer()
          if worktree.canBrowse {
            Menu {
              Button("New Chat Here", systemImage: "square.and.pencil") { openWorktree(worktree.path) }
              if let forkWorktree, context != nil {
                Button("Fork Current Chat Here", systemImage: "arrow.branch") { forkWorktree(worktree.path) }
              }
              Button("Browse Files", systemImage: "folder") { browse(worktree.path) }
            } label: {
              Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton).accessibilityLabel("Worktree Actions")
          }
        }
        .help(worktree.path)
        .contextMenu { Button("Copy Worktree Path") { macCopyWorkspaceText(worktree.path) } }
  }

  private func create(fork: Bool) {
    refresh = Refresh(creation: (worktreeName.trimmingCharacters(in: .whitespacesAndNewlines),
      base.trimmingCharacters(in: .whitespacesAndNewlines), fork))
  }

  private func update(_ refresh: Refresh) async {
    updating = true
    defer { if !Task.isCancelled { updating = false } }
    do {
      let updated = try await location.use { connection in
        if let branch = refresh.branch { try await WorkspaceGitRepository.switchBranch(branch, on: connection) }
        if let request = refresh.creation {
          let path = try await connection.createWorktree(name: request.name, base: request.base.isEmpty ? "HEAD" : request.base)
          try Task.checkCancellation()
          if request.fork { forkWorktree?(path) }
          else { openWorktree(path) }
        }
        let context = try await connection.gitContext(includeConversations: true)
        if let context { return (context.repository, context as WorkspaceGitContext?) }
        return (try await WorkspaceGitRepository.load(on: connection), nil as WorkspaceGitContext?)
      }
      try Task.checkCancellation()
      repository = updated.0
      context = updated.1
      error = nil
      loaded = true
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
  }
}

private struct MacWorkspaceGitHistory: View {
  let location: MacWorkspaceLocation
  let head: String
  @State private var commits: [WorkspaceGitCommit] = []
  @State private var hasMore = true
  @State private var loading = false
  @State private var page = 0
  @State private var error: String?
  @State private var selection: WorkspaceGitCommit?

  var body: some View {
    List {
      ForEach(commits) { commit in
        Button { selection = commit } label: {
          VStack(alignment: .leading, spacing: 4) {
            Text(commit.subject).lineLimit(2)
            Text("\(commit.id.prefix(7)) · \(commit.author) · \(commit.date.formatted(date: .abbreviated, time: .omitted))")
              .font(.caption).foregroundStyle(.secondary).lineLimit(1)
          }
          .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { Button("Copy Commit Hash") { macCopyWorkspaceText(commit.id) } }
      }
      if let error { MacWorkspaceError(message: error) }
      if loading { ProgressView("Loading commits…") }
      else if hasMore { Button(error == nil ? "Load More Commits" : "Retry") { page += 1 } }
    }
    .listStyle(.plain)
    .task(id: page) {
      loading = true
      defer { if !Task.isCancelled { loading = false } }
      do {
        let result = try await location.use {
          try await WorkspaceGitCommit.loadPage(head: head, offset: commits.count, on: $0)
        }
        try Task.checkCancellation()
        commits += result.commits
        hasMore = result.hasMore
        error = nil
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
    .sheet(item: $selection) { commit in
      MacWorkspaceSheet(title: commit.subject) { MacWorkspaceChanges(location: location, commit: commit) }
    }
  }
}

struct MacWorkspaceSheet<Content: View>: View {
  let title: String
  @ViewBuilder var content: () -> Content
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      .padding(14)
      Divider()
      content().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(minWidth: 480, idealWidth: 720, minHeight: 300, idealHeight: 520)
  }
}
