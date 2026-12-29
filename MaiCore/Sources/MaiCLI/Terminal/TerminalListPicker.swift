import Foundation

/// A scrolling, single-selection dialog. The caller retains the values that the labels represent.
struct TerminalListPicker: Sendable {
  enum Placement: Sendable {
    case centered
    case top(row: Int, column: Int, maxItems: Int)
  }

  enum Action: Sendable { case select, edit, delete, toggle }
  struct Choice: Sendable {
    let index: Int
    let action: Action
  }

  let title: String
  let placement: Placement
  private(set) var labels: [String]
  let returnsOnEscape: Bool
  let spaceToggles: Bool
  enum Toggle: Sendable { case item, group, server }
  var toggle: Toggle?
  var editable: Set<Int>
  let deletable: Set<Int>
  var feedback: String?
  var controls: String?
  private(set) var filter: String?
  private var matches: [Int]
  private var selection: Int
  private var top = 0

  init(title: String, labels: [String], selected: Int,
    returnsOnEscape: Bool = false, spaceToggles: Bool = false,
    editable: Set<Int> = [], deletable: Set<Int> = [], placement: Placement = .centered
  ) {
    self.title = Self.singleLine(title)
    self.placement = placement
    self.labels = labels.map(Self.singleLine)
    self.returnsOnEscape = returnsOnEscape
    self.spaceToggles = spaceToggles && labels.count == 2
    self.editable = editable
    self.deletable = deletable
    matches = Array(labels.indices)
    selection = labels.indices.contains(selected) ? selected : 0
  }

  var selected: Int? { matches.indices.contains(selection) ? matches[selection] : nil }
  var editingSelection: Int? { selected.flatMap { editable.contains($0) ? $0 : nil } }
  var deletingSelection: Int? { selected.flatMap { deletable.contains($0) ? $0 : nil } }
  var matchCount: Int { matches.count }
  var position: Int { selection + 1 }

  mutating func updateLabels(_ labels: [String]) {
    self.labels = labels.map(Self.singleLine)
    if let filter {
      setFilter(filter)
    } else {
      matches = Array(labels.indices)
      selection = min(selection, max(0, matches.count - 1))
    }
  }

  mutating func setFilter(_ query: String) {
    let previous = selected
    let text = query.components(separatedBy: .controlCharacters).joined(separator: " ")
    filter = text
    let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
    matches = labels.indices.filter { index in
      words.allSatisfy { labels[index].localizedStandardContains($0) }
    }
    selection = previous.flatMap { matches.firstIndex(of: $0) } ?? 0
  }

  mutating func move(by offset: Int) {
    guard !matches.isEmpty else { return }
    selection = min(matches.count - 1, max(0, selection + offset))
  }

  mutating func select(at position: Int) {
    selection = position
  }

  mutating func visibleItems(height: Int) -> ArraySlice<Int> {
    guard height > 0 else { return matches.prefix(0) }
    top = min(top, selection, max(0, matches.count - height))
    top = max(top, selection - height + 1)
    return matches[top..<min(matches.count, top + height)]
  }

  static func singleLine(_ text: String) -> String {
    text.components(separatedBy: .controlCharacters).joined(separator: " ")
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}

enum TerminalDialogResult<Value> {
  case submit(Value)
  case back

  var value: Value? {
    if case .submit(let value) = self { return value }
    return nil
  }
}

enum TerminalDialog {
  case help(HelpBrowser)
  case list(TerminalListPicker)
  case value(title: String, beforeCaret: String, afterCaret: String, detail: String?, adjusts: Bool,
    range: ClosedRange<Double>? = nil)
}

extension TerminalDialogResult: Sendable where Value: Sendable {}
