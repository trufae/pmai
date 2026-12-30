import MaiForge
import SwiftUI

struct ItemMark: Codable, Equatable {
  var pinned = false

  @ViewBuilder var badge: some View {
    if pinned {
      Image(systemName: "pin.fill").font(.caption2).foregroundStyle(Color.accentColor)
        .accessibilityLabel("Pinned")
    }
  }
}

extension Project {
  func markKey(_ ticket: Ticket) -> String {
    "\(kind.rawValue)/\(server)/\(repo)/\(ticket.board.rawValue)/\(ticket.id)"
  }
}

extension Array {
  func pinnedFirst(_ pinned: (Element) -> Bool) -> Self {
    var top: Self = [], rest: Self = []
    for item in self {
      if pinned(item) { top.append(item) } else { rest.append(item) }
    }
    return top + rest
  }
}

struct ItemMarkMenu: View {
  @Environment(Desk.self) private var desk
  let project: Project
  let key: String

  var body: some View {
    let mark = desk.marks(for: project)[key] ?? ItemMark()
    Button(mark.pinned ? "Unpin" : "Pin", systemImage: mark.pinned ? "pin.slash" : "pin") {
      var updated = mark
      updated.pinned.toggle()
      desk.setMark(updated, for: key, in: project)
    }
  }
}
