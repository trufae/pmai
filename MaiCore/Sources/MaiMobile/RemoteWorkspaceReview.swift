import Foundation
import MaiACP
import MaiCore
import MaiStandardTools
import Observation

@MainActor @Observable final class RemoteWorkspaceReview {
  enum Pane { case changes, git, todos }

  private var task: Task<Void, Never>?
  private var files: [WorkspaceChanges.File] = []
  private var todos: [AgentTodoItem] = []
  private var pane: Pane?
  private var selection: [String: Any]?
  private var repository: WorkspaceGitRepository?
  private var commits: [WorkspaceGitCommit] = []
  private var search = ""
  private var hasMore = false
  private var commit: WorkspaceGitCommit?
  private var worktree: WorkspaceGitRepository.Worktree?
  private var worktreeChats: [ACPSessionInfo]?
  private var error = ""

  func load(_ pane: Pane, profile: RemoteHostConnection, preparation: Task<Void, Error>?) {
    reset()
    self.pane = pane
    read(profile: profile, preparation: preparation) { connection in
      switch pane {
      case .changes:
        let changes = try await WorkspaceChanges.load(on: connection, contextLines: 3)
        try Task.checkCancellation()
        self.files = changes.files
      case .git:
        guard let context = try await connection.gitContext() else {
          throw WorkspaceFileError("Update the paired pmai host to browse Git.")
        }
        try Task.checkCancellation()
        self.repository = context.repository
        if let head = context.repository?.head {
          self.hasMore = true
          try await self.gitPage(head: head, on: connection)
        }
      case .todos:
        let list = try await connection.todos(.init(.list))
        try Task.checkCancellation()
        self.todos = list.items
      }
    }
  }

  func history(query: String?, profile: RemoteHostConnection, preparation: Task<Void, Error>?) {
    guard pane == .git, commit == nil, worktree == nil, task == nil, let head = repository?.head else { return }
    if let query {
      search = String(query.prefix(160)).trimmingCharacters(in: .whitespacesAndNewlines)
      commits = []
      hasMore = true
    }
    guard hasMore else { return }
    read(profile: profile, preparation: preparation) { connection in
      try await self.gitPage(head: head, on: connection)
    }
  }

  private func gitPage(head: String, on connection: WorkspaceConnection) async throws {
    let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
    let result = try await WorkspaceGitCommit.loadPage(head: head, offset: commits.count, searchWords: words, on: connection)
    try Task.checkCancellation()
    commits.append(contentsOf: result.commits)
    hasMore = result.hasMore
  }

  func showCommit(_ id: String, profile: RemoteHostConnection, preparation: Task<Void, Error>?) {
    guard pane == .git, worktree == nil, task == nil, let commit = commits.first(where: { $0.id == id }) else { return }
    self.commit = commit
    files = []
    selection = nil
    read(profile: profile, preparation: preparation) { connection in
      let changes = try await WorkspaceChanges.load(on: connection, commit: commit, contextLines: 3)
      try Task.checkCancellation()
      self.files = changes.files
    }
  }

  func closeCommit() {
    guard pane == .git, commit != nil else { return }
    task?.cancel()
    task = nil
    files = []
    selection = nil
    commit = nil
    error = ""
  }

  func showWorktree(_ path: String, profile: RemoteHostConnection, preparation: Task<Void, Error>?) {
    guard pane == .git, task == nil, commit == nil,
      let checkout = repository?.worktrees.first(where: { $0.path == path && $0.canBrowse }) else { return }
    worktree = checkout
    worktreeChats = nil
    read(profile: profile, preparation: preparation) { connection in
      guard let context = try await connection.gitContext(includeConversations: true),
        let current = context.repository?.worktrees.first(where: { $0.path == path && $0.canBrowse }) else {
        throw WorkspaceFileError("This worktree is no longer available on the host.")
      }
      try Task.checkCancellation()
      self.worktree = current
      self.worktreeChats = context.conversations(in: current).filter { $0.isArchived != true }
    }
  }

  func chatsInOpenWorktree(_ path: String) -> [ACPSessionInfo]? {
    guard pane == .git, worktree?.path == path else { return nil }
    return worktreeChats
  }

  var canCreateWorktree: Bool {
    pane == .git && repository?.root != nil && commit == nil && worktree == nil && task == nil
  }

  func closeWorktree() {
    guard pane == .git, worktree != nil else { return }
    task?.cancel()
    task = nil
    worktree = nil
    worktreeChats = nil
    error = ""
  }

  private func read(profile: RemoteHostConnection, preparation: Task<Void, Error>?,
    _ body: @escaping @MainActor (WorkspaceConnection) async throws -> Void
  ) {
    error = ""
    task = Task {
      do {
        if profile.backend != .openCode { try await preparation?.value }
        try Task.checkCancellation()
        let connection = try profile.workspace()
        do {
          try await body(connection)
        } catch {
          await connection.close()
          throw error
        }
        await connection.close()
        try Task.checkCancellation()
      } catch {
        guard !Task.isCancelled else { return }
        self.error = error.localizedDescription
      }
      task = nil
    }
  }

  func select(_ id: Int?, in pane: Pane) {
    guard self.pane == pane else { return }
    guard let file = files.first(where: { $0.id == id }) else {
      selection = nil
      return
    }
    var lines: [[String: String]] = []
    var bytes = 0
    for line in file.lines {
      guard lines.count < 600, bytes < 120_000 else { break }
      let kind: String
      switch line.kind {
      case .addition: kind = "addition"
      case .deletion: kind = "deletion"
      case .hunk: kind = "hunk"
      default: kind = ""
      }
      var text = String(decoding: line.raw.utf8.prefix(4_000), as: UTF8.self)
      if line.raw.utf8.count > 4_000 { text += "…" }
      bytes += text.utf8.count
      lines.append(["text": text, "kind": kind])
    }
    selection = ["path": file.path ?? "Diff", "lines": lines, "truncated": lines.count < file.lines.count]
  }

  func reset() {
    task?.cancel()
    task = nil
    files = []
    todos = []
    pane = nil
    selection = nil
    repository = nil
    commits = []
    search = ""
    hasMore = false
    commit = nil
    worktree = nil
    worktreeChats = nil
    error = ""
  }

  var changesSnapshot: [String: Any] {
    guard pane == .changes else { return [:] }
    return fileSnapshot
  }

  private var fileSnapshot: [String: Any] {
    ["loaded": task == nil, "error": error, "fileCount": files.count,
      "files": files.prefix(1_000).map { ["id": $0.id, "path": $0.path ?? "Diff"] as [String: Any] },
      "selection": selection as Any? ?? NSNull()]
  }

  var todosSnapshot: [String: Any] {
    guard pane == .todos else { return [:] }
    return ["loaded": task == nil, "error": error,
      "items": todos.map { ["title": $0.title, "done": $0.isDone] as [String: Any] }]
  }

  var gitSnapshot: [String: Any] {
    guard pane == .git else { return [:] }
    let branches = repository?.branches ?? []
    let worktrees = repository?.worktrees ?? []
    return ["loading": task != nil, "error": error, "search": search, "hasMore": hasMore,
      "hasRepository": repository != nil, "hasHead": repository?.head != nil,
      "canCreateWorktree": canCreateWorktree,
      "currentBranch": repository?.currentWorktree?.branchLabel ?? "",
      "branchCount": branches.count, "worktreeCount": worktrees.count,
      "branches": branches.prefix(1_000).map {
        ["ref": $0.ref, "name": $0.name, "remote": $0.isRemote] as [String: Any]
      },
      "worktrees": worktrees.prefix(1_000).map {
        ["path": $0.path, "branch": $0.branchLabel, "current": $0.path == repository?.currentWorktree?.path,
          "canOpen": $0.canBrowse] as [String: Any]
      },
      "commits": commits.map(commitSummary),
      "commit": commit.map(commitSummary) as Any? ?? NSNull(),
      "commitChanges": commit == nil ? [:] : fileSnapshot,
      "worktree": worktree.map(worktreeSnapshot) as Any? ?? NSNull()]
  }

  private func worktreeSnapshot(_ worktree: WorkspaceGitRepository.Worktree) -> [String: Any] {
    ["path": worktree.path, "branch": worktree.branchLabel, "loaded": worktreeChats != nil,
      "chats": (worktreeChats ?? []).map { ["id": $0.sessionID, "title": $0.title, "cwd": $0.cwd] }]
  }

  private func commitSummary(_ commit: WorkspaceGitCommit) -> [String: Any] {
    ["id": commit.id, "subject": commit.subject, "author": commit.author,
      "time": commit.date.timeIntervalSince1970]
  }
}
