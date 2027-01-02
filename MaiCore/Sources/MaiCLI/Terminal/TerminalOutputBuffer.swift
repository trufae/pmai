import Foundation
import MaiCore
import MaiMarkdown

/// The visible terminal transcript, independent of model context and input history.
/// Logical lines retain styling and are wrapped again when the window changes size.
/// Only SGR styling is replayed: output cannot move the cursor into the fixed footer.
struct TerminalOutputBuffer {
  struct Version: Equatable {
    var identity: UUID
    var revision: UInt64
  }
  var contentVersion: Version { Version(identity: identity, revision: revision) }
  private let identity = UUID()
  private var revision: UInt64 = 0
  private var projection: (identity: UUID, revision: UInt64, selection: TerminalOutputSelection)?
  private struct Glyph {
    var text: String
    var style: String
    var width: Int {
      if text.utf8.count == 1 { return 1 }
      return TerminalLineEditor.displayWidth(of: text)
    }
  }

  /// Store text once per style run, rather than two Strings per character.
  /// Glyphs are transient while wrapping; cursor edits split only the affected run.
  private struct Glyphs: Sequence, ExpressibleByArrayLiteral {
    private struct Run {
      var text: String
      var style: String
      var count: Int
    }
    private var runs: [Run] = []
    private(set) var count = 0
    var isEmpty: Bool { count == 0 }
    var endsWithASCII: Bool { runs.last?.text.utf8.last.map { $0 < 128 } ?? false }
    var text: String { runs.map(\.text).joined() }
    var singleASCIIRun: (text: String, style: String)? {
      guard runs.count == 1, let run = runs.first, run.text.utf8.count == run.count else { return nil }
      return (run.text, run.style)
    }

    init(arrayLiteral elements: Glyph...) {
      self.init(elements)
    }

    init(_ elements: some Sequence<Glyph>) {
      // A clipped/edited sequence may contain intentionally separate combining
      // characters. Keep those boundaries when rebuilding a short preview.
      runs = elements.map { Run(text: $0.text, style: $0.style, count: 1) }
      count = runs.count
    }

    struct Iterator: IteratorProtocol {
      private let runs: [Run]
      private var run = 0
      private var text: String.Iterator?

      fileprivate init(_ glyphs: Glyphs) { runs = glyphs.runs }

      mutating func next() -> Glyph? {
        while run < runs.count {
          if text == nil { text = runs[run].text.makeIterator() }
          if let character = text?.next() {
            return Glyph(text: String(character), style: runs[run].style)
          }
          run += 1
          text = nil
        }
        return nil
      }
    }

    func makeIterator() -> Iterator { Iterator(self) }

    private func location(_ index: Int) -> (run: Int, index: String.Index) {
      precondition(index >= 0 && index < count)
      if index == count - 1 {
        let last = runs.count - 1
        return (last, runs[last].text.index(before: runs[last].text.endIndex))
      }
      var offset = index
      for (run, value) in runs.enumerated() {
        if offset < value.count {
          return (run, value.text.index(value.text.startIndex, offsetBy: offset))
        }
        offset -= value.count
      }
      preconditionFailure("Invalid glyph index")
    }

    subscript(index: Int) -> Glyph {
      get {
        let position = location(index)
        return Glyph(text: String(runs[position.run].text[position.index]),
          style: runs[position.run].style)
      }
      set {
        let position = location(index)
        let end = runs[position.run].text.index(after: position.index)
        let old = runs[position.run]
        let prefix = String(old.text[..<position.index])
        let suffix = String(old.text[end...])
        var replacement: [Run] = []
        if !prefix.isEmpty {
          replacement.append(Run(text: prefix, style: old.style, count: prefix.count))
        }
        replacement.append(Run(text: newValue.text, style: newValue.style, count: 1))
        if !suffix.isEmpty {
          replacement.append(Run(text: suffix, style: old.style, count: suffix.count))
        }
        // Preserve grapheme boundaries at the cursor, even if replacement text
        // could combine with its neighbours when concatenated into one String.
        runs.replaceSubrange(position.run...position.run, with: replacement)
      }
    }

    mutating func append(_ glyph: Glyph) {
      append(glyph.text, style: glyph.style, count: 1)
    }

    mutating func append(_ text: String, style: String, count: Int) {
      if runs.last?.style == style {
        runs[runs.count - 1].text += text
        runs[runs.count - 1].count += count
      } else {
        runs.append(Run(text: text, style: style, count: count))
      }
      self.count += count
    }

    mutating func removeSubrange(_ range: PartialRangeFrom<Int>) {
      guard range.lowerBound < count else { return }
      let position = location(range.lowerBound)
      let prefix = String(runs[position.run].text[..<position.index])
      runs.removeSubrange((position.run + 1)...)
      if prefix.isEmpty { runs.removeLast() }
      else {
        runs[position.run].text = prefix
        runs[position.run].count = prefix.count
      }
      count = range.lowerBound
    }
  }

  fileprivate struct Position: Equatable {
    var line: Int
    var glyph: Int
    var isActivityFooter = false
  }

  struct Row: Equatable {
    fileprivate var position: Position
    var text: String
    /// Spaces omitted before the next row. Zero joins a split word, nil ends a line.
    var wrapSpaces: Int?
    /// Exclude background fill and message borders from the copied text.
    var contentCells = 0..<Int.max
    fileprivate var toolGroupHeader: Int?
    fileprivate var disclosure: [Int]?

    static func placeholder(_ text: String = "") -> Row {
      Row(position: Position(line: 0, glyph: 0), text: text)
    }
  }

  private struct ActivityFrame {
    var end: Int
    // A named disclosure owns its content, even between two tool calls.
    var title: String?
    var lastThought: Int?
    var hasWork = false
    var expanded: Bool?
    var isExpanded: Bool { expanded ?? hasWork }
  }

  /// The part of an expanded block that can scroll underneath its disclosures.
  private struct BlockViewport {
    let body: Range<Int>
    let leadingRows: Int
    let height: Int
    var toolMembers: [Int] = []

    var first: Int { body.lowerBound - leadingRows }
  }

  private struct Line {
    var glyphs: Glyphs = []
    var cachedWidth = 0
    var rows: [Row] = []
    var discarded = false
    var activityStart: Int?
  }

  private struct ReplyBlock {
    var source = ""
    var output = TerminalOutputBuffer()
    var renderer: MarkdownTerminalRenderer?
    var width = 0
    var finished = false
    var toggled: Set<[Int]> = []
    var headers: [Int: [Int]] = [:]
    var rating: MessageRating?

    mutating func append(_ text: String) {
      source += text
      // Unseen conversations are laid out from source when first painted.
      guard width > 0 else { return }
      output.append(renderer?.feed(text) ?? text)
    }

    mutating func configure(
      _ template: MarkdownTerminalRenderer?, width: Int, colors: ConfiguredTerminalUI?
    ) {
      if self.width > 0, headers.isEmpty, renderer?.hasWidthDependentOutput != true {
        // The output buffer can rewrap plain replies and rendered Markdown prose.
        // Pending Markdown still needs the new width before it emits a table or fence.
        self.width = width
        renderer?.options.width = width
        return
      }
      renderer = template.map {
        var options = $0.options
        options.width = width
        return MarkdownTerminalRenderer(theme: $0.theme, options: options)
      }
      self.width = width
      output = TerminalOutputBuffer()
      output.configureColors(colors)
      headers.removeAll()
      if finished, let renderer, let parts = MarkdownDetails.split(source) {
        render(parts, path: [], with: renderer)
      } else {
        output.append(renderer?.feed(source) ?? source)
        if finished { output.append(renderer?.flush() ?? "") }
      }
      if let rating { output.append("\n" + rating.emoji) }
    }

    // Paths stay stable when a sibling opens or the terminal rewraps.
    private mutating func render(_ parts: [MarkdownDetails.Part], path: [Int], with renderer: MarkdownTerminalRenderer) {
      for (index, part) in parts.enumerated() {
        if index > 0 { output.append("\n") }
        switch part {
        case .markdown(let text):
          output.append(renderer.render(text))
        case .details(let details):
          let key = path + [index]
          let expanded = details.open != toggled.contains(key)
          headers[output.lines.count - 1] = key
          let arrow = renderer.options.unicode ? (expanded ? "▾ " : "▸ ") : (expanded ? "[-] " : "[+] ")
          output.append(renderer.render(arrow + details.summary))
          if expanded && !details.body.isEmpty {
            output.append("\n")
            render(MarkdownDetails.split(details.body) ?? [.markdown(details.body)], path: key, with: renderer)
          }
        }
      }
    }
  }

  private var lines = [Line()]
  private let framesActivity: Bool
  private var activityFrames: [Int: ActivityFrame] = [:]
  // Keep exact wrapped-row counts without rewalking old text on each streamed delta.
  private var rowCounts: [Int] = []
  /// Prefix counts support navigation without flattening the retained transcript.
  private var rowOffsets = [0]
  private var rowCountWidth = 0
  private var totalRowCount = 0
  private var dirtyRowCounts: Set<Int> = []
  private var overflowMeasurement: (columns: Int, height: Int, overflows: Bool, throughLine: Int)?
  /// Reasoning and reply blocks each occupy one logical line. Their source
  /// survives changes to visibility and Markdown rendering.
  private var thinkingBlocks: [Int: TerminalOutputBuffer] = [:]
  private var activeThinking: Set<Int> = []
  private var thinkingDisplay: ThinkingDisplay = .full
  private var replyBlocks: [Int: ReplyBlock] = [:]
  private var userBlocks: [Int: (prompt: String, text: String, command: Bool)] = [:]
  private var retainedBlocks: [Int: TerminalOutputBuffer] = [:]
  private var queuedBlocks: [String: (index: Int, label: String)] = [:]
  private var toolBlocks: [Int: TerminalToolBlock] = [:]
  private var toolGroupStarts: [Int: Int] = [:]
  private var toolGroupEnds: [Int: Int] = [:]
  private var toolGroupMembers: [Int: [Int]] = [:]
  private var toolGroupSummaries: [Int: TerminalToolGroupSummary] = [:]
  private var expandedToolGroups: Set<Int> = []
  private var revealToolGroupEnd: Int?
  private var blockViewport: BlockViewport?
  private var paintedTop: Position?
  private var runningTools: Set<Int> = []
  private var groupTools = false
  private var visibleRows: [Row] = []
  private var tools = ConfiguredTerminalUI().tools
  private var toolCalls = ConfiguredTerminalUI().toolCalls
  private var markdownRenderer: MarkdownTerminalRenderer?
  private var colors: ConfiguredTerminalUI?
  private var wrap: TerminalWrapMode = .char
  private var fillsLineBackgrounds = false
  /// Tool preview rows were already clipped to the draw width, so wrapping
  /// them again would only split them a second time.
  private var clippedPreviewStart: Int?
  private var highlight = ""
  static let highlightStyle = "\u{1B}[0;30;47m"
  private var cursor = 0
  private var style = ""
  private var escape = ""
  private var top: Position?
  private var selection: TerminalOutputSelection = .all
  private var excludedSelection: TerminalOutputSelection?
  private static let reset = "\u{1B}[0m"

  init(framesActivity: Bool = false) {
    self.framesActivity = framesActivity
  }

  var isFollowing: Bool { top == nil }

  func shellCaret(in rows: [Row]) -> (row: Int, column: Int)? {
    guard isFollowing, let last = lines.last,
      let row = rows.lastIndex(where: { $0.position.line == lines.count - 1 && $0.position.glyph <= cursor })
    else { return nil }
    let start = rows[row].position.glyph
    let column = last.glyphs.prefix(cursor).dropFirst(start).reduce(0) { $0 + $1.width }
    return (row, column)
  }
  var isAtBeginning: Bool { top?.line == 0 && top?.glyph == 0 }
  var logicalLineCount: Int { lines.count }
  /// The last painted top row also pins a viewport that was following the tail.
  var viewportAnchor: (line: Int, glyph: Int)? {
    (top ?? paintedTop).map { ($0.line, $0.glyph) }
  }
  var readingAnchor: (line: Int, glyph: Int)? { top.map { ($0.line, $0.glyph) } }
  mutating func restoreAnchor(line: Int, glyph: Int) {
    top = Position(line: min(max(0, line), lines.count - 1), glyph: max(0, glyph))
  }

  mutating func follow() { top = nil }

  /// Share retained blocks while keeping this pane's own scroll anchor.
  mutating func updateView(from source: TerminalOutputBuffer, selection: TerminalOutputSelection) {
    if let projection, projection.identity == source.identity,
      projection.revision == source.revision, projection.selection == selection { return }
    let anchor = top
    if selection == .iconlog {
      var output = TerminalOutputBuffer()
      let icons = source.toolBlocks.keys.sorted().compactMap { index in
        source.toolBlocks[index]?.call.map { ToolIcon.emoji(for: $0.name) }
      }.joined()
      if !icons.isEmpty { output.append(icons) }
      self = output
      top = anchor
      projection = (source.identity, source.revision, selection)
      return
    }
    self = source
    top = anchor.flatMap { $0.line < lines.count ? $0 : nil }
    if tools == .icons && self.selection != selection {
      for index in toolBlocks.keys { invalidateLine(index) }
    }
    self.selection = selection
    if selection != source.selection {
      toolGroupMembers = [:]
      for index in lines.indices { invalidateLine(index) }
    }
    configureExcluding(nil)
    if selection != .all { configureToolGroups(false) }
    if selection == .thinking { configureThinking(.full) }
    if case .tools = selection, tools.isTransient { configureTools(.all) }
    // Preserve this pane's layout caches and anchor until the source changes.
    projection = (source.identity, source.revision, selection)
  }

  mutating func clear() {
    revision &+= 1
    projection = nil
    lines = [Line()]
    activityFrames.removeAll()
    rowCounts = []
    rowOffsets = [0]
    totalRowCount = 0
    dirtyRowCounts = []
    overflowMeasurement = nil
    thinkingBlocks.removeAll()
    activeThinking.removeAll()
    replyBlocks.removeAll()
    userBlocks.removeAll()
    retainedBlocks.removeAll()
    queuedBlocks.removeAll()
    toolBlocks.removeAll()
    toolGroupStarts.removeAll()
    toolGroupEnds.removeAll()
    toolGroupMembers.removeAll()
    toolGroupSummaries.removeAll()
    expandedToolGroups.removeAll()
    revealToolGroupEnd = nil
    blockViewport = nil
    paintedTop = nil
    runningTools.removeAll()
    visibleRows.removeAll()
    cursor = 0
    style = ""
    escape = ""
    top = nil
  }

  mutating func configureColors(_ ui: ConfiguredTerminalUI?) {
    guard colors != ui else { return }
    colors = ui
    for index in lines.indices { invalidateLine(index) }
    let muted = thinkingColors
    for index in thinkingBlocks.keys { thinkingBlocks[index]?.configureColors(muted) }
    for index in replyBlocks.keys {
      let theme = isActivityReply(index) ? muted : ui
      replyBlocks[index]?.output.configureColors(theme)
    }
  }

  private func isActivityReply(_ index: Int) -> Bool {
    guard let start = lines[index].activityStart else { return false }
    return activityFrames[start]?.title == nil
  }

  private var thinkingColors: ConfiguredTerminalUI? {
    var theme = colors
    theme?.foreground = colors?.thinkingForeground ?? ""
    return theme
  }

  mutating func configureWrap(_ mode: TerminalWrapMode) {
    guard wrap != mode else { return }
    wrap = mode
    for index in lines.indices { invalidateLine(index) }
  }

  mutating func configureThinking(_ display: ThinkingDisplay) {
    guard display != thinkingDisplay else { return }
    let bridged = groupsAcrossThinking
    thinkingDisplay = display
    if bridged != groupsAcrossThinking { rebuildToolGroups() }
    for index in thinkingBlocks.keys { invalidateLine(index) }
    // With tools in a separate pane, reasoning may be the only visible content.
    if excludedSelection != nil {
      for (start, frame) in activityFrames {
        invalidateLine(start)
        invalidateLine(frame.end)
      }
    }
  }

  /// Keep the source intact so closing a dedicated view restores its blocks.
  mutating func configureExcluding(_ selection: TerminalOutputSelection?) {
    guard excludedSelection != selection else { return }
    let bridged = groupsAcrossThinking
    excludedSelection = selection
    if bridged != groupsAcrossThinking { rebuildToolGroups() }
    toolGroupMembers = [:]
    toolGroupSummaries = [:]
    for index in thinkingBlocks.keys { invalidateLine(index) }
    for index in toolBlocks.keys { invalidateLine(index) }
    for index in activityFrames.keys { invalidateLine(index) }
  }

  private func isExcluded(_ index: Int) -> Bool {
    switch excludedSelection {
    case .thinking: return thinkingBlocks[index] != nil
    case .iconlog: return toolBlocks[index] != nil
    case .tools(let name):
      return toolBlocks[index].map { name == nil || $0.call?.name == name } ?? false
    default: return false
    }
  }

  @discardableResult
  mutating func appendThinking(_ text: String, to block: Int? = nil) -> Int {
    let index: Int
    if let block {
      index = block
    } else {
      if !lines[lines.count - 1].glyphs.isEmpty { append("\n") }
      index = lines.count - 1
      var buffer = TerminalOutputBuffer()
      buffer.configureColors(thinkingColors)
      thinkingBlocks[index] = buffer
      activeThinking.insert(index)
      lines.append(Line())
      cursor = 0
      addActivity(at: index, thinking: true)
    }
    thinkingBlocks[index]?.append(text)
    invalidateLine(index)
    return index
  }

  private var thoughtLines: ArraySlice<String> {
    let text = lines.map { $0.glyphs.text }
    guard let first = text.firstIndex(where: { !$0.isEmpty }),
      let last = text.lastIndex(where: { !$0.isEmpty }) else { return [] }
    return text[first...last]
  }

  mutating func finishThinking(_ block: Int) {
    activeThinking.remove(block)
    // Compare complete passages before wrapping. An echo can arrive in the
    // same stream or in a second block with no intervening call or reply.
    if let passage = thinkingBlocks[block]?.thoughtLines, !passage.isEmpty {
      let middle = passage.startIndex + passage.count / 2
      if passage.count > 1, passage.count.isMultiple(of: 2) || passage[middle].isEmpty,
        passage[..<middle].elementsEqual(passage.suffix(passage.count / 2))
      {
        thinkingBlocks[block]?.lines.removeSubrange(middle..<passage.endIndex)
      }
      if let previous = thinkingBlocks[block - 1], previous.thoughtLines == thinkingBlocks[block]?.thoughtLines {
        lines[block - 1].discarded = true
        invalidateLine(block - 1)
      }
    }
    invalidateLine(block)
    if let start = lines[block].activityStart, let frame = activityFrames[start] {
      if let previous = frame.lastThought { invalidateLine(previous) }
      activityFrames[start]?.lastThought = block
      if start != block { invalidateLine(start) }
      if frame.end != block { invalidateLine(frame.end) }
    }
  }

  /// Consecutive activity shares a disclosure. A streamed reply can become
  /// activity once a tool call or another model turn follows it.
  private mutating func addActivity(at index: Int, thinking: Bool = false) {
    guard framesActivity, lines[index].activityStart == nil else { return }
    let previous = index > 0 ? lines[index - 1].activityStart : nil
    let start = previous.flatMap { activityFrames[$0]?.title == nil ? $0 : nil } ?? index
    var frame = activityFrames[start] ?? ActivityFrame(end: index)
    // The previous last line loses its bottom border as the frame grows.
    if frame.end != start { invalidateLine(frame.end) }
    frame.end = index
    frame.hasWork = frame.hasWork || !thinking
    if activityFrames[index + 1]?.title == nil, let next = activityFrames.removeValue(forKey: index + 1) {
      if let latest = next.lastThought {
        if let previous = frame.lastThought { invalidateLine(previous) }
        frame.lastThought = latest
      }
      frame.end = next.end
      frame.hasWork = frame.hasWork || next.hasWork
      frame.expanded = frame.expanded ?? next.expanded
    }
    activityFrames[start] = frame
    for member in index...frame.end {
      lines[member].activityStart = start
      invalidateLine(member)
    }
    if start != index { invalidateLine(start) }
  }

  /// Keep an independent disclosure in the transcript. Markdown replies
  /// reflow at the pane width. Status lines retain their own styling.
  mutating func appendDisclosure(title: String, text: String, markdown: Bool) {
    let index: Int
    if markdown {
      index = appendReply(text)
      finishReply(index)
    } else {
      var body = TerminalOutputBuffer()
      body.append(text)
      index = retain(body)
    }
    lines[index].activityStart = index
    activityFrames[index] = ActivityFrame(end: index, title: title, hasWork: true)
    invalidateLine(index)
  }

  mutating func markReplyActivity(_ block: Int) {
    guard framesActivity, let reply = replyBlocks[block], !reply.source.isEmpty,
      lines[block].activityStart == nil else { return }
    replyBlocks[block]?.width = 0
    addActivity(at: block)
  }

  /// The header uses the first glyph position, ahead of any content on the same line.
  func activityHeader(at row: Int) -> Int? {
    guard selection == .all, visibleRows.indices.contains(row) else { return nil }
    let position = visibleRows[row].position
    guard position.glyph == 0, let frame = activityFrames[position.line] else { return nil }
    return tools == .icons && frame.title == nil ? nil : position.line
  }

  mutating func toggleActivityFrame(row: Int) -> Bool {
    guard let start = activityHeader(at: row) else { return false }
    pinViewport(activity: start)
    return toggleActivityFrame(start: start)
  }

  mutating func toggleActivityFrame(start: Int) -> Bool {
    guard let frame = activityFrames[start] else { return false }
    if frame.isExpanded, let top, lines[top.line].activityStart == start {
      self.top = Position(line: start, glyph: 0)
    }
    activityFrames[start]?.expanded = !frame.isExpanded
    for index in start...frame.end { invalidateLine(index) }
    return true
  }

  mutating func pinViewport(activity start: Int? = nil) {
    if let start, activityHeader(at: 0) == start {
      top = visibleRows.first?.position
    } else if top == nil { top = paintedTop }
  }

  mutating func configureMarkdown(_ renderer: MarkdownTerminalRenderer?) {
    markdownRenderer = renderer
    // Let this buffer wrap fenced code so Ctrl+C can distinguish wraps from newlines.
    markdownRenderer?.options.wrapCode = false
    for index in thinkingBlocks.keys { invalidateLine(index) }
    for index in userBlocks.keys { invalidateLine(index) }
    for (index, tool) in toolBlocks where tool.call?.name == MaiTodoTools.listName {
      invalidateLine(index)
    }
    for index in replyBlocks.keys {
      replyBlocks[index]?.width = 0
      invalidateLine(index)
    }
  }

  mutating func configureTools(_ display: ToolResultDisplay) {
    guard tools != display else { return }
    let bridged = groupsAcrossThinking
    tools = display
    // A compact activity can also contain reasoning and interim replies.
    for index in lines.indices where lines[index].activityStart != nil || toolBlocks[index] != nil {
      invalidateLine(index)
    }
    if bridged != groupsAcrossThinking { rebuildToolGroups() }
  }

  mutating func configureToolCalls(_ display: ToolCallDisplay) {
    guard toolCalls != display else { return }
    toolCalls = display
    for index in toolBlocks.keys { invalidateLine(index) }
  }

  mutating func configureToolGroups(_ enabled: Bool) {
    guard groupTools != enabled else { return }
    let bridged = groupsAcrossThinking
    groupTools = enabled
    if enabled { expandedToolGroups.removeAll() }
    if bridged != groupsAcrossThinking { rebuildToolGroups() }
    for index in toolBlocks.keys { invalidateLine(index) }
  }

  private var groupsAcrossThinking: Bool {
    groupTools && tools != .icons && (thinkingDisplay == .status || excludedSelection == .thinking)
  }

  private mutating func extendToolGroup(to index: Int, prefix: String) {
    var previous = index - 1
    if groupsAcrossThinking {
      while thinkingBlocks[previous] != nil { previous -= 1 }
    }
    let start = toolBlocks[previous]?.prefix == prefix ? toolGroupStarts[previous] ?? index : index
    toolGroupStarts[index] = start
    toolGroupEnds[start] = index + 1
    toolGroupMembers[start] = nil
  }

  private mutating func rebuildToolGroups() {
    toolGroupStarts.removeAll()
    toolGroupEnds.removeAll()
    toolGroupMembers.removeAll()
    toolGroupSummaries.removeAll()
    for index in toolBlocks.keys.sorted() {
      extendToolGroup(to: index, prefix: toolBlocks[index]!.prefix)
      invalidateLine(index)
    }
    expandedToolGroups.formIntersection(toolGroupEnds.keys)
  }

  func workingRow(width: Int) -> Row {
    var label = "working..."
    if tools == .live, let index = runningTools.max(), let call = toolBlocks[index]?.call {
      label = call.displayPurpose ?? String(ToolCallPreview.render(call, display: .truncate).dropFirst(2))
    }
    let text = TerminalToolBlock.truncatedCall(TerminalListPicker.singleLine(label), width: width)
    let style = TerminalThemeStyle.resolve(TerminalThemeStyle.thinkingForeground.marker, ui: colors)
    return .placeholder(style + "\u{1B}[3m" + text + Self.reset)
  }

  var hasRunningToolSummary: Bool {
    guard !tools.isTransient, tools != .icons else { return false }
    return runningTools.contains { index in
      groupTools || lines[index].activityStart.flatMap { activityFrames[$0] }?.isExpanded == false
    }
  }

  mutating func refreshToolGroupTimes() {
    for start in Set(runningTools.compactMap { lines[$0].activityStart }) where activityFrames[start]?.isExpanded == false {
      invalidateLine(start)
    }
    guard groupTools else { return }
    for start in Set(runningTools.compactMap { toolGroupStarts[$0] }) {
      invalidateToolGroup(containing: start)
    }
  }

  private mutating func groupMembers(start: Int, end: Int) -> [Int] {
    if let members = toolGroupMembers[start] { return members }
    let members = (start..<end).filter {
      guard toolBlocks[$0] != nil, !isExcluded($0) else { return false }
      if case .tools(let name) = selection { return name == nil || toolBlocks[$0]?.call?.name == name }
      return true
    }
    toolGroupMembers[start] = members
    return members
  }

  private mutating func invalidateToolGroup(containing index: Int) {
    guard let start = toolGroupStarts[index], let end = toolGroupEnds[start] else { return }
    toolGroupSummaries[start] = nil
    invalidateLine(start)
    if (selection != .all || isExcluded(start)),
      let header = groupMembers(start: start, end: end).first, header != start {
      invalidateLine(header)
    }
  }

  /// Hit-test the rows just painted, without laying out the entire transcript.
  mutating func toggleToolGroup(row: Int, showLatest: Bool = false) -> Bool {
    guard groupTools, tools != .icons, visibleRows.indices.contains(row) else { return false }
    guard let start = visibleRows[row].toolGroupHeader, let end = toolGroupEnds[start] else { return false }
    let members = groupMembers(start: start, end: end)
    pinViewport()
    if expandedToolGroups.insert(start).inserted {
      if showLatest { revealToolGroupEnd = start }
    } else {
      expandedToolGroups.remove(start)
      if let viewport = blockViewport, viewport.toolMembers.first == members.first {
        top = self.position(at: viewport.first, width: rowCountWidth)
      }
    }
    for index in members { invalidateLine(index) }
    return true
  }

  func toolCall(at row: Int) -> Int? {
    guard tools != .icons, visibleRows.indices.contains(row), activityHeader(at: row) == nil else { return nil }
    let hit = visibleRows[row]
    guard !hit.position.isActivityFooter, hit.toolGroupHeader == nil,
      toolBlocks[hit.position.line] != nil else { return nil }
    return hit.position.line
  }

  mutating func toggleToolCall(_ index: Int) {
    guard toolBlocks[index] != nil else { return }
    toolBlocks[index]?.isExpanded.toggle()
    invalidateLine(index)
  }

  @discardableResult
  mutating func appendTool(
    call: ToolCall?, result: ToolResult?, prefix: String = "", to block: Int? = nil
  ) -> Int {
    let index: Int
    if let block {
      index = block
    } else {
      if !lines[lines.count - 1].glyphs.isEmpty { append("\n") }
      index = lines.count - 1
      extendToolGroup(to: index, prefix: prefix)
      toolBlocks[index] = TerminalToolBlock(call: call, result: nil, prefix: prefix)
      runningTools.insert(index)
      lines.append(Line())
      cursor = 0
      addActivity(at: index)
    }
    if let call { toolBlocks[index]?.call = call }
    if let result {
      toolBlocks[index]?.result = result
      toolBlocks[index]?.timing.finishedAt = Date()
      runningTools.remove(index)
      if let start = lines[index].activityStart, start != index { invalidateLine(start) }
    }
    invalidateToolGroup(containing: index)
    invalidateLine(index)
    return index
  }

  /// Slash commands keep the chat bubble but drop its fill and ornament, so
  /// they read as plain, unadorned transcript lines.
  static func isCommand(_ text: String) -> Bool {
    text.trimmingCharacters(in: .whitespaces).hasPrefix("/")
  }

  @discardableResult
  mutating func appendUserMessage(_ text: String, prompt: String = "") -> Int {
    if !lines[lines.count - 1].glyphs.isEmpty { append("\n") }
    let index = lines.count - 1
    userBlocks[index] = (prompt, text, Self.isCommand(text))
    lines.append(Line())
    cursor = 0
    invalidateLine(index)
    return index
  }

  mutating func appendQueuedMessage(_ message: AgentMessage, label: String) {
    var preview = TerminalOutputBuffer()
    preview.append("\(label): \(message.text)")
    queuedBlocks[message.id] = (retain(preview), label)
  }

  mutating func updateQueuedMessage(_ message: AgentMessage) -> Bool {
    guard let block = queuedBlocks[message.id] else { return false }
    var preview = TerminalOutputBuffer()
    preview.append("\(block.label): \(message.text)")
    retain(preview, at: block.index)
    return true
  }

  @discardableResult
  mutating func discardQueuedMessages(where matches: (String) -> Bool) -> Bool {
    let removed = queuedBlocks.keys.filter(matches)
    for id in removed {
      let index = queuedBlocks.removeValue(forKey: id)!.index
      retainedBlocks[index] = nil
      // Keep logical line numbers stable for scroll anchors and other blocks.
      lines[index] = Line(discarded: true)
      invalidateLine(index)
    }
    return !removed.isEmpty
  }

  /// Classic terminals use the same layout as retained, resizable messages.
  static func userMessage(_ text: String, prompt: String = "", width: Int,
    colors: ConfiguredTerminalUI?, markdown: MarkdownTerminalRenderer? = nil) -> String
  {
    var buffer = TerminalOutputBuffer()
    buffer.configureColors(colors)
    buffer.configureMarkdown(markdown)
    buffer.appendUserMessage(text, prompt: prompt)
    return blockRows(&buffer, index: 0, width: max(1, width)).map(\.text).joined(separator: "\n")
  }

  @discardableResult
  mutating func appendReply(_ text: String, to block: Int? = nil) -> Int {
    let index: Int
    if let block {
      index = block
    } else {
      if !lines[lines.count - 1].glyphs.isEmpty { append("\n") }
      index = lines.count - 1
      replyBlocks[index] = ReplyBlock()
      lines.append(Line())
      cursor = 0
    }
    replyBlocks[index]?.append(text)
    invalidateLine(index)
    return index
  }

  mutating func finishReply(_ block: Int) {
    if var reply = replyBlocks.removeValue(forKey: block) {
      reply.output.append(reply.renderer?.flush() ?? "")
      reply.finished = true
      if reply.width > 0, reply.renderer != nil, MarkdownDetails.mayContainDetails(reply.source) {
        reply.width = 0
      }
      replyBlocks[block] = reply
    }
    invalidateLine(block)
  }

  mutating func toggleDetails(row: Int) -> Bool {
    guard visibleRows.indices.contains(row), let key = visibleRows[row].disclosure else { return false }
    let index = visibleRows[row].position.line
    pinViewport()
    if replyBlocks[index]?.toggled.remove(key) == nil { replyBlocks[index]?.toggled.insert(key) }
    replyBlocks[index]?.width = 0
    invalidateLine(index)
    return true
  }

  mutating func setReplyRating(_ rating: MessageRating, at block: Int) {
    guard replyBlocks[block]?.rating != rating else { return }
    replyBlocks[block]?.rating = rating
    replyBlocks[block]?.width = 0
    invalidateLine(block)
  }

  mutating func append(_ text: String) {
    guard !text.isEmpty else { return }
    // Ordinary provider text can be retained a line at a time. Controls and
    // Unicode still use the cursor/grapheme parser below, including deltas
    // that could extend a preceding non-ASCII character.
    if escape.isEmpty, cursor == lines[lines.count - 1].glyphs.count,
      cursor == 0 || lines[lines.count - 1].glyphs.endsWithASCII,
      text.utf8.allSatisfy({ $0 == 10 || (32..<127).contains($0) })
    {
      for (offset, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
        if offset > 0 {
          lines.append(Line())
          revision &+= 1
          invalidateOverflow(from: lines.count - 1)
          cursor = 0
        }
        if !line.isEmpty {
          let count = line.utf8.count
          lines[lines.count - 1].glyphs.append(String(line), style: style, count: count)
          cursor += count
          invalidateLine(lines.count - 1)
        }
      }
      return
    }
    var changed = false
    for character in text {
      if !escape.isEmpty {
        escape.append(character)
        if escape.hasPrefix("\u{1B}[") {
          if escape.count > 2, let scalar = character.asciiValue, (0x40...0x7E).contains(scalar) {
            if character == "m" {
              let parameters = String(escape.dropFirst(2).dropLast())
              if parameters.isEmpty || parameters == "0" || parameters.hasPrefix("0;") {
                style = escape
              } else {
                style += escape
              }
            } else if character == "K" {
              let parameters = String(escape.dropFirst(2).dropLast())
              let last = lines.count - 1
              if parameters == "2" {
                lines[last].glyphs = []
                cursor = 0
              } else if parameters.isEmpty || parameters == "0" {
                lines[last].glyphs.removeSubrange(cursor...)
              }
              invalidateLine(last)
            }
            escape = ""
          }
        } else if escape.hasPrefix("\u{1B}]") {
          if character == "\u{7}" || escape.hasSuffix("\u{1B}\\") { escape = "" }
        } else if escape.count > 1 {
          escape = ""
        }
        // Discard malformed/unterminated controls without growing forever.
        if escape.utf8.count > 4096 { escape = "" }
        continue
      }
      switch character {
      case "\u{1B}": escape = String(character)
      case "\n", "\r\n":
        if changed { invalidateLine(lines.count - 1); changed = false }
        lines.append(Line())
        revision &+= 1
        invalidateOverflow(from: lines.count - 1)
        cursor = 0
      case "\r": cursor = 0
      case "\u{8}": cursor = max(0, cursor - 1)
      case "\t":
        let column = lines[lines.count - 1].glyphs.prefix(cursor).reduce(0) { $0 + $1.width }
        for _ in 0..<(8 - column % 8) { put(" ") }
        changed = true
      default:
        if character.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) {
          put(String(character))
          changed = true
        }
      }
    }
    if changed { invalidateLine(lines.count - 1) }
  }

  /// Compose retained sections without serializing styled rows back into text.
  @discardableResult
  mutating func retain(_ buffer: TerminalOutputBuffer, at block: Int? = nil) -> Int {
    let index: Int
    if let block { index = block }
    else {
      if !lines[lines.count - 1].glyphs.isEmpty { append("\n") }
      index = lines.count - 1
      lines.append(Line())
      cursor = 0
    }
    retainedBlocks[index] = buffer
    invalidateLine(index)
    return index
  }

  private mutating func put(_ text: String) {
    let last = lines.count - 1
    // A provider may split an accent or an emoji sequence across deltas.
    // Adjacent printable ASCII cannot form one grapheme. Avoid allocating
    // and segmenting a two-character String for every ordinary output byte.
    if cursor > 0, cursor == lines[last].glyphs.count,
      text.utf8.count > 1 || !lines[last].glyphs.endsWithASCII {
      let combined = lines[last].glyphs[cursor - 1].text + text
      if combined.count == 1 {
        lines[last].glyphs[cursor - 1].text = combined
        return
      }
    }
    let glyph = Glyph(text: text, style: style)
    if cursor < lines[last].glyphs.count {
      lines[last].glyphs[cursor] = glyph
    } else {
      lines[last].glyphs.append(glyph)
    }
    cursor += 1
  }

  private mutating func wrappedLine(_ index: Int, width: Int) -> [Row] {
    if lines[index].cachedWidth == width { return lines[index].rows }
    let rows: [Row]
    if selection == .all, let start = lines[index].activityStart, let frame = activityFrames[start] {
      rows = activityRows(index, start: start, frame: frame, width: width)
    } else {
      rows = lineRows(index, width: width, thinking: thinkingDisplay)
    }
    lines[index].cachedWidth = width
    lines[index].rows = rows
    return rows
  }

  private mutating func activityRows(_ index: Int, start: Int, frame: ActivityFrame, width: Int) -> [Row] {
    if frame.title == nil {
      if tools.isTransient { return [] }
      if tools == .icons {
        guard index == start else { return [] }
        // Walk backwards so each new call stays visible, even in a narrow split.
        var icons: [String] = []
        var remaining = width
        for member in (start...frame.end).reversed() {
          guard !isExcluded(member), let block = toolBlocks[member] else { continue }
          let icon = ToolIcon.emoji(for: block.call?.name ?? "")
          let cells = TerminalLineEditor.displayWidth(of: icon)
          if cells > remaining {
            if remaining > 0 { icons.append("…") }
            break
          }
          icons.append(icon)
          remaining -= cells
        }
        guard !icons.isEmpty else { return [] }
        return [Row(position: Position(line: start, glyph: 0), text: icons.reversed().joined())]
      }
    }
    let decorated = width >= 6
    // Reasoning-only frames open on request. Frames with tools open automatically
    // and keep each completed preview at the configured size.
    let display: ThinkingDisplay = frame.hasWork ? thinkingDisplay : .full
    if index == start || index == frame.end {
      guard (start...frame.end).contains(where: {
        !isExcluded($0) && !activeThinking.contains($0) && (display != .status || thinkingBlocks[$0] == nil)
      }) else { return [] }
    }
    let base = Self.reset + TerminalThemeStyle.base(colors)
    let edge = base + TerminalThemeStyle.resolve(TerminalThemeStyle.thinkingForeground.marker, ui: colors)
    var rows: [Row] = []
    if index == start {
      var label = (frame.isExpanded ? "▾ " : "▸ ") + (frame.title ?? "Activity")
      if !frame.isExpanded {
        let timings = (start...frame.end).compactMap { isExcluded($0) ? nil : toolBlocks[$0]?.timing }
        if !timings.isEmpty { label += " · " + ToolRunTiming.summary(timings) }
      }
      let shown = TerminalThemeStyle.clippedRow(label, width: decorated ? width - 3 : width)
      let header = decorated
        ? "╭ " + shown.text + (shown.cells < width - 3 ? " " : "")
          + String(repeating: "─", count: max(0, width - 4 - shown.cells)) + "╮" : shown.text
      rows.append(Row(position: Position(line: index, glyph: 0), text: edge + header + base,
        contentCells: 0..<0))
    }
    // Keep the latest completed thought across subsequent calls. Streaming
    // reasoning still belongs to the live panel until it finishes.
    let preview = !frame.isExpanded && frame.lastThought == index && thinkingDisplay != .status
    if (frame.isExpanded || preview) && !activeThinking.contains(index) {
      let bodyWidth = decorated ? width - 4 : width
      let compact: ThinkingDisplay = thinkingDisplay == .full || thinkingDisplay == .activity ? .five : thinkingDisplay
      rows += lineRows(index, width: bodyWidth, thinking: preview ? compact : display).map { row in
        var row = row
        if index == start { row.position.glyph += 1 }
        guard decorated else { return row }
        let body = TerminalThemeStyle.clippedRow(row.text, width: bodyWidth)
        let lower = min(body.cells, row.contentCells.lowerBound)
        let upper = min(body.cells, row.contentCells.upperBound)
        row.contentCells = (lower + 2)..<(upper + 2)
        row.text = edge + "│ " + base + body.text + edge
          + String(repeating: " ", count: bodyWidth - body.cells + 1) + "│" + base
        return row
      }
    }
    if decorated && index == frame.end {
      let footer = "╰" + String(repeating: "─", count: width - 2) + "╯"
      let position = Position(line: index, glyph: (rows.last?.position.glyph ?? 0) + 1,
        isActivityFooter: true)
      rows.append(Row(position: position, text: edge + footer + base, wrapSpaces: 0, contentCells: 0..<0))
    }
    return rows
  }

  private mutating func lineRows(_ index: Int, width: Int, thinking display: ThinkingDisplay) -> [Row] {
    guard !lines[index].discarded, !isExcluded(index) else { return [] }
    switch selection {
    case .all: break
    case .iconlog: return []  // Materialized as one logical line by updateView.
    case .thinking:
      guard thinkingBlocks[index] != nil else { return [] }
    case .tools(let name):
      guard let tool = toolBlocks[index], name == nil || tool.call?.name == name else { return [] }
    }
    let originalStart = toolGroupStarts[index] ?? index
    let groupEnd = toolGroupEnds[originalStart] ?? index + 1
    let iconGroup = tools == .icons && toolBlocks[index] != nil
    let isGroup = groupTools && selection == .all && toolBlocks[index] != nil
    let groupIndices = iconGroup || isGroup
      ? groupMembers(start: originalStart, end: groupEnd) : [index]
    let groupStart = groupIndices.first ?? index
    if iconGroup && index != groupStart { return [] }
    if isGroup && index != groupStart && !expandedToolGroups.contains(originalStart) { return [] }
    if userBlocks[index] != nil {
      return userMessageRows(index, width: width)
    }
    if retainedBlocks[index] != nil {
      retainedBlocks[index]?.configureHighlight(highlight)
      return Self.blockRows(&retainedBlocks[index]!, index: index, width: width)
    }
    if let tool = toolBlocks[index] {
      let isHeader = !iconGroup && isGroup && index == groupStart
      let expanded = expandedToolGroups.contains(originalStart)
      var text = ""
      var previewStart: Int?
      if iconGroup {
        text = tool.prefix + groupIndices.compactMap { toolBlocks[$0] }.map { block in
          // Prefix once per row; each glyph keeps its own error styling.
          var block = block
          block.prefix = ""
          return block.render(display: .icons, colors: colors != nil).text
        }.joined()
      } else if !isHeader || expanded {
        (text, previewStart) = tool.render(
          display: tool.isExpanded ? .all : tools, calls: tool.isExpanded ? .lines(.max) : toolCalls,
          colors: colors != nil, width: width,
          inExpandedGroup: isGroup, markdown: markdownRenderer)
      }
      if isHeader {
        let summary: TerminalToolGroupSummary
        if let cached = toolGroupSummaries[originalStart] { summary = cached }
        else {
          summary = TerminalToolGroupSummary(groupIndices.compactMap { toolBlocks[$0] })
          toolGroupSummaries[originalStart] = summary
        }
        let color: TerminalThemeStyle = summary.failed ? .errorForeground : .toolCallForeground
        let style = colors != nil ? color.marker + TerminalThemeStyle.toolCallBackground.marker
          + TerminalThemeStyle.toolCallBold.marker : ""
        let header = summary.header(prefix: tool.prefix + style + (expanded ? "▾ " : "▸ "),
          width: width, expanded: expanded)
        text = expanded ? header + "\n" + text : header
        previewStart = previewStart.map { $0 + 1 }
      }
      var output = TerminalOutputBuffer()
      output.configureColors(colors)
      output.fillsLineBackgrounds = true
      // A bounded preview is already clipped per line, so wrapping again would
      // only split one line into several rows. Icon rows and complete output
      // still wrap: whole emojis move to the next row, long lines stay readable.
      output.clippedPreviewStart = previewStart
      output.append(text)
      if isHeader || !isGroup && !tool.isExpanded && tools == .lines(0) && toolCalls == .truncate {
        output.truncateLine(to: width)
      }
      output.configureHighlight(highlight)
      var rows = text.isEmpty ? [] : Self.blockRows(&output, index: index, width: width)
      if isHeader, !rows.isEmpty { rows[0].toolGroupHeader = originalStart }
      return rows
    }
    if replyBlocks[index] != nil {
      if replyBlocks[index]!.width != width {
        let theme = isActivityReply(index) ? thinkingColors : colors
        replyBlocks[index]?.configure(markdownRenderer, width: width, colors: theme)
      }
      replyBlocks[index]?.output.configureWrap(wrap)
      replyBlocks[index]?.output.configureHighlight(highlight)
      let headers = replyBlocks[index]!.headers
      return Self.blockRows(&replyBlocks[index]!.output, index: index, width: width, headers: headers)
    }
    if thinkingBlocks[index] != nil {
      var result: [Row] = []
      if display == .full || (display != .status && !activeThinking.contains(index))
      {
        thinkingBlocks[index]?.configureWrap(wrap)
        if let template = markdownRenderer {
          let source = thinkingBlocks[index]!.lines.map { $0.glyphs.text }
            .joined(separator: "\n")
          var options = template.options
          options.width = width
          var renderer = MarkdownTerminalRenderer(theme: template.theme, options: options)
          var output = TerminalOutputBuffer()
          output.append(renderer.feed(source) + renderer.flush())
          // Preserve the original terminal styling for plain reasoning.
          if output.lines.map({ $0.glyphs.text }).joined(separator: "\n") == source {
            thinkingBlocks[index]?.configureHighlight(highlight)
            result = Self.blockRows(&thinkingBlocks[index]!, index: index, width: width)
          } else {
            output.configureColors(thinkingColors)
            output.configureWrap(wrap)
            output.configureHighlight(highlight)
            result = Self.blockRows(&output, index: index, width: width)
          }
        } else {
          thinkingBlocks[index]?.configureHighlight(highlight)
          result = Self.blockRows(&thinkingBlocks[index]!, index: index, width: width)
        }
        if display != .full && display != .activity {
          // A paragraph break before the call shouldn't consume the preview.
          while let last = result.last, TerminalThemeStyle.clippedRow(last.text, width: .max).cells == 0 {
            result.removeLast()
          }
          result = Array(result.suffix(display.lineCount))
        }
      }
      return result
    }
    var result: [Row] = []
    let backgrounds: [TerminalThemeStyle] = [
      .diffAddedBackground, .diffRemovedBackground, .toolCallBackground, .toolResultBackground,
    ]
    let background = fillsLineBackgrounds ? backgrounds.first { role in
      lines[index].glyphs.contains { $0.style.contains(role.marker) }
    }.flatMap { role in
      colors.flatMap { TerminalLineEditor.backgroundColorCode(role.value(in: $0)) }
    } : nil
    let base = TerminalThemeStyle.base(colors) + (background.map { "\u{1B}[\($0)m" } ?? "")
    func filled(_ row: Row, used: Int) -> Row {
      guard background != nil else { return row }
      var row = row
      row.contentCells = 0..<used
      row.text += Self.reset + base + String(repeating: " ", count: max(0, width - used))
      return row
    }
    let clipsToWidth = clippedPreviewStart.map { index >= $0 } ?? false
    let wrapsWords = wrap == .word && width > 1 && !clipsToWidth
    if highlight.isEmpty, let run = lines[index].glyphs.singleASCIIRun {
      // A single ASCII style run has one cell per byte. Slice entire rows
      // without constructing a String and resolving width for every glyph.
      let styled = run.style.isEmpty ? base : base + Self.reset + base
        + TerminalThemeStyle.resolve(run.style, ui: colors)
          .replacingOccurrences(of: Self.reset, with: Self.reset + base)
      let bytes = run.text.utf8
      var start = bytes.startIndex
      while start < bytes.endIndex {
        var end = bytes.index(start, offsetBy: width, limitedBy: bytes.endIndex) ?? bytes.endIndex
        if wrapsWords, end < bytes.endIndex {
          // A split inside a word or its separator moves the entire word.
          // Preserve leading indentation and hard-wrap overlong words.
          let trailingSpaces = bytes[bytes.index(before: end)] == 32
          if (bytes[end] != 32 || (trailingSpaces && bytes[end...].contains(where: { $0 != 32 }))),
            var separator = bytes[start..<end].lastIndex(of: 32)
          {
            while separator > start, bytes[bytes.index(before: separator)] == 32 {
              bytes.formIndex(before: &separator)
            }
            if separator > start { end = separator }
          }
        }
        var row = Row(position: Position(line: index, glyph: bytes.distance(from: bytes.startIndex, to: start)),
          text: styled + String(decoding: bytes[start..<end], as: UTF8.self))
        let used = bytes.distance(from: start, to: end)
        if clipsToWidth {
          result.append(filled(row, used: used))
          break
        }
        start = end
        // The general wrapper skips spaces once the preceding row is full.
        while start < bytes.endIndex, bytes[start] == 32 { bytes.formIndex(after: &start) }
        if start < bytes.endIndex { row.wrapSpaces = bytes.distance(from: end, to: start) }
        result.append(filled(row, used: used))
      }
      return result
    }
    var row = Row(position: Position(line: index, glyph: 0), text: base)
    var used = 0
    var rowStyle = ""
    let matches = highlightedGlyphs(in: lines[index].glyphs)
    func startRow(at offset: Int, skipping spaces: Int) {
      row.wrapSpaces = spaces
      result.append(filled(row, used: used))
      row = Row(position: Position(line: index, glyph: offset), text: base)
      used = 0
      rowStyle = ""
    }

    var glyphs = lines[index].glyphs.enumerated().makeIterator()
    var previousWasSpace = true
    var skippedSpaces = 0
    while let (offset, glyph) = glyphs.next() {
      let cells = glyph.width
      // A wide character cannot be painted in a one-column viewport.
      guard cells <= width else { continue }
      let isSpace = glyph.text == " "
      if wrapsWords, isSpace, !previousWasSpace, used > 0,
        let next = Self.wrapBeforeWord(afterSpaceIn: &glyphs, available: width - used)
      {
        startRow(at: next, skipping: next - offset)
        previousWasSpace = true
        continue
      }
      previousWasSpace = isSpace
      // Already clipped to this width: overflow can only be a glyph the source
      // text itself carried past the clip, so never spend a second screen row.
      if used + cells > width {
        if clipsToWidth { break }
        // Keep spaces at a soft boundary in the source for wider layouts.
        if isSpace { skippedSpaces += 1; continue }
        startRow(at: offset, skipping: skippedSpaces)
        skippedSpaces = 0
      }
      let glyphStyle = glyph.style + (matches.contains(offset) ? Self.highlightStyle : "")
      if rowStyle != glyphStyle {
        let styled = TerminalThemeStyle.resolve(glyphStyle, ui: colors)
          .replacingOccurrences(of: Self.reset, with: Self.reset + base)
        row.text += Self.reset + base + styled
        rowStyle = glyphStyle
      }
      row.text += glyph.text
      used += cells
    }
    result.append(filled(row, used: used))
    return result
  }

  /// Look ahead across style runs. Only skip the separator if the word moves
  /// to a new row, so indentation and spaces inside a row stay intact.
  private static func wrapBeforeWord(
    afterSpaceIn glyphs: inout EnumeratedSequence<Glyphs>.Iterator, available: Int
  ) -> Int? {
    var lookahead = glyphs
    var wordStart = lookahead
    var cells = 1  // The first space has already been read.
    while let (offset, glyph) = lookahead.next() {
      if glyph.text == " " {
        cells += 1
        wordStart = lookahead
        continue
      }
      cells += glyph.width
      while cells <= available, let (_, next) = lookahead.next(), next.text != " " {
        cells += next.width
      }
      guard cells > available else { return nil }
      glyphs = wordStart
      return offset
    }
    return nil
  }

  private mutating func userMessageRows(_ index: Int, width: Int) -> [Row] {
    // Reserve a tail, two sides and right padding, plus room for a wide grapheme.
    let message = userBlocks[index]!
    // Commands keep the bubble fill but drop the edges, corner and spacer row,
    // so they read as plain transcript lines on the same background.
    let decorated = width >= 6 && !message.command
    var theme = colors
    if let colors, !colors.bubbleForeground.isEmpty { theme?.foreground = colors.bubbleForeground }
    let fill = colors.flatMap { $0.bubbleBackground.isEmpty ? nil : $0.bubbleBackground }
    if let fill { theme?.background = fill }
    let bodyWidth = decorated ? width - 4 : width
    let renderedText: String
    if !message.command, let template = markdownRenderer {
      var options = template.options
      options.width = bodyWidth
      renderedText = MarkdownTerminalRenderer(theme: template.theme, options: options)
        .render(message.text)
    } else {
      renderedText = message.text
    }
    var output = TerminalOutputBuffer()
    output.configureColors(theme)
    output.configureWrap(wrap)
    output.configureHighlight(highlight)
    output.append(colors == nil ? message.prompt + renderedText
      : TerminalThemeStyle.promptForeground.marker + message.prompt + Self.reset
        + TerminalThemeStyle.bold.marker + renderedText)
    let body = Self.blockRows(&output, index: index,
      width: bodyWidth)
    guard decorated else { return body }
    let widths = body.map {
      TerminalLineEditor.displayWidth(of: $0.text.replacingOccurrences(
        of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression))
    }
    let contentWidth = widths.max() ?? 0
    let base = colors == nil ? "" : Self.reset + TerminalThemeStyle.base(colors)
    let edge = base + (fill.flatMap(TerminalLineEditor.foregroundColorCode)
      .map { "\u{1B}[\($0)m" } ?? "")
    let inside = colors == nil ? "" : Self.reset + TerminalThemeStyle.base(theme)
    func row(_ text: String, _ glyph: Int) -> Row {
      Row(position: Position(line: index, glyph: glyph), text: text)
    }
    let top = fill == nil
      ? " ╭" + String(repeating: "─", count: contentWidth + 1) + "╮"
      : " " + String(repeating: "▂", count: contentWidth + 2)
    var result = [row(base, 0), row(edge + top + base, 1)]
    let side = fill == nil ? "│" : "█"
    for (offset, line) in body.enumerated() {
      let padding = String(repeating: " ",
        count: contentWidth - widths[offset])
      var decoratedLine = line
      decoratedLine.position.glyph += 2
      decoratedLine.contentCells = 2..<(2 + widths[offset])
      decoratedLine.text = edge + (offset == body.count - 1 ? "◢" : " ") + side
        + inside + line.text + inside + padding + " " + edge
        + (fill == nil ? "│" : "") + base
      result.append(decoratedLine)
    }
    let end = (body.last?.position.glyph ?? 0) + 3
    let bottom = fill == nil
      ? " ╰" + String(repeating: "─", count: contentWidth + 1) + "╯"
      : " " + String(repeating: "▔", count: contentWidth + 2)
    result.append(row(edge + bottom + base, end))
    result.append(row(base, end + 1))
    return result
  }

  mutating func configureHighlight(_ text: String) {
    guard highlight != text else { return }
    highlight = text
    for index in lines.indices { invalidateLine(index) }
  }

  /// Match before wrapping and styling so ANSI transitions and narrow panes do not split hits.
  private func highlightedGlyphs(in glyphs: Glyphs) -> IndexSet {
    guard !highlight.isEmpty else { return [] }
    let text = glyphs.text
    var matches = IndexSet()
    var start = text.startIndex
    while start < text.endIndex, let range = text.range(of: highlight, range: start..<text.endIndex) {
      let lower = text.distance(from: text.startIndex, to: range.lowerBound)
      let upper = text.distance(from: text.startIndex, to: range.upperBound)
      matches.insert(integersIn: lower..<upper)
      start = text.index(after: range.lowerBound)
    }
    return matches
  }

  @discardableResult
  mutating func scrollToFirstHighlight(width: Int) -> Bool {
    guard !highlight.isEmpty else { return false }
    let rows = allRows(width: max(1, width))
    guard let hit = rows.firstIndex(where: { $0.text.contains(Self.highlightStyle) }) else { return false }
    // Leave room for pinned disclosures so they cannot cover the search hit.
    let line = rows[hit].position.line
    var headers = selection == .all && lines[line].activityStart != nil ? 1 : 0
    if groupTools, tools != .icons, let start = toolGroupStarts[line], expandedToolGroups.contains(start) {
      headers += 1
    }
    top = rows[max(0, hit - headers)].position
    return true
  }

  /// Compact tool entries occupy one row. Clip parsed glyphs so ANSI colors,
  /// child prefixes and wide characters all count toward the same cell budget.
  /// The original tool block is rendered again when the terminal grows.
  private mutating func truncateLine(to width: Int) {
    let glyphs = lines[0].glyphs
    guard glyphs.reduce(0, { $0 + $1.width }) > width else { return }
    var used = 0
    let visible = glyphs.prefix { glyph in
      guard used + glyph.width < width else { return false }
      used += glyph.width
      return true
    }
    lines[0].glyphs = Glyphs(Array(visible) + [Glyph(text: "…", style: visible.last?.style ?? "")])
  }

  /// Block-local row positions become positions in their parent logical line.
  private static func blockRows(_ buffer: inout TerminalOutputBuffer, index: Int, width: Int,
    headers: [Int: [Int]] = [:])
    -> [Row]
  {
    let rows = buffer.allRows(width: width)
    var spans = buffer.lines.map { $0.glyphs.count }
    for row in rows {
      spans[row.position.line] = max(spans[row.position.line], row.position.glyph + 1)
    }
    var offsets = [0]
    for span in spans {
      offsets.append(offsets.last! + span + 1)
    }
    var result = rows.map { row in
      var row = row
      if !headers.isEmpty { row.disclosure = headers[row.position.line] }
      row.position = Position(line: index, glyph: offsets[row.position.line] + row.position.glyph)
      return row
    }
    if !result.isEmpty && buffer.lines.last?.glyphs.isEmpty == true { result.removeLast() }
    return result
  }

  private mutating func allRows(width: Int) -> [Row] {
    lines.indices.flatMap { wrappedLine($0, width: width) }
  }

  private func topIndex(in rows: [Row], height: Int) -> Int {
    let bottom = max(0, rows.count - height)
    guard let top else { return bottom }
    let index =
      rows.lastIndex {
        $0.position.line < top.line
          || ($0.position.line == top.line && $0.position.glyph <= top.glyph)
      } ?? 0
    return min(index, bottom)
  }

  @discardableResult
  mutating func scroll(lines delta: Int, width: Int, height: Int) -> Bool {
    let previous = top
    let width = max(1, width)
    updateRowCounts(width: width)
    let bottom = max(0, totalRowCount - max(1, height))
    let current = scrollOffset(width: width, bottom: bottom)
    let index = current + max(-current, min(bottom - current, delta))
    top = index == bottom ? nil : position(at: index, width: width)
    return top != previous
  }

  private mutating func invalidateLine(_ index: Int) {
    revision &+= 1
    lines[index].cachedWidth = 0
    dirtyRowCounts.insert(index)
    invalidateOverflow(from: index)
  }

  private mutating func invalidateOverflow(from index: Int) {
    // Once a stable prefix fills the screen, later output cannot make it fit.
    // Keep that proof while replies or command output append below it.
    if let measured = overflowMeasurement,
      !measured.overflows || index <= measured.throughLine { overflowMeasurement = nil }
  }

  /// Measure overflow before reserving a gutter, so the scrollbar cannot create
  /// its own need for scrolling. Stop after a screenful of rows, preserving the
  /// scrollbar's cached counts at the actual drawing width for long transcripts.
  mutating func contentWidth(columns: Int, height: Int, scrollbar: Int, toolGroupScrollbar: Bool = false) -> Int {
    let columns = max(1, columns)
    let groupGutter: UInt = toolGroupScrollbar && height >= 3 && groupTools
      && !expandedToolGroups.isEmpty && tools != .icons ? 1 : 0
    let gutter = Int(min(max(scrollbar.magnitude, groupGutter), UInt(columns - 1)))
    guard gutter > 0, height > 0 else { return columns }
    if let measured = overflowMeasurement, measured.columns == columns, measured.height == height {
      return measured.overflows ? columns - gutter : columns
    }
    // Probing the full width and then drawing with a gutter used to reflow
    // entire reply blocks twice on every wheel event. Only probe after edits
    // or geometry changes; scrolling does not change whether content fits.
    var remaining = height
    for index in lines.indices {
      remaining -= wrappedLine(index, width: columns).count
      if remaining < 0 {
        overflowMeasurement = (columns, height, true, index)
        return columns - gutter
      }
    }
    overflowMeasurement = (columns, height, false, lines.count - 1)
    return columns
  }

  private mutating func updateRowCounts(width: Int) {
    if rowCountWidth != width {
      rowCounts = []
      rowOffsets = [0]
      totalRowCount = 0
      rowCountWidth = width
      dirtyRowCounts = []
    }
    for index in rowCounts.count..<lines.count {
      rowCounts.append(0)
      rowOffsets.append(totalRowCount)
      dirtyRowCounts.insert(index)
    }
    var firstChanged = rowCounts.count
    for index in dirtyRowCounts {
      let count = wrappedLine(index, width: width).count
      if count != rowCounts[index] { firstChanged = min(firstChanged, index) }
      totalRowCount += count - rowCounts[index]
      rowCounts[index] = count
    }
    dirtyRowCounts.removeAll(keepingCapacity: true)
    for index in firstChanged..<rowCounts.count {
      rowOffsets[index + 1] = rowOffsets[index] + rowCounts[index]
    }
  }

  /// Last row starting at or before an anchor, also for blocks with many rows.
  private func localRow(_ rows: [Row], glyph: Int) -> Int {
    var lower = 0
    var upper = rows.count
    while lower < upper {
      let middle = lower + (upper - lower) / 2
      if rows[middle].position.glyph <= glyph { lower = middle + 1 }
      else { upper = middle }
    }
    return max(0, lower - 1)
  }

  private mutating func scrollOffset(width: Int, bottom: Int) -> Int {
    guard let top else { return bottom }
    let rows = wrappedLine(top.line, width: width)
    // Hidden logical lines anchor to the last preceding visible row.
    let local = rows.isEmpty ? -1 : localRow(rows, glyph: top.glyph)
    return min(bottom, max(0, rowOffsets[top.line] + local))
  }

  private mutating func position(at offset: Int, width: Int) -> Position? {
    guard (0..<totalRowCount).contains(offset) else { return nil }
    let line = lineIndex(at: offset)
    return wrappedLine(line, width: width)[offset - rowOffsets[line]].position
  }

  private func lineIndex(at offset: Int) -> Int {
    var lower = 0
    var upper = rowCounts.count
    while lower < upper {
      let middle = lower + (upper - lower) / 2
      if rowOffsets[middle + 1] <= offset { lower = middle + 1 }
      else { upper = middle }
    }
    return lower
  }

  /// Position within the scrollable rows, from the beginning (0) to latest (100).
  mutating func scrollPercentage(width: Int, height: Int) -> Int {
    // Following output needs only the visible tail, never a full-history count.
    guard !isFollowing else { return 100 }
    let width = max(1, width)
    updateRowCounts(width: width)
    let bottom = max(0, totalRowCount - max(1, height))
    guard bottom > 0 else { return 100 }
    let offset = scrollOffset(width: width, bottom: bottom)
    return Int(Double(offset) / Double(bottom) * 100)
  }

  /// An overflowing Activity can use its right border when the pane has no gutter.
  var hasBlockScrollbar: Bool { blockViewport != nil }

  mutating func scrollbar(width: Int, height: Int) -> TerminalScrollbar {
    let width = max(1, width)
    let height = max(1, height)
    updateRowCounts(width: width)
    let bottom = max(0, totalRowCount - height)
    let offset = scrollOffset(width: width, bottom: bottom)
    if let viewport = blockViewport {
      return TerminalScrollbar(
        rows: viewport.body.count, top: offset - viewport.first,
        height: viewport.height, leadingRows: viewport.leadingRows, firstRow: viewport.first)
    }
    return TerminalScrollbar(rows: totalRowCount, top: offset, height: height)
  }

  /// Set an absolute wrapped-row position, retaining the logical anchor on reflow.
  mutating func scroll(to offset: Int, width: Int, height: Int) {
    let width = max(1, width)
    updateRowCounts(width: width)
    let bottom = max(0, totalRowCount - max(1, height))
    let index = min(bottom, max(0, offset))
    top = index == bottom ? nil : position(at: index, width: width)
  }

  mutating func visibleRows(width: Int, height: Int) -> [String] {
    visibleTextRows(width: width, height: height).map(\.text)
  }

  mutating func visibleTextRows(width: Int, height: Int, pinToolGroups: Bool = false) -> [Row] {
    if let start = revealToolGroupEnd {
      revealToolGroupEnd = nil
      if pinToolGroups, height >= 3, let layout = expandedToolGroup(start, width: width) {
        let headers = lines[layout.header.position.line].activityStart == nil ? 1 : 2
        if layout.body.count > height - headers {
          top = position(at: layout.body.upperBound - height, width: width)
        }
      }
    }
    var rows = visibleLayout(width: width, height: height)
    // Overlay clipped headers in place so following the tail never loses the
    // newest output. Keep the underlying position for scrolling and selection.
    paintedTop = rows.first?.position
    blockViewport = nil
    var leading = 0
    if selection == .all, height >= 2, let first = paintedTop, !first.isActivityFooter,
      let start = lines[first.line].activityStart, let frame = activityFrames[start], frame.isExpanded,
      tools != .icons || frame.title != nil,
      let header = wrappedLine(start, width: width).first
    {
      rows[0] = header
      leading = 1
      let end = rows.firstIndex { $0.position.isActivityFooter } ?? rows.count
      if width >= 6, end >= 3, first != header.position || end == rows.count {
        updateRowCounts(width: width)
        let body = (rowOffsets[start] + 1)..<(rowOffsets[frame.end + 1] - 1)
        if body.count > end - leading {
          blockViewport = BlockViewport(body: body, leadingRows: leading, height: end - leading)
        }
      }
    }
    if pinToolGroups, height - leading >= 3, rows.indices.contains(leading),
      !rows[leading].position.isActivityFooter,
      let start = toolGroupStarts[rows[leading].position.line],
      let layout = expandedToolGroup(start, width: width),
      layout.body.count > height - leading - 1
    {
      var header = layout.header
      header.contentCells = 0..<0
      rows[leading] = header
      leading += 1
      blockViewport = BlockViewport(body: layout.body, leadingRows: leading,
        height: height - leading, toolMembers: layout.members)
    }
    visibleRows = rows
    return rows
  }

  private mutating func expandedToolGroup(_ start: Int, width: Int)
    -> (header: Row, body: Range<Int>, members: [Int])?
  {
    guard groupTools, tools != .icons, selection == .all,
      expandedToolGroups.contains(start), let end = toolGroupEnds[start] else { return nil }
    let members = groupMembers(start: start, end: end)
    guard let first = members.first, let last = members.last else { return nil }
    updateRowCounts(width: width)
    let rows = wrappedLine(first, width: width)
    guard let index = rows.firstIndex(where: { $0.toolGroupHeader == start }) else { return nil }
    let hasFooter = wrappedLine(last, width: width).last?.position.isActivityFooter == true
    let bodyEnd = rowOffsets[last + 1] - (hasFooter ? 1 : 0)
    return (rows[index], (rowOffsets[first] + index + 1)..<bodyEnd, members)
  }

  /// Browse by call where possible, paging within a single long result.
  mutating func scrollToolGroup(direction: Int, width: Int, height: Int) -> Bool {
    guard let viewport = blockViewport, !viewport.toolMembers.isEmpty else { return false }
    updateRowCounts(width: width)
    let current = scrollOffset(width: width, bottom: max(0, totalRowCount - height)) + viewport.leadingRows
    let step = max(1, viewport.height - 1)
    let bounds = viewport.body.lowerBound...(viewport.body.upperBound - viewport.height)
    guard direction < 0 ? current > bounds.lowerBound : current < bounds.upperBound else { return false }
    let calls = viewport.toolMembers.map { rowOffsets[$0] }
    let next = if direction < 0 {
      max(current - step, calls.last(where: { $0 < current }) ?? bounds.lowerBound)
    } else {
      min(current + step, calls.first(where: { $0 > current }) ?? bounds.upperBound)
    }
    let destination = min(bounds.upperBound, max(bounds.lowerBound, next))
    guard destination != current else { return false }
    top = position(at: destination - viewport.leadingRows, width: width)
    return true
  }

  /// Locate the painted viewport only when a selection needs absolute row numbers.
  mutating func visibleRowOffset(width: Int) -> Int {
    guard let first = paintedTop else { return 0 }
    updateRowCounts(width: width)
    return rowOffsets[first.line] + localRow(wrappedLine(first.line, width: width), glyph: first.glyph)
  }

  mutating func textRows(in range: Range<Int>, width: Int) -> [Row] {
    updateRowCounts(width: width)
    guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= totalRowCount else { return [] }
    let first = lineIndex(at: range.lowerBound)
    let last = lineIndex(at: range.upperBound - 1)
    var result: [Row] = []
    for line in first...last {
      let start = max(0, range.lowerBound - rowOffsets[line])
      let end = min(rowCounts[line], range.upperBound - rowOffsets[line])
      result += wrappedLine(line, width: width)[start..<end]
    }
    return result
  }

  func visibleLine(at row: Int) -> Int? {
    visibleRows.indices.contains(row) ? visibleRows[row].position.line : nil
  }

  private mutating func visibleLayout(width: Int, height: Int) -> [Row] {
    let width = max(1, width)
    let height = max(1, height)
    if top == nil {
      // Streaming only visits enough cached logical lines to fill the viewport.
      var tail: [Row] = []
      for index in lines.indices.reversed() {
        let rows = wrappedLine(index, width: width)
        tail.insert(contentsOf: rows.suffix(height - tail.count), at: 0)
        if tail.count == height { break }
      }
      return tail
    }
    // Browsing a long transcript should not traverse its entire history for
    // every streamed token. Only lay out lines in the anchored viewport.
    if let top {
      var visible: [Row] = []
      for index in top.line..<lines.count {
        let rows = wrappedLine(index, width: width)
        let first =
          index == top.line
          ? localRow(rows, glyph: top.glyph) : 0
        visible += rows.dropFirst(first).prefix(height - visible.count)
        if visible.count == height { return visible }
      }
    }
    // Growing the window near the end may expose more rows above the anchor.
    let rows = allRows(width: width)
    let index = topIndex(in: rows, height: height)
    return Array(rows[index..<min(rows.count, index + height)])
  }
}

