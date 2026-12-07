import Foundation
import MaiACP
import MaiCore
import Observation

@MainActor @Observable final class RemoteWorkspaceReview {
  enum Pane { case changes, todos }

  private var task: Task<Void, Never>?
  private var files: [WorkspaceChanges.File] = []
  private var todos: [AgentTodoItem] = []
  private var pane: Pane?
  private var selection: [String: Any]?
  private var loaded = false
  private var error = ""

  func load(_ pane: Pane, profile: RemoteHostConnection, preparation: Task<Void, Error>?) {
    reset()
    self.pane = pane
    task = Task {
      do {
        if profile.backend != .openCode { try await preparation?.value }
        try Task.checkCancellation()
        let connection = try profile.workspace()
        do {
          switch pane {
          case .changes:
            let changes = try await WorkspaceChanges.load(on: connection, contextLines: 3)
            try Task.checkCancellation()
            files = changes.files
          case .todos:
            let list = try await connection.todos(.init(.list))
            try Task.checkCancellation()
            todos = list.items
          }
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
      loaded = true
      task = nil
    }
  }

  func select(_ id: Int?) {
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
    loaded = false
    error = ""
  }

  var changesSnapshot: [String: Any] {
    guard pane == .changes else { return [:] }
    return ["loaded": loaded, "error": error, "fileCount": files.count,
      "files": files.prefix(1_000).map { ["id": $0.id, "path": $0.path ?? "Diff"] as [String: Any] },
      "selection": selection as Any? ?? NSNull()]
  }

  var todosSnapshot: [String: Any] {
    guard pane == .todos else { return [:] }
    return ["loaded": loaded, "error": error,
      "items": todos.map { ["title": $0.title, "done": $0.isDone] as [String: Any] }]
  }
}
