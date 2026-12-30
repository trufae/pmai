import MaiForge
import SwiftUI

struct ItemMark: Codable, Equatable {
  enum Tint: String, Codable, CaseIterable {
    case red, orange, yellow, green, blue, purple, pink

    var color: Color {
      switch self {
      case .red: .red
      case .orange: .orange
      case .yellow: .yellow
      case .green: .green
      case .blue: .blue
      case .purple: .purple
      case .pink: .pink
      }
    }
  }

  var pinned = false
  var tint: Tint?
  var emoji: String?

  static let choices = ["⭐", "🔥", "⏳", "✅", "🚧", "🐛", "💡", "❓"] + CommentReaction.allCases.map(\.emoji)

  @ViewBuilder var badge: some View {
    if let emoji { Text(verbatim: emoji).font(.body).fixedSize() }
    if pinned {
      Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.primary)
        .accessibilityLabel("Pinned")
    }
  }
}

struct ItemMarkBackground: View {
  let tint: ItemMark.Tint?
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    if let tint {
      tint.color.opacity(scheme == .dark ? 0.26 : 0.18)
    }
  }
}

extension View {
  func markedRow(_ mark: ItemMark?) -> some View {
    listRowBackground(ItemMarkBackground(tint: mark?.tint))
      .accessibilityValue([mark?.emoji, mark?.tint?.rawValue.capitalized].compactMap { $0 }.joined(separator: ", "))
  }
}

extension Project {
  func markPrefix(_ board: Board) -> String {
    "\(kind.rawValue)/\(server)/\(repo)/\(board.rawValue)/"
  }

  func markKey(_ ticket: Ticket) -> String { markPrefix(ticket.board) + ticket.id }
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
  var allowsPin = true

  var body: some View {
    let mark = desk.marks(for: project)[key] ?? ItemMark()
    if allowsPin {
      Button(mark.pinned ? "Unpin" : "Pin", systemImage: mark.pinned ? "pin.slash" : "pin") {
        var updated = mark
        updated.pinned.toggle()
        desk.setMark(updated, for: key, in: project)
      }
    }
    Menu("Private emoji", systemImage: "face.smiling") {
      Picker("Emoji", selection: Binding(get: { mark.emoji }, set: { emoji in
        var updated = mark
        updated.emoji = emoji
        desk.setMark(updated, for: key, in: project)
      })) {
        Label("None", systemImage: "circle.slash").tag(String?.none)
        ForEach(ItemMark.choices, id: \.self) { emoji in
          Text(verbatim: emoji).tag(Optional(emoji))
        }
      }.pickerStyle(.inline)
    }
    Menu("Color", systemImage: "paintpalette") {
      Picker("Color", selection: Binding(get: { mark.tint }, set: { tint in
        var updated = mark
        updated.tint = tint
        desk.setMark(updated, for: key, in: project)
      })) {
        Label("None", systemImage: "circle.slash").tag(ItemMark.Tint?.none)
        ForEach(ItemMark.Tint.allCases, id: \.self) { tint in
          Label {
            Text(tint.rawValue.capitalized)
          } icon: {
            Image(systemName: "circle.fill").symbolRenderingMode(.palette).foregroundStyle(tint.color)
          }.tag(Optional(tint))
        }
      }.pickerStyle(.inline)
    }
  }
}
