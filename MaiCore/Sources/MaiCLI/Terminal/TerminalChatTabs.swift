import Foundation

enum REPLTabSelection: Sendable {
  case slot(Int)
  case chat(UUID)
  case new
  case fork
  case close
}

/// One row on the alternate screen. Its hit targets use terminal cell widths.
struct TerminalChatTabs {
  struct Tab: Equatable {
    let id: UUID
    let title: String
    let marker: String

    init(id: UUID, title: String, marker: String) {
      self.id = id
      let clean = String(title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
      self.title = clean.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      self.marker = marker
    }
  }

  enum Action {
    case select(REPLTabSelection)
    case scroll(Int)
  }

  struct Cell {
    let text: String
    let selected: Bool
    let action: Action?
  }

  var tabs: [Tab] = []
  var selected: UUID?
  private var offset = 0
  private var revealSelected = true

  mutating func update(_ tabs: [Tab], selected: UUID) {
    if self.selected != selected || self.tabs.map(\.id) != tabs.map(\.id) {
      revealSelected = true
    }
    self.tabs = tabs
    self.selected = selected
  }

  mutating func scroll(_ direction: Int) {
    offset = min(max(0, tabs.count - 1), max(0, offset + direction))
    revealSelected = false
  }

  mutating func layout(width: Int) -> [Cell] {
    guard width >= 2, !tabs.isEmpty else { return [] }
    let add = Cell(text: " + ", selected: false, action: .select(.new))
    let available = width - (width >= 6 ? 3 : 0)
    let labels = tabs.enumerated().map { " \($0.offset + 1) \($0.element.marker)\($0.element.title) " }
    let widths = labels.map { min(30, TerminalScreen.displayWidth($0)) }
    let overflow = widths.reduce(0, +) + tabs.count - 1 > available
    let controls = overflow && available >= 8
    let space = available - (controls ? 4 : 0)
    if !overflow { offset = 0 }
    if revealSelected, let index = tabs.firstIndex(where: { $0.id == selected }) {
      offset = min(offset, index)
      var needed = widths[offset...index].reduce(0, +) + index - offset
      while offset < index, needed > space {
        needed -= widths[offset] + 1
        offset += 1
      }
    }

    var cells: [Cell] = []
    if controls {
      cells.append(Cell(text: offset > 0 ? "‹ " : "  ", selected: false,
        action: offset > 0 ? .scroll(-1) : nil))
    }
    var used = 0
    var index = offset
    while index < tabs.count {
      let gap = index == offset ? 0 : 1
      if gap + widths[index] > space - used, index != offset { break }
      let label = Self.clip(labels[index], to: min(widths[index], space - used))
      if gap > 0 { cells.append(Cell(text: " ", selected: false, action: nil)) }
      cells.append(Cell(text: label, selected: tabs[index].id == selected,
        action: .select(.chat(tabs[index].id))))
      used += gap + TerminalScreen.displayWidth(label)
      index += 1
    }
    if used < space, width >= 6 {
      cells.append(Cell(text: String(repeating: " ", count: space - used), selected: false, action: nil))
    }
    if controls {
      cells.append(Cell(text: index < tabs.count ? " ›" : "  ", selected: false,
        action: index < tabs.count ? .scroll(1) : nil))
    }
    if width >= 6 { cells.append(add) }
    return cells
  }

  private static func clip(_ label: String, to width: Int) -> String {
    guard TerminalScreen.displayWidth(label) > width else { return label }
    if width < 3 { return String(label.trimmingCharacters(in: .whitespaces).prefix(width)) }
    var result = ""
    var remaining = width - 1
    for character in label {
      let size = TerminalScreen.displayWidth(String(character))
      guard size <= remaining else { break }
      result.append(character)
      remaining -= size
    }
    return result + "…"
  }
}
