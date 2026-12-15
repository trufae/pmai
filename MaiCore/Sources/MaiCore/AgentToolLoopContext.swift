import Foundation

enum AgentToolLoopContext {
  /// Carry the answer and optional handoff forward. Save every original
  /// exchange for recall, including its protocol fields and exact output.
  static func checkpoint(
    _ history: [AgentMessage], activeTaskID: String?, answerID: String, summary: String?
  ) -> [AgentMessage] {
    var working = AgentConversationContext.messages(from: history)
    guard let start = working.firstIndex(where: { $0.id == activeTaskID }),
      let end = working.indices.last, start < end, working[end].id == answerID
    else { return history }

    let task = working[(start + 1)..<end]
    let protected = AgentPromptContext.protectedInstructionMessageIDs(in: working, activeTaskID: activeTaskID)
    var results: [String: [AgentMessage]] = [:]
    for message in task {
      for result in message.toolResults { results[result.callID, default: []].append(message) }
    }

    var archived: Set<String> = []
    for message in task where !message.toolCalls.isEmpty {
      let calls = Set(message.toolCalls.map(\.id))
      guard calls.allSatisfy({ results[$0] != nil }) else { continue }
      let batch = [message] + calls.flatMap { results[$0] ?? [] }
      guard batch.allSatisfy({ entry in
        !protected.contains(entry.id) && !entry.content.contains(where: hasAttachment)
          && entry.toolResults.allSatisfy { calls.contains($0.callID) }
      }) else { continue }
      archived.formUnion(batch.map(\.id))
    }
    guard !archived.isEmpty else { return history }

    if let summary {
      working[end].content.append(.text("\n\nTool work summary for future turns:\n" + summary))
    }
    working.removeAll { archived.contains($0.id) }
    return AgentConversationContext.replacing(history, with: working).map {
      var message = $0
      if archived.contains(message.id) { message.context?.toolLoopArchived = true }
      return message
    }
  }

  private static func hasAttachment(_ part: ContentPart) -> Bool {
    switch part {
    case .file, .resource, .image, .audio: return true
    case .toolResult(let result): return result.content.contains(where: hasAttachment)
    default: return false
    }
  }
}
