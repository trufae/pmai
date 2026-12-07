import Foundation

enum REPLTabSelection: Sendable {
  case slot(Int)
  case chat(UUID)
  case new
  case fork
  case close(UUID?)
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
    case toggleView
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

  mutating func layout(width: Int, viewOpen: Bool) -> [Cell] {
    guard width >= 2, !tabs.isEmpty else { return [] }
    let toggle = Cell(text: " = ", selected: viewOpen, action: .toggleView)
    let add = Cell(text: " + ", selected: false, action: .select(.new))
    let close = "[x] "
    let closeWidth = close.count + 1
    let showsToggle = width >= 5
    let tabWidth = width - (showsToggle ? toggle.text.count : 0)
    let showsAdd = tabWidth >= 6
    let available = tabWidth - (showsAdd ? add.text.count : 0)
    let numbers = tabs.indices.map { index in
      let slot = index + 1
      return " \(slot <= 9 ? "^" : "")\(slot)"
    }
    let titles = tabs.map { " \($0.marker)\($0.title)" }
    let widths = tabs.indices.map {
      min(30, numbers[$0].count + TerminalScreen.displayWidth(titles[$0]) + closeWidth)
    }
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
    if showsToggle { cells.append(toggle) }
    if controls {
      cells.append(Cell(text: offset > 0 ? "‹ " : "  ", selected: false,
        action: offset > 0 ? .scroll(-1) : nil))
    }
    var used = 0
    var index = offset
    while index < tabs.count {
      let gap = index == offset ? 0 : 1
      let remaining = space - used - gap
      if widths[index] > remaining, index != offset { break }
      let width = min(widths[index], remaining)
      let tab = tabs[index]
      let number = numbers[index]
      let showsClose = width >= number.count + closeWidth
      let titleWidth = width - number.count - (showsClose ? closeWidth : 0)
      let label = width >= number.count
        ? number + Self.clip(titles[index], to: titleWidth)
        : String(number.dropFirst().prefix(width))
      if gap > 0 { cells.append(Cell(text: " ", selected: false, action: nil)) }
      cells.append(Cell(text: showsClose ? label + " " : label, selected: tab.id == selected,
        action: .select(.chat(tab.id))))
      used += gap + TerminalScreen.displayWidth(label)
      if showsClose {
        cells.append(Cell(text: close, selected: tab.id == selected, action: .select(.close(tab.id))))
        used += closeWidth
      }
      index += 1
    }
    if used < space, showsAdd {
      cells.append(Cell(text: String(repeating: " ", count: space - used), selected: false, action: nil))
    }
    if controls {
      cells.append(Cell(text: index < tabs.count ? " ›" : "  ", selected: false,
        action: index < tabs.count ? .scroll(1) : nil))
    }
    if showsAdd { cells.append(add) }
    return cells
  }

  private static func clip(_ label: String, to width: Int) -> String {
    guard width > 0 else { return "" }
    guard TerminalScreen.displayWidth(label) > width else { return label }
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
