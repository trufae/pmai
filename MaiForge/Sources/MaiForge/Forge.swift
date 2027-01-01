import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ForgeKind: String, Codable, CaseIterable, Sendable {
  case github = "GitHub", gitlab = "GitLab", gitea = "Gitea"

  public var defaultServer: String {
    switch self {
    case .github: "https://github.com"
    case .gitlab: "https://gitlab.com"
    case .gitea: "https://gitea.com"
    }
  }
}

public enum Board: String, Codable, CaseIterable, Sendable {
  case pulls = "Pull requests", issues = "Issues", advisories = "Advisories"
}

public enum TicketState: String, Sendable {
  case open = "Open", closed = "Closed", merged = "Merged"
}

public struct ForgeContributor: Codable, Hashable, Sendable {
  public let login: String?
  public let username: String?
  public let avatar_url: String?
  public var name: String { login ?? username ?? "" }

  init(_ row: Object) {
    login = row["login"] as? String
    username = row["username"] as? String
    avatar_url = row["avatar_url"] as? String
  }
}

public struct Ticket: Identifiable, Hashable, Codable, Sendable {
  public let id: String
  public let board: Board
  public let title: String
  public let body: String
  public let author: String
  public var avatar: String? = nil
  public let state: String
  public let url: URL?
  public let revision: String?
  public var nodeID: String? = nil
  public var draft: Bool? = nil
  public var headRepository: String? = nil
  public var headBranch: String? = nil
  public var baseBranch: String? = nil
  public let severity: String?
  public var labels: [String]?
  public var milestone: Milestone? = nil
  public let createdAt: String?
  public var publishedAt: Date? = nil
  public var postedAt: Date? { publishedAt ?? createdAt.flatMap(RepositoryActivity.date) }
  public let updatedAt: String?
  public let comments: Int?
  public let commitCount: Int?
  public let additions: Int?
  public let deletions: Int?
}

public struct Reply: Identifiable, Sendable {
  public enum Kind: Sendable { case discussion, review, inline, readOnly }
  public let kind: Kind
  public var reactions: [String: Int] = [:]
  public internal(set) var suggestions: [ReviewSuggestion] = []
  public var rootCommentID: String? = nil
  public let id: String
  public let author: String
  public let body: String
  public let location: String?
  public var date: Date? = nil
  public var avatar: String? = nil
}

public struct Page<Element: Sendable>: Sendable {
  public let items: [Element]
  public let hasMore: Bool
}

public enum ForgeError: LocalizedError, Equatable {
  case invalidProject, unsupported, invalidResponse, changed, edited, http(Int)
  case githubForbidden(message: String, rateLimited: Bool)

  static func forbidden(_ data: Data, limited: Bool = false) -> Self {
    struct Response: Decodable { let message: String }
    let message = (try? JSONDecoder().decode(Response.self, from: data))?.message ?? ""
    let rateLimited = limited || message.localizedCaseInsensitiveContains("rate limit")
    let fallback = rateLimited ? "API rate limit reached. Try again later." : "Access denied."
    return .githubForbidden(message: message.isEmpty ? fallback : String(message.prefix(600)),
      rateLimited: rateLimited || message.localizedCaseInsensitiveContains("rate limit"))
  }

  public var errorDescription: String? {
    switch self {
    case .invalidProject: "Enter an HTTPS server and an owner/repository path."
    case .unsupported: "This operation is unavailable on this server."
    case .invalidResponse: "The server returned an unexpected response."
    case .edited: "This text changed on the server. Copy your edits and reload before saving."
    case .changed: "The pull request changed. Reload the diff before reviewing."
    case .githubForbidden(let message, _): "GitHub (HTTP 403) · \(message)"
    case .http(let code): "Forge request failed (HTTP \(code)). Check the project and token permissions."
    }
  }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(_ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    completionHandler(nil)
  }
}

typealias Object = [String: Any]

struct GitHubActionError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

public struct Forge: Sendable {
  public let kind: ForgeKind
  public let project: String
  private let root: String
  private let token: String
  private let cli: GitHubCLI?
  private let session: URLSession
  public typealias RemoteFallback = @Sendable () async throws -> GitHubCLI
  private let remoteFallback: RemoteFallback?
  var gitlab: Bool { kind == .gitlab }
  public var boards: [Board] { kind == .gitea ? [.pulls, .issues] : Board.allCases }

  public init(_ kind: ForgeKind, server: String, project: String, token: String = "",
    session: URLSession = .shared, cli: GitHubCLI? = nil, remoteFallback: RemoteFallback? = nil) throws {
    guard cli == nil || (kind == .github && server == kind.defaultServer && token.isEmpty) else { throw ForgeError.invalidProject }
    self.cli = cli
    self.remoteFallback = remoteFallback
    let names = project.components(separatedBy: "/")
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
    guard let parts = URLComponents(string: server), parts.scheme == "https",
      let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
      parts.query == nil, parts.fragment == nil, parts.path == "" || parts.path == "/",
      names.count >= 2, kind == .gitlab || names.count == 2,
      names.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." &&
        $0.rangeOfCharacter(from: allowed.inverted) == nil }),
      let encoded = project.addingPercentEncoding(withAllowedCharacters: allowed)
    else { throw ForgeError.invalidProject }
    let origin = server.hasSuffix("/") ? String(server.dropLast()) : server
    let path = encoded.replacingOccurrences(of: "%2F", with: "/")
    switch kind {
    case .github:
      let api = origin == "https://github.com" ? "https://api.github.com" : origin + "/api/v3"
      root = api + "/repos/" + path
    case .gitlab: root = origin + "/api/v4/projects/" + encoded
    case .gitea: root = origin + "/api/v1/repos/" + path
    }
    self.kind = kind
    self.project = project
    self.token = token
    self.session = session
  }

  /// Retry only explicitly selected operations, never all requests or individual steps of a merge.
  func withGitHubFallback<T>(_ fallback: RemoteFallback? = nil, perform: (Forge) async throws -> T) async throws -> T {
    do {
      return try await perform(self)
    } catch ForgeError.githubForbidden(let reason, false) {
      guard kind == .github, cli == nil, root.hasPrefix("https://api.github.com/repos/"),
        let provider = fallback ?? remoteFallback else {
        throw ForgeError.githubForbidden(message: reason, rateLimited: false)
      }
      try Task.checkCancellation()
      do {
        let remote = try await Forge(.github, server: ForgeKind.github.defaultServer, project: project, cli: provider())
        try Task.checkCancellation()
        return try await perform(remote)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw GitHubActionError(message: "GitHub (HTTP 403) · \(reason)\nRemote gh · \(error.localizedDescription)")
      }
    }
  }

  func route(_ board: Board, _ id: String? = nil) throws -> String {
    guard boards.contains(board) else { throw ForgeError.unsupported }
    let base = switch board {
    case .issues: "issues"
    case .pulls: gitlab ? "merge_requests" : "pulls"
    case .advisories: gitlab ? "issues" : "security-advisories"
    }
    guard let id else { return base }
    guard !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) ||
      (board == .advisories && !gitlab && ((65...90).contains($0) || (97...122).contains($0) || $0 == 45)) })
    else { throw ForgeError.invalidResponse }
    return base + "/" + id
  }

  func send(_ path: String, _ method: String = "GET", _ body: Object? = nil,
    accept: String = "application/json") async throws -> Data {
    guard let url = URL(string: path.isEmpty ? root : root + "/" + path) else { throw ForgeError.invalidProject }
    return try await Self.request(url, kind: kind, token: token, session: session, cli: cli, method: method, body: body, accept: accept)
  }

  private func validateCommit(_ sha: String) throws {
    guard [40, 64].contains(sha.utf8.count), sha.utf8.allSatisfy({
      (48...57).contains($0) || (97...102).contains($0)
    }) else { throw ForgeError.invalidProject }
  }

  public func githubCommitAuthors(from sha: String) async throws -> [String: ForgeContributor] {
    guard kind == .github else { throw ForgeError.unsupported }
    try validateCommit(sha)
    let data = try await send("commits?sha=\(sha)&per_page=50")
    struct Entry: Decodable {
      let sha: String
      let author: ForgeContributor?
      let committer: ForgeContributor?
    }
    var authors: [String: ForgeContributor] = [:]
    for entry in try JSONDecoder().decode([Entry].self, from: data) {
      authors[entry.sha] = entry.author ?? entry.committer
    }
    return authors
  }

  public func commitStats(_ sha: String) async throws -> (added: Int, removed: Int) {
    try validateCommit(sha)
    let path = switch kind {
    case .github: "commits/\(sha)"
    case .gitlab: "repository/commits/\(sha)?stats=true"
    case .gitea: "git/commits/\(sha)?stat=true"
    }
    struct Response: Decodable {
      struct Stats: Decodable { let additions: Int; let deletions: Int }
      let stats: Stats
    }
    let data = try await send(path)
    let stats = try JSONDecoder().decode(Response.self, from: data).stats
    return (stats.additions, stats.deletions)
  }

  public func githubCommitDiff(_ sha: String) async throws -> String {
    guard kind == .github else { throw ForgeError.unsupported }
    try validateCommit(sha)
    let data = try await send("commits/\(sha)", accept: "application/vnd.github.diff")
    let patch = String(decoding: data, as: UTF8.self)
    guard patch.isEmpty || patch.hasPrefix("diff --git ") else { throw ForgeError.invalidResponse }
    return patch
  }

  func graphQL(_ query: String, variables: Object) async throws -> Object {
    guard kind == .github, let base = root.range(of: "/repos/", options: .backwards)
    else { throw ForgeError.unsupported }
    let origin = String(root[..<base.lowerBound])
    let graph = origin.hasSuffix("/api/v3") ? String(origin.dropLast(3)) : origin
    guard let url = URL(string: graph + "/graphql") else { throw ForgeError.invalidProject }
    let data = try await Self.request(url, kind: kind, token: token, session: session, cli: cli, method: "POST",
      body: ["query": query, "variables": variables])
    let response = try object(data)
    if let message = (response["errors"] as? [Object])?.first?["message"] as? String {
      throw GitHubActionError(message: message)
    }
    guard let fields = response["data"] as? Object else { throw ForgeError.invalidResponse }
    return fields
  }

  public func setPullDraft(_ item: Ticket, draft: Bool) async throws {
    guard kind == .github, item.board == .pulls, item.state == "open", item.draft == !draft,
      let id = item.nodeID, !id.isEmpty
    else { throw ForgeError.unsupported }
    let field = draft ? "convertPullRequestToDraft" : "markPullRequestReadyForReview"
    let query = "mutation($id: ID!) { \(field)(input: {pullRequestId: $id}) { pullRequest { id isDraft } } }"
    let fields = try await graphQL(query, variables: ["id": id])
    guard let result = fields[field] as? Object, let pull = result["pullRequest"] as? Object,
      pull["id"] as? String == id, pull["isDraft"] as? Bool == draft else { throw ForgeError.invalidResponse }
  }

  public func githubLogin() async throws -> String {
    guard kind == .github, !token.isEmpty || cli != nil, let base = root.range(of: "/repos/", options: .backwards),
      let url = URL(string: String(root[..<base.lowerBound]) + "/user") else { throw ForgeError.unsupported }
    let data = try await Self.request(url, kind: kind, token: token, session: session, cli: cli, method: "GET")
    guard let login = try object(data)["login"] as? String, !login.isEmpty else { throw ForgeError.invalidResponse }
    return login
  }

  public static func githubRepositories(token: String, page: Int = 1, session: URLSession = .shared)
    async throws -> Page<String> {
    let url = URL(string: "https://api.github.com/user/repos?sort=pushed&per_page=100&page=\(max(page, 1))")!
    let data = try await request(url, kind: .github, token: token, session: session)
    struct Repository: Decodable { let full_name: String }
    let names = try JSONDecoder().decode([Repository].self, from: data).map(\.full_name)
    return Page(items: names, hasMore: names.count == 100)
  }

  private static func request(_ url: URL, kind: ForgeKind, token: String, session: URLSession, cli: GitHubCLI? = nil,
    method: String = "GET", body: Object? = nil, accept: String = "application/json") async throws -> Data {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    request.httpMethod = method
    request.httpShouldHandleCookies = false
    request.setValue(accept, forHTTPHeaderField: "Accept")
    if !token.isEmpty {
      if kind == .gitlab { request.setValue(token, forHTTPHeaderField: "PRIVATE-TOKEN") }
      else { request.setValue((kind == .gitea ? "token " : "Bearer ") + token, forHTTPHeaderField: "Authorization") }
    }
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    if let cli { return try await cli.send(request) }
    let (data, response) = try await session.data(for: request, delegate: NoRedirect())
    guard let http = response as? HTTPURLResponse else { throw ForgeError.invalidResponse }
    if kind == .github && http.statusCode == 403 {
      throw ForgeError.forbidden(data, limited: http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" ||
        http.value(forHTTPHeaderField: "Retry-After") != nil)
    }
    guard (200..<300).contains(http.statusCode) else { throw ForgeError.http(http.statusCode) }
    return data
  }

  func object(_ data: Data) throws -> Object {
    guard let value = try JSONSerialization.jsonObject(with: data) as? Object else { throw ForgeError.invalidResponse }
    return value
  }

  func rows(_ path: String, page: Int) async throws -> [Object] {
    let count = kind == .gitea ? "limit" : "per_page"
    let join = path.contains("?") ? "&" : "?"
    let data = try await send("\(path)\(join)page=\(max(1, page))&\(count)=30")
    guard let rows = try JSONSerialization.jsonObject(with: data) as? [Object] else { throw ForgeError.invalidResponse }
    return rows
  }

  func contributor(_ row: Object) -> ForgeContributor? {
    for key in ["user", "author", "publisher"] {
      if let user = row[key] as? Object { return ForgeContributor(user) }
    }
    return nil
  }

  func ticket(_ row: Object, board: Board) throws -> Ticket {
    let advisory = board == .advisories && !gitlab
    let id = advisory ? row["ghsa_id"] as? String : (row[gitlab ? "iid" : "number"] as? NSNumber)?.stringValue
    guard let id, let title = row[advisory ? "summary" : "title"] as? String else { throw ForgeError.invalidResponse }
    _ = try route(board, id)
    if gitlab && board == .advisories && row["confidential"] as? Bool != true { throw ForgeError.invalidResponse }
    let url = (row[gitlab ? "web_url" : "html_url"] as? String).flatMap(URL.init(string:))
    let head = row["head"] as? Object
    let merged = board == .pulls && (row["merged_at"] is String || row["merged"] as? Bool == true ||
      row["state"] as? String == "merged")
    let person = contributor(row)
    return Ticket(id: id, board: board, title: title,
      body: row[gitlab || advisory ? "description" : "body"] as? String ?? "",
      author: person?.name ?? "", avatar: person?.avatar_url, state: merged ? "merged" : row["state"] as? String ?? "",
      url: url?.scheme == "https" ? url : nil,
      revision: (head?["sha"] ?? row["sha"]) as? String,
      nodeID: row["node_id"] as? String, draft: row["draft"] as? Bool,
      headRepository: (head?["repo"] as? Object)?["full_name"] as? String,
      headBranch: head?["ref"] as? String,
      baseBranch: (row["base"] as? Object)?["ref"] as? String,
      severity: row["severity"] as? String,
      labels: row["labels"] as? [String] ?? (row["labels"] as? [Object])?.compactMap { $0["name"] as? String },
      milestone: try (row["milestone"] as? Object).map(milestone),
      createdAt: row["created_at"] as? String,
      publishedAt: advisory ? (row["published_at"] as? String).flatMap(RepositoryActivity.date) : nil,
      updatedAt: row["updated_at"] as? String,
      comments: (row[gitlab ? "user_notes_count" : "comments"] as? Int).map {
        $0 + (board == .pulls && kind == .github ? row["review_comments"] as? Int ?? 0 : 0)
      },
      commitCount: board == .pulls ? row["commits"] as? Int : nil,
      additions: row["additions"] as? Int, deletions: row["deletions"] as? Int)
  }

  public func list(_ board: Board, page: Int = 1, closed: Bool) async throws -> Page<Ticket> {
    try await list(board, page: page, state: closed ? .closed : .open)
  }

  public func list(_ board: Board, page: Int = 1, state: TicketState = .open) async throws -> Page<Ticket> {
    guard state != .merged || board == .pulls else { throw ForgeError.unsupported }
    var path = try route(board)
    if board != .advisories || gitlab {
      switch state {
      case .open: path += gitlab ? "?state=opened" : "?state=open"
      case .closed: path += "?state=closed"
      case .merged: path += gitlab ? "?state=merged" : "?state=closed"
      }
      if gitlab && board != .pulls { path += "&confidential=" + (board == .advisories ? "true" : "false") }
      if kind == .gitea && board == .issues { path += "&type=issues" }
    }
    let values = try await rows(path, page: page)
    let items = try values.compactMap { row -> Ticket? in
      if board == .issues && (row["pull_request"] is Object || row["confidential"] as? Bool == true) { return nil }
      let item = try ticket(row, board: board)
      // GitHub and Gitea include merged pulls in their closed pages.
      if board == .pulls && (item.state == "merged") != (state == .merged) { return nil }
      return item
    }
    return Page(items: items, hasMore: values.count == 30)
  }

  /// GitHub mixes pull requests into issue pages. Ask for the matching
  /// total directly, including when the queue has more than one page.
  public func total(_ board: Board, state: TicketState = .open) async throws -> Int {
    if kind == .github && board != .advisories {
      guard state != .merged || board == .pulls, let repo = URL(string: root) else { throw ForgeError.unsupported }
      let api = repo.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      let filter = switch state {
      case .open: "is:open"
      case .closed: board == .pulls ? "is:closed -is:merged" : "is:closed"
      case .merged: "is:merged"
      }
      var components = URLComponents(url: api.appendingPathComponent("search/issues"), resolvingAgainstBaseURL: false)
      let query = "repo:\(project) is:\(board == .pulls ? "pr" : "issue") \(filter)"
      components?.queryItems = [.init(name: "q", value: query), .init(name: "per_page", value: "1")]
      guard let url = components?.url else { throw ForgeError.invalidProject }
      let data = try await Self.request(url, kind: kind, token: token, session: session, cli: cli)
      let result = try object(data)
      guard let count = result["total_count"] as? Int, result["incomplete_results"] as? Bool != true else {
        throw ForgeError.invalidResponse
      }
      return count
    }
    var ids = Set<String>()
    var page = 1
    while true {
      try Task.checkCancellation()
      let result = try await list(board, page: page, state: state)
      let previous = ids.count
      ids.formUnion(result.items.map(\.id))
      if !result.hasMore { return ids.count }
      if !result.items.isEmpty && ids.count == previous { throw ForgeError.invalidResponse }
      page += 1
    }
  }

  public func detail(_ item: Ticket) async throws -> Ticket {
    try ticket(object(await send(route(item.board, item.id))), board: item.board)
  }

  public func pinnedTicket(_ board: Board, id: String) async throws -> Ticket {
    let row = try object(await send(route(board, id)))
    if board == .issues && (row["pull_request"] is Object || row["confidential"] as? Bool == true) {
      throw ForgeError.unsupported
    }
    return try ticket(row, board: board)
  }

  public func create(title: String, body: String, confidential: Bool = false) async throws -> Ticket {
    var fields: Object = ["title": title, gitlab ? "description" : "body": body]
    if confidential {
      guard gitlab else { throw ForgeError.unsupported }
      fields["confidential"] = true
    }
    return try ticket(object(await send("issues", "POST", fields)), board: confidential ? .advisories : .issues)
  }

  public func renamePull(_ item: Ticket, title: String) async throws -> Ticket {
    guard item.board == .pulls else { throw ForgeError.unsupported }
    guard try await detail(item).title == item.title else { throw ForgeError.edited }
    let response = try await send(route(.pulls, item.id), gitlab ? "PUT" : "PATCH", ["title": title])
    return try ticket(object(response), board: .pulls)
  }

  public func update(_ item: Ticket, title: String, body: String) async throws {
    guard item.board != .advisories || gitlab else { throw ForgeError.unsupported }
    let current = try await detail(item)
    guard current.title == item.title, current.body == item.body else { throw ForgeError.edited }
    let fields = ["title": title, gitlab ? "description" : "body": body]
    _ = try await send(route(item.board, item.id), gitlab ? "PUT" : "PATCH", fields)
  }

  public func setClosed(_ closed: Bool, for item: Ticket) async throws {
    guard item.board == .issues || (gitlab && item.board == .advisories) else { throw ForgeError.unsupported }
    let fields = gitlab ? ["state_event": closed ? "close" : "reopen"] : ["state": closed ? "closed" : "open"]
    let path = try route(item.board, item.id)
    _ = try await withGitHubFallback { try await $0.send(path, gitlab ? "PUT" : "PATCH", fields) }
  }

  func discussion(_ item: Ticket) throws -> String {
    guard item.board != .advisories || gitlab else { throw ForgeError.unsupported }
    return try route(gitlab ? item.board : .issues, item.id) + (gitlab ? "/notes" : "/comments")
  }

  public func replies(_ item: Ticket, page: Int = 1) async throws -> Page<Reply> {
    let values = try await rows(discussion(item), page: page)
    return Page(items: try values.map { try reply($0) }, hasMore: values.count == 30)
  }

  func reply(_ row: Object) throws -> Reply {
    guard let id = row["id"] as? NSNumber else { throw ForgeError.invalidResponse }
    let position = row["position"] as? Object
    let path = (row["path"] ?? position?["new_path"]) as? String
    let line = (row["line"] ?? position?["new_line"]) as? NSNumber
    let person = contributor(row)
    let values = row["reactions"] as? Object
    let reactions = values?.compactMapValues { $0 as? Int } ?? [:]
    return Reply(kind: row["system"] as? Bool == true ? .readOnly : .discussion, reactions: reactions, suggestions: kind == .github ? ReviewSuggestion.parse(row) : [], id: id.stringValue, author: person?.name ?? "", body: row["body"] as? String ?? "",
      location: path.map { $0 + (line.map { ":\($0)" } ?? "") },
      date: ((row["submitted_at"] ?? row["created_at"]) as? String).flatMap(RepositoryActivity.date), avatar: person?.avatar_url)
  }

  private func checkedReply(_ note: Reply, on item: Ticket) async throws -> (String, String) {
    guard !note.id.isEmpty, note.id.utf8.allSatisfy({ (48...57).contains($0) }) else { throw ForgeError.invalidResponse }
    let path: String
    let method: String
    switch note.kind {
    case .discussion:
      guard item.board != .advisories || gitlab else { throw ForgeError.unsupported }
      path = try (gitlab ? discussion(item) : "issues/comments") + "/" + note.id
      method = gitlab ? "PUT" : "PATCH"
    case .inline:
      guard kind == .github, item.board == .pulls else { throw ForgeError.unsupported }
      path = "pulls/comments/" + note.id
      method = "PATCH"
    case .review:
      guard kind == .github, item.board == .pulls else { throw ForgeError.unsupported }
      path = try route(.pulls, item.id) + "/reviews/" + note.id
      method = "PUT"
    case .readOnly: throw ForgeError.unsupported
    }
    let row = try object(await send(path))
    let current = try reply(row)
    guard current.id == note.id, current.body == note.body else { throw ForgeError.edited }
    if kind == .github, let parent = row[note.kind == .inline ? "pull_request_url" : "issue_url"] as? String,
      URL(string: parent)?.lastPathComponent != item.id { throw ForgeError.invalidResponse }
    return (path, method)
  }

  public func deleteReply(_ note: Reply, on item: Ticket) async throws {
    guard kind == .github, note.kind == .discussion || note.kind == .inline else { throw ForgeError.unsupported }
    let (path, _) = try await checkedReply(note, on: item)
    try Task.checkCancellation()
    // Never retry a destructive action under a different account.
    _ = try await send(path, "DELETE")
  }

  public func updateReply(_ note: Reply, on item: Ticket, body: String) async throws -> Reply {
    guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ForgeError.invalidResponse }
    let (path, method) = try await checkedReply(note, on: item)
    let updated = try reply(object(await withGitHubFallback { try await $0.send(path, method, ["body": body]) }))
    guard updated.id == note.id else { throw ForgeError.invalidResponse }
    return Reply(kind: note.kind, reactions: updated.reactions,
      suggestions: note.kind == .inline ? updated.suggestions : [], rootCommentID: note.rootCommentID, id: note.id, author: note.author, body: updated.body, location: note.location, date: note.date, avatar: updated.avatar ?? note.avatar)
  }

  public func comment(_ item: Ticket, body: String) async throws {
    let path = try discussion(item)
    _ = try await withGitHubFallback { try await $0.send(path, "POST", ["body": body]) }
  }
}

extension Forge {
  // Keep the API credential on the original request. Storage URLs are signed separately.
  func downloadGitHub(_ path: String, accept: String) async throws -> URL {
    guard kind == .github, let url = URL(string: root + "/" + path) else { throw ForgeError.unsupported }
    var request = URLRequest(url: url)
    request.httpShouldHandleCookies = false
    request.setValue(accept, forHTTPHeaderField: "Accept")
    if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
    if let cli {
      let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      do {
        _ = try await cli.send(request, destination: file)
        return file
      } catch {
        try? FileManager.default.removeItem(at: file)
        throw error
      }
    }
    for hop in 0...1 {
      let (file, response) = try await session.download(for: request, delegate: NoRedirect())
      guard let http = response as? HTTPURLResponse else { throw ForgeError.invalidResponse }
      if http.statusCode == 200 { return file }
      try? FileManager.default.removeItem(at: file)
      guard hop == 0, http.statusCode == 302, let value = http.value(forHTTPHeaderField: "Location"),
        let location = URL(string: value), location.scheme == "https", location.host != nil,
        location.user == nil, location.password == nil else { throw ForgeError.http(http.statusCode) }
      request = URLRequest(url: location, cachePolicy: .reloadIgnoringLocalCacheData)
      request.httpShouldHandleCookies = false
    }
    throw ForgeError.invalidResponse
  }
}
