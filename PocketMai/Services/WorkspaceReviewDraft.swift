import Foundation
import MaiACP
import MaiCore

extension WorkspaceReviewDraft {
  static func collect(from messages: [ChatMessage], isResponding: Bool) -> [Self] {
    let toolRun =
      #/<tool_run\b[^>]*>\s*(github_pr(?:_diff|_comments)?|github_issue|github_review|github_comment) tool \(([^\n]*)\):\n([\s\S]*?)<\/tool_run>/#
    var inputs: [Message] = []
    for message in messages {
      if Task.isCancelled { return [] }
      guard [.user, .assistant, .tool].contains(message.role) else { continue }
      let tools = message.role == .user ? [] : message.text.matches(of: toolRun).compactMap { match -> Message.Tool? in
        guard let values = try? JSONDecoder().decode(JSONValue.self, from: Data(match.2.utf8)).objectValue
        else { return nil }
        return Message.Tool(name: String(match.1), arguments: values,
          result: String(match.3).trimmingCharacters(in: .whitespacesAndNewlines))
      }
      inputs.append(Message(id: message.id, role: message.role.rawValue, text: message.text,
        presentationText: message.presentationText, createdAt: message.createdAt, tools: tools))
    }
    return collect(from: inputs, isResponding: isResponding)
  }
}
