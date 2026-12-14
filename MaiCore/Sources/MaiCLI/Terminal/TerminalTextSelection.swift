import Foundation

/// A selection covers display cells in one pane, including across rows.
struct TerminalTextSelection {
  struct Point: Comparable {
    let row: Int
    let column: Int

    static func < (lhs: Self, rhs: Self) -> Bool {
      (lhs.row, lhs.column) < (rhs.row, rhs.column)
    }
  }

  struct Pane {
    let row: Int
    let column: Int
    let width: Int
    let lines: [TerminalOutputBuffer.Row]
    var offset = 0

    var rows: Range<Int> { offset..<(offset + lines.count) }

    func lines(in rows: Range<Int>) -> ArraySlice<TerminalOutputBuffer.Row> {
      lines[(rows.lowerBound - offset)..<(rows.upperBound - offset)]
    }

    func contains(_ event: TerminalMouseEvent) -> Bool {
      (row..<(row + lines.count)).contains(event.row)
        && (column..<(column + width)).contains(event.column)
    }

    func point(at event: TerminalMouseEvent) -> Point {
      if event.row < row { return Point(row: offset, column: 0) }
      if event.row >= row + lines.count {
        return Point(row: rows.upperBound - 1, column: width - 1)
      }
      return Point(row: offset + event.row - row, column: min(width - 1, max(0, event.column - column)))
    }

    func scrollDirection(at event: TerminalMouseEvent) -> Int {
      // Mouse reports cannot go above row one when the pane touches the screen edge.
      if event.row < row || event.row == 1 { return -1 }
      if event.row >= row + lines.count { return 1 }
      return 0
    }
  }

  let inView: Bool
  let anchor: Point
  var end: Point
  var dragging = true
  var moved = false
  var scrollEvent: TerminalMouseEvent?

  var isEmpty: Bool { anchor == end }
  var rows: Range<Int> { min(anchor, end).row..<(max(anchor, end).row + 1) }

  func cells(in row: Int, width: Int) -> Range<Int>? {
    guard !isEmpty, rows.contains(row) else { return nil }
    let start = min(anchor, end)
    let finish = max(anchor, end)
    return (row == start.row ? start.column : 0)..<(row == finish.row ? finish.column + 1 : width)
  }

  func text(in lines: ArraySlice<TerminalOutputBuffer.Row>, width: Int) -> String {
    guard !isEmpty, lines.count == rows.count else { return "" }
    var result = ""
    for (row, line) in zip(rows, lines) {
      guard let cells = cells(in: row, width: width) else { continue }
      let text = Self.transform(line.text, cells: cells.clamped(to: line.contentCells), highlight: "").selected
      let hasNext = row < rows.upperBound - 1
      if hasNext, let spaces = line.wrapSpaces {
        result += text + String(repeating: " ", count: spaces)
      } else {
        result += text.dropLast(text.reversed().prefix(while: { $0 == " " }).count)
        if hasNext { result += "\n" }
      }
    }
    return result
  }

  private static let sgr = try! NSRegularExpression(pattern: #"\x1B\[[0-?]*[ -/]*m"#)
  private static let reset = "\u{1B}[0m"

  /// Preserve the source style outside the selection and copy whole graphemes
  /// when either cell of a wide character is selected.
  static func transform(_ line: String, cells: Range<Int>, highlight: String)
    -> (styled: String, selected: String)
  {
    var styled = ""
    var selected = ""
    var column = 0
    var inside = false
    var style = ""

    func append(_ run: Substring) {
      for character in run {
        let text = String(character)
        let width = TerminalLineEditor.displayWidth(of: text)
        let hit = width == 0 ? inside : cells.overlaps(column..<(column + width))
        if hit != inside {
          styled += Self.reset + (hit ? highlight : style)
          inside = hit
        }
        styled.append(character)
        if hit { selected.append(character) }
        column += width
      }
    }

    var start = line.startIndex
    for match in sgr.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
      guard let range = Range(match.range, in: line) else { continue }
      append(line[start..<range.lowerBound])
      let code = line[range]
      if code == Self.reset { style = "" }
      style += code
      if !inside { styled += code }
      start = range.upperBound
    }
    append(line[start...])
    if inside { styled += Self.reset + style }
    return (styled, selected)
  }
}
