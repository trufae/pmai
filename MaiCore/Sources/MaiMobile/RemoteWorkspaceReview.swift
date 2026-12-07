import Foundation
import MaiACP
import Observation

@MainActor @Observable final class RemoteWorkspaceReview {
  private var task: Task<Void, Never>?
  private var files: [WorkspaceChanges.File] = []
  private var selection: [String: Any]?
  private var loaded = false
  private var error = ""

  func load(profile: RemoteHostConnection, preparation: Task<Void, Error>?) {
    reset()
    task = Task {
      do {
        if profile.backend != .openCode { try await preparation?.value }
        try Task.checkCancellation()
        let connection = try profile.workspace()
        let changes: WorkspaceChanges
        do {
          changes = try await WorkspaceChanges.load(on: connection, contextLines: 3)
          await connection.close()
        } catch {
          await connection.close()
          throw error
        }
        try Task.checkCancellation()
        files = changes.files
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
    selection = nil
    loaded = false
    error = ""
  }

  var snapshot: [String: Any] {
    ["loaded": loaded, "error": error, "fileCount": files.count,
      "files": files.prefix(1_000).map { ["id": $0.id, "path": $0.path ?? "Diff"] as [String: Any] },
      "selection": selection as Any? ?? NSNull()]
  }
}
