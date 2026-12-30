import MaiACP
import MaiForge
import MaiStandardTools
import SwiftUI

struct LineCounts: Sendable {
  let added: Int
  let removed: Int

  init(added: Int, removed: Int) {
    self.added = added
    self.removed = removed
  }

  // WorkspaceGitCommit validates full object IDs when reading history.
  static func history(_ commits: [WorkspaceGitCommit], on connection: WorkspaceConnection) async throws -> [String: Self] {
    guard !commits.isEmpty else { return [:] }
    let ids = commits.map(\.id)
    let result = try await connection.run("""
      LC_ALL=C git --no-pager log --no-walk=unsorted --no-color --no-show-signature --no-notes \
        --no-ext-diff --no-textconv --root --diff-merges=first-parent --shortstat --format=%H \
        \(ids.joined(separator: " ")) --
      """)
    guard !result.isError else { throw WorkspaceFileError(result.text) }
    return parseStats(result.text, ids: Set(ids))
  }

  static func parseStats(_ text: String, ids: Set<String>) -> [String: Self] {
    var counts: [String: Self] = [:]
    var current: String?
    for line in text.split(whereSeparator: \.isNewline) {
      if ids.contains(String(line)) {
        current = String(line)
        counts[String(line)] = Self(added: 0, removed: 0)
      } else if let id = current, line.contains("changed") {
        var added = 0, removed = 0
        for field in line.split(separator: ",").dropFirst() {
          let words = field.split(separator: " ")
          guard let first = words.first, let value = Int(first) else { continue }
          if field.contains("(+)") { added = value }
          if field.contains("(-)") { removed = value }
        }
        counts[id] = Self(added: added, removed: removed)
      }
    }
    return counts
  }

  init?(_ item: Ticket) {
    guard let added = item.additions, let removed = item.deletions else { return nil }
    self.added = added
    self.removed = removed
  }

  private init(patch: String) {
    let lines = WorkspaceChanges.parsePatch(patch).files.lazy.flatMap(\.lines)
    added = lines.count { $0.kind == .addition }
    removed = lines.count { $0.kind == .deletion }
  }

  static func fromPatch(_ item: Ticket, forge: Forge) async throws -> Self {
    try Task.checkCancellation()
    return try await Self(patch: forge.diff(item))
  }

  var badge: some View {
    HStack(spacing: 5) {
      Text("+\(added)").foregroundStyle(.green)
      Text("−\(removed)").foregroundStyle(.red)
    }
    .font(.caption.monospacedDigit().weight(.semibold))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(added) additions, \(removed) deletions")
  }
}
