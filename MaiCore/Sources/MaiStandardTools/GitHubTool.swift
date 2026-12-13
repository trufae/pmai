import Foundation
import MaiCore

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

public struct GitLineChanges: Decodable, Equatable, Sendable {
  public let additions: Int
  public let deletions: Int

  public init(additions: Int, deletions: Int) {
    self.additions = additions
    self.deletions = deletions
  }
}

/// GitHub REST tools. Reads allow anonymous access; writes require a token.
public struct MaiGitHubTool: AgentTool {
  public static let listReposName = "github_list_repos"
  public static let searchReposName = "github_search_repos"
  public static let listPRsName = "github_list_prs"
  public static let prName = "github_pr"
  public static let prDiffName = "github_pr_diff"
  public static let prCommentsName = "github_pr_comments"
  public static let commentName = "github_comment"
  public static let reviewName = "github_review"
  public static let createPRName = "github_create_pr"
  public static let listFilesName = "github_list_files"
  public static let readFileName = "github_read_file"
  public static let commitsName = "github_commits"
  public static let commitName = "github_commit"
  public static let issuesName = "github_issues"
  public static let issueName = "github_issue"
  public static let releasesName = "github_releases"
  public static let ciStatusName = "github_ci_status"
  public static let ciLogName = "github_ci_log"

  public static let toolNames: [String] = [
    listReposName, searchReposName,
    listPRsName, prName, prDiffName, listFilesName, readFileName,
    commitsName, commitName, issuesName, issueName, releasesName, ciStatusName, ciLogName,
    prCommentsName, commentName, reviewName, createPRName,
  ]

  private static let writeNames: Set<String> = [commentName, reviewName, createPRName]

  private static let repoParameter = ToolParameterDef(
    name: "repo", type: "string",
    description: "Repository as owner/name, such as torvalds/linux, or a github.com URL.",
    required: true)
  private static let refParameter = ToolParameterDef(
    name: "ref", type: "string",
    description: "Branch, tag, or commit SHA. Omit for the default branch.",
    required: false)
  private static let limitParameter = ToolParameterDef(
    name: "limit", type: "integer",
    description: "Maximum number of results, 1-30. Default: 10.",
    required: false)
  private static let pageParameter = ToolParameterDef(
    name: "page", type: "integer",
    description: "Result page, starting at 1. Default: 1. Increase to fetch more results.",
    required: false)
  private static let numberParameter = ToolParameterDef(
    name: "number", type: "integer", description: "Issue or pull request number.", required: true)
  private static let pullRequestParameters: [ToolParameterDef] = [
    .init(name: "repo", type: "string", description: "Repository as owner/name, or the full GitHub pull request URL.", required: true),
    .init(name: "number", type: "integer", description: "Pull request number. Omit when repo is a pull request URL.", required: false),
  ]
  private static let bodyParameter = ToolParameterDef(
    name: "body", type: "string", description: "Markdown comment text.", required: true)

  public static let definitions: [ToolDefinition] = [
    ToolDefinition(
      name: listReposName,
      description:
        "List GitHub repositories for a user or organization, newest updated first. Omit owner to list repositories accessible to the authenticated account (requires a configured token).",
      parameters: [
        ToolParameterDef(
          name: "owner", type: "string",
          description:
            "GitHub username or organization name. A username lists public repositories; omit to include the authenticated account's accessible private repositories.",
          required: false),
        ToolParameterDef(
          name: "owner_type", type: "string",
          description: "Owner type: user or org. Default: user. Use org for an organization.",
          required: false),
        limitParameter,
        pageParameter,
      ]),
    ToolDefinition(
      name: searchReposName,
      description:
        "Search GitHub repositories by keywords and GitHub search qualifiers. Returns repository names, links, descriptions, languages, and stars, ordered by best match.",
      parameters: [
        ToolParameterDef(
          name: "query", type: "string",
          description:
            "Repository search query, such as radare2, user:trufae, org:radareorg language:C, or topic:swift stars:>100. Private results require a configured token with access.",
          required: true),
        limitParameter,
        pageParameter,
      ]),
    ToolDefinition(
      name: listPRsName,
      description: "List pull requests of a GitHub repository.",
      parameters: [
        repoParameter,
        ToolParameterDef(
          name: "state", type: "string",
          description: "Filter: open, closed, or all. Default: open.",
          required: false),
        limitParameter,
      ]),
    ToolDefinition(
      name: prName,
      description:
        "Show one pull request: title, author, state, branches, description, and changed files with additions/deletions. Use github_pr_diff for the code changes.",
      parameters: pullRequestParameters),
    ToolDefinition(
      name: prDiffName,
      description: "Fetch the unified diff of a pull request, for code review or bug hunting.",
      parameters: pullRequestParameters),
    ToolDefinition(
      name: listFilesName,
      description: "List files and folders at a path of a GitHub repository.",
      parameters: [
        repoParameter,
        ToolParameterDef(
          name: "path", type: "string",
          description: "Folder path inside the repository. Omit for the repository root.",
          required: false),
        refParameter,
      ]),
    ToolDefinition(
      name: readFileName,
      description: "Read one text file from a GitHub repository.",
      parameters: [
        repoParameter,
        ToolParameterDef(
          name: "path", type: "string",
          description: "File path inside the repository, such as src/main.c.",
          required: true),
        refParameter,
      ]),
    ToolDefinition(
      name: commitsName,
      description:
        "List recent commits of a GitHub repository, optionally for one file or folder. Useful to inspect history or suggest commit messages.",
      parameters: [
        repoParameter,
        ToolParameterDef(
          name: "path", type: "string",
          description: "Only commits touching this file or folder. Omit for all commits.",
          required: false),
        refParameter,
        limitParameter,
      ]),
    ToolDefinition(
      name: commitName,
      description: "Show one commit: message, author, stats, and per-file patches.",
      parameters: [
        repoParameter,
        ToolParameterDef(
          name: "sha", type: "string",
          description: "Commit SHA, full or abbreviated.", required: true),
      ]),
    ToolDefinition(
      name: issuesName,
      description: "List issues of a GitHub repository.",
      parameters: [
        repoParameter,
        ToolParameterDef(
          name: "state", type: "string",
          description: "Filter: open, closed, or all. Default: open.",
          required: false),
        limitParameter,
      ]),
    ToolDefinition(
      name: issueName,
      description: "Show one issue with its description and comments.",
      parameters: [
        repoParameter,
        ToolParameterDef(
          name: "number", type: "integer",
          description: "Issue number.", required: true),
      ]),
    ToolDefinition(
      name: releasesName,
      description:
        "List releases of a GitHub repository as markdown, with each release's downloadable assets and source archives as download links.",
      parameters: [
        repoParameter,
        limitParameter,
      ]),
    ToolDefinition(
      name: ciStatusName,
      description:
        "List CI check runs (GitHub Actions jobs and other checks) for a commit, branch, or tag, with status, conclusion, and job IDs for github_ci_log.",
      parameters: [
        repoParameter,
        ToolParameterDef(
          name: "ref", type: "string",
          description:
            "Branch, tag, or commit SHA to check. Use the PR head SHA from github_pr for pull requests.",
          required: true),
      ]),
    ToolDefinition(
      name: ciLogName,
      description:
        "Fetch the log of one GitHub Actions job by its job ID (the check run ID from github_ci_status). Returns the log tail where failures usually appear.",
      parameters: [
        repoParameter,
        ToolParameterDef(
          name: "job_id", type: "integer",
          description: "GitHub Actions job ID from github_ci_status.", required: true),
      ]),
    ToolDefinition(
      name: prCommentsName,
      description:
        "Read PR conversation comments, reviews, and inline comments with IDs and reply relationships. Each category is paginated independently; increase page to read more.",
      parameters: [repoParameter, numberParameter, pageParameter, limitParameter]),
    ToolDefinition(
      name: commentName,
      description:
        "Post a conversation comment on an issue or PR. Requires a GitHub token with Issues or Pull requests write access.",
      parameters: [repoParameter, numberParameter, bodyParameter]),
    ToolDefinition(
      name: reviewName,
      description:
        "Submit a PR review with optional inline comments in one request. Read github_pr, github_pr_diff, and github_pr_comments first. Requires a token with Pull requests write access. Use fenced suggestion blocks in inline comment bodies for applicable code replacements.",
      parameters: [],
      inputSchemaJSON: #"""
        {
          "type":"object", "additionalProperties":false,
          "required":["repo","number","commit_id"],
          "properties":{
            "repo":{"type":"string","description":"Repository as owner/name or a github.com URL."},
            "number":{"type":"integer","minimum":1,"description":"Pull request number."},
            "commit_id":{"type":"string","description":"Full head commit SHA returned by github_pr for the diff being reviewed."},
            "body":{"type":"string","description":"Review summary. Required for COMMENT and REQUEST_CHANGES."},
            "event":{"type":"string","enum":["COMMENT","APPROVE","REQUEST_CHANGES"],"description":"Review action. Default: COMMENT. Publishes immediately."},
            "comments":{
              "type":"array","description":"Inline comments to publish together in this review.",
              "items":{
                "type":"object","additionalProperties":false,"required":["path","line","body"],
                "properties":{
                  "path":{"type":"string","description":"Exact repository-relative file path from the PR diff."},
                  "line":{"type":"integer","minimum":1,"description":"File line number in the diff; last line for a range."},
                  "side":{"type":"string","enum":["LEFT","RIGHT"],"description":"LEFT for deletions, RIGHT for additions/context. Default: RIGHT."},
                  "start_line":{"type":"integer","minimum":1,"description":"First line of a multiline range. Omit for a single line."},
                  "start_side":{"type":"string","enum":["LEFT","RIGHT"],"description":"Side of start_line. Defaults to side. Requires start_line."},
                  "body":{"type":"string","description":"Markdown comment. Use a fenced suggestion block to replace the selected RIGHT-side line or range."}
                }
              }
            }
          }
        }
        """#),
    ToolDefinition(
      name: createPRName,
      description:
        "Create a PR from an existing pushed branch. Requires a token with Pull requests write access. Use gh/git for branch creation, commits, and pushing.",
      parameters: [
        repoParameter,
        ToolParameterDef(
          name: "head", type: "string",
          description: "Existing source branch; use owner:branch for a fork.", required: true),
        ToolParameterDef(
          name: "base", type: "string", description: "Existing target branch.", required: true),
        ToolParameterDef(
          name: "title", type: "string", description: "Pull request title.", required: true),
        ToolParameterDef(
          name: "body", type: "string", description: "Markdown pull request description.",
          required: false),
        ToolParameterDef(
          name: "draft", type: "boolean", description: "Create as a draft. Default: false.",
          required: false),
      ]),
  ].map { definition in
    var definition = definition
    definition.annotations.requiresInternet = true
    definition.annotations.readOnly = !writeNames.contains(definition.name)
    definition.annotations.idempotent = definition.annotations.readOnly
    return definition
  }

  public let definition: ToolDefinition
  public let apiKey: String
  private static let toolSession = URLSession(configuration: .ephemeral)

  public init?(name: String, apiKey: String = "") {
    guard let definition = Self.definitions.first(where: { $0.name == name }) else { return nil }
    self.definition = definition
    self.apiKey = apiKey
  }

  public static func makeTools(apiKey: String = "") -> [MaiGitHubTool] {
    definitions.compactMap { MaiGitHubTool(name: $0.name, apiKey: apiKey) }
  }

  public static func lineChanges(for url: String, apiKey: String = "", session: URLSession = .shared)
    async throws -> GitLineChanges
  {
    try await GitHubService(apiKey: apiKey, session: session).lineChanges(for: url)
  }

  public func call(arguments: JSONValue, context: ToolExecutionContext) async throws -> ToolOutput {
    let result = await Self.execute(
      name: definition.name,
      arguments: arguments.objectValue ?? [:], apiKey: apiKey, session: Self.toolSession)
    return ToolOutput(text: result, isError: result.hasPrefix("Error:"))
  }

  public static func execute(
    name: String,
    arguments: [String: AgentToolArgumentValue],
    apiKey: String = "",
    session: URLSession = .shared
  ) async -> String {
    let service = GitHubService(apiKey: apiKey, session: session)
    if name == listReposName || name == searchReposName {
      let page = numberArgument(arguments, key: "page") ?? 1
      if arguments["page"] != nil && numberArgument(arguments, key: "page") == nil {
        return "Error: page must be a positive integer."
      }
      if name == searchReposName {
        let query = (arguments["query"]?.stringValue ?? "")
          .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return "Error: query is required." }
        return await service.searchRepositories(
          query: query, limit: limitArgument(arguments), page: page)
      }
      let owner = (arguments["owner"]?.stringValue ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let ownerType = (arguments["owner_type"]?.stringValue ?? "user")
        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard ["user", "org"].contains(ownerType) else {
        return "Error: owner_type must be user or org."
      }
      let allowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
      guard owner.unicodeScalars.allSatisfy(allowed.contains) else {
        return "Error: owner must be a GitHub username or organization name."
      }
      if owner.isEmpty {
        guard ownerType == "user" else { return "Error: owner is required for an organization." }
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          return
            "Error: provide owner or configure a GitHub token to list the authenticated account's repositories."
        }
      }
      return await service.listRepositories(
        owner: owner, ownerType: ownerType, limit: limitArgument(arguments), page: page)
    }
    guard let repo = repoPath(arguments["repo"]?.stringValue ?? "") else {
      return "Error: repo is required as owner/name, such as torvalds/linux."
    }
    if writeNames.contains(name), apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return "Error: configure a GitHub token before posting comments, reviews, or pull requests."
    }
    switch name {
    case prCommentsName, commentName, reviewName:
      guard let number = numberArgument(arguments, key: "number") else {
        return "Error: number must be a positive integer."
      }
      if name == prCommentsName {
        guard let page = arguments["page"] == nil ? 1 : numberArgument(arguments, key: "page")
        else {
          return "Error: page must be a positive integer."
        }
        return await service.pullRequestComments(
          repo: repo, number: number, page: page, limit: limitArgument(arguments))
      }
      if name == commentName {
        guard let body = arguments["body"]?.stringValue,
          !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return "Error: body is required." }
        return await service.post(
          "/repos/\(repo)/issues/\(number)/comments", body: ["body": .string(body)])
      }
      return await service.review(repo: repo, number: number, arguments: arguments)
    case createPRName:
      for key in ["head", "base", "title"] {
        guard let value = arguments[key]?.stringValue,
          !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return "Error: \(key) is required." }
      }
      if let draft = arguments["draft"], draft.boolValue == nil {
        return "Error: draft must be a boolean."
      }
      if let body = arguments["body"], body.stringValue == nil {
        return "Error: body must be a string."
      }
      return await service.post(
        "/repos/\(repo)/pulls",
        body: arguments.filter { ["head", "base", "title", "body", "draft"].contains($0.key) })
    case listPRsName:
      return await service.listPullRequests(
        repo: repo, state: stateArgument(arguments), limit: limitArgument(arguments))
    case prName:
      guard let number = pullRequestNumber(arguments) else {
        return "Error: number is required."
      }
      return await service.pullRequest(repo: repo, number: number)
    case prDiffName:
      guard let number = pullRequestNumber(arguments) else {
        return "Error: number is required."
      }
      return await service.pullRequestDiff(repo: repo, number: number)
    case listFilesName:
      return await service.listFiles(
        repo: repo,
        path: arguments["path"]?.stringValue ?? "",
        ref: arguments["ref"]?.stringValue ?? "")
    case readFileName:
      let path = (arguments["path"]?.stringValue ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !path.isEmpty else { return "Error: path is required." }
      return await service.readFile(
        repo: repo, path: path, ref: arguments["ref"]?.stringValue ?? "")
    case commitsName:
      return await service.commits(
        repo: repo,
        path: arguments["path"]?.stringValue ?? "",
        ref: arguments["ref"]?.stringValue ?? "",
        limit: limitArgument(arguments))
    case commitName:
      let sha = (arguments["sha"]?.stringValue ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !sha.isEmpty else { return "Error: sha is required." }
      return await service.commit(repo: repo, sha: sha)
    case issuesName:
      return await service.listIssues(
        repo: repo, state: stateArgument(arguments), limit: limitArgument(arguments))
    case issueName:
      guard let number = numberArgument(arguments, key: "number") else {
        return "Error: number is required."
      }
      return await service.issue(repo: repo, number: number)
    case releasesName:
      return await service.listReleases(repo: repo, limit: limitArgument(arguments))
    case ciStatusName:
      let ref = (arguments["ref"]?.stringValue ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !ref.isEmpty else { return "Error: ref is required." }
      return await service.ciStatus(repo: repo, ref: ref)
    case ciLogName:
      guard let jobID = numberArgument(arguments, key: "job_id") else {
        return "Error: job_id is required."
      }
      return await service.ciLog(repo: repo, jobID: jobID)
    default:
      return "Error: unknown GitHub tool."
    }
  }

  /// Accepts owner/name, github.com URLs, and git remote URLs.
  public static func repoPath(_ raw: String) -> String? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    for prefix in ["https://github.com/", "http://github.com/", "github.com/", "git@github.com:"]
    where s.lowercased().hasPrefix(prefix) {
      s = String(s.dropFirst(prefix.count))
      break
    }
    if s.lowercased().hasSuffix(".git") { s.removeLast(4) }
    let parts = s.split(separator: "/").map(String.init)
    guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
    guard
      parts[0].unicodeScalars.allSatisfy(allowed.contains),
      parts[1].unicodeScalars.allSatisfy(allowed.contains)
    else { return nil }
    return "\(parts[0])/\(parts[1])"
  }

  private static func stateArgument(_ arguments: [String: AgentToolArgumentValue]) -> String {
    let state = (arguments["state"]?.stringValue ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return ["open", "closed", "all"].contains(state) ? state : "open"
  }

  private static func limitArgument(_ arguments: [String: AgentToolArgumentValue]) -> Int {
    let limit = arguments["limit"]?.intValue ?? 10
    return min(max(limit, 1), 30)
  }

  private static func numberArgument(
    _ arguments: [String: AgentToolArgumentValue], key: String
  ) -> Int? {
    guard let number = arguments[key]?.intValue, number > 0 else { return nil }
    return number
  }

  private static func pullRequestNumber(_ arguments: [String: AgentToolArgumentValue]) -> Int? {
    if arguments["number"] != nil { return numberArgument(arguments, key: "number") }
    guard let repo = arguments["repo"]?.stringValue,
      let url = URLComponents(string: repo.trimmingCharacters(in: .whitespacesAndNewlines)),
      ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
      url.host?.lowercased() == "github.com", url.user == nil, url.password == nil, url.port == nil
    else { return nil }
    let path = url.percentEncodedPath.split(separator: "/")
    guard path.count >= 4, path[2] == "pull" else { return nil }
    let value = path[3].replacingOccurrences(of: #"\.(diff|patch)$"#, with: "", options: .regularExpression)
    guard let number = Int(value), number > 0 else { return nil }
    return number
  }
}

private struct GitHubService {
  let apiKey: String
  let session: URLSession
  private let userAgent = "mai/1.0 (+https://github.com/trufae/mai)"
  private let requestTimeout: TimeInterval = 15
  private let maxBodyChars = 4_000
  private let maxFileChars = 30_000
  private let maxDiffChars = 30_000
  private let maxLogChars = 15_000

  private struct RequestError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  func lineChanges(for url: String) async throws -> GitLineChanges {
    struct Repository: Decodable { let default_branch: String }
    struct Commit: Decodable { let stats: GitLineChanges }
    struct Comparison: Decodable { let files: [GitLineChanges] }

    let invalid = RequestError(message: "Use a github.com pull request, branch, commit, or BASE...HEAD comparison URL.")
    guard let components = URLComponents(string: url),
      ["https", "http"].contains(components.scheme?.lowercased() ?? ""),
      components.host?.lowercased() == "github.com", components.port == nil,
      components.user == nil, components.password == nil else { throw invalid }
    let path = components.percentEncodedPath.split(separator: "/").map { $0.removingPercentEncoding ?? "" }
    guard path.count >= 4, path.allSatisfy({ !$0.isEmpty }), path.prefix(2).allSatisfy({
      !$0.contains("/") && $0 != "." && $0 != ".."
    }), let repo = MaiGitHubTool.repoPath(path.prefix(2).joined(separator: "/")) else { throw invalid }
    let endpoint = "/repos/\(repo)"
    let ref = path[3].replacingOccurrences(of: #"\.(diff|patch)$"#, with: "", options: .regularExpression)
    let decoder = JSONDecoder()
    let comparison: String
    switch path[2] {
    case "pull":
      guard let id = Int(ref), id > 0 else { throw invalid }
      return try await decoder.decode(GitLineChanges.self, from: get("\(endpoint)/pulls/\(id)"))
    case "commit":
      guard ref.range(of: #"\A[0-9a-fA-F]{4,64}\z"#, options: .regularExpression) != nil else { throw invalid }
      return try await decoder.decode(Commit.self, from: get("\(endpoint)/commits/\(ref)")).stats
    case "tree":
      let head = path.dropFirst(3).joined(separator: "/")
      guard !head.contains("..") else { throw invalid }
      let repository = try await decoder.decode(Repository.self, from: get(endpoint))
      comparison = "\(repository.default_branch)...\(head)"
    case "compare":
      comparison = path.dropFirst(3).joined(separator: "/")
    default:
      throw invalid
    }
    let refs = comparison.components(separatedBy: "...")
    guard refs.count == 2, refs.allSatisfy({
      !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".") && !$0.contains("..")
    }) else { throw invalid }
    let response = try await decoder.decode(Comparison.self, from: get("\(endpoint)/compare",
      pathComponent: comparison, query: [URLQueryItem(name: "per_page", value: "1")]))
    // At GitHub's file limit there is no way to tell if this list is complete.
    guard response.files.count < 300 else {
      throw RequestError(message: "GitHub limits comparisons to 300 files, so the complete line totals are unavailable.")
    }
    let totals = response.files.reduce(into: (additions: 0, deletions: 0)) { totals, file in
      totals.additions += file.additions
      totals.deletions += file.deletions
    }
    return GitLineChanges(additions: totals.additions, deletions: totals.deletions)
  }

  // MARK: - Repositories

  func listRepositories(owner: String, ownerType: String, limit: Int, page: Int) async -> String {
    let path =
      owner.isEmpty ? "/user/repos" : "/\(ownerType == "org" ? "orgs" : "users")/\(owner)/repos"
    let location = owner.isEmpty ? "the authenticated account" : owner
    do {
      let data = try await get(
        path,
        query: [
          URLQueryItem(name: "sort", value: "updated"),
          URLQueryItem(name: "direction", value: "desc"),
          URLQueryItem(name: "per_page", value: String(limit)),
          URLQueryItem(name: "page", value: String(page)),
        ])
      guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        return "Error: unexpected GitHub response."
      }
      if items.isEmpty { return "No repositories found for \(location) (page \(page))." }
      return "Repositories for \(location) (page \(page), \(items.count) shown):\n"
        + repositorySummaries(items)
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  func searchRepositories(query: String, limit: Int, page: Int) async -> String {
    do {
      let data = try await get(
        "/search/repositories",
        query: [
          URLQueryItem(name: "q", value: query),
          URLQueryItem(name: "per_page", value: String(limit)),
          URLQueryItem(name: "page", value: String(page)),
        ])
      guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        let items = result["items"] as? [[String: Any]]
      else { return "Error: unexpected GitHub response." }
      let total = intValue(result["total_count"]) ?? items.count
      var text =
        "Repository search for '\(query)' (\(total) matches, page \(page), \(items.count) shown):\n"
        + (items.isEmpty ? "No repositories found on this page." : repositorySummaries(items))
      if result["incomplete_results"] as? Bool == true {
        text += "\nGitHub returned incomplete search results."
      }
      return text
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  private func repositorySummaries(_ items: [[String: Any]]) -> String {
    items.map { repo in
      let name = stringValue(repo["full_name"]) ?? "?"
      let url = stringValue(repo["html_url"]) ?? "https://github.com/\(name)"
      var details = [(repo["private"] as? Bool) == true ? "private" : "public"]
      if repo["fork"] as? Bool == true { details.append("fork") }
      if repo["archived"] as? Bool == true { details.append("archived") }
      if let language = stringValue(repo["language"]) { details.append(language) }
      details.append("\(intValue(repo["stargazers_count"]) ?? 0) stars")
      if let branch = stringValue(repo["default_branch"]) {
        details.append("default branch: \(branch)")
      }
      var line = "- [\(name)](\(url)) (\(details.joined(separator: ", ")))"
      if let description = stringValue(repo["description"]) {
        line += "\n  " + truncated(description, limit: 500)
      }
      return line
    }.joined(separator: "\n")
  }

  // MARK: - Pull requests

  func pullRequestComments(repo: String, number: Int, page: Int, limit: Int) async -> String {
    do {
      var sections = [
        "PR #\(number) of \(repo), discussion page \(page) (up to \(limit) per category). Increase page to read more."
      ]
      for (title, path) in [
        ("Conversation comments", "/repos/\(repo)/issues/\(number)/comments"),
        ("Reviews", "/repos/\(repo)/pulls/\(number)/reviews"),
        ("Inline comments", "/repos/\(repo)/pulls/\(number)/comments"),
      ] {
        let data = try await get(
          path,
          query: [
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "per_page", value: String(limit)),
          ])
        guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
          return "Error: unexpected GitHub response for \(title)."
        }
        let comments = items.map { item -> String in
          let id = intValue(item["id"]).map(String.init) ?? "?"
          let author = stringValue((item["user"] as? [String: Any])?["login"]) ?? "?"
          let date = stringValue(item["submitted_at"]) ?? stringValue(item["created_at"]) ?? ""
          var lines = ["- id: \(id) @\(author) \(date)"]
          for key in [
            "html_url", "state", "path", "line", "side", "start_line", "start_side",
            "original_line", "original_start_line", "commit_id", "original_commit_id",
            "pull_request_review_id", "in_reply_to_id",
          ] {
            if let value = item[key], !(value is NSNull) { lines.append("  \(key): \(value)") }
          }
          lines.append(truncated(stringValue(item["body"]) ?? "", limit: maxBodyChars))
          return lines.joined(separator: "\n")
        }
        sections.append(
          "\(title):\n"
            + (comments.isEmpty ? "None on this page." : comments.joined(separator: "\n\n")))
      }
      return sections.joined(separator: "\n\n")
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  func review(repo: String, number: Int, arguments: [String: JSONValue]) async -> String {
    let commit = arguments["commit_id"]?.stringValue ?? ""
    guard commit.count == 40,
      commit.unicodeScalars.allSatisfy({
        CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0)
      })
    else { return "Error: commit_id must be the full head SHA from github_pr." }
    let event = arguments["event"]?.stringValue ?? "COMMENT"
    guard ["COMMENT", "APPROVE", "REQUEST_CHANGES"].contains(event) else {
      return "Error: event must be COMMENT, APPROVE, or REQUEST_CHANGES."
    }
    let body = arguments["body"]?.stringValue ?? ""
    guard event == "APPROVE" || !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return "Error: body is required for COMMENT and REQUEST_CHANGES."
    }
    if let value = arguments["body"], value.stringValue == nil {
      return "Error: body must be a string."
    }
    if let value = arguments["comments"], value.arrayValue == nil {
      return "Error: comments must be an array of inline comment objects."
    }
    var comments: [JSONValue] = []
    for value in arguments["comments"]?.arrayValue ?? [] {
      guard var comment = value.objectValue,
        let path = comment["path"]?.stringValue, !path.isEmpty,
        let text = comment["body"]?.stringValue,
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        let line = comment["line"]?.intValue, line > 0
      else { return "Error: each inline comment requires path, body, and a positive line." }
      let side = comment["side"]?.stringValue ?? "RIGHT"
      guard ["LEFT", "RIGHT"].contains(side) else {
        return "Error: inline comment side must be LEFT or RIGHT."
      }
      comment["side"] = .string(side)
      if let start = comment["start_line"] {
        let startSide = comment["start_side"]?.stringValue ?? side
        guard let startLine = start.intValue, startLine > 0,
          ["LEFT", "RIGHT"].contains(startSide),
          startSide != side || startLine < line
        else {
          return
            "Error: invalid inline comment range; use start_line before line and a valid start_side."
        }
        comment["start_side"] = .string(startSide)
      } else if comment["start_side"] != nil {
        return "Error: start_side requires start_line."
      }
      comments.append(.object(comment))
    }
    return await post(
      "/repos/\(repo)/pulls/\(number)/reviews",
      body: [
        "commit_id": .string(commit), "event": .string(event), "body": .string(body),
        "comments": .array(comments),
      ])
  }

  func listPullRequests(repo: String, state: String, limit: Int) async -> String {
    do {
      let data = try await get(
        "/repos/\(repo)/pulls",
        query: [
          URLQueryItem(name: "state", value: state),
          URLQueryItem(name: "per_page", value: String(limit)),
        ])
      guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        return "Error: unexpected GitHub response."
      }
      if items.isEmpty { return "No \(state) pull requests in \(repo)." }
      let lines = items.map { pr -> String in
        let number = intValue(pr["number"]).map { "#\($0)" } ?? "#?"
        let title = stringValue(pr["title"]) ?? ""
        let author = stringValue((pr["user"] as? [String: Any])?["login"]) ?? "?"
        let state = prStateLabel(pr)
        let updated = stringValue(pr["updated_at"]) ?? ""
        let draft = (pr["draft"] as? Bool) == true ? " [draft]" : ""
        return "- \(number) [\(state)]\(draft) \(title) (@\(author), updated \(updated))"
      }
      return "Pull requests of \(repo) (\(state)):\n" + lines.joined(separator: "\n")
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  func pullRequest(repo: String, number: Int) async -> String {
    do {
      let data = try await get("/repos/\(repo)/pulls/\(number)")
      guard let pr = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return "Error: unexpected GitHub response."
      }
      var lines: [String] = []
      let title = stringValue(pr["title"]) ?? ""
      lines.append("PR #\(number) of \(repo): \(title)")
      let author = stringValue((pr["user"] as? [String: Any])?["login"]) ?? "?"
      lines.append("Author: @\(author)  State: \(prStateLabel(pr))")
      let base = stringValue((pr["base"] as? [String: Any])?["ref"]) ?? "?"
      let head = stringValue((pr["head"] as? [String: Any])?["ref"]) ?? "?"
      let headSHA = stringValue((pr["head"] as? [String: Any])?["sha"]) ?? "?"
      lines.append("Branches: \(head) -> \(base)  Head SHA: \(headSHA)")
      let additions = intValue(pr["additions"]) ?? 0
      let deletions = intValue(pr["deletions"]) ?? 0
      let changed = intValue(pr["changed_files"]) ?? 0
      lines.append("Changes: \(changed) files, +\(additions) -\(deletions)")
      if let body = stringValue(pr["body"]), !body.isEmpty {
        lines.append("")
        lines.append(truncated(body, limit: maxBodyChars))
      }
      let files = await pullRequestFiles(repo: repo, number: number)
      if !files.isEmpty {
        lines.append("")
        lines.append("Changed files:")
        lines.append(files)
      }
      return lines.joined(separator: "\n")
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  private func pullRequestFiles(repo: String, number: Int) async -> String {
    guard
      let data = try? await get(
        "/repos/\(repo)/pulls/\(number)/files",
        query: [URLQueryItem(name: "per_page", value: "100")]),
      let items = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    else { return "" }
    return items.map { file in
      let name = stringValue(file["filename"]) ?? "?"
      let status = stringValue(file["status"]) ?? "?"
      let additions = intValue(file["additions"]) ?? 0
      let deletions = intValue(file["deletions"]) ?? 0
      return "- \(name) (\(status), +\(additions) -\(deletions))"
    }.joined(separator: "\n")
  }

  func pullRequestDiff(repo: String, number: Int) async -> String {
    do {
      let data = try await get(
        "/repos/\(repo)/pulls/\(number)", accept: "application/vnd.github.diff")
      guard let diff = String(data: data, encoding: .utf8), !diff.isEmpty else {
        return "PR #\(number) of \(repo) has an empty diff."
      }
      return "Diff of PR #\(number) of \(repo):\n" + truncated(diff, limit: maxDiffChars)
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  // MARK: - Repository contents

  func listFiles(repo: String, path: String, ref: String) async -> String {
    let cleanPath = normalizedPath(path)
    do {
      let data = try await get(
        "/repos/\(repo)/contents/\(escapedPath(cleanPath))", query: refQuery(ref))
      guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        // A file path returns a single object instead of an array.
        return "Error: '\(cleanPath)' is not a folder. Use github_read_file for files."
      }
      if items.isEmpty { return "Empty folder." }
      let lines = items.map { item -> String in
        let name = stringValue(item["name"]) ?? "?"
        let type = stringValue(item["type"]) ?? "file"
        let size = intValue(item["size"]) ?? 0
        return type == "dir" ? "- \(name)/" : "- \(name) (\(size) bytes)"
      }
      let location = cleanPath.isEmpty ? repo : "\(repo)/\(cleanPath)"
      return "Files in \(location):\n" + lines.joined(separator: "\n")
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  func readFile(repo: String, path: String, ref: String) async -> String {
    let cleanPath = normalizedPath(path)
    do {
      let data = try await get(
        "/repos/\(repo)/contents/\(escapedPath(cleanPath))",
        query: refQuery(ref),
        accept: "application/vnd.github.raw+json")
      guard let text = String(data: data, encoding: .utf8) else {
        return "Error: '\(cleanPath)' is not a UTF-8 text file (\(data.count) bytes)."
      }
      return "Content of \(repo)/\(cleanPath):\n" + truncated(text, limit: maxFileChars)
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  // MARK: - Commits

  func commits(repo: String, path: String, ref: String, limit: Int) async -> String {
    var query = [URLQueryItem(name: "per_page", value: String(limit))]
    let cleanPath = normalizedPath(path)
    if !cleanPath.isEmpty {
      query.append(URLQueryItem(name: "path", value: cleanPath))
    }
    let cleanRef = ref.trimmingCharacters(in: .whitespacesAndNewlines)
    if !cleanRef.isEmpty {
      query.append(URLQueryItem(name: "sha", value: cleanRef))
    }
    do {
      let data = try await get("/repos/\(repo)/commits", query: query)
      guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        return "Error: unexpected GitHub response."
      }
      if items.isEmpty { return "No commits found." }
      let lines = items.map { item -> String in
        let sha = String((stringValue(item["sha"]) ?? "?").prefix(10))
        let commit = item["commit"] as? [String: Any] ?? [:]
        let message =
          (stringValue(commit["message"]) ?? "")
          .components(separatedBy: .newlines).first ?? ""
        let author = commit["author"] as? [String: Any] ?? [:]
        let name = stringValue(author["name"]) ?? "?"
        let date = stringValue(author["date"]) ?? ""
        return "- \(sha) \(date) \(name): \(message)"
      }
      return "Commits of \(repo):\n" + lines.joined(separator: "\n")
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  func commit(repo: String, sha: String) async -> String {
    do {
      let data = try await get("/repos/\(repo)/commits/\(sha)")
      guard let item = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return "Error: unexpected GitHub response."
      }
      var lines: [String] = []
      let fullSHA = stringValue(item["sha"]) ?? sha
      lines.append("Commit \(fullSHA) of \(repo)")
      let commit = item["commit"] as? [String: Any] ?? [:]
      let author = commit["author"] as? [String: Any] ?? [:]
      let name = stringValue(author["name"]) ?? "?"
      let date = stringValue(author["date"]) ?? ""
      lines.append("Author: \(name)  Date: \(date)")
      if let stats = item["stats"] as? [String: Any] {
        let additions = intValue(stats["additions"]) ?? 0
        let deletions = intValue(stats["deletions"]) ?? 0
        lines.append("Stats: +\(additions) -\(deletions)")
      }
      if let message = stringValue(commit["message"]), !message.isEmpty {
        lines.append("")
        lines.append(truncated(message, limit: maxBodyChars))
      }
      let files = item["files"] as? [[String: Any]] ?? []
      var patches: [String] = []
      for file in files {
        let filename = stringValue(file["filename"]) ?? "?"
        let status = stringValue(file["status"]) ?? "?"
        patches.append("--- \(filename) (\(status))")
        if let patch = stringValue(file["patch"]), !patch.isEmpty {
          patches.append(patch)
        }
      }
      if !patches.isEmpty {
        lines.append("")
        lines.append(truncated(patches.joined(separator: "\n"), limit: maxDiffChars))
      }
      return lines.joined(separator: "\n")
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  // MARK: - Issues

  func listIssues(repo: String, state: String, limit: Int) async -> String {
    do {
      // The /issues endpoint returns pull requests interleaved with issues, so
      // requesting exactly `limit` items and filtering PRs out afterward yields
      // fewer than `limit` issues (or none, when the recent window is all PRs).
      // Over-fetch (at least 20) and trim to `limit` once PRs have been removed.
      let data = try await get(
        "/repos/\(repo)/issues",
        query: [
          URLQueryItem(name: "state", value: state),
          URLQueryItem(name: "per_page", value: String(max(limit, 20))),
        ])
      guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        return "Error: unexpected GitHub response."
      }
      // The issues endpoint also returns pull requests; keep plain issues only.
      let issues = items.filter { $0["pull_request"] == nil }.prefix(limit)
      if issues.isEmpty { return "No \(state) issues in \(repo)." }
      let lines = issues.map { issue -> String in
        let number = intValue(issue["number"]).map { "#\($0)" } ?? "#?"
        let title = stringValue(issue["title"]) ?? ""
        let author = stringValue((issue["user"] as? [String: Any])?["login"]) ?? "?"
        let state = stringValue(issue["state"]) ?? "?"
        let comments = intValue(issue["comments"]) ?? 0
        let labels = (issue["labels"] as? [[String: Any]] ?? [])
          .compactMap { stringValue($0["name"]) }
        let labelText = labels.isEmpty ? "" : " [\(labels.joined(separator: ", "))]"
        return "- \(number) [\(state)]\(labelText) \(title) (@\(author), \(comments) comments)"
      }
      return "Issues of \(repo) (\(state)):\n" + lines.joined(separator: "\n")
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  func issue(repo: String, number: Int) async -> String {
    do {
      let data = try await get("/repos/\(repo)/issues/\(number)")
      guard let issue = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return "Error: unexpected GitHub response."
      }
      var lines: [String] = []
      let title = stringValue(issue["title"]) ?? ""
      lines.append("Issue #\(number) of \(repo): \(title)")
      let author = stringValue((issue["user"] as? [String: Any])?["login"]) ?? "?"
      let state = stringValue(issue["state"]) ?? "?"
      let created = stringValue(issue["created_at"]) ?? ""
      lines.append("Author: @\(author)  State: \(state)  Created: \(created)")
      if let body = stringValue(issue["body"]), !body.isEmpty {
        lines.append("")
        lines.append(truncated(body, limit: maxBodyChars))
      }
      if let comments = await issueComments(repo: repo, number: number), !comments.isEmpty {
        lines.append("")
        lines.append("Comments:")
        lines.append(comments)
      }
      return lines.joined(separator: "\n")
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  private func issueComments(repo: String, number: Int) async -> String? {
    guard
      let data = try? await get(
        "/repos/\(repo)/issues/\(number)/comments",
        query: [URLQueryItem(name: "per_page", value: "20")]),
      let items = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    else { return nil }
    return items.map { comment in
      let author = stringValue((comment["user"] as? [String: Any])?["login"]) ?? "?"
      let date = stringValue(comment["created_at"]) ?? ""
      let body = truncated(stringValue(comment["body"]) ?? "", limit: 1_000)
      return "@\(author) (\(date)):\n\(body)"
    }.joined(separator: "\n---\n")
  }

  // MARK: - Releases

  func listReleases(repo: String, limit: Int) async -> String {
    do {
      let data = try await get(
        "/repos/\(repo)/releases",
        query: [URLQueryItem(name: "per_page", value: String(limit))])
      guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        return "Error: unexpected GitHub response."
      }
      if items.isEmpty { return "No releases in \(repo)." }
      let blocks = items.map { release -> String in
        let tag = stringValue(release["tag_name"]) ?? "?"
        let name = stringValue(release["name"])
        let heading = (name == nil || name == tag) ? tag : "\(tag) — \(name!)"
        var badges: [String] = []
        if (release["prerelease"] as? Bool) == true { badges.append("pre-release") }
        if (release["draft"] as? Bool) == true { badges.append("draft") }
        let badgeText = badges.isEmpty ? "" : " [\(badges.joined(separator: ", "))]"
        let date = stringValue(release["published_at"]) ?? stringValue(release["created_at"]) ?? ""
        let dateText = date.isEmpty ? "" : " (\(date))"

        var lines = ["### \(heading)\(badgeText)\(dateText)"]
        if let page = stringValue(release["html_url"]) {
          lines.append("Release page: \(page)")
        }

        let assets = release["assets"] as? [[String: Any]] ?? []
        let assetLinks = assets.compactMap { asset -> String? in
          guard let url = stringValue(asset["browser_download_url"]) else { return nil }
          let assetName = stringValue(asset["name"]) ?? url
          let size = intValue(asset["size"]).map { " (\(formattedBytes($0)))" } ?? ""
          let downloads = intValue(asset["download_count"]).map { ", \($0) downloads" } ?? ""
          return "- [\(assetName)](\(url))\(size)\(downloads)"
        }
        if assetLinks.isEmpty {
          lines.append("Assets: none")
        } else {
          lines.append("Assets:")
          lines.append(contentsOf: assetLinks)
        }

        // Source archives are always available for a tag, even without assets.
        let escapedTag = tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tag
        lines.append(
          "- [Source code (zip)](https://github.com/\(repo)/archive/refs/tags/\(escapedTag).zip)")
        lines.append(
          "- [Source code (tar.gz)](https://github.com/\(repo)/archive/refs/tags/\(escapedTag).tar.gz)"
        )
        return lines.joined(separator: "\n")
      }
      return "Releases of \(repo) (showing \(items.count)):\n\n"
        + blocks.joined(separator: "\n\n")
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  private func formattedBytes(_ bytes: Int) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: Int64(bytes))
  }

  // MARK: - CI

  func ciStatus(repo: String, ref: String) async -> String {
    do {
      let data = try await get(
        "/repos/\(repo)/commits/\(ref)/check-runs",
        query: [URLQueryItem(name: "per_page", value: "50")])
      guard
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        let runs = object["check_runs"] as? [[String: Any]]
      else {
        return "Error: unexpected GitHub response."
      }
      if runs.isEmpty { return "No check runs for \(ref) in \(repo)." }
      let lines = runs.map { run -> String in
        let id = intValue(run["id"]).map(String.init) ?? "?"
        let name = stringValue(run["name"]) ?? "?"
        let status = stringValue(run["status"]) ?? "?"
        let conclusion = stringValue(run["conclusion"]) ?? "pending"
        var line = "- \(name): \(status)/\(conclusion) (job_id: \(id))"
        if let output = run["output"] as? [String: Any],
          let summary = stringValue(output["summary"]), !summary.isEmpty
        {
          line += "\n  \(truncated(summary, limit: 300))"
        }
        return line
      }
      return "Check runs for \(ref) in \(repo):\n" + lines.joined(separator: "\n")
        + "\n\nUse github_ci_log with a job_id to read a GitHub Actions job log."
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  func ciLog(repo: String, jobID: Int) async -> String {
    do {
      let data = try await get("/repos/\(repo)/actions/jobs/\(jobID)/logs", accept: "*/*")
      guard let log = String(data: data, encoding: .utf8), !log.isEmpty else {
        return "Job \(jobID) has an empty log."
      }
      // Failures show up at the end, so keep the tail.
      let tail =
        log.count > maxLogChars
        ? "[... log truncated ...]\n" + log.suffix(maxLogChars)
        : log
      return "Log of job \(jobID) in \(repo):\n" + tail
    } catch {
      // Check output and annotations can still explain unavailable logs.
      if let fallback = await checkRunDetails(repo: repo, checkRunID: jobID) {
        return fallback
      }
      return
        "Error: \(error.localizedDescription) (job logs require a token with Actions read access; github_ci_status shows check summaries)."
    }
  }

  private func checkRunDetails(repo: String, checkRunID: Int) async -> String? {
    guard
      let data = try? await get("/repos/\(repo)/check-runs/\(checkRunID)"),
      let run = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { return nil }
    var lines: [String] = []
    let name = stringValue(run["name"]) ?? "?"
    let status = stringValue(run["status"]) ?? "?"
    let conclusion = stringValue(run["conclusion"]) ?? "pending"
    lines.append(
      "Raw log of job \(checkRunID) unavailable; check run details for '\(name)' (\(status)/\(conclusion)):"
    )
    if let output = run["output"] as? [String: Any] {
      if let title = stringValue(output["title"]) { lines.append(title) }
      if let summary = stringValue(output["summary"]) {
        lines.append(truncated(summary, limit: maxBodyChars))
      }
      if let text = stringValue(output["text"]) {
        lines.append(truncated(text, limit: maxBodyChars))
      }
    }
    if let data = try? await get(
      "/repos/\(repo)/check-runs/\(checkRunID)/annotations",
      query: [URLQueryItem(name: "per_page", value: "50")]),
      let annotations = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
      !annotations.isEmpty
    {
      lines.append("")
      lines.append("Annotations:")
      for annotation in annotations {
        let path = stringValue(annotation["path"]) ?? "?"
        let line = intValue(annotation["start_line"]) ?? 0
        let level = stringValue(annotation["annotation_level"]) ?? "note"
        let message = truncated(stringValue(annotation["message"]) ?? "", limit: 500)
        lines.append("- \(path):\(line) [\(level)] \(message)")
      }
    }
    return lines.count > 1 ? lines.joined(separator: "\n") : nil
  }

  // MARK: - HTTP

  func post(_ path: String, body: [String: JSONValue]) async -> String {
    do {
      let data = try await request(path, body: body)
      guard let item = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        let id = intValue(item["id"]), let url = stringValue(item["html_url"])
      else {
        return
          "Error: unexpected GitHub write response. Check the discussion or PR list before retrying."
      }
      let number = intValue(item["number"]).map { " #\($0)" } ?? ""
      return "Created\(number) (id: \(id)): \(url)"
    } catch let error as URLError {
      return
        "Error: \(error.localizedDescription). The write outcome is unknown; check the discussion or PR list before retrying."
    } catch {
      return "Error: \(error.localizedDescription)"
    }
  }

  private func get(
    _ path: String,
    pathComponent: String? = nil,
    query: [URLQueryItem] = [],
    accept: String = "application/vnd.github+json"
  ) async throws -> Data {
    try await request(path, pathComponent: pathComponent, query: query, accept: accept)
  }

  private func request(
    _ path: String,
    pathComponent: String? = nil,
    query: [URLQueryItem] = [],
    accept: String = "application/vnd.github+json",
    body: [String: JSONValue]? = nil
  ) async throws -> Data {
    var components = URLComponents(string: "https://api.github.com")
    components?.path = path
    if let pathComponent {
      let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/;%"))
      guard let segment = pathComponent.addingPercentEncoding(withAllowedCharacters: allowed) else {
        throw RequestError(message: "invalid GitHub API path component.")
      }
      components?.percentEncodedPath += "/" + segment
    }
    if !query.isEmpty {
      components?.queryItems = query
      // Preserve literal plus signs in qualifiers such as language:C++.
      let encodedQuery = components?.percentEncodedQuery?
        .replacingOccurrences(of: "+", with: "%2B")
      components?.percentEncodedQuery = encodedQuery
    }
    guard let url = components?.url else {
      throw RequestError(message: "invalid GitHub API URL.")
    }
    var request = URLRequest(url: url)
    if let body {
      request.httpMethod = "POST"
      request.httpBody = try JSONEncoder().encode(body)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    request.setValue(accept, forHTTPHeaderField: "Accept")
    let token = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    if !token.isEmpty {
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
    request.timeoutInterval = requestTimeout
    let (data, response) = try await session.data(for: request, delegate: GitHubRedirectDelegate())
    guard let http = response as? HTTPURLResponse else {
      throw RequestError(message: "no HTTP response from GitHub.")
    }
    guard (200..<300).contains(http.statusCode) else {
      if http.statusCode == 403 || http.statusCode == 429,
        (http.value(forHTTPHeaderField: "x-ratelimit-remaining") ?? "") == "0"
      {
        throw RequestError(
          message:
            "GitHub API rate limit exceeded. Try again after the rate limit resets."
        )
      }
      if http.statusCode == 404 {
        throw RequestError(
          message:
            "not found on GitHub. Check the repository/ref and token access to private repositories."
        )
      }
      let body = String(data: data.prefix(300), encoding: .utf8) ?? ""
      if http.statusCode == 401 || http.statusCode == 403 {
        throw RequestError(
          message:
            "GitHub HTTP \(http.statusCode): \(body). Check token validity, repository access, and Issues/Pull requests write permissions for posting."
        )
      }
      throw RequestError(message: "GitHub HTTP \(http.statusCode): \(body)")
    }
    return data
  }

  private func refQuery(_ ref: String) -> [URLQueryItem] {
    let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? [] : [URLQueryItem(name: "ref", value: trimmed)]
  }

  private func normalizedPath(_ path: String) -> String {
    path.trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  }

  private func escapedPath(_ path: String) -> String {
    let allowed = CharacterSet.urlPathAllowed
    return path.split(separator: "/")
      .map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
      .joined(separator: "/")
  }

  private func prStateLabel(_ pr: [String: Any]) -> String {
    if stringValue(pr["merged_at"]) != nil { return "merged" }
    return stringValue(pr["state"]) ?? "?"
  }

  private func truncated(_ text: String, limit: Int) -> String {
    guard text.count > limit else { return text }
    return text.prefix(limit) + "\n[... truncated, \(text.count - limit) characters omitted ...]"
  }

  private func stringValue(_ raw: Any?) -> String? {
    guard let s = raw as? String, !s.isEmpty else { return nil }
    return s
  }

  private func intValue(_ raw: Any?) -> Int? {
    if let int = raw as? Int { return int }
    if let double = raw as? Double { return Int(exactly: double) }
    if let number = raw as? NSNumber { return number.intValue }
    return nil
  }
}

/// Signed log-download URLs need no GitHub credentials.
final class GitHubRedirectDelegate: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    // Never redirect a write: it could repost private review text to another host.
    guard task.originalRequest?.httpMethod != "POST" else {
      completionHandler(nil)
      return
    }
    var request = request
    if request.url?.scheme != "https" || request.url?.host != "api.github.com"
      || (request.url?.port ?? 443) != 443
    {
      request.setValue(nil, forHTTPHeaderField: "Authorization")
    }
    completionHandler(request)
  }
}
