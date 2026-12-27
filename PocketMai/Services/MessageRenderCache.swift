import Foundation
import MaiCore

struct PreparedMessageContent: Sendable {
  let visibleText: String
  let parts: [MessageRenderPart]
  var hideBubble: Bool { visibleText.isEmpty && parts.contains { !$0.isVisible } }

  /// Keep canonical part IDs and paging offsets; grouping is presentation only.
  func groups(from start: Int) -> [(range: Range<Int>, visibleIndex: Int)] {
    var groups: [(range: Range<Int>, visibleIndex: Int)] = []
    var index = start
    while index > 0, index < parts.count, !parts[index].isVisible, !parts[index - 1].isVisible {
      index -= 1
    }
    var visibleIndex = parts.prefix(index).count(where: \.isVisible)
    while index < parts.count {
      let first = index
      index += 1
      if !parts[first].isVisible {
        while index < parts.count {
          guard !parts[index].isVisible else { break }
          index += 1
        }
      }
      groups.append((first..<index, visibleIndex))
      if parts[first].isVisible { visibleIndex += 1 }
    }
    return groups
  }
}

enum MessageRenderPart: Identifiable, Sendable {
  case visible(id: Int, text: String)
  case tool(id: Int, entry: ToolEntry, section: HiddenMessageSection)
  case reasoning(id: Int, section: HiddenMessageSection)
  case transcript(id: Int, section: HiddenMessageSection)

  var id: Int {
    switch self {
    case .visible(let id, _), .tool(let id, _, _), .reasoning(let id, _),
      .transcript(let id, _):
      return id
    }
  }

  var isTool: Bool {
    if case .tool = self { return true }
    return false
  }

  var hasToolError: Bool {
    if case .tool(_, let entry, _) = self { return entry.hasError }
    return false
  }

  var toolTiming: ToolRunTiming? {
    if case .tool(_, _, let section) = self { return section.toolTiming }
    return nil
  }

  var isVisible: Bool {
    if case .visible = self { return true }
    return false
  }
}

struct MessageActivitySummary {
  var updateCount = 0
  var timings: [ToolRunTiming?] = []
  var failedCount = 0
  var reasoning = ""
  var lastTool = ""
  var latestPreview = ""
  var stats: GenerationStats?

  init() {}

  init(parts: ArraySlice<MessageRenderPart>, stats: GenerationStats? = nil) {
    self.stats = stats
    for part in parts {
      updateCount += 1
      switch part {
      case .tool(_, let entry, let section):
        timings.append(section.toolTiming)
        if entry.hasError { failedCount += 1 }
        lastTool = entry.preview
        latestPreview = entry.preview
      case .reasoning(_, let section):
        reasoning = section.content
        latestPreview = reasoningPreview
      default:
        break
      }
    }
  }

  func title(isLive: Bool, now: Date) -> String {
    let updates = "Activity · \(updateCount) updates"
    guard !timings.isEmpty else { return updates }
    let knownTimings = timings.map { isLive || $0?.finishedAt != nil ? $0 : nil }
    return updates + " · " + ToolRunTiming.summary(knownTimings, now: now)
  }

  var reasoningPreview: String {
    reasoning.suffix(240).split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  func toolDuration(isLive: Bool, now: Date) -> String? {
    let known = timings.compactMap { $0 }
    guard !known.isEmpty, known.count == timings.count,
      (isLive || known.allSatisfy({ $0.finishedAt != nil })),
      let start = known.map(\.startedAt).min(),
      let end = known.map({ $0.finishedAt ?? now }).max() else { return nil }
    return ModelUsageFormat.duration(max(0, end.timeIntervalSince(start)))
  }
}

enum MessageRenderCache {
  @MainActor
  static func isActivity(_ message: ChatMessage) -> Bool {
    guard message.role != .user, message.role != .error, message.attachments.isEmpty else { return false }
    return preparedContent(messageID: message.id, text: message.presentationText).hideBubble
  }

  @MainActor
  static func activitySummary(for messages: [ChatMessage]) -> MessageActivitySummary {
    var summary = MessageActivitySummary()
    for message in messages {
      let content = preparedContent(messageID: message.id, text: message.presentationText)
      let next = MessageActivitySummary(parts: content.parts[...], stats: message.stats)
      summary.updateCount += next.updateCount
      summary.timings += next.timings
      summary.failedCount += next.failedCount
      if !next.reasoning.isEmpty { summary.reasoning = next.reasoning }
      if !next.lastTool.isEmpty { summary.lastTool = next.lastTool }
      if !next.latestPreview.isEmpty { summary.latestPreview = next.latestPreview }
      if let stats = next.stats {
        if summary.stats == nil { summary.stats = stats } else { summary.stats?.merge(stats) }
      }
    }
    return summary
  }

  @MainActor
  static func failedToolCount(_ message: ChatMessage) -> Int {
    preparedContent(messageID: message.id, text: message.presentationText).parts.count(where: \.hasToolError)
  }

  private struct MarkdownCacheKey: Hashable {
    let messageID: UUID
    let partID: Int
  }

  fileprivate struct PreparedEntry: Sendable {
    let text: String
    let content: PreparedMessageContent
    let incrementalBaseText: String
    let incrementalBaseContent: PreparedMessageContent?
  }

  fileprivate struct MarkdownEntry: Sendable {
    let text: String
    let blocks: [MarkdownBlock]
  }

  private struct StreamingMarkdownEntry {
    let text: String
    let stableEndOffset: Int
    let stableBlocks: [MarkdownBlock]
  }

  private static let maxEntries = 160
  @MainActor private static var preparedEntries = RenderCache<UUID, PreparedEntry>(
    maximumCount: maxEntries, maximumCost: 8 * 1_024 * 1_024)
  @MainActor private static var markdownEntries = RenderCache<MarkdownCacheKey, MarkdownEntry>(
    maximumCount: maxEntries, maximumCost: 8 * 1_024 * 1_024)
  @MainActor private static var streamingMarkdownEntries:
    RenderCache<MarkdownCacheKey, StreamingMarkdownEntry> = .init(
      maximumCount: maxEntries, maximumCost: 8 * 1_024 * 1_024)

  struct RemoteWindow: Sendable {
    fileprivate struct Entry: Sendable {
      let prepared: PreparedEntry
      let markdown: [Int: MarkdownEntry]
      let cost: Int
    }

    fileprivate var entries: [UUID: Entry] = [:]
  }

  static func prepareRemoteWindow(_ messages: [ChatMessage], reusing previous: RemoteWindow?) -> RemoteWindow {
    var window = RemoteWindow()
    var remaining = 8 * 1_024 * 1_024
    for message in messages.suffix(3 * ConversationMessageRenderWindow.batchSize).reversed() {
      if Task.isCancelled { break }
      let text = message.presentationText
      guard text.utf8.count <= remaining / 4 else { break }
      if let entry = previous?.entries[message.id], entry.prepared.text == text {
        guard entry.cost <= remaining else { break }
        remaining -= entry.cost
        window.entries[message.id] = entry
        continue
      }
      let content = buildPreparedContent(text: text)
      let boundary = isPreparedIncrementalBoundary(text)
      let prepared = PreparedEntry(text: text, content: content,
        incrementalBaseText: boundary ? text : "", incrementalBaseContent: boundary ? content : nil)
      var markdown: [Int: MarkdownEntry] = [:]
      for part in content.parts.suffix(ConversationMessageRenderWindow.batchSize) {
        if Task.isCancelled { break }
        if case .visible(let id, let text) = part {
          markdown[id] = MarkdownEntry(text: text, blocks: MarkdownParser.blocks(from: text))
        }
      }
      let cost = text.utf8.count * 4 + content.parts.count * 128
        + markdown.values.reduce(0) { $0 + $1.text.utf8.count * 2 + $1.blocks.count * 128 }
      guard cost <= remaining else { break }
      remaining -= cost
      window.entries[message.id] = .init(prepared: prepared, markdown: markdown, cost: cost)
    }
    return window
  }

  @MainActor
  static func install(_ window: RemoteWindow) {
    for (id, entry) in window.entries {
      let prepared = entry.prepared
      if preparedEntries.value(for: id)?.text != prepared.text {
        preparedEntries.insert(prepared, for: id,
          cost: prepared.text.utf8.count * 4 + prepared.content.parts.count * 128)
      }
      for (partID, markdown) in entry.markdown {
        let key = MarkdownCacheKey(messageID: id, partID: partID)
        if markdownEntries.value(for: key)?.text != markdown.text {
          markdownEntries.insert(markdown, for: key,
            cost: markdown.text.utf8.count * 2 + markdown.blocks.count * 128)
        }
      }
    }
  }

  @MainActor
  static func partCount(for message: ChatMessage) -> Int {
    preparedContent(messageID: message.id, text: message.presentationText).parts.count
  }

  @MainActor
  static func preparedContent(messageID: UUID, text: String) -> PreparedMessageContent {
    let entry = preparedEntries.value(for: messageID)
    if let entry, entry.text.utf8.elementsEqual(text.utf8) {
      return entry.content
    }

    // Reasoning closed by a bare `</think>` reaches back into the prefix that was
    // already shown as prose, so that case re-parses the whole message instead.
    if let entry,
      let baseContent = entry.incrementalBaseContent,
      !entry.incrementalBaseText.isEmpty,
      text.utf8.starts(with: entry.incrementalBaseText.utf8),
      case let suffix = String(decoding: text.utf8.dropFirst(entry.incrementalBaseText.utf8.count), as: UTF8.self),
      !MessageContentFilter.beginsWithUnopenedReasoning(suffix)
    {
      let suffixContent = buildPreparedContent(
        text: suffix,
        partIDOffset: baseContent.parts.count)
      let content = mergedPreparedContent(baseContent, suffixContent)
      let isBoundary = isPreparedIncrementalBoundary(text)
      preparedEntries.insert(PreparedEntry(
        text: text,
        content: content,
        incrementalBaseText: isBoundary ? text : entry.incrementalBaseText,
        incrementalBaseContent: isBoundary ? content : baseContent), for: messageID,
        cost: text.utf8.count * 4 + content.parts.count * 128)
      return content
    }

    let content = buildPreparedContent(text: text)
    let isBoundary = isPreparedIncrementalBoundary(text)
    preparedEntries.insert(PreparedEntry(
      text: text,
      content: content,
      incrementalBaseText: isBoundary ? text : "",
      incrementalBaseContent: isBoundary ? content : nil), for: messageID,
      cost: text.utf8.count * 4 + content.parts.count * 128)
    return content
  }

  private static func buildPreparedContent(
    text: String,
    partIDOffset: Int = 0
  ) -> PreparedMessageContent {
    let rendered = MessageContentFilter.render(text)
    var parts: [MessageRenderPart] = []
    for part in rendered.parts {
      switch part.kind {
      case .visible(let visibleText):
        parts.append(.visible(id: partIDOffset + parts.count, text: visibleText))
      case .hidden(let section):
        switch section.tag {
        case "context", "tool_context", "tool_run":
          for entry in ToolCallParser.parse(section.content) {
            parts.append(
              .tool(id: partIDOffset + parts.count, entry: entry, section: section))
          }
        case "think":
          parts.append(.reasoning(id: partIDOffset + parts.count, section: section))
        case "conversation":
          parts.append(.transcript(id: partIDOffset + parts.count, section: section))
        default:
          break
        }
      }
    }
    return PreparedMessageContent(visibleText: rendered.visibleText, parts: parts)
  }

  @MainActor
  static func markdownBlocks(
    messageID: UUID,
    partID: Int = 0,
    text: String,
    isStreaming: Bool = false
  ) -> [MarkdownBlock] {
    let key = MarkdownCacheKey(messageID: messageID, partID: partID)
    if isStreaming {
      markdownEntries.removeValue(for: key)
      return streamingMarkdownBlocks(for: key, text: text)
    }

    streamingMarkdownEntries.removeValue(for: key)
    if let entry = markdownEntries.value(for: key), entry.text == text {
      return entry.blocks
    }

    let blocks = MarkdownParser.blocks(from: text)
    markdownEntries.insert(MarkdownEntry(text: text, blocks: blocks), for: key,
      cost: text.utf8.count * 2 + blocks.count * 128)
    return blocks
  }

  @MainActor
  private static func streamingMarkdownBlocks(
    for key: MarkdownCacheKey,
    text: String
  ) -> [MarkdownBlock] {
    var stableBlocks: [MarkdownBlock] = []
    var start = text.startIndex
    if let entry = streamingMarkdownEntries.value(for: key),
      text.utf8.starts(with: entry.text.utf8),
      let boundary = String.Index(text.utf8.index(text.utf8.startIndex, offsetBy: entry.stableEndOffset), within: text)
    {
      stableBlocks = entry.stableBlocks
      start = boundary
    }

    let end = streamingStableEnd(in: text[start...])
    if end > start {
      stableBlocks += visibleMarkdownBlocks(from: String(text[start..<end]), idOffset: stableBlocks.count)
    }
    let entry = StreamingMarkdownEntry(
      text: text, stableEndOffset: text[..<end].utf8.count, stableBlocks: stableBlocks)
    streamingMarkdownEntries.insert(entry, for: key,
      cost: text.utf8.count * 2 + stableBlocks.count * 128)
    return stableBlocks + visibleMarkdownBlocks(from: String(text[end...]), idOffset: stableBlocks.count)
  }

  private static func mergedPreparedContent(
    _ base: PreparedMessageContent,
    _ suffix: PreparedMessageContent
  ) -> PreparedMessageContent {
    let parts = base.parts + suffix.parts
    let visibleText = joinedVisibleText(base.visibleText, suffix.visibleText)
    return PreparedMessageContent(visibleText: visibleText, parts: parts)
  }

  private static func joinedVisibleText(_ first: String, _ second: String) -> String {
    let firstTrimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
    let secondTrimmed = second.trimmingCharacters(in: .whitespacesAndNewlines)
    if firstTrimmed.isEmpty { return secondTrimmed }
    if secondTrimmed.isEmpty { return firstTrimmed }
    return "\(firstTrimmed)\n\n\(secondTrimmed)"
  }

  private static func visibleMarkdownBlocks(from text: String, idOffset: Int) -> [MarkdownBlock] {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
    return MarkdownParser.blocks(from: text, idOffset: idOffset).filter { !$0.isVisiblyEmpty }
  }

  // Only a terminated blank line outside a fence settles a Markdown prefix.
  // Swift treats CRLF as a single Character, even when received in two chunks.
  private static func streamingStableEnd(in tail: Substring) -> String.Index {
    var stableEnd = tail.startIndex
    var lineStart = tail.startIndex
    var inCode = false
    for index in tail.indices {
      let character = tail[index]
      guard character == "\n" || character == "\r" || character == "\r\n" else { continue }
      let line = tail[lineStart..<index].trimmingCharacters(in: .whitespaces)
      lineStart = tail.index(after: index)
      if line.hasPrefix("```") { inCode.toggle() }
      if !inCode && line.isEmpty { stableEnd = lineStart }
    }
    return stableEnd
  }

  private static func isPreparedIncrementalBoundary(_ text: String) -> Bool {
    guard !text.isEmpty else { return false }
    let tail = String(text.suffix(96)).lowercased()
    guard tail.contains("\n\n") || tail.contains("</") else { return false }
    guard !hasUnclosedHiddenTag(in: text) else { return false }
    if text.hasSuffix("\n\n") || text.hasSuffix("\r\n\r\n") {
      return true
    }
    let trimmedTail = tail.trimmingCharacters(in: .whitespacesAndNewlines)
    return hiddenClosingTags.contains { trimmedTail.hasSuffix($0) }
  }

  private static func hasUnclosedHiddenTag(in text: String) -> Bool {
    guard text.utf8.contains(0x3C) else { return false }
    let lowercased = text.lowercased()
    for tag in hiddenTagNames {
      guard let opening = lowercased.range(of: "<\(tag)", options: .backwards) else {
        continue
      }
      let closing = lowercased.range(of: "</\(tag)>", options: .backwards)
      if closing == nil || opening.lowerBound > closing!.lowerBound {
        return true
      }
    }
    return false
  }

  private static let hiddenTagNames = [
    "context", "tool_context", "tool_run", "tool_call", "think", "conversation", "speech",
  ]
  private static let hiddenClosingTags = hiddenTagNames.map { "</\($0)>" }
}
