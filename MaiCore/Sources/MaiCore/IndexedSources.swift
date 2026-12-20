import Foundation

/// Runtime-local snapshots. A handle is usable only while its originating
/// result remains in the caller's conversation, including after projection.
package actor IndexedSources {
  package typealias Validation = @Sendable () -> Bool

  private struct Snapshot {
    let owner: String
    let label: String
    let text: String
    let valid: Validation
    var index: MaiVectorDatabase?
  }

  private let capacity: Int
  private var bytes = 0
  private var snapshots: [String: Snapshot] = [:]
  private var recent: [String] = []
  // Sparse postings can be much larger than the text. Keep only the most
  // recently queried index and use literal lookup for oversized sources.
  private var indexed: String?

  package init(capacity: Int = 32_000_000) {
    self.capacity = capacity
  }

  private func remove(_ id: String) {
    if let old = snapshots.removeValue(forKey: id) { bytes -= old.text.utf8.count }
    recent.removeAll { $0 == id }
  }

  package func retain(
    owner: String, label: String, text: String, sourceID: String? = nil, valid: @escaping Validation = { true }
  ) -> String? {
    let size = text.utf8.count
    guard size > 0, size <= capacity else { return nil }
    if let sourceID, let existing = snapshots[sourceID] {
      guard existing.owner == owner else { return nil }
      recent.removeAll { $0 == sourceID }
      recent.append(sourceID)
      return sourceID
    }
    if sourceID == nil, let id = recent.last(where: { id in
      guard let old = snapshots[id], old.owner == owner, old.label == label,
        old.text.utf8.count == size else { return false }
      return old.text.utf8.elementsEqual(text.utf8) && old.valid()
    }) {
      recent.removeAll { $0 == id }
      recent.append(id)
      return id
    }
    while let oldest = recent.first, bytes > capacity - size || recent.count >= 32 {
      remove(oldest)
    }
    let id = sourceID ?? UUID().uuidString
    snapshots[id] = Snapshot(owner: owner, label: label, text: text, valid: valid)
    bytes += size
    recent.append(id)
    return id
  }

  func recall(
    owner: String, id: String, queries: [String], offset: Int, limit: Int, ranked: Bool = true
  ) throws -> ToolOutput {
    guard var source = snapshots[id], source.owner == owner else {
      return ToolOutput(text: "Error: source unavailable or expired. Read the original again.", isError: true)
    }
    guard source.valid() else {
      remove(id)
      return ToolOutput(text: "Error: source changed or access expired. Read the original again.", isError: true)
    }
    recent.removeAll { $0 == id }
    recent.append(id)
    let text = source.text
    let label = String(source.label.prefix(256))
    guard offset >= 0, let start = text.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex)
    else { return ToolOutput(text: "Error: offset outside source.", isError: true) }
    let budget = min(4000, max(128, limit))
    if queries.isEmpty {
      let end = text.index(start, offsetBy: budget, limitedBy: text.endIndex) ?? text.endIndex
      let next = end == text.endIndex ? "End of source." : "Next offset: \(offset + budget)."
      return ToolOutput(text: "\(label) at offset \(offset)\n\(text[start..<end])\n\(next)")
    }

    guard queries.count <= 8, queries.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 512 }) else {
      return ToolOutput(text: "Error: supply up to eight nonempty queries of at most 512 bytes each.", isError: true)
    }
    var groups: [[Hit]] = []
    for query in queries {
      try Task.checkCancellation()
      var hits: [Hit] = []
      var cursor = start
      while hits.count < 8, cursor < text.endIndex,
        let match = text.range(of: query, options: [.literal, .caseInsensitive], range: cursor..<text.endIndex)
      {
        let line = text.lineRange(for: match)
        hits.append(Hit(line: line, anchor: match.lowerBound))
        cursor = line.upperBound
      }
      groups.append(hits)
    }
    if ranked, groups.contains(where: { $0.isEmpty }), text.utf8.count <= 2_000_000 {
      if source.index == nil {
        try Task.checkCancellation()
        var database = MaiVectorDatabase()
        try database.replace(with: MaiVectorChunker.chunks(text: text, source: id))
        if let indexed { snapshots[indexed]?.index = nil }
        indexed = id
        source.index = database
        snapshots[id] = source
      }
      // Rank passages, but show only the lines that explain the match.
      for i in groups.indices where groups[i].isEmpty {
        try Task.checkCancellation()
        let terms = Set(MaiVectorTokenizer.frequencies(queries[i]).keys)
        let matches = try source.index?.query(queries[i], limit: 6) ?? []
        for match in matches {
          let lines = match.chunk.text.split(separator: "\n")
          var best = 0
          var candidate: Substring?
          for line in lines {
            let score = terms.intersection(MaiVectorTokenizer.frequencies(String(line)).keys).count
            if score > best { best = score; candidate = line }
          }
          if let candidate, let range = text.range(of: String(candidate), options: .literal, range: start..<text.endIndex) {
            groups[i].append(Hit(line: text.lineRange(for: range), anchor: range.lowerBound))
          }
        }
      }
    }
    try Task.checkCancellation()
    var seen = Set<String.Index>()
    var selected: [(String.Index, String)] = []
    var remaining = budget
    // Round robin keeps one frequent term from crowding out the others.
    for rank in 0..<8 {
      for hits in groups where rank < hits.count && remaining > 48 && selected.count < 12 {
        let hit = hits[rank]
        guard seen.insert(hit.line.lowerBound).inserted else { continue }
        let width = min(remaining - 32, min(600, max(96, budget / max(2, queries.count))))
        let left = text.index(hit.anchor, offsetBy: -(width / 3), limitedBy: hit.line.lowerBound)
          ?? hit.line.lowerBound
        let excerpt = text[left..<hit.line.upperBound].prefix(width)
        let row = excerpt.trimmingCharacters(in: .newlines)
        selected.append((left, row))
        remaining -= row.count + 32
      }
    }
    // Count each character once, even when several hits are near EOF.
    var cursor = text.startIndex
    var line = 1
    var position = 0
    var output: [String] = []
    for (index, row) in selected.sorted(by: { $0.0 < $1.0 }) {
      try Task.checkCancellation()
      for character in text[cursor..<index] {
        if character.isNewline { line += 1 }
        position += 1
      }
      cursor = index
      output.append("L\(line) @\(position): " + row)
    }
    let body = output.isEmpty ? "No matches. Try an exact identifier or read by offset." : output.joined(separator: "\n")
    return ToolOutput(text: "\(label) (line @character offset)\n\(body)")
  }

  private struct Hit {
    let line: Range<String.Index>
    let anchor: String.Index
  }
}

/// Installed only for a tool call whose agent has opted in and can recall.
package struct IndexedSourceScope: Sendable {
  @TaskLocal package static var current: IndexedSourceScope?
  let store: IndexedSources
  let owner: String
  package let byteBudget: Int

  package func retain(
    label: String, text: String, sourceID: String? = nil, valid: @escaping IndexedSources.Validation = { true }
  ) async -> String? {
    await store.retain(owner: owner, label: label, text: text, sourceID: sourceID, valid: valid)
  }

  func recall(_ args: [String: JSONValue], in transcript: [AgentMessage]) async throws -> ToolOutput {
    let history = AgentConversationContext.messages(from: transcript, includingToolLoopEvidence: true)
    var queries: [String] = []
    if let values = args["queries"]?.arrayValue {
      queries = values.compactMap(\.stringValue)
      guard !queries.isEmpty, queries.count == values.count else {
        return ToolOutput(text: "Error: queries must contain search strings.", isError: true)
      }
    } else if let query = args["query"]?.stringValue {
      queries = [query]
    }
    var sources: [String] = []
    var seen = Set<String>()
    for message in history.reversed() {
      for result in message.toolResults {
        let metadata = result.structuredContent?.objectValue
        let reads = metadata?["reads"]?.arrayValue ?? []
        let ids = [metadata?["indexed_source"]?.stringValue] + reads.map {
          $0.objectValue?["metadata"]?.objectValue?["indexed_source"]?.stringValue
        }
        for id in ids.compactMap({ $0 }) where seen.insert(id).inserted {
          sources.append(id)
        }
      }
    }
    let limit = min(args["limit"]?.intValue ?? 2000, byteBudget / 2)
    if args["source_id"] == nil && args["id"] == nil && !queries.isEmpty {
      guard !sources.isEmpty else {
        return ToolOutput(text: "Error: no indexed sources in this chat. Read a file or page first.", isError: true)
      }
      // Search exact terms together without building a new sparse index
      // for every file where the symbol is absent.
      let recent = sources.prefix(4)
      var results: [String] = []
      var failed = true
      for source in recent {
        let result = try await store.recall(owner: owner, id: source, queries: queries,
          offset: args["offset"]?.intValue ?? 0, limit: limit / recent.count, ranked: false)
        failed = failed && result.isError
        results.append(result.text)
      }
      return ToolOutput(text: results.joined(separator: "\n"), isError: failed)
    }
    let id: String
    if let source = args["source_id"]?.stringValue {
      guard args["id"] == nil, seen.contains(source) else {
        return ToolOutput(text: "Error: no such retained source in this conversation.", isError: true)
      }
      id = source
    } else {
      let excluded = MaiContextTools.recallCallIDs(in: history)
      guard let messageID = args["id"]?.stringValue,
        let message = history.first(where: { $0.id == messageID && $0.role == .tool }),
        !message.toolResults.isEmpty, message.toolResults.allSatisfy({ !excluded.contains($0.callID) }),
        let handle = await retain(label: "Saved result " + messageID,
          text: AgentSmartContextPrompt.evidenceText(message))
      else { return ToolOutput(text: "Error: supply source_id or a retained tool message id.", isError: true) }
      id = handle
    }
    return try await store.recall(owner: owner, id: id, queries: queries,
      offset: args["offset"]?.intValue ?? 0, limit: limit)
  }
}
