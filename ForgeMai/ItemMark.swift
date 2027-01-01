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
enum PrivateMarkPicker: View, Identifiable {
  case emoji(selected: String?, toggle: (String) -> Void)
  case color(selected: ItemMark.Tint?, toggle: (ItemMark.Tint) -> Void)

  nonisolated var id: String {
    switch self {
    case .emoji: "emoji"
    case .color: "color"
    }
  }

  var body: some View {
    switch self {
    case let .emoji(selected, toggle):
      MarkGrid(title: "Private emoji", choices: ItemMark.choices, selected: selected, toggle: toggle) { emoji in
        Text(verbatim: emoji).font(.system(size: 30))
      }
    case let .color(selected, toggle):
      MarkGrid(title: "Color", choices: ItemMark.Tint.allCases, selected: selected, toggle: toggle,
        minimum: 66, height: 260) { tint in
          VStack(spacing: 4) {
            Circle().fill(tint.color).frame(width: 34, height: 34)
              .overlay {
                if tint == selected {
                  Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.black)
                    .frame(width: 21, height: 21).background(.white, in: Circle())
                }
              }
            Text(tint.rawValue.capitalized).font(.caption)
          }.padding(.vertical, 6)
        }
    }
  }
}

private struct MarkGrid<Value: Hashable, Content: View>: View {
  let title: String
  let choices: [Value]
  let selected: Value?
  let toggle: (Value) -> Void
  var minimum: CGFloat = 48
  var height: CGFloat = 310
  let label: (Value) -> Content
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ScrollView {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: 6)], spacing: 6) {
          ForEach(choices, id: \.self) { choice in
            let active = choice == selected
            Button {
              toggle(choice)
              dismiss()
            } label: {
              label(choice)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(Color.accentColor.opacity(active ? 0.2 : 0), in: .rect(cornerRadius: 12))
                .overlay {
                  if active { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 2) }
                }
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityHint(active ? "Remove selection" : "Select")
          }
          if let selected {
            Button {
              toggle(selected)
              dismiss()
            } label: {
              Label("Clear selection", systemImage: "circle.slash")
                .labelStyle(.iconOnly).font(.title2).frame(maxWidth: .infinity, minHeight: 50)
                .contentShape(Rectangle())
            }
          }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16).padding(.vertical, 8)
      }
      .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }
    .presentationDetents([.height(height), .large])
    .presentationDragIndicator(.visible)
  }
}

struct ItemMarkMenu: View {
  @Environment(Desk.self) private var desk
  let project: Project
  let key: String
  @Binding var markPicker: PrivateMarkPicker?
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
      markPicker = .emoji(selected: mark.emoji) { emoji in
        var updated = desk.marks(for: project)[key] ?? ItemMark()
        updated.emoji = updated.emoji == emoji ? nil : emoji
        desk.setMark(updated, for: key, in: project)
      }
    }
    Button("Color", systemImage: "paintpalette") {
      markPicker = .color(selected: mark.tint) { tint in
        var updated = desk.marks(for: project)[key] ?? ItemMark()
        updated.tint = updated.tint == tint ? nil : tint
        desk.setMark(updated, for: key, in: project)
      }
    }
  }
}
