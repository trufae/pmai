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

  static let choices = ["⭐", "🤔", "🔥", "⏳", "✅", "🚧", "🐛", "💡", "❓"] + CommentReaction.allCases.map(\.emoji)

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

// Present from the list, not the transient context menu that opened it.
struct PrivateEmojiPicker: View, Identifiable {
  let id = UUID()
  let selected: String?
  let toggle: (String) -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ScrollView {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 48), spacing: 6)], spacing: 6) {
          ForEach(ItemMark.choices, id: \.self) { emoji in
            let active = emoji == selected
            Button {
              toggle(emoji)
              dismiss()
            } label: {
              Text(verbatim: emoji).font(.system(size: 30))
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(Color.accentColor.opacity(active ? 0.2 : 0), in: .rect(cornerRadius: 12))
                .overlay {
                  if active { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 2) }
                }
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityHint(active ? "Remove this reaction" : "Set private reaction")
          }
          if let selected {
            Button {
              toggle(selected)
              dismiss()
            } label: {
              Label("Remove reaction", systemImage: "circle.slash")
                .labelStyle(.iconOnly).font(.title2).frame(maxWidth: .infinity, minHeight: 50)
                .contentShape(Rectangle())
            }
          }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16).padding(.vertical, 8)
      }
      .navigationTitle("Private emoji").navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }
    .presentationDetents([.height(310), .large])
    .presentationDragIndicator(.visible)
  }
}

struct ItemMarkMenu: View {
  @Environment(Desk.self) private var desk
  let project: Project
  let key: String
  @Binding var emojiPicker: PrivateEmojiPicker?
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
    Button("Private emoji", systemImage: "face.smiling") {
      emojiPicker = PrivateEmojiPicker(selected: mark.emoji) { emoji in
        var updated = desk.marks(for: project)[key] ?? ItemMark()
        updated.emoji = updated.emoji == emoji ? nil : emoji
        desk.setMark(updated, for: key, in: project)
      }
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
