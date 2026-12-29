import MaiMeters
import Foundation

public struct MarkdownLayoutOptions: Equatable, Sendable {
  /// Columns available for tables, code blocks, and rules.
  public var width: Int
  /// Use box drawing and bullet glyphs instead of ASCII.
  public var unicode: Bool
  /// Print link destinations after link text.
  public var linkDestinations: Bool
  /// Draw table frames and separators; false uses two spaces between columns.
  public var tableBorders: Bool
  /// Terminal adornments are opt-in for clients that generate portable documents.
  public var meters: MeterMode = .off
  public var meterStyle: MeterStyle = .solid
  /// Retained terminal buffers apply their own soft wrapping after Markdown layout.
  package var wrapCode = true

  public init(
    width: Int = 80, unicode: Bool = true, linkDestinations: Bool = true,
    tableBorders: Bool = true
  ) {
    self.width = width
    self.unicode = unicode
    self.linkDestinations = linkDestinations
    self.tableBorders = tableBorders
  }

  /// The checkbox used by Markdown tasks and numbered todo listings.
  public func taskMarker(checked: Bool) -> String {
    if unicode { return checked ? "✅" : "☐ " }
    return checked ? "[x]" : "[ ]"
  }
}

/// Turns markdown into styled lines as it arrives. Lines are emitted as soon
/// as their kind is known and their inline markup is complete up to a word
/// boundary; code fences, tables, and rules wait for the lines they need.
/// Feeding a whole document at once yields exactly the same events as feeding
/// it in pieces, so one-shot rendering is just streaming everything.
public struct MarkdownStreamLayout: Equatable, Sendable {
  public var options: MarkdownLayoutOptions
  private(set) var hasWidthDependentOutput = false

  private var pending: [Character] = []
  private var carriageReturn = false
  private var base: MarkdownLineBase?
  private var contentStarted = false
  private var held = false
  private var inFence = false
  private var codeColumn = 0
  private var table: [String] = []
  private var meterPrefix = ""
  private var tasks = 0
  private var completed = 0

  public init(options: MarkdownLayoutOptions = MarkdownLayoutOptions()) {
    self.options = options
  }

  public mutating func reset() {
    self = MarkdownStreamLayout(options: options)
  }

  public mutating func feed(_ chunk: String) -> [MarkdownLayoutEvent] {
    var events: [MarkdownLayoutEvent] = []
    var appended = false
    for char in chunk {
      if char == "\n" || char == "\r\n" {
        carriageReturn = false
        events += completeLine()
        appended = false
        continue
      }
      if char == "\r" {
        carriageReturn = true
        continue
      }
      if carriageReturn {
        carriageReturn = false
        events += completeLine()
      }
      pending.append(char)
      appended = true
    }
    if appended { events += advancePartial() }
    return events
  }

  /// Ends the document: renders whatever is still buffered and resets.
  public mutating func flush() -> [MarkdownLayoutEvent] {
    defer { reset() }
    return finishDocument()
  }

  /// Complete pending layout so the caller can inspect its width dependence before resetting.
  mutating func finishDocument() -> [MarkdownLayoutEvent] {
    var events: [MarkdownLayoutEvent] = []
    if !pending.isEmpty || base != nil || held || contentStarted {
      let line = String(pending)
      let lineBase = base
      let started = contentStarted
      pending = []
      base = nil
      contentStarted = false
      held = false
      if inFence {
        if !started, isClosingFence(line) {
          inFence = false
          events.append(.spans([fenceSpan(opening: false)]))
        } else {
          events += codeEvents(line)
          events.append(.lineBreak)
        }
      } else if let lineBase {
        events += endContent(line, base: lineBase, started: started)
      } else if !table.isEmpty, MarkdownTable.isCandidateLine(line) {
        table.append(line)
        events += flushTable()
      } else {
        events += flushTable()
        events += finishLine(line, terminated: false)
      }
    } else {
      events += flushTable()
    }
    events += taskSummary(afterNewline: events.last == .lineBreak || events.isEmpty)
    if inFence { events.append(.spans([fenceSpan(opening: false)])) }
    return events
  }

  // MARK: - Lines

  private mutating func completeLine() -> [MarkdownLayoutEvent] {
    let line = String(pending)
    let lineBase = base
    let started = contentStarted
    pending = []
    base = nil
    contentStarted = false
    held = false

    if inFence {
      if !started, isClosingFence(line) {
        inFence = false
        return [.spans([fenceSpan(opening: false)]), .lineBreak]
      }
      let events = codeEvents(line) + [.lineBreak]
      codeColumn = 0
      return events
    }
    if let lineBase {
      return endContent(line, base: lineBase, started: started) + [.lineBreak]
    }

    if MarkdownTable.isCandidateLine(line) {
      table.append(line)
      return taskSummary()
    }
    return flushTable() + finishLine(line, terminated: true)
  }

  private mutating func finishLine(_ line: String, terminated: Bool) -> [MarkdownLayoutEvent] {
    let chars = Array(line)
    let end: [MarkdownLayoutEvent] = terminated ? [.lineBreak] : []
    let analysis = MarkdownLineClassifier.analyze(chars, complete: true)
    if case .decided(let kind, let start) = analysis, kind.isTask {
      return taskEvents(String(chars[start...]), base: kind) + end
    }
    let summary = taskSummary()
    switch analysis {
    case .blank:
      return summary + end
    case .rule:
      return summary + [.spans([ruleSpan()])] + end
    case .fence(let language):
      inFence = true
      codeColumn = 0
      return summary + [.spans([fenceSpan(opening: true, language: language)]), .lineBreak]
    case .decided(let lineBase, let contentStart):
      let text = String(chars[contentStart...])
      return summary + markerEvents(lineBase) + endContent(text, base: lineBase, started: false) + end
    case .needMore, .hold:
      return summary + contentEvents(line, base: .paragraph, started: false) + end
    }
  }

  private mutating func advancePartial() -> [MarkdownLayoutEvent] {
    if inFence { return advanceCode() }
    if held { return [] }
    var events: [MarkdownLayoutEvent] = []
    if base == nil {
      switch MarkdownLineClassifier.analyze(pending, complete: false) {
      case .needMore:
        return []
      case .hold:
        held = true
        return []
      case .decided(let lineBase, let contentStart):
        if lineBase.isTask {
          held = true
          return []
        }
        events += flushTable()
        events += taskSummary()
        base = lineBase
        events += markerEvents(lineBase)
        pending.removeFirst(contentStart)
      case .blank, .rule, .fence:
        return []
      }
    }
    guard let lineBase = base else { return events }
    if !contentStarted, lineBase.trimsLeadingContent {
      pending.removeFirst(pending.prefix(while: { $0 == " " || $0 == "\t" }).count)
    }
    guard !pending.isEmpty else { return events }
    let length = MarkdownInlineParser.streamableLength(of: String(pending))
    guard length > 0 else { return events }
    let piece = String(pending[..<length])
    pending.removeFirst(length)
    // Keep only a short candidate label, never hold up streaming prose.
    if options.meters != .off, meterPrefix.utf8.count <= 160 {
      meterPrefix += piece.prefix(161)
    }
    events += contentEvents(piece, base: lineBase, started: true)
    contentStarted = true
    return events
  }

  private mutating func advanceCode() -> [MarkdownLayoutEvent] {
    if !contentStarted {
      let trimmed = pending.drop(while: { $0 == " " || $0 == "\t" })
      // Spaces or backticks alone may still turn into the closing fence.
      if trimmed.isEmpty || trimmed.allSatisfy({ $0 == "`" }) || trimmed.starts(with: "```") {
        return []
      }
    }
    let text = String(pending)
    pending = []
    guard !text.isEmpty else { return [] }
    contentStarted = true
    return codeEvents(text)
  }

  private mutating func flushTable() -> [MarkdownLayoutEvent] {
    guard !table.isEmpty else { return [] }
    let lines = table
    table = []
    if let parsed = MarkdownTable.parse(lines) {
      hasWidthDependentOutput = true
      let laidOut = MarkdownTableLayout.lines(
        for: parsed,
        width: options.width,
        unicode: options.unicode,
        linkDestinations: options.linkDestinations,
        borders: options.tableBorders, meters: options.meters, meterStyle: options.meterStyle)
      return laidOut.flatMap { [.spans($0), .lineBreak] }
    }
    var events: [MarkdownLayoutEvent] = []
    for line in lines { events += finishLine(line, terminated: true) }
    return events
  }

  // MARK: - Pieces

  private func isClosingFence(_ line: String) -> Bool {
    line.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("```")
  }

  private mutating func fenceSpan(opening: Bool, language: String = "") -> MarkdownSpan {
    hasWidthDependentOutput = true
    let width = max(4, options.width)
    let horizontal = options.unicode ? "─" : "-"
    var text = (options.unicode ? (opening ? "┌" : "└") : "+") + horizontal
    if !language.isEmpty {
      var label = ""
      var columns = 0
      for char in language {
        let cells = MarkdownDisplayWidth.width(of: char)
        guard columns + cells <= width - 5 else { break }
        label.append(char)
        columns += cells
      }
      if !label.isEmpty { text += " " + label + " " }
    }
    text += String(repeating: horizontal, count: width - MarkdownDisplayWidth.width(of: text) - 1)
    text += options.unicode ? (opening ? "┐" : "┘") : "+"
    return MarkdownSpan(text, role: .fence)
  }

  /// Keep code rows free of decorations so selecting them copies only the code.
  private mutating func codeEvents(_ text: String) -> [MarkdownLayoutEvent] {
    var events: [MarkdownLayoutEvent] = []
    var piece = ""
    for char in text {
      if char == "\t" {
        if !piece.isEmpty { events.append(.spans([MarkdownSpan(piece, role: .code)])) }
        piece = ""
        events += codeEvents(String(repeating: " ", count: 8 - codeColumn % 8))
        continue
      }
      let cells = MarkdownDisplayWidth.width(of: char)
      if options.wrapCode, codeColumn > 0, codeColumn + cells > max(4, options.width) {
        if !piece.isEmpty { events.append(.spans([MarkdownSpan(piece, role: .code)])) }
        events.append(.lineBreak)
        piece = ""
        codeColumn = 0
      }
      piece.append(char)
      codeColumn += cells
    }
    if !piece.isEmpty { events.append(.spans([MarkdownSpan(piece, role: .code)])) }
    return events
  }

  private mutating func ruleSpan() -> MarkdownSpan {
    hasWidthDependentOutput = true
    return MarkdownSpan(
      String(repeating: options.unicode ? "─" : "-", count: max(3, options.width)), role: .rule)
  }

  private func markerEvents(_ base: MarkdownLineBase) -> [MarkdownLayoutEvent] {
    switch base {
    case .paragraph, .heading:
      return []
    case .quote:
      return [.spans([MarkdownSpan(options.unicode ? "│ " : "| ", role: .quote)])]
    case .bullet(let indent):
      let glyph: String
      if options.unicode {
        glyph = indent == 0 ? "•" : indent == 1 ? "◦" : "▪"
      } else {
        glyph = indent == 0 ? "-" : indent == 1 ? "*" : "+"
      }
      return [.spans([MarkdownSpan(indentation(indent) + glyph + " ", role: .listMarker)])]
    case .ordered(let indent, let label):
      return [.spans([MarkdownSpan(indentation(indent) + label + " ", role: .listMarker)])]
    case .task(let indent, let checked):
      let box = options.taskMarker(checked: checked)
      return [
        .spans([MarkdownSpan(indentation(indent) + box + " ", role: .taskMarker(checked: checked))])
      ]
    case .numberedTask(let indent, let label, let checked):
      let number = String(label.dropLast())
      let padding = String(repeating: " ", count: max(0, 2 - number.count))
      return [.spans([
        MarkdownSpan(indentation(indent) + padding + number + "  ", role: .listMarker),
        MarkdownSpan(options.taskMarker(checked: checked) + " ", role: .taskMarker(checked: checked)),
      ])]
    case .footnote(let key):
      return [.spans([MarkdownSpan("[^\(key)] ", role: .footnoteLabel)])]
    }
  }

  private func indentation(_ level: Int) -> String {
    String(repeating: " ", count: 2 * level)
  }

  private mutating func taskEvents(_ text: String, base: MarkdownLineBase) -> [MarkdownLayoutEvent] {
    hasWidthDependentOutput = true
    if options.meters != .off {
      tasks += 1
      switch base {
      case .task(_, true), .numberedTask(_, _, true): completed += 1
      default: break
      }
    }
    let marker = markerEvents(base)
    guard case .spans(let prefix)? = marker.first else { return marker }
    let indent = MarkdownDisplayWidth.width(of: prefix)
    let width = options.width - indent
    guard width >= 2 else { return marker + contentEvents(text, base: base, started: false) }
    let spans = MarkdownSpan.spans(
      for: MarkdownInlineParser.runs(from: text), role: .body, linkDestinations: options.linkDestinations)
    let continuation = MarkdownSpan(String(repeating: " ", count: indent))
    var events: [MarkdownLayoutEvent] = []
    for (index, row) in MarkdownTableLayout.wrap(spans, width: width).enumerated() {
      if index > 0 { events.append(.lineBreak) }
      events.append(.spans((index == 0 ? prefix : [continuation]) + row))
    }
    return events
  }

  private mutating func endContent(_ text: String, base: MarkdownLineBase, started: Bool)
    -> [MarkdownLayoutEvent]
  {
    defer { meterPrefix = "" }
    var events = contentEvents(text, base: base, started: started)
    guard options.meters != .off, meterPrefix.utf8.count + text.utf8.count <= 160 else { return events }
    let field = (meterPrefix + text).trimmingCharacters(in: .whitespaces)
    guard let fraction = MarkdownMeter.field(field, base: base) else { return events }
    let prefix = markerEvents(base).reduce(0) { count, event in
      if case .spans(let spans) = event { return count + MarkdownDisplayWidth.width(of: spans) }
      return count
    }
    hasWidthDependentOutput = true
    let used = prefix + MarkdownDisplayWidth.width(of: meterPrefix + text)
    let cells = options.meters.width(available: options.width - used - 2,
      preferred: options.meterStyle == .compact ? 8 : 16)
    guard cells > 0 else { return events }
    let style = options.unicode ? options.meterStyle : .ascii
    let gap = max(2, min(24, options.width - cells) - used)
    events.append(.spans([MarkdownSpan(String(repeating: " ", count: gap) + style.bar(fraction, width: cells), role: .meter)]))
    return events
  }

  private mutating func taskSummary(afterNewline: Bool = true) -> [MarkdownLayoutEvent] {
    defer { tasks = 0; completed = 0 }
    guard tasks >= 2 else { return [] }
    let label = "  \(completed)/\(tasks) completed"
    let cells = options.meters.width(available: options.width - label.count,
      preferred: options.meterStyle == .compact ? 8 : 16)
    guard cells > 0 else { return [] }
    let style = options.unicode ? options.meterStyle : .ascii
    let bar = style.bar(Double(completed) / Double(tasks), width: cells)
    let summary = MarkdownLayoutEvent.spans([MarkdownSpan(bar, role: .meter), MarkdownSpan(label)])
    return afterNewline ? [summary, .lineBreak] : [.lineBreak, summary]
  }

  private func contentEvents(
    _ text: String,
    base: MarkdownLineBase,
    started: Bool
  ) -> [MarkdownLayoutEvent] {
    var content = Substring(text)
    if !started, base.trimsLeadingContent {
      content = content.drop(while: { $0 == " " || $0 == "\t" })
    }
    guard !content.isEmpty else { return [] }
    let role: MarkdownTextRole
    switch base {
    case .heading(let level): role = .heading(level)
    case .quote: role = .quote
    default: role = .body
    }
    let spans = MarkdownSpan.spans(
      for: MarkdownInlineParser.runs(from: String(content)),
      role: role,
      linkDestinations: options.linkDestinations)
    return MarkdownSpan.events(for: spans)
  }
}
