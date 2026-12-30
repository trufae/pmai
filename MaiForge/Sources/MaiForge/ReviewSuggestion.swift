import Foundation

public struct ReviewSuggestion: Sendable, Equatable {
  public let path: String
  public let lines: ClosedRange<Int>
  public let revision: String
  public let replacement: [String]

  static func parse(_ row: Object) -> [Self] {
    guard row["side"] as? String == "RIGHT", let end = row["line"] as? Int,
      let path = row["path"] as? String, !path.isEmpty,
      let revision = row["commit_id"] as? String, !revision.isEmpty,
      let body = row["body"] as? String, body.contains("suggestion") else { return [] }
    let start = row["start_line"] as? Int ?? end
    guard start > 0, start <= end, (row["start_side"] as? String ?? "RIGHT") == "RIGHT" else { return [] }

    // Track other fences too, so examples inside a larger code block aren't actionable.
    var result: [Self] = []
    var fence = ""
    var code: [String]?
    for line in body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
      let marker = line.trimmingCharacters(in: .whitespaces)
      if fence.isEmpty {
        guard let first = marker.first, first == "`" || first == "~" else { continue }
        let prefix = marker.prefix { $0 == first }
        guard prefix.count >= 3 else { continue }
        fence = String(prefix)
        if marker.dropFirst(prefix.count) == "suggestion" { code = [] }
      } else if marker.hasPrefix(fence), marker.allSatisfy({ $0 == fence.first }) {
        if let code {
          result.append(Self(path: path, lines: start...end, revision: revision, replacement: code))
        }
        code = nil
        fence = ""
      } else {
        code?.append(line)
      }
    }
    return result
  }

  func applying(to data: Data) throws -> Data {
    guard let source = String(data: data, encoding: .utf8), !source.contains("\0") else {
      throw GitHubActionError(message: "Suggestions require a UTF-8 text file.")
    }
    // Swift treats CRLF as one Character. Keep every untouched line ending verbatim.
    var start = source.startIndex
    for _ in 1..<lines.lowerBound {
      guard let newline = source[start...].firstIndex(where: { $0 == "\n" || $0 == "\r\n" })
      else { throw ForgeError.changed }
      start = source.index(after: newline)
    }
    var end = start
    var separator = start > source.startIndex && source[source.index(before: start)] == "\r\n" ? "\r\n" : "\n"
    var terminated = false
    for _ in lines {
      guard end < source.endIndex else { throw ForgeError.changed }
      if let newline = source[end...].firstIndex(where: { $0 == "\n" || $0 == "\r\n" }) {
        separator = String(source[newline])
        end = source.index(after: newline)
        terminated = true
      } else {
        end = source.endIndex
        terminated = false
      }
    }
    let text = replacement.joined(separator: separator) + (terminated && !replacement.isEmpty ? separator : "")
    var updated = source
    updated.replaceSubrange(start..<end, with: text)
    let result = Data(updated.utf8)
    guard result != data else { throw GitHubActionError(message: "This suggestion makes no changes.") }
    return result
  }
}

extension Forge {
  public func applySuggestion(_ suggestion: ReviewSuggestion, from note: Reply, on item: Ticket) async throws {
    guard kind == .github, item.board == .pulls, item.state == "open", note.kind == .inline,
      note.suggestions.contains(suggestion), suggestion.revision == item.revision,
      let repo = item.headRepository, !repo.isEmpty, let branch = item.headBranch, !branch.isEmpty,
      !note.id.isEmpty, note.id.allSatisfy(\.isNumber) else { throw ForgeError.unsupported }
    let fresh = try await detail(item)
    guard fresh.state == "open", fresh.revision == item.revision, fresh.headRepository == repo,
      fresh.headBranch == branch, fresh.nodeID == item.nodeID else { throw ForgeError.changed }
    let comment = try object(await send("pulls/comments/" + note.id))
    guard ReviewSuggestion.parse(comment).contains(suggestion),
      comment["body"] as? String == note.body else { throw ForgeError.changed }

    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/-._~"))
    guard let path = suggestion.path.addingPercentEncoding(withAllowedCharacters: allowed),
      !path.components(separatedBy: "/").contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
      suggestion.revision.allSatisfy(\.isHexDigit) else { throw ForgeError.invalidResponse }
    let data = try await send("contents/\(path)?ref=\(suggestion.revision)", accept: "application/vnd.github.raw+json")
    let contents = try suggestion.applying(to: data).base64EncodedString()
    let input: Object = [
      "branch": ["repositoryNameWithOwner": repo, "branchName": branch],
      "expectedHeadOid": suggestion.revision,
      "message": ["headline": "Apply review suggestion to \(suggestion.path)"],
      "fileChanges": ["additions": [["path": suggestion.path, "contents": contents]]]
    ]
    try Task.checkCancellation()
    let fields = try await graphQL("""
      mutation($input: CreateCommitOnBranchInput!) {
        createCommitOnBranch(input: $input) { commit { oid } }
      }
      """, variables: ["input": input])
    guard let result = fields["createCommitOnBranch"] as? Object,
      let commit = result["commit"] as? Object, commit["oid"] is String else { throw ForgeError.invalidResponse }
  }
}
