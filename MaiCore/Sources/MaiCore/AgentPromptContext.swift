import Foundation

/// A model-call view of a stored chat. Instructions are host-loaded context,
/// not conversational evidence for a summarizer to rewrite. Stored messages
/// remain unchanged, including the original skill calls and their results.
struct AgentPromptContext {
  var instructions: [AgentMessage]
  let conversation: [AgentMessage]
  let preservedConversation: [AgentMessage]

  init(messages: [AgentMessage], activeTaskID: String? = nil) {
    let messages = AgentConversationContext.messages(from: messages)
    self.instructions = messages.filter(Self.isInstruction)
    // Keep discoveries at their original calls so each lookup appends to the cached prefix.
    conversation = AgentSkillContext.conversation(in: messages).filter { !Self.isInstruction($0) }
      .map { message in
        guard Self.isLegacySummary(message) else { return message }
        var evidence = message
        evidence.role = .user
        return evidence
      }
    // Keep exact current task text and skill receipts even when the compact
    // model omits them. Whole mixed exchanges preserve tool-call pairing.
    var retained = Self.protectedInstructionMessageIDs(in: messages, activeTaskID: activeTaskID)
    if let task = messages.last(where: { $0.role == .user }) { retained.insert(task.id) }
    preservedConversation = conversation.filter { retained.contains($0.id) }
  }

  var summaryConversation: [AgentMessage] {
    AgentToolCatalogContext.receipts(in: AgentSkillContext.conversation(in: conversation, receiptsOnly: true))
  }

  static func isLegacySummary(_ message: AgentMessage) -> Bool {
    message.role == .system && message.text.hasPrefix("Conversation summary (compacted):")
  }

  static func isInstruction(_ message: AgentMessage) -> Bool {
    (message.role == .system || message.role == .developer) && !isLegacySummary(message)
  }

  static func protectedInstructionMessageIDs(
    in messages: [AgentMessage], activeTaskID: String? = nil
  ) -> Set<String> {
    var retained = AgentSkillContext.protectedMessageIDs(in: messages, activeTaskID: activeTaskID)
      .union(AgentToolCatalogContext.protectedMessageIDs(in: messages, activeTaskID: activeTaskID))
    if let activeTaskID, let start = messages.firstIndex(where: { $0.id == activeTaskID }) {
      retained.formUnion(messages[start...].filter { $0.role == .user }.map(\.id))
    }
    let pins = messages.indices.filter { messages[$0].isPinned || messages[$0].toolCalls.contains(where: AskUserTool.matches) }
    if !pins.isEmpty {
      let transcript = AgentTranscript(messages: messages)
      for pin in pins {
        // Keep both halves of a pinned tool exchange together.
        for linked in transcript.linkedRemovalIndexes(for: pin) {
          retained.insert(messages[linked].id)
        }
      }
    }
    return retained
  }

  /// Freeze membership at reduction time. A lookup appended later must not
  /// jump ahead of the conversation the provider has already processed.
  static func loadIDs(in messages: [AgentMessage]) -> [String] {
    messages.compactMap { message in
      guard message.role == .assistant, message.providerState == nil else { return nil }
      let calls = message.toolCalls
      guard !calls.isEmpty, calls.allSatisfy({ call in
        ToolProxy.isDiscovery(call) || MaiSkillTools.invokedSkillName(for: call) != nil
      }) else { return nil }
      return message.id
    }
  }

  /// Pack complete discovery/skill batches just after their user prompt.
  /// Never move calls across tasks or split mixed batches. MCP results retain
  /// the tool role and ordinary operations keep their original chronology.
  static func packingLoads(_ messages: [AgentMessage], ids: [String]) -> [AgentMessage] {
    guard !ids.isEmpty else { return messages }
    let selected = Set(ids)
    var output: [AgentMessage] = []
    var pending: [AgentMessage] = []
    var index = 0
    while index < messages.count {
      let message = messages[index]
      if message.role == .user || isInstruction(message)
        || (message.role == .assistant && message.toolCalls.isEmpty) {
        output += pending
        pending.removeAll(keepingCapacity: true)
        output.append(message)
        index += 1
        continue
      }
      var end = index + 1
      if message.role == .assistant && selected.contains(message.id) {
        while end < messages.count && messages[end].role == .tool { end += 1 }
        let results = messages[(index + 1)..<end].flatMap(\.toolResults)
        if !results.isEmpty, results.allSatisfy({ !$0.isError }),
          results.map(\.callID).sorted() == message.toolCalls.map(\.id).sorted() {
          output += messages[index..<end]
          index = end
          continue
        }
      }
      pending += messages[index..<end]
      index = end
    }
    return output + pending
  }

  func messages(brief: String? = nil) -> [AgentMessage] {
    guard let brief else { return instructions + conversation }
    let retained = Set(preservedConversation.map(\.id))
    let attachments = conversation.filter { !retained.contains($0.id) }
      .flatMap { $0.content.flatMap(AgentSmartContextPrompt.binaryAttachments) }
    return instructions
      + [AgentMessage(role: .user, content: [.text(brief)] + attachments)]
      + Self.packingLoads(preservedConversation, ids: Self.loadIDs(in: preservedConversation))
  }
}

/// A proxy catalog is host-provided schema, even though loading it is logged
/// as a tool exchange. Identify it by the call, never by output text.
private enum AgentToolCatalogContext {
  private static func currentTurn(in messages: [AgentMessage], activeTaskID: String?) -> ArraySlice<
    AgentMessage
  > {
    let start =
      activeTaskID.flatMap { id in messages.firstIndex { $0.id == id } }
      ?? messages.lastIndex { $0.role == .user } ?? messages.startIndex
    return messages[start...]
  }

  static func receipts(in messages: [AgentMessage]) -> [AgentMessage] {
    let calls = Set(
      messages.flatMap(\.toolCalls).filter(ToolProxy.isDiscovery).map(\.id))
    guard !calls.isEmpty else { return messages }
    return messages.map { message in
      var projected = message
      if message.role == .tool {
        projected.content = message.content.map { part in
          guard case .toolResult(var result) = part, !result.isError, calls.contains(result.callID)
          else { return part }
          result.content =
            [
              .text(
                "[Tool catalog loaded by list-tools, call \(result.callID).]"
              )
            ]
            + result.content.flatMap(AgentSmartContextPrompt.binaryAttachments)
          result.structuredContent = nil
          return .toolResult(result)
        }
      }
      return projected
    }
  }

  static func protectedMessageIDs(in messages: [AgentMessage], activeTaskID: String?) -> Set<String>
  {
    let current = currentTurn(in: messages, activeTaskID: activeTaskID)
    let successful = Set(current.flatMap(\.toolResults).filter { !$0.isError }.map(\.callID))
    let exchanges = current.filter { message in
      message.role == .assistant
        && message.toolCalls.contains {
          ToolProxy.isDiscovery($0) && successful.contains($0.id)
        }
    }
    let paired = Set(exchanges.flatMap(\.toolCalls).map(\.id))
    return Set(
      exchanges.map(\.id)
        + current.filter {
          $0.role == .tool && $0.toolResults.contains { paired.contains($0.callID) }
        }.map(\.id))
  }
}
