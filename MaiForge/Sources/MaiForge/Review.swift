import Foundation

public enum Verdict: String, CaseIterable, Sendable {
  case comment = "Comment", approve = "Approve", changes = "Request changes"
}

public struct Annotation: Identifiable, Codable, Hashable, Sendable {
  public let id: UUID
  public let oldPath: String
  public let path: String
  public let oldLine: Int?
  public let newLine: Int?
  public let body: String

  public init(oldPath: String, path: String, oldLine: Int?, newLine: Int?, body: String) {
    id = UUID()
    self.oldPath = oldPath
    self.path = path
    self.oldLine = oldLine
    self.newLine = newLine
    self.body = body
  }
}

extension Forge {
  func checkedHead(_ item: Ticket) async throws -> String {
    guard item.board == .pulls, let head = item.revision, !head.isEmpty,
      try await detail(item).revision == head else { throw ForgeError.changed }
    return head
  }

  public func diff(_ item: Ticket) async throws -> String {
    guard item.board == .pulls else { throw ForgeError.unsupported }
    let path = try route(.pulls, item.id)
    let suffix = gitlab ? "/raw_diffs" : kind == .gitea ? ".diff" : ""
    let data = try await send(path + suffix, accept: kind == .github ? "application/vnd.github.diff" : "*/*")
    _ = try await checkedHead(item)
    return String(decoding: data, as: UTF8.self)
  }

  public func reviewHistory(_ item: Ticket, inline: Bool, page: Int = 1) async throws -> Page<Reply> {
    guard item.board == .pulls, !gitlab, !inline || kind == .github else { throw ForgeError.unsupported }
    let path = try route(.pulls, item.id) + (inline ? "/comments" : "/reviews")
    let values = try await rows(path, page: page)
    return Page(items: try values.map { row in
      let note = try reply(row)
      return Reply(kind: inline ? .inline : kind == .github ? .review : .readOnly,
        reactions: note.reactions, rootCommentID: (row["in_reply_to_id"] as? NSNumber)?.stringValue, id: note.id, author: note.author, body: note.body,
        location: note.location ?? row["state"] as? String, date: note.date, avatar: note.avatar)
    }, hasMore: values.count == 30)
  }

  public func replyInline(_ note: Reply, on item: Ticket, body: String) async throws {
    let root = note.rootCommentID ?? note.id
    guard kind == .github, item.board == .pulls, note.kind == .inline, !root.isEmpty,
      root.utf8.allSatisfy({ (48...57).contains($0) }) else { throw ForgeError.unsupported }
    let path = try route(.pulls, item.id) + "/comments/\(root)/replies"
    _ = try await send(path, "POST", ["body": body])
  }

  public func review(_ item: Ticket, verdict: Verdict, body: String, notes: [Annotation] = []) async throws {
    let path = try route(.pulls, item.id)
    let head = try await checkedHead(item)
    if gitlab {
      // GitLab publishes discussions one at a time. Never retry part of a batch.
      switch verdict {
      case .approve where notes.isEmpty && body.isEmpty:
        _ = try await send(path + "/approve", "POST", ["sha": head])
      case .comment where notes.isEmpty:
        try await comment(item, body: body)
      case .comment where notes.count == 1 && body.isEmpty:
        let note = notes[0]
        let mr = try object(await send(path))
        guard let refs = mr["diff_refs"] as? Object,
          let base = refs["base_sha"] as? String, let start = refs["start_sha"] as? String,
          refs["head_sha"] as? String == head else { throw ForgeError.changed }
        var position: Object = ["position_type": "text", "base_sha": base, "head_sha": head,
          "start_sha": start, "new_path": note.path, "old_path": note.oldPath]
        position["new_line"] = note.newLine
        position["old_line"] = note.oldLine
        _ = try await send(path + "/discussions", "POST", ["body": note.body, "position": position])
      default: throw ForgeError.unsupported
      }
      return
    }
    let event = switch verdict {
    case .approve: kind == .github ? "APPROVE" : "APPROVED"
    case .changes: "REQUEST_CHANGES"
    case .comment: "COMMENT"
    }
    let comments: [Object] = try notes.map { note in
      guard let line = note.newLine ?? note.oldLine, line > 0 else { throw ForgeError.invalidResponse }
      var fields: Object = ["path": note.path, "body": note.body]
      if kind == .github {
        fields["line"] = line
        fields["side"] = note.newLine == nil ? "LEFT" : "RIGHT"
      } else {
        fields[note.newLine == nil ? "old_position" : "new_position"] = line
      }
      return fields
    }
    _ = try await send(path + "/reviews", "POST", ["commit_id": head, "event": event,
      "body": body, "comments": comments])
  }
}

struct PullActionError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

public enum PullMergeMethod: String, CaseIterable, Sendable {
  case squash, rebase, merge
}

extension Forge {
  public func mergePull(_ item: Ticket, method: PullMergeMethod, title: String, message: String,
    fallback: (@Sendable () async throws -> GitHubCLI)? = nil) async throws {
    do {
      try await mergeReviewedPull(item, method: method, title: title, message: message)
    } catch ForgeError.githubForbidden(let reason, false) {
      guard canUseRemoteFallback, let fallback else {
        throw ForgeError.githubForbidden(message: reason, rateLimited: false)
      }
      // A definitive refusal is safe to retry once. Revalidate the original PR under the host identity.
      try Task.checkCancellation()
      do {
        let remote = try await Forge(.github, server: ForgeKind.github.defaultServer, project: project, cli: fallback())
        try await remote.mergeReviewedPull(item, method: method, title: title, message: message)
      } catch {
        throw PullActionError(message: "GitHub (HTTP 403) · \(reason)\nRemote gh · \(error.localizedDescription)")
      }
    }
  }

  private func mergeReviewedPull(_ item: Ticket, method: PullMergeMethod, title: String, message: String) async throws {
    guard kind == .github, item.board == .pulls, item.state == "open", item.draft == false,
      let sha = item.revision, !sha.isEmpty, let base = item.baseBranch, !base.isEmpty else { throw ForgeError.unsupported }
    let fresh = try await detail(item)
    guard fresh.state == "open", fresh.draft == false, fresh.revision == sha,
      fresh.baseBranch == base, fresh.nodeID == item.nodeID else { throw ForgeError.changed }
    var body = ["merge_method": method.rawValue, "sha": sha]
    if method != .rebase {
      let subject = title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !subject.isEmpty, !subject.contains(where: \.isNewline) else { throw ForgeError.invalidResponse }
      body["commit_title"] = subject
      body["commit_message"] = message
    }
    try Task.checkCancellation()
    let result = try object(await send(route(.pulls, item.id) + "/merge", "PUT", body))
    guard result["merged"] as? Bool == true else {
      throw PullActionError(message: result["message"] as? String ?? "GitHub did not merge this pull request.")
    }
  }
}
