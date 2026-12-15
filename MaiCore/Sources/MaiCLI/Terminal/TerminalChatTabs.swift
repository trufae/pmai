import Foundation
import MaiCore

enum REPLTabSelection: Sendable {
  case slot(Int)
  case chat(UUID)
  case new
  case fork
  case close(UUID?)
  case closeAgent(chatID: UUID, pid: AgentPID)
  case menu(UUID, column: Int)
}

/// Chat and agent rows on the alternate screen. Hit targets use terminal cell widths.
struct TerminalChatTabs {
  private static let closeButton = "[^x]"
  private static let spinnerFrames = ["/", "-", "\\", "|"]
  static var spinnerFrame: String {
    spinnerFrames[Int(ProcessInfo.processInfo.systemUptime * 10) % spinnerFrames.count]
  }

  enum Status {
    case idle, working, waiting, finished, paused, queued

    func marker(workingFrame: String) -> String {
      switch self {
      case .idle: ""
      case .working: workingFrame
      case .waiting: "🔔"
      case .finished: "🏁"
      case .paused: "‖"
      case .queued: "q"
      }
    }
  }

  struct Tab: Equatable {
    let id: UUID
    let title: String
    let status: Status

    init(id: UUID, title: String, status: Status) {
      self.id = id
      let clean = String(title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
      self.title = clean.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      self.status = status
    }

    var label: String {
      let marker = status.marker(workingFrame: TerminalChatTabs.spinnerFrame)
      return marker.isEmpty ? title : "\(marker) \(title)"
    }
  }

  struct AgentTabs: Equatable {
    struct Agent: Equatable {
      let pid: AgentPID
      let path: String
      let name: String
      let childCount: Int
      let status: Status
    }

    let focused: AgentPID?
    let mainCount: Int
    let agents: [Agent]

    init(_ processes: [AgentProcessInfo], focused: AgentPID?) {
      self.focused = focused
      let main = processes.first { $0.depth == 0 }?.pid
      var counts: [AgentPID: Int] = [:]
      for process in processes {
        if let parent = process.parent { counts[parent, default: 0] += 1 }
      }
      mainCount = main.flatMap { counts[$0] } ?? 0
      agents = processes.compactMap { process in
        guard process.depth > 0 else { return nil }
        let parent = process.depth > 1 ? process.parent.map { "\($0)→" } ?? "" : ""
        let name = TerminalListPicker.singleLine(process.displayName)
        let status: Status
        if process.state.isTerminal { status = .idle }
        else if process.pauseRequested || process.state == .paused { status = .paused }
        else if process.state == .queued { status = .queued }
        else if process.state.isWaiting || process.needsAttention { status = .waiting }
        else { status = .working }
        return Agent(pid: process.pid, path: "\(parent)\(process.pid)", name: name,
          childCount: counts[process.pid, default: 0], status: status)
      }
    }
  }

  enum Action {
    case select(REPLTabSelection)
    case agent(REPLAgentSwitch)
    case toggleView
    case scroll(Int)
  }

  struct Cell {
    let text: String
    let selected: Bool
    let action: Action?
    var animating = false
  }

  var tabs: [Tab] = []
  var selected: UUID?
  var subtabs = AgentTabs([], focused: nil)
  var agentShortcuts = false
  private var chats = Viewport()
  private var agents = Viewport()

  mutating func update(_ tabs: [Tab], selected: UUID, subtabs: AgentTabs) {
    if self.selected != selected || self.tabs.map(\.id) != tabs.map(\.id) {
      chats.revealSelected = true
    }
    if self.selected != selected || subtabs.agents.isEmpty { agentShortcuts = false }
    if self.selected != selected || self.subtabs.focused != subtabs.focused
      || self.subtabs.agents.map(\.pid) != subtabs.agents.map(\.pid) {
      agents = Viewport()
    }
    self.tabs = tabs
    self.selected = selected
    self.subtabs = subtabs
  }

  mutating func scroll(_ direction: Int, row: Int) {
    if row == 1 { chats.scroll(direction, count: tabs.count) }
    else { agents.scroll(direction, count: subtabs.agents.count) }
  }

  mutating func layout(width: Int, viewOpen: Bool, workingFrame: String) -> [Cell] {
    guard width >= 2, !tabs.isEmpty else { return [] }
    let toggle = Cell(text: " = ", selected: viewOpen, action: .toggleView)
    let add = Cell(text: " + ", selected: false, action: .select(.new))
    let close = Self.closeButton + " "
    let closeWidth = close.count + 1
    let showsToggle = width >= 5
    let tabWidth = width - (showsToggle ? toggle.text.count : 0)
    let showsAdd = tabWidth >= 6
    let available = tabWidth - (showsAdd ? add.text.count : 0)
    let numbers = tabs.indices.map { index in
      let slot = index + 1
      return " \(!agentShortcuts && slot <= 9 ? "^" : "")\(slot)"
    }
    let markers = tabs.map { $0.status.marker(workingFrame: workingFrame) }
    let markerWidths = markers.map { $0.isEmpty ? 0 : 1 + TerminalScreen.displayWidth($0) }
    let widths = tabs.indices.map {
      min(30, numbers[$0].count + markerWidths[$0] + 1 + TerminalScreen.displayWidth(tabs[$0].title) + closeWidth)
    }
    let selectedIndex = tabs.firstIndex { $0.id == selected }
    var cells = showsToggle ? [toggle] : []
    cells += chats.layout(widths: widths, available: available, selected: selectedIndex) { index, width in
      let tab = tabs[index]
      let number = numbers[index]
      let markerWidth = markerWidths[index]
      let showsClose = width >= number.count + markerWidth + closeWidth
      let titleWidth = width - number.count - (showsClose ? closeWidth : 0)
      let isSelected = index == selectedIndex
      let select: Action = .select(.chat(tab.id))
      var cells: [Cell] = []
      var label = width >= number.count ? number : String(number.dropFirst().prefix(width))
      if markerWidth > 0, markerWidth <= titleWidth {
        cells.append(Cell(text: label + " ", selected: isSelected, action: select))
        cells.append(Cell(text: markers[index], selected: isSelected, action: select,
          animating: tab.status == .working))
        label = Self.clip(" \(tab.title)", to: titleWidth - markerWidth)
      } else {
        label += Self.clip(" \(tab.title)", to: titleWidth)
      }
      cells.append(Cell(text: showsClose ? label + " " : label, selected: isSelected, action: select))
      if showsClose {
        cells.append(Cell(text: close, selected: isSelected, action: .select(.close(tab.id))))
      }
      return cells
    }
    if showsAdd { cells.append(add) }
    return cells
  }

  mutating func agentLayout(width: Int, workingFrame: String) -> [Cell] {
    guard let selected, width >= 2, !subtabs.agents.isEmpty else { return [] }
    func select(_ pid: AgentPID?) -> Action { .agent(.session(chatID: selected, pid: pid)) }
    // Keep Main reachable even when the focused agent is several screens away.
    let indicator = width >= 5 ? " ^0" : ""
    let tabWidth = width - indicator.count
    let heading = "↳"
    let mainLabel = width >= 25 ? " Main (\(subtabs.mainCount)) "
      : width >= 15 ? " M(\(subtabs.mainCount)) " : "M"
    let main = agentShortcuts && tabWidth >= 8
      ? " ^1" + (width >= 25 ? mainLabel : " M ") : mainLabel
    var cells = [
      Cell(text: heading, selected: false, action: nil),
      Cell(text: main, selected: subtabs.focused == nil, action: select(nil)),
    ]
    let available = tabWidth - heading.count - main.count
    let items = subtabs.agents
    let selectedIndex = items.firstIndex { $0.pid == subtabs.focused }
    let close = " " + Self.closeButton
    let markers = items.map { $0.status.marker(workingFrame: workingFrame) }
    let counts = items.map { " (\($0.childCount))" }
    let shortcuts = items.indices.map { agentShortcuts && $0 < 8 ? "^\($0 + 2) " : "" }
    let widths = items.indices.map { index in
      let item = items[index]
      let markerWidth = markers[index].isEmpty ? 0 : 1 + TerminalScreen.displayWidth(markers[index])
      let titleWidth = shortcuts[index].count + item.path.count + 1 + TerminalScreen.displayWidth(item.name)
      return min(30, 2 + markerWidth + titleWidth + counts[index].count + close.count)
    }
    cells += agents.layout(widths: widths, available: available, selected: selectedIndex) { index, width in
      let item = items[index]
      let focused = index == selectedIndex
      let action = select(item.pid)
      let marker = markers[index]
      let count = counts[index]
      let pid = shortcuts[index] + item.pid.description
      let showsClose = width >= item.pid.description.count + close.count
      let labelWidth = width - (showsClose ? close.count : 0)
      let suffix = labelWidth >= count.count + pid.count ? count : ""
      let remaining = labelWidth - suffix.count
      let markerWidth = TerminalScreen.displayWidth(marker)
      let showMarker = !marker.isEmpty && remaining >= markerWidth + 3 + pid.count
      let titleWidth = remaining - (showMarker ? markerWidth + 1 : 0)
      let padding = titleWidth >= pid.count + 2 ? " " : ""
      let room = titleWidth - 2 * padding.count
      let fullPath = shortcuts[index] + item.path
      let path = room >= fullPath.count ? fullPath : String(pid.prefix(room))
      let name = Self.clip(" " + item.name, to: room - path.count)
      let label = Cell(text: padding + path + name + suffix + padding, selected: focused, action: action)
      var cells = showMarker ? [
        Cell(text: " ", selected: focused, action: action),
        Cell(text: marker, selected: focused, action: action, animating: item.status == .working),
        label,
      ] : [label]
      if showsClose {
        cells.append(Cell(text: close, selected: focused, action: .select(.closeAgent(chatID: selected, pid: item.pid))))
      }
      return cells
    }
    if !indicator.isEmpty {
      cells.append(Cell(text: indicator, selected: false, action: nil))
    }
    return cells
  }

  /// Each row scrolls independently. Keyboard focus brings its tab back into view.
  private struct Viewport {
    var offset = 0
    var revealSelected = true

    mutating func scroll(_ direction: Int, count: Int) {
      offset = min(max(0, count - 1), max(0, offset + direction))
      revealSelected = false
    }

    mutating func layout(
      widths: [Int], available: Int, selected: Int?, render: (Int, Int) -> [Cell]
    ) -> [Cell] {
      guard available > 0, !widths.isEmpty else { return [] }
      let overflow = widths.reduce(0, +) + widths.count - 1 > available
      let controls = overflow && available >= 8
      let space = available - (controls ? 4 : 0)
      if !overflow {
        offset = 0
      } else if revealSelected, let index = selected {
        offset = index
        var free = space - widths[index]
        while offset > 0, widths[offset - 1] + 1 <= free {
          offset -= 1
          free -= widths[offset] + 1
        }
      }

      var cells: [Cell] = []
      if controls {
        cells.append(Cell(text: offset > 0 ? "‹ " : "  ", selected: false,
          action: offset > 0 ? .scroll(-1) : nil))
      }
      var remaining = space
      var index = offset
      while index < widths.count {
        if index != offset {
          guard widths[index] + 1 <= remaining else { break }
          cells.append(Cell(text: " ", selected: false, action: nil))
          remaining -= 1
        }
        let tab = render(index, min(widths[index], remaining))
        cells += tab
        for cell in tab { remaining -= TerminalScreen.displayWidth(cell.text) }
        index += 1
      }
      if remaining > 0 {
        cells.append(Cell(text: String(repeating: " ", count: remaining), selected: false, action: nil))
      }
      if controls {
        cells.append(Cell(text: index < widths.count ? " ›" : "  ", selected: false,
          action: index < widths.count ? .scroll(1) : nil))
      }
      return cells
    }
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
