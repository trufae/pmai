import Foundation
import MaiCore
import MaiStandardTools

public struct WorkspaceReviewTarget: Hashable, Sendable {
  public enum Kind: String, Sendable { case pullRequest = "PR", mergeRequest = "MR", issue = "Issue" }

  public let url: URL
  public let kind: Kind
  public let repository: String
  public let number: Int

  public var title: String { "\(repository) · \(kind.rawValue) #\(number)" }

  public init?(_ value: String) {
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

  public static func references(in text: String) -> [Self] {
    text.matches(of: #/https?://[^\s<>()\[\]\x60]+/#).compactMap {
      Self(String($0.output).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"'")))
    }
  }

  public static func == (lhs: Self, rhs: Self) -> Bool { lhs.url == rhs.url }
  public func hash(into hasher: inout Hasher) { hasher.combine(url) }
}

public struct WorkspaceReviewDraft: Identifiable, Sendable {
  public let id: String
  public let target: WorkspaceReviewTarget
  public let text: String
  public let date: Date
  public let isPosted: Bool

  public init(id: String, target: WorkspaceReviewTarget, text: String, date: Date, isPosted: Bool = false) {
    self.id = id
    self.target = target
    self.text = text
    self.date = date
    self.isPosted = isPosted
  }

  public static func onHost(_ connection: WorkspaceConnection, required: Bool = false) async throws -> [Self] {
    struct HostDraft: Decodable {
      let url: String
      let body: String
      let updated: Double
    }
    let data = try await WorkspaceCommandOutput.read("""
      export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
      if ! command -v gsadv >/dev/null 2>&1; then
        printf 'missing-gsadv'
      elif ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        printf 'missing-checkout'
      else
        gsadv review-drafts --json
      fi
      """, on: connection)
    if data == Data("missing-gsadv".utf8) || data == Data("missing-checkout".utf8) {
      guard required else { return [] }
      throw WorkspaceFileError(data == Data("missing-gsadv".utf8)
        ? "Install gsadv on the pmai host or add it to the host’s PATH."
        : "The linked folder is not a Git checkout. Check the project’s remote path.")
    }
    guard !data.isEmpty else { return [] }
    let drafts = try JSONDecoder().decode([HostDraft].self, from: data)
    return drafts.enumerated().compactMap { index, draft in
      guard let target = WorkspaceReviewTarget(draft.url) else { return nil }
      return Self(id: "gsadv-\(index)-\(draft.updated)", target: target, text: draft.body,
        date: Date(timeIntervalSince1970: draft.updated / 1000))
    }
  }

  public struct Message: Sendable {
    public struct Tool: Sendable {
      public let name: String
      public let arguments: [String: JSONValue]
      public let result: String

      public init(name: String, arguments: [String: JSONValue], result: String) {
        self.name = name
        self.arguments = arguments
        self.result = result
      }
    }

    public let id: UUID
    public let role: String
    public let text: String
    public let presentationText: String
    public let createdAt: Date
    public let tools: [Tool]

    public init(id: UUID, role: String, text: String, presentationText: String, createdAt: Date, tools: [Tool]) {
      self.id = id
      self.role = role
      self.text = text
      self.presentationText = presentationText
      self.createdAt = createdAt
      self.tools = tools
    }
  }

  public static func collect(from messages: [Message], isResponding: Bool) -> [Self] {
    let reviewIntent = #/(?i)\b(review|reviews|reviewing|investigate|assess|evaluate|audit)\b/#
    var drafts: [WorkspaceReviewTarget: Self] = [:]
    var request: Message?
    var response: Message?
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
      if message.role == "user" {
        finishTurn()
        request = message
        response = nil
        paths.removeAll()
        posted.removeAll()
      } else if message.role == "assistant" || message.role == "tool" {
        guard let request else { continue }
        let isReview = request.presentationText.contains(reviewIntent)
        for tool in message.tools {
          let values = tool.arguments
          let result = tool.result
          if tool.name == "github_review" || tool.name == "github_comment" {
            let target = tool.name == "github_review"
              ? githubTarget(arguments: values, isIssue: false)
              : Self.commentTarget(arguments: values, result: result, request: request)
            if let target, isReview || tool.name == "github_review" || drafts[target] != nil,
              let draft = postedReview(target: target, values: values, result: result, message: message)
            {
              posted[target] = draft
            }
          } else if isReview, let target = githubTarget(arguments: values, isIssue: tool.name == "github_issue") {
            paths.insert(target)
          }
        }
        if isReview, message.role == "assistant", !visibleText(message).isEmpty { response = message }
      }
    }
    if !isResponding { finishTurn() }
    return drafts.values.sorted { $0.date > $1.date }
  }

  private static func visibleText(_ message: Message) -> String {
    MessageContentFilter.render(message.presentationText).visibleText
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func githubTarget(arguments: [String: JSONValue], isIssue: Bool) -> WorkspaceReviewTarget? {
    guard let rawRepo = arguments["repo"]?.stringValue, let repo = MaiGitHubTool.repoPath(rawRepo),
      let number = arguments["number"]?.intValue
    else { return nil }
    return WorkspaceReviewTarget("https://github.com/\(repo)/\(isIssue ? "issues" : "pull")/\(number)")
  }

  private static func commentTarget(arguments: [String: JSONValue], result: String, request: Message)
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
    target: WorkspaceReviewTarget, values: [String: JSONValue], result: String, message: Message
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
