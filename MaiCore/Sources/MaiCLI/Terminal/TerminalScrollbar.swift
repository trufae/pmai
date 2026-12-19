import Foundation
import MaiCore

/// Geometry shared by painting and hit-testing a scrollbar.
struct TerminalScrollbar: Equatable {
  let height: Int
  let maximum: Int
  let thumb: Range<Int>
  let leadingRows: Int
  /// Absolute transcript offset at the top of this track.
  let firstRow: Int

  init(rows: Int, top: Int, height: Int, leadingRows: Int = 0, firstRow: Int = 0) {
    self.height = max(1, height)
    self.leadingRows = leadingRows
    self.firstRow = firstRow
    maximum = max(0, rows - self.height)
    let size =
      maximum == 0
      ? self.height
      : min(self.height, max(1, Int(Double(self.height) * Double(self.height) / Double(rows))))
    let travel = self.height - size
    let start =
      maximum == 0
      ? 0
      : Int((Double(min(maximum, max(0, top))) * Double(travel) / Double(maximum)).rounded())
    thumb = (leadingRows + start)..<(leadingRows + start + size)
  }

  func offset(at row: Int, grab: Int) -> Int {
    let travel = height - thumb.count
    guard travel > 0 else { return firstRow }
    let start = min(travel, max(0, row - leadingRows - min(max(0, grab), thumb.count - 1)))
    return firstRow + Int((Double(start) * Double(maximum) / Double(travel)).rounded())
  }

  func cell(at row: Int, width: Int = 1, ui: ConfiguredTerminalUI? = nil) -> String {
    guard maximum > 0, width > 0, (leadingRows..<(leadingRows + height)).contains(row) else { return "" }
    let handle = thumb.contains(row)
    if let color = ui.flatMap({
      TerminalLineEditor.backgroundColorCode(handle ? $0.selectionBackground : $0.backgroundLine)
    }) {
      // A colored gutter can be painted without adding spaces to selections.
      return "\u{1B}[\(color)m\u{1B}[\(width)X\u{1B}[0m"
    }
    let color = handle ? "7" : "2;7"
    return "\u{1B}[\(color)m"
      + String(repeating: " ", count: width) + "\u{1B}[0m"
  }
}
