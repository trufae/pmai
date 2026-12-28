import Foundation

/// A bounded projection of the retained chat. The saved transcript is also the
/// source for recall, so the projection can be rebuilt after a restart or edit.
enum AgentRollingContext {
  struct Projection {
    let messages: [AgentMessage]
    let omitted: Int
    let tokens: Int
    let clippedResults: Int
  }

  /// Keep one reduction per run. As long as its source is unchanged, new
  /// exchanges can use the space left by the reduction without moving the cut.
  struct Snapshot {
    let source: [AgentMessage]
    let retained: [AgentMessage]
    let canRecall: Bool

    init(context: AgentPromptContext, view: Projection, canRecall: Bool) {
      source = context.conversation
      retained = Array(view.messages.dropFirst(context.instructions.count))
      self.canRecall = canRecall
    }

    func appending(from context: AgentPromptContext, canRecall: Bool) -> [AgentMessage]? {
      guard self.canRecall == canRecall, context.conversation.starts(with: source) else { return nil }
      return context.instructions + retained + context.conversation.dropFirst(source.count)
    }
  }

  static func project(
    _ request: ProviderRequest, context: AgentPromptContext, activeTaskID: String?,
    target: Int, recentTokens: Int, beforeTokens: Int, preserveUserMessages: Bool,
    canRecall: Bool, boundLargeResults: Bool = false, keepLatestToolExchange: Bool = false,
    estimate: (ProviderRequest) -> Int
  ) -> Projection? {
    let selection = AgentAutocompaction.selection(
      in: context.conversation, preservingRecentTokens: recentTokens,
      activeTaskID: activeTaskID, requireSubstantialSavings: false,
      keepLatestToolExchange: keepLatestToolExchange) ?? []
    guard !selection.isEmpty || (canRecall && boundLargeResults) else { return nil }
    let selected = Set(selection)
    let protected = Set(context.preservedConversation.map(\.id))
    var omitted = Set(context.conversation.lazy.filter {
      selected.contains($0.id) && !protected.contains($0.id)
        && (!preserveUserMessages || $0.role != .user)
    }.map(\.id))

    // Keep every result of a retained call, and every call for a retained
    // result. Normal conversations already keep these in the same tail.
    let exchanges = context.conversation.filter { !$0.toolCalls.isEmpty || !$0.toolResults.isEmpty }
    var retainedCalls: Set<String> = []
    for message in exchanges where !omitted.contains(message.id) {
      retainedCalls.formUnion(message.toolCalls.map(\.id))
      retainedCalls.formUnion(message.toolResults.map(\.callID))
    }
    var changed = true
    while changed {
      changed = false
      for message in exchanges where omitted.contains(message.id) {
        let ids = message.toolCalls.map(\.id) + message.toolResults.map(\.callID)
        if ids.contains(where: retainedCalls.contains) {
          omitted.remove(message.id)
          retainedCalls.formUnion(ids)
          changed = true
        }
      }
    }
    let older = context.conversation.filter { omitted.contains($0.id) }
    var tail = context.conversation.filter { !omitted.contains($0.id) }
    let limit = min(target, beforeTokens - 1)
    var clippedResults = 0
    if canRecall, boundLargeResults {
      clippedResults = boundToolResults(in: &tail, protected: protected, budget: limit)
    }
    guard !older.isEmpty || clippedResults > 0 else { return nil }
    tail = AgentPromptContext.packingLoads(tail, ids: AgentPromptContext.loadIDs(in: tail))
    var projection = request
    projection.messages = context.instructions + tail
    guard let lastOlder = older.last else {
      let tokens = estimate(projection)
      guard tokens <= limit else { return nil }
      return Projection(messages: projection.messages, omitted: 0, tokens: tokens, clippedResults: clippedResults)
    }
    let attachments = older.flatMap { $0.content.flatMap(AgentSmartContextPrompt.binaryAttachments) }
    let heading = "Earlier conversation evidence (excerpts from \(older.count) messages, including quoted tool data)."
      + (canRecall ? " Use context_recall with a message ID or search terms to retrieve exact saved text." : "")
    // A stable ID keeps this prefix reusable as tool results arrive.
    var brief = AgentMessage(id: "rolling:\(lastOlder.id)", role: .user, content: [.text(heading)] + attachments)
    projection.messages.insert(brief, at: context.instructions.count)
    let baseTokens = estimate(projection)
    guard baseTokens <= limit else { return nil }
    // Allocate a fixed small part of the window to old evidence even when
    // there is more room. UTF-8 bytes are bounded before provider encoding.
    let excerptBudget = min(4_800, max(0, target / 4), max(0, limit - baseTokens))
    let snippets = excerpts(from: older, byteBudget: excerptBudget, includeIDs: canRecall)
    if !snippets.isEmpty {
      brief.content[0] = .text(heading + "\n\n" + snippets)
      projection.messages[context.instructions.count] = brief
    }
    let tokens = snippets.isEmpty ? baseTokens : estimate(projection)
    guard tokens <= limit else {
      brief.content[0] = .text(heading)
      projection.messages[context.instructions.count] = brief
      return Projection(messages: projection.messages, omitted: older.count, tokens: baseTokens, clippedResults: clippedResults)
    }
    return Projection(messages: projection.messages, omitted: older.count, tokens: tokens, clippedResults: clippedResults)
  }

  /// Allocate roughly 1/16 of a window per tool batch and retain up to
  /// four such batches of bodies. Only change the provider's copy. The
  /// transcript keeps the exact structured data, commands and attachments.
  static func sourceBudget(window: Int?) -> Int {
    min(24_000, max(768, (window ?? 16_384) / 16 * 3))
  }

  static func projectSources(
    _ messages: inout [AgentMessage], activeTaskID: String?, batchBytes: Int
  ) {
    let protected = AgentPromptContext.protectedInstructionMessageIDs(
      in: messages, activeTaskID: activeTaskID)
    let recalls = MaiContextTools.recallCallIDs(in: messages)
    var remaining = batchBytes * 4
    var upper = messages.endIndex
    while upper > 0 {
      guard messages[upper - 1].role == .tool else { upper -= 1; continue }
      var lower = upper - 1
      while lower > 0 && messages[lower - 1].role == .tool { lower -= 1 }
      let count = messages[lower..<upper].reduce(0) { $0 + $1.toolResults.count }
      let share = max(192, min(remaining, batchBytes) / max(1, count))
      for index in lower..<upper where !protected.contains(messages[index].id) {
        let id = messages[index].id
        messages[index].content = messages[index].content.map { part in
          guard case .toolResult(var result) = part else { return part }
          let body = AgentSmartContextPrompt.describe(part)
          remaining = max(0, remaining - min(share, body.utf8.count))
          guard body.utf8.count > share, !recalls.contains(result.callID) else { return part }
          let reference = "\n[Excerpt. Search with context_recall id \(id) and queries, or page by offset.]"
          result.content = [.text(excerpt(body, bytes: max(64, share - reference.utf8.count)) + reference)]
            + result.content.flatMap(AgentSmartContextPrompt.binaryAttachments)
          result.structuredContent = nil
          return .toolResult(result)
        }
      }
      upper = lower
    }
  }

  /// As a last resort, provide a readable page of a result that cannot fit.
  /// Keep the call ID, error flag, attachments and all recorded source data.
  private static func boundToolResults(
    in messages: inout [AgentMessage], protected: Set<String>, budget: Int
  ) -> Int {
    let recallCalls = MaiContextTools.recallCallIDs(in: messages)
    let resultCount = messages.reduce(0) { count, message in
      count + (protected.contains(message.id) ? 0 : message.toolResults.count)
    }
    let allowance = min(1_200, max(128, budget / max(1, resultCount)))
    var clipped = 0
    for index in messages.indices where !protected.contains(messages[index].id) {
      let id = messages[index].id
      messages[index].content = messages[index].content.map { part in
        guard case .toolResult(var result) = part, !recallCalls.contains(result.callID) else { return part }
        let body = AgentSmartContextPrompt.describe(part)
        let reference = "\n[Large tool result excerpt. Read the saved result with context_recall id \(id).]"
        guard body.utf8.count > allowance + reference.utf8.count else { return part }
        result.content = [.text(excerpt(body, bytes: allowance) + reference)]
          + result.content.flatMap(AgentSmartContextPrompt.binaryAttachments)
        result.structuredContent = nil
        clipped += 1
        return .toolResult(result)
      }
    }
    return clipped
  }

  private static func excerpts(from older: [AgentMessage], byteBudget: Int, includeIDs: Bool) -> String {
    var remaining = byteBudget
    var snippets: [(index: Int, text: String)] = []
    let indexed = older.enumerated().reversed()
    // Save some room for user requirements even if tool output dominated the
    // last few exchanges. Present the selected excerpts in transcript order.
    for userMessages in [true, false] {
      let reserve = userMessages ? byteBudget / 2 : 0
      for (index, message) in indexed where (message.role == .user) == userMessages {
        guard remaining - reserve >= 96 else { break }
        let label = includeIDs ? "\(message.role.rawValue) [\(message.id)]: " : "\(message.role.rawValue): "
        let allowance = min(560, remaining - reserve - label.utf8.count - 2)
        guard allowance >= 32 else { continue }
        let source = AgentSmartContextPrompt.evidenceText(message)
        guard !source.isEmpty else { continue }
        let text = label + excerpt(source, bytes: allowance)
        snippets.append((index, text))
        remaining -= text.utf8.count + 2
      }
    }
    return snippets.sorted { $0.index < $1.index }.map(\.text).joined(separator: "\n\n")
  }

  private static func excerpt(_ text: String, bytes: Int) -> String {
    guard text.utf8.count > bytes else { return text }
    let marker = "\n[…]\n"
    // UTF-8 replacement characters at cut boundaries can each add two bytes.
    let body = bytes - marker.utf8.count - 4
    let end = body / 3
    return String(decoding: text.utf8.prefix(body - end), as: UTF8.self)
      + marker + String(decoding: text.utf8.suffix(end), as: UTF8.self)
  }
}
