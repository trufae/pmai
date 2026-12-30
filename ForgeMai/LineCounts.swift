import MaiACP
import MaiForge
import SwiftUI

struct LineCounts: Sendable {
  let added: Int
  let removed: Int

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

  static func fetch(_ item: Ticket, from forge: Forge) async throws -> Self {
    if forge.kind != .gitlab {
      let detail = try await forge.detail(item)
      guard detail.revision == item.revision else { throw ForgeError.changed }
      if let stats = Self(detail) { return stats }
    }
    return try await fromPatch(item, forge: forge)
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
