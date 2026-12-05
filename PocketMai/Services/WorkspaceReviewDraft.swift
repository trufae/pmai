import Foundation
import MaiACP
import MaiCore
import MaiStandardTools

struct WorkspaceReviewTarget: Hashable, Sendable {
  enum Kind: String, Sendable { case pullRequest = "PR", mergeRequest = "MR", issue = "Issue" }

  let url: URL
  let kind: Kind
  let repository: String
  let number: Int

  var title: String { "\(repository) · \(kind.rawValue) #\(number)" }

  init?(_ value: String) {
    guard var parts = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
      let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
      let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil, parts.password == nil
    else { return nil }
    let path = parts.path.split(separator: "/")
    let marker: Int
    if host == "github.com" {
      guard path.count >= 4 else { return nil }
      marker = 2
      switch path[marker] {
      case "pull": kind = .pullRequest
      case "issues": kind = .issue
      default: return nil
      }
    } else {
      guard let dash = path.firstIndex(of: "-"), dash >= 2, dash + 2 < path.count else { return nil }
      marker = dash + 1
      switch path[marker] {
      case "merge_requests": kind = .mergeRequest
      case "issues", "work_items": kind = .issue
      default: return nil
      }
    }
    guard let number = Int(path[marker + 1]), number > 0 else { return nil }
    repository = path.prefix(host == "github.com" ? marker : marker - 1).joined(separator: "/")
    self.number = number
    var canonicalPath = path.prefix(marker + 1).map(String.init)
    if host == "github.com" {
      canonicalPath[0] = canonicalPath[0].lowercased()
      canonicalPath[1] = canonicalPath[1].lowercased()
    }
    if host != "github.com", kind == .issue { canonicalPath[marker] = "issues" }
    parts.scheme = scheme
    parts.host = host
    parts.path = "/" + (canonicalPath + [String(number)]).joined(separator: "/")
    parts.query = nil
    parts.fragment = nil
    guard let url = parts.url else { return nil }
    self.url = url
  }

  static func references(in text: String) -> [Self] {
    text.matches(of: #/https?://[^\s<>()\[\]\x60]+/#).compactMap {
      Self(String($0.output).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"'")))
    }
  }

  static func == (lhs: Self, rhs: Self) -> Bool { lhs.url == rhs.url }
  func hash(into hasher: inout Hasher) { hasher.combine(url) }
}

struct WorkspaceReviewDraft: Identifiable, Sendable {
  let id: String
  let target: WorkspaceReviewTarget
  let text: String
  let date: Date
  var isPosted = false

  static func collect(from messages: [ChatMessage], isResponding: Bool) -> [Self] {
    let reviewIntent = #/(?i)\b(review|reviews|reviewing|investigate|assess|evaluate|audit)\b/#
    let toolRun =
      #/<tool_run\b[^>]*>\s*(github_pr(?:_diff|_comments)?|github_issue|github_review|github_comment) tool \(([^\n]*)\):\n([\s\S]*?)<\/tool_run>/#
    var drafts: [WorkspaceReviewTarget: Self] = [:]
    var request: ChatMessage?
    var response: ChatMessage?
    var paths: Set<WorkspaceReviewTarget> = []
    var posted: [WorkspaceReviewTarget: Self] = [:]

    func finishTurn() {
      for (target, draft) in posted { drafts[target] = draft }
      guard let request, let response, request.presentationText.contains(reviewIntent) else { return }
      let requested = Set(WorkspaceReviewTarget.references(in: request.text))
      let referenced = Set(WorkspaceReviewTarget.references(in: response.presentationText))
      let targets = requested.isEmpty ? (paths.isEmpty ? referenced : paths) : requested
      guard targets.count == 1, let target = targets.first, posted[target] == nil else { return }
      let text = visibleText(response)
      guard !text.isEmpty else { return }
      drafts[target] = Self(id: response.id.uuidString, target: target, text: text, date: response.createdAt)
    }

    for message in messages {
      if Task.isCancelled { return [] }
      if message.role == .user {
        finishTurn()
        request = message
        response = nil
        paths.removeAll()
        posted.removeAll()
      } else if message.role == .assistant || message.role == .tool {
        guard let request else { continue }
        let isReview = request.presentationText.contains(reviewIntent)
        for match in message.text.matches(of: toolRun) {
          guard let values = try? JSONDecoder().decode(JSONValue.self, from: Data(match.2.utf8)).objectValue
          else { continue }
          let result = String(match.3).trimmingCharacters(in: .whitespacesAndNewlines)
          if match.1 == "github_review" || match.1 == "github_comment" {
            let target = match.1 == "github_review"
              ? githubTarget(arguments: values, isIssue: false)
              : Self.commentTarget(arguments: values, result: result, request: request)
            if let target, isReview || match.1 == "github_review" || drafts[target] != nil,
              let draft = postedReview(target: target, values: values, result: result, message: message)
            {
              posted[target] = draft
            }
          } else if isReview, let target = githubTarget(arguments: values, isIssue: match.1 == "github_issue") {
            paths.insert(target)
          }
        }
        if isReview, message.role == .assistant, !visibleText(message).isEmpty { response = message }
      }
    }
    if !isResponding { finishTurn() }
    return drafts.values.sorted { $0.date > $1.date }
  }

  static func onHost(_ connection: WorkspaceConnection) async throws -> [Self] {
    struct HostDraft: Decodable {
      let url: String
      let body: String
      let updated: Double
    }
    let data = try await WorkspaceCommandOutput.read("""
      if command -v gsadv >/dev/null 2>&1 &&
        gsadv --help | grep -q '^  review-drafts ' &&
        git rev-parse --is-inside-work-tree >/dev/null 2>&1
      then
        gsadv review-drafts
      fi
      """, on: connection)
    guard !data.isEmpty else { return [] }
    let drafts = try JSONDecoder().decode([HostDraft].self, from: data)
    return drafts.enumerated().compactMap { index, draft in
      guard let target = WorkspaceReviewTarget(draft.url) else { return nil }
      return Self(id: "gsadv-\(index)-\(draft.updated)", target: target, text: draft.body,
        date: Date(timeIntervalSince1970: draft.updated / 1000))
    }
  }

  private static func visibleText(_ message: ChatMessage) -> String {
    MessageContentFilter.render(message.presentationText).visibleText
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func githubTarget(arguments: [String: JSONValue], isIssue: Bool) -> WorkspaceReviewTarget? {
    guard let rawRepo = arguments["repo"]?.stringValue, let repo = MaiGitHubTool.repoPath(rawRepo),
      let number = arguments["number"]?.intValue
    else { return nil }
    return WorkspaceReviewTarget("https://github.com/\(repo)/\(isIssue ? "issues" : "pull")/\(number)")
  }

  private static func commentTarget(arguments: [String: JSONValue], result: String, request: ChatMessage)
    -> WorkspaceReviewTarget?
  {
    let candidates = [true, false].compactMap { githubTarget(arguments: arguments, isIssue: $0) }
    for text in [result, request.text] {
      let references = Set(WorkspaceReviewTarget.references(in: text)).intersection(candidates)
      if references.count == 1 { return references.first }
    }
    return nil
  }

  private static func postedReview(
    target: WorkspaceReviewTarget, values: [String: JSONValue], result: String, message: ChatMessage
  ) -> Self? {
    let response = result.hasPrefix("completed\n") ? result.dropFirst(10) : result[...]
    guard response.hasPrefix("Created ") else { return nil }
    var sections = [values["body"]?.stringValue ?? ""]
    for comment in values["comments"]?.arrayValue ?? [] {
      guard let fields = comment.objectValue, let path = fields["path"]?.stringValue,
        let line = fields["line"]?.intValue, let body = fields["body"]?.stringValue else { continue }
      sections.append("\(path):\(line)\n\n\(body)")
    }
    let text = sections.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }.joined(separator: "\n\n")
    guard !text.isEmpty else { return nil }
    return Self(id: message.id.uuidString, target: target, text: text, date: message.createdAt, isPosted: true)
  }
}
