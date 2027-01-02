import MaiForge
import SwiftUI

struct ItemMark: Codable, Equatable {
  enum Tint: String, Codable, CaseIterable {
    case red, orange, yellow, green, blue, purple
    case pink, peach, lemon, mint, sky, lavender
    case rose, coral, gold, lime, cyan, violet
    case crimson, rust, amber, forest, navy, indigo
    case brown, sand, olive, teal, slate, gray

    var color: Color {
      switch self {
      case .red: .red
      case .orange: .orange
      case .yellow: .yellow
      case .green: .green
      case .blue: .blue
      case .purple: .purple
      case .pink: .pink
      case .peach: Color(red: 1, green: 0.74, blue: 0.57)
      case .lemon: Color(red: 1, green: 0.95, blue: 0.55)
      case .mint: .mint
      case .sky: Color(red: 0.48, green: 0.8, blue: 1)
      case .lavender: Color(red: 0.76, green: 0.67, blue: 1)
      case .rose: Color(red: 1, green: 0.45, blue: 0.61)
      case .coral: Color(red: 1, green: 0.43, blue: 0.31)
      case .gold: Color(red: 0.92, green: 0.72, blue: 0.12)
      case .lime: Color(red: 0.63, green: 0.86, blue: 0.15)
      case .cyan: .cyan
      case .violet: Color(red: 0.55, green: 0.28, blue: 1)
      case .crimson: Color(red: 0.8, green: 0.08, blue: 0.2)
      case .rust: Color(red: 0.73, green: 0.29, blue: 0.14)
      case .amber: Color(red: 0.93, green: 0.53, blue: 0.04)
      case .forest: Color(red: 0.1, green: 0.49, blue: 0.24)
      case .navy: Color(red: 0.15, green: 0.28, blue: 0.59)
      case .indigo: .indigo
      case .brown: .brown
      case .sand: Color(red: 0.8, green: 0.68, blue: 0.51)
      case .olive: Color(red: 0.53, green: 0.58, blue: 0.19)
      case .teal: .teal
      case .slate: Color(red: 0.35, green: 0.45, blue: 0.57)
      case .gray: .gray
      }
    }
  }

  var pinned = false
  var tint: Tint?
  var emoji: String?

  static let choices = [
    "⭐", "🤔", "🔥", "⏳", "✅", "🚧",
    "👍", "👎", "😄", "🎉", "😕", "❤️",
    "🚀", "👀", "🐛", "💡", "❓", "⚠️",
    "🟢", "🟡", "🟠", "🔴", "🟣", "🔵",
    "✔️", "❌", "🚫", "🛑", "⛔", "💯",
    "❗", "‼️", "⁉️", "💥", "🚨", "⚡",
    "📌", "📍", "🔖", "🏷️", "🚩", "🎯",
    "⏰", "🕒", "📅", "🔜", "⏸️", "🔄",
    "📝", "📚", "📋", "📎", "💬", "📣",
    "🔍", "🧪", "🔬", "🩹", "🧹", "🗑️",
    "🛠️", "🔧", "⚙️", "🔩", "🧰", "🧱",
    "💻", "📱", "🖥️", "💾", "🔌", "📦",
    "🔒", "🔑", "🛡️", "💣", "🕳️", "☠️",
    "✨", "🏆", "🥇", "💎", "🎁", "🍾",
    "👏", "🙌", "🤝", "💪", "🙏", "👌",
    "😂", "🤣", "😅", "😎", "🥳", "😍",
    "😬", "🙃", "🙄", "😴", "🤯", "🫠",
    "😢", "😭", "😡", "🤦", "💀", "💩",
    "🐢", "🐌", "🐈", "🐧", "🦄", "🤖",
    "🧡", "💛", "💚", "💙", "💜", "🖤",
  ]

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
      MarkGrid(title: "Private emoji", choices: ItemMark.choices, selected: selected, toggle: toggle,
        recentKey: "marks.recentEmoji", key: \.self) { emoji in
        Text(verbatim: emoji).font(.system(size: 30))
      }
    case let .color(selected, toggle):
      MarkGrid(title: "Color", choices: ItemMark.Tint.allCases, selected: selected, toggle: toggle,
        recentKey: "marks.recentColors", key: \.rawValue) { tint in
        Circle().fill(tint.color).frame(width: 34, height: 34)
          .overlay {
            if tint == selected {
              Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.black)
                .frame(width: 21, height: 21).background(.white, in: Circle())
            }
          }
          .accessibilityLabel(tint.rawValue.capitalized)
      }
    }
  }
}

private struct MarkGrid<Value: Hashable, Content: View>: View {
  let title: String
  let choices: [Value]
  let selected: Value?
  let toggle: (Value) -> Void
  let recentKey: String
  let key: KeyPath<Value, String>
  let label: (Value) -> Content
  @Environment(\.dismiss) private var dismiss

  private var recent: [String] {
    UserDefaults.standard.stringArray(forKey: recentKey) ?? []
  }

  private func choose(_ choice: Value) {
    if choice != selected {
      let name = choice[keyPath: key]
      let updated = [name] + recent.filter { $0 != name }
      UserDefaults.standard.set(Array(updated.prefix(6)), forKey: recentKey)
    }
    toggle(choice)
    dismiss()
  }

  private func grid(_ values: ArraySlice<Value>) -> some View {
    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 6), spacing: 4) {
      ForEach(values, id: \.self) { choice in
        let active = choice == selected
        Button {
          choose(choice)
        } label: {
          label(choice)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(Color.accentColor.opacity(active ? 0.16 : 0), in: .rect(cornerRadius: 12))
            .overlay {
              if active { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 2) }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityHint(active ? "Remove selection" : "Select")
      }
    }
    .buttonStyle(.plain)
  }

  var body: some View {
    let picks = recent.compactMap { name in choices.first { $0[keyPath: key] == name } }
    let ordered = picks + choices.filter { !picks.contains($0) }
    NavigationStack {
      VStack(spacing: 8) {
        grid(ordered.prefix(6))
        Divider()
        ScrollView {
          grid(ordered.dropFirst(6))
            .padding(.bottom, 8)
        }
      }
      .padding(.horizontal, 12).padding(.top, 8)
      .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        if let selected {
          ToolbarItem(placement: .topBarTrailing) {
            Button("Clear") { choose(selected) }
          }
        }
      }
    }
    .presentationDetents([.medium, .large])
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
