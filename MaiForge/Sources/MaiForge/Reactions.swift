import Foundation

public enum CommentReaction: String, CaseIterable, Sendable {
  case like = "+1", dislike = "-1", laugh, hooray, confused, heart, rocket, eyes

  public var emoji: String {
    switch self {
    case .like: "👍"
    case .dislike: "👎"
    case .laugh: "😄"
    case .hooray: "🎉"
    case .confused: "😕"
    case .heart: "❤️"
    case .rocket: "🚀"
    case .eyes: "👀"
    }
  }
}

extension Forge {
  /// Only remove a reaction belonging to the authenticated user.
  public func toggleReaction(_ reaction: CommentReaction, on note: Reply) async throws -> Bool {
    guard kind == .github, note.kind == .discussion || note.kind == .inline,
      !note.id.isEmpty, note.id.utf8.allSatisfy({ (48...57).contains($0) }) else { throw ForgeError.unsupported }
    let path = (note.kind == .inline ? "pulls" : "issues") + "/comments/\(note.id)/reactions"
    let login = try await githubLogin()
    let content = reaction.rawValue.replacingOccurrences(of: "+", with: "%2B")
    var page = 1
    while true {
      let entries = try await rows(path + "?content=" + content, page: page)
      for entry in entries {
        guard entry["content"] as? String == reaction.rawValue, let user = entry["user"] as? Object,
          let author = user["login"] as? String, author.caseInsensitiveCompare(login) == .orderedSame,
          let id = entry["id"] as? Int else { continue }
        _ = try await send(path + "/\(id)", "DELETE")
        return false
      }
      if entries.count < 30 { break }
      page += 1
    }
    _ = try await send(path, "POST", ["content": reaction.rawValue])
    return true
  }
}
