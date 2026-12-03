import Foundation

/// A scrolling, single-selection dialog. The caller retains the values that the labels represent.
struct TerminalListPicker {
  let title: String
  let labels: [String]
  private(set) var selected: Int
  private var top = 0

  init(title: String, labels: [String], selected: Int) {
    self.title = Self.singleLine(title)
    self.labels = labels.map(Self.singleLine)
    self.selected = labels.indices.contains(selected) ? selected : 0
  }

  mutating func move(by offset: Int) {
    selected = min(labels.count - 1, max(0, selected + offset))
  }

  mutating func visibleItems(height: Int) -> Range<Int> {
    top = min(top, selected, max(0, labels.count - height))
    top = max(top, selected - height + 1)
    return top..<min(labels.count, top + height)
  }

  private static func singleLine(_ text: String) -> String {
    text.components(separatedBy: .controlCharacters).joined(separator: " ")
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}
