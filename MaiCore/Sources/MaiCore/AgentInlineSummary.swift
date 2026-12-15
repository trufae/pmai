import Foundation

enum AgentInlineSummary {
  private static let openingTag = "<SUMMARY>"
  private static let closingTag = "</SUMMARY>"
  private static let maximumBytes = 4_096

  static let instructions = """
    When ready to give a final answer, start your response with <SUMMARY> and end that block with </SUMMARY>. Then write the normal answer to the user. The block is private conversation context for your next turn. It replaces the past messages, so merge any previous summary with new facts, user constraints, decisions, and the outcome you are about to report. Keep only details needed to continue, with exact identifiers, values, and unresolved work where relevant. Aim for 150 words or fewer. Omit small talk and hidden reasoning. While you still need to call tools, follow the tool protocol as usual and leave the summary for the final answer. If you send the final answer using respond, put the block at the start of its content.
    """

  static let toolLoopInstructions = """
    When the tool work is finished, start your final reply with a private <SUMMARY>…</SUMMARY> block, followed by the normal answer to the user. The block carries this task's tool findings into later conversation. Keep relevant outcomes, exact paths, IDs and values, unresolved errors and uncertainty. Distinguish completed actions from attempts. Skip duplicate calls, superseded results, unrelated history and hidden reasoning. Aim for 150 words or fewer. While tools are still needed, follow the tool protocol without a summary. If you use respond for the final answer, put the block at the start of its content.
    """

  /// A leading envelope is private even when the provider cuts it short.
  /// Leave occurrences in the ordinary answer alone.
  static func extract(from message: inout AgentMessage) -> String? {
    let text = textParts(in: message).joined()
    let visible = MessageContentFilter.removingReasoningSections(from: text)
    let start = visible.drop(while: \.isWhitespace)
    if start.isEmpty { return nil }
    let prefix = start.prefix(openingTag.count).uppercased()
    guard prefix == openingTag else {
      if openingTag.hasPrefix(prefix), prefix != "<" { replaceText(in: &message, with: "") }
      return nil
    }
    let body = start.dropFirst(openingTag.count)
    guard let end = body.range(of: closingTag, options: [.caseInsensitive, .literal]) else {
      replaceText(in: &message, with: "")
      return nil
    }
    let summary = body[..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    let answer = body[end.upperBound...].drop(while: \.isNewline)
    replaceText(in: &message, with: String(answer))
    guard !summary.isEmpty, summary.utf8.count <= maximumBytes,
      summary.range(of: openingTag, options: [.caseInsensitive, .literal]) == nil
    else { return nil }
    return summary
  }

  static func textParts(in message: AgentMessage) -> [String] {
    message.content.compactMap { part in
      if case .text(let text) = part { return text }
      return nil
    }
  }

  private static func replaceText(in message: inout AgentMessage, with answer: String) {
    let index = message.content.firstIndex {
      if case .text = $0 { return true }
      return false
    } ?? message.content.endIndex
    message.content.removeAll {
      if case .text = $0 { return true }
      return false
    }
    if !answer.isEmpty { message.content.insert(.text(answer), at: index) }
  }

  static func checkpoint(_ summary: String, at answerID: String, in history: [AgentMessage]) -> [AgentMessage] {
    let working = AgentConversationContext.messages(from: history)
    guard let answer = working.last, answer.id == answerID, !answer.isPinned else { return history }
    let transcript = AgentTranscript(messages: working)
    let pinned = Set(working.indices.filter { working[$0].isPinned }
      .flatMap { transcript.linkedRemovalIndexes(for: $0) })
    let retained = working.enumerated().compactMap { index, message in
      AgentPromptContext.isInstruction(message) || pinned.contains(index) ? message : nil
    }
    // The final answer anchors a working-context revision. History and
    // normal exports still see the original, user-visible assistant answer.
    let replacement = AgentMessage(id: answerID, role: .user,
      content: "Conversation so far (assistant summary):\n\n" + summary)
    return AgentConversationContext.replacing(history, with: retained + [replacement])
  }
}
