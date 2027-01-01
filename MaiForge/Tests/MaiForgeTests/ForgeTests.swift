import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import MaiForge

private final class Fixture: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    let url = request.url!
    let body: String
    var status = 200
    switch url.absoluteString {
    case _ where url.host == "api.github.com" && url.path == "/search/issues" &&
      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "repo:a/b is:pr is:closed -is:merged":
      body = #"{"total_count":123,"incomplete_results":false}"#
    case "https://api.github.com/repos/a/b/commits?sha=0123456789012345678901234567890123456789&per_page=50":
      body = #"[{"sha":"a","author":null,"committer":{"login":"kim"}},{"sha":"b","author":{"login":"alex","avatar_url":"https://avatars.githubusercontent.com/u/2"},"committer":{"login":"bot"}}]"#
    case "https://api.github.com/repos/a/b/commits/0123456789012345678901234567890123456789"
      where request.value(forHTTPHeaderField: "Accept") == "application/vnd.github.diff":
      body = "diff --git a/test b/test"
    case "https://api.github.com/repos/a/b/commits/0123456789012345678901234567890123456789":
      body = #"{"stats":{"additions":27,"deletions":3,"total":30}}"#
    case "https://api.github.com/repos/a/b/releases/tags/build%2Fv1":
      body = #"{"id":7,"tag_name":"build/v1","body":"**Ready**","draft":false,"prerelease":false,"assets":[{"id":3,"name":"Editor.zip","size":1024}]}"#
    case "https://example.org/api/v4/projects/a%2Fb/releases/v1":
      body = #"{"tag_name":"v1","description":"Fixes","assets":{"links":[{"name":"Editor.zip","url":"https://example.org/editor.zip"}]}}"#
    case "https://example.org/api/v1/repos/a/b/releases/tags/v1":
      body = #"{"id":7,"tag_name":"v1","body":"Fixes","assets":[{"name":"Editor.zip","browser_download_url":"https://example.org/editor.zip"}]}"#
    case "https://api.github.com/repos/a/b/releases?per_page=30&page=1":
      body = #"[{"id":7,"tag_name":"v1","name":"First","body":"Original","draft":false,"prerelease":false,"assets":[]}]"#
    case "https://api.github.com/repos/a/b/releases/7" where request.httpMethod == "GET":
      body = #"{"id":7,"tag_name":"v1","body":"Newer","draft":false,"prerelease":false,"assets":[]}"#
    case "https://api.github.com/repos/a/b/releases?per_page=30":
      body = #"[{"tag_name":"v2","draft":true,"published_at":"2025-01-03T00:00:00Z"},{"tag_name":"v1","published_at":"2025-01-01T00:00:00Z"}]"#
    case "https://api.github.com/repos/a/b":
      body = request.httpMethod == "PATCH" ? #"{"description":"Updated"}"# :
        #"{"description":"Original","stargazers_count":12,"html_url":"https://github.com/a/b"}"#
    case "https://api.github.com/repos/a/b/readme" where request.value(forHTTPHeaderField: "Accept") == "application/vnd.github.raw+json":
      body = "# Hello"
    case "https://api.github.com/repos/a/b/issues?state=all&milestone=3&page=1&per_page=30":
      body = #"[{"number":1,"title":"Bug","state":"open"},{"number":7,"title":"Fix","state":"closed","pull_request":{"merged_at":"2026-01-02T00:00:00Z"}}]"#
    case "https://example.org/api/v4/projects/a%2Fb/milestones/3/issues?page=1&per_page=30":
      body = #"[{"iid":1,"title":"Bug","state":"closed"}]"#
    case "https://example.org/api/v4/projects/a%2Fb/milestones/3/merge_requests?page=1&per_page=30":
      body = #"[{"iid":1,"title":"Fix","state":"opened"}]"#
    case "https://example.org/api/v1/repos/a/b/issues?state=all&milestones=3&page=1&limit=30":
      body = #"[{"number":1,"title":"Other"},{"number":7,"title":"Fix","pull_request":{"merged":true},"milestone":{"id":3,"title":"Release"}}]"#
    case "https://api.github.com/repos/a/b/milestones/3" where request.httpMethod == "PATCH":
      body = #"{"number":3,"title":"Release","state":"closed"}"#
    case "https://api.github.com/repos/a/b/milestones/3" where request.httpMethod == "DELETE":
      body = ""
    case "https://api.github.com/repos/a/b/milestones?state=all&page=1&per_page=30":
      body = #"[{"id":999,"number":3,"title":"Release","due_on":"2027-01-03T23:59:59Z"}]"#
    case "https://api.github.com/repos/a/b/issues/7" where request.httpMethod == "PATCH":
      let stream = request.httpBodyStream
      stream?.open()
      defer { stream?.close() }
      var bytes = [UInt8](repeating: 0, count: 256)
      let count = stream?.read(&bytes, maxLength: 256) ?? 0
      let data = request.httpBody ?? Data(bytes.prefix(max(count, 0)))
      let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      #expect(fields?["milestone"] as? Int == 3)
      body = "{}"
    case "https://api.github.com/repos/a/b/pulls/7/comments?page=1&per_page=30":
      body = #"[{"id":82,"in_reply_to_id":81,"body":"Follow up"}]"#
    case "https://api.github.com/repos/a/b/pulls/7/comments/81/replies" where request.httpMethod == "POST":
      body = #"{"id":83}"#
    case "https://api.github.com/graphql" where request.httpMethod == "POST":
      body = #"{"data":{"convertPullRequestToDraft":{"pullRequest":{"id":"P9","isDraft":true}}}}"#
    case "https://api.github.com/repos/a/b/pulls/9":
      body = #"{"number":9,"node_id":"P9","title":"Ready","state":"open","draft":false,"base":{"ref":"main"},"head":{"sha":"abc"}}"#
    case "https://api.github.com/repos/a/b/pulls/9/merge" where request.httpMethod == "PUT" && request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture":
      status = 403
      body = #"{"message":"Resource not accessible by personal access token"}"#
    case "https://api.github.com/repos/a/b/pulls/9/merge" where request.httpMethod == "PUT":
      let stream = request.httpBodyStream
      stream?.open()
      defer { stream?.close() }
      var bytes = [UInt8](repeating: 0, count: 1024)
      let count = stream?.read(&bytes, maxLength: 1024) ?? 0
      let data = request.httpBody ?? Data(bytes.prefix(max(count, 0)))
      let fields = try? JSONDecoder().decode([String: String].self, from: data)
      #expect(fields?["sha"] == "abc")
      if fields?["merge_method"] == "rebase" {
        #expect(fields?["commit_title"] == nil && fields?["commit_message"] == nil)
      } else {
        #expect(fields?["merge_method"] == "squash")
        #expect(fields?["commit_title"] == "Ship" && fields?["commit_message"] == "Notes")
      }
      body = #"{"merged":true}"#
    case "https://api.github.com/user":
      body = #"{"login":"sam"}"#
    case "https://api.github.com/repos/a/b/issues/comments/81/reactions?content=%2B1&page=1&per_page=30":
      body = #"[{"content":"+1","id":9,"user":{"login":"alex"}},{"content":"+1","id":11,"user":{"login":"sam"}}]"#
    case "https://api.github.com/repos/a/b/issues/comments/81/reactions/11" where request.httpMethod == "DELETE":
      body = ""
    case "https://api.github.com/repos/a/b/pulls/comments/81/reactions?content=heart&page=1&per_page=30":
      body = "[]"
    case "https://api.github.com/repos/a/b/pulls/comments/81/reactions" where request.httpMethod == "POST":
      body = #"{"id":12}"#
    case "https://api.github.com/repos/a/b/issues/comments/81":
      body = request.httpMethod == "PATCH" ? #"{"id":81,"body":"Updated"}"# : #"{"id":81,"body":"Old"}"#
    case "https://api.github.com/repos/a/b/pulls/comments/81":
      body = request.httpMethod == "PATCH" ? #"{"id":81,"body":"Inline"}"# : #"{"id":81,"body":"Old"}"#
    case "https://api.github.com/repos/a/b/pulls/7/reviews/81":
      body = request.httpMethod == "PUT" ? #"{"id":81,"body":"Review"}"# : #"{"id":81,"body":"Old"}"#
    case "https://api.github.com/repos/a/b/issues/14/comments" where request.httpMethod == "POST":
      status = 403
      body = #"{"message":"Resource not accessible by personal access token"}"#
    case _ where url.path.hasPrefix("/repos/a/b/issues/11/labels") || url.path == "/repos/a/b/issues/11":
      status = 403
      body = #"{"message":"Resource not accessible by personal access token"}"#
    case "https://api.github.com/repos/a/b/issues/12/labels":
      status = 403
      body = #"{"message":"You have exceeded a secondary rate limit."}"#
    case "https://api.github.com/repos/a/b/issues/13/labels":
      status = 503
      body = ""
    case "https://api.github.com/repos/a/b/issues/7/labels/needs%20review%2Fui" where request.httpMethod == "DELETE":
      body = "[]"
    case "https://api.github.com/user/repos?sort=pushed&per_page=100&page=2"
      where request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture":
      body = #"[{"full_name":"a/demo"},{"full_name":"b/demo"}]"#
    case "https://api.github.com/repos/a/b/pulls?state=closed&page=1&per_page=30":
      body = #"[{"number":7,"title":"Declined","state":"closed","merged_at":null},{"number":8,"title":"Landed","state":"closed","merged_at":"2026-01-03T00:00:00Z"}]"#
    case "https://api.github.com/repos/a/b/contents/AGENTS.md?ref=release%2Fstable":
      body = "Prefix with component"
    case "https://api.github.com/repos/a/b/contents/CONTRIBUTING.md?ref=release%2Fstable":
      status = 404
      body = ""
    case "https://api.github.com/repos/a/b/contents/.github/CONTRIBUTING.md?ref=release%2Fstable":
      body = "Use imperative mood"
    case "https://api.github.com/repos/a/b/pulls/7/commits?page=1&per_page=30":
      body = #"[{"sha":"abc","author":null,"commit":{"message":"Fix crash\n\nDetails","author":{"name":"Sam"},"committer":{"date":"2026-01-03T00:00:00Z"}}}]"#
    case "https://api.github.com/repos/a/b/pulls/7" where request.httpMethod == "PATCH":
      body = #"{"number":7,"title":"Updated","body":"New description","commits":312,"additions":14,"deletions":3}"#
    case "https://api.github.com/repos/a/b/pulls/7":
      body = #"{"number":7,"title":"New","head":{"sha":"def"}}"#
    case "https://api.github.com/repos/a/b/issues?state=open&page=1&per_page=30":
      body = #"[{"number":1,"title":"Bug"},{"number":2,"title":"PR","pull_request":{}}]"#
    case "https://example.org/api/v4/projects/a%2Fb%2Fc/issues?state=opened&confidential=true&page=1&per_page=30":
      body = #"[{"iid":3,"title":"Private","confidential":true}]"#
    case "https://example.org/api/v1/repos/a/b/pulls?state=open&page=1&limit=30":
      body = #"[{"number":4,"title":"Patch","head":{"sha":"abc"}}]"#
    default:
      client?.urlProtocol(self, didFailWithError: ForgeError.invalidResponse)
      return
    }
    client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status,
      httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

private func fixture(_ kind: ForgeKind, project: String = "a/b") throws -> Forge {
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [Fixture.self]
  return try Forge(kind, server: kind == .github ? kind.defaultServer : "https://example.org",
    project: project, session: URLSession(configuration: config))
}

@Test func distinctQueues() async throws {
  let issues = try await fixture(.github).list(.issues)
  #expect(issues.items.map(\.id) == ["1"])
  let reports = try await fixture(.gitlab, project: "a/b/c").list(.advisories)
  #expect(reports.items.first?.id == "3")
  let gitea = try fixture(.gitea)
  #expect(!gitea.boards.contains(.advisories))
  let pulls = try await gitea.list(.pulls)
  #expect(pulls.items.first?.revision == "abc")
}

@Test func separateMergedPullsFromClosed() async throws {
  let forge = try fixture(.github)
  let closed = try await forge.list(.pulls, state: .closed)
  let merged = try await forge.list(.pulls, state: .merged)
  #expect(closed.items.map(\.id) == ["7"])
  #expect(merged.items.map(\.id) == ["8"])
  #expect(merged.items.first?.state == "merged")
}

@Test func renamePullFromList() async throws {
  let forge = try fixture(.github)
  let item = try forge.ticket(["number": 7, "title": "New"], board: .pulls)
  let updated = try await forge.renamePull(item, title: "Updated")
  #expect(updated.title == "Updated")
  #expect(item.commitCount == nil && updated.commitCount == 312)
  #expect(updated.additions == 14 && updated.deletions == 3)
  await #expect(throws: ForgeError.edited) { _ = try await forge.renamePull(updated, title: "Again") }
}

@Test func refuseStaleReview() async throws {
  let forge = try fixture(.github)
  let item = try forge.ticket(["number": 7, "title": "Old", "head": ["sha": "abc"]], board: .pulls)
  await #expect(throws: ForgeError.changed) {
    try await forge.review(item, verdict: .approve, body: "")
  }
}

@Test func neverFallbackToPublicIssue() async throws {
  let forge = try fixture(.gitea)
  await #expect(throws: ForgeError.unsupported) {
    _ = try await forge.draftAdvisory(title: "Private", description: "", severity: "low", package: "demo")
  }
  let gitlab = try fixture(.gitlab)
  #expect(throws: ForgeError.invalidResponse) {
    _ = try gitlab.ticket(["iid": 3, "title": "Public"], board: .advisories)
  }
}

@Test func browseGitHubRepositories() async throws {
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [Fixture.self]
  let page = try await Forge.githubRepositories(token: "fixture", page: 2, session: URLSession(configuration: config))
  #expect(page.items == ["a/demo", "b/demo"])
  #expect(!page.hasMore)
}

@Test func removeOnlyChosenPullRequestLabel() async throws {
  let forge = try fixture(.github)
  let item = try forge.ticket(["number": 7, "title": "Fix", "labels": [["name": "needs review/ui"]]], board: .pulls)
  #expect(item.labels == ["needs review/ui"])
  try await forge.setLabel(RepositoryLabel(id: 1, name: "needs review/ui"), on: item, enabled: false)
}

@Test func postedTimeIgnoresLaterActivityAndPrivateDraftAge() throws {
  let forge = try fixture(.github)
  let issue = try forge.ticket(["number": 5, "title": "Crash", "created_at": "2026-01-01T10:00:00.000Z",
    "updated_at": "2026-01-04T10:00:00Z"], board: .issues)
  let report = try forge.ticket(["ghsa_id": "GHSA-2345-6789-cfgh", "summary": "Fix",
    "created_at": "2025-12-01T10:00:00Z", "published_at": "2026-01-01T10:00:00Z"], board: .advisories)
  let posted = try Date("2026-01-01T10:00:00Z", strategy: .iso8601)
  #expect(issue.postedAt == posted)
  #expect(report.postedAt == posted)
}

@Test func distinguishCommitsCommentsAndNewIssues() throws {
  let forge = try fixture(.github)
  func pr(_ revision: String, _ comments: Int) throws -> Ticket {
    try forge.ticket(["number": 4, "title": "Fix", "head": ["sha": revision], "comments": comments], board: .pulls)
  }
  let issue = try forge.ticket(["number": 5, "title": "Crash"], board: .issues)
  let now = Date(timeIntervalSince1970: 100)
  var feed = RepositoryActivity()
  feed.record([try pr("a", 0)], inline: [], now: now)
  #expect(feed.notices.allSatisfy { $0.read })
  feed = try JSONDecoder().decode(RepositoryActivity.self, from: JSONEncoder().encode(feed))
  feed.record([try pr("b", 1), issue], inline: ["4"], now: now.addingTimeInterval(1))
  feed.record([try pr("b", 1), issue], inline: [], now: now.addingTimeInterval(2))
  #expect(Set(feed.notices.filter { !$0.read }.map(\.message)) == ["New commits · New comments · Review comments", "New issue"])
}

@Test func mergeReviewedHeadOnly() async throws {
  let forge = try fixture(.github)
  let original = try forge.ticket(["number": 9, "title": "Ready"], board: .pulls)
  let pull = try await forge.detail(original)
  try await forge.setPullDraft(pull, draft: true)
  for method in [PullMergeMethod.squash, .rebase] {
    try await forge.mergePull(pull, method: method, title: "Ship", message: "Notes")
  }
  var retargeted = pull
  retargeted.baseBranch = "other"
  await #expect(throws: ForgeError.changed) {
    try await forge.mergePull(retargeted, method: .merge, title: "Ship", message: "")
  }
}

private func linkedForge(_ remote: GitHubCLI) throws -> Forge {
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [Fixture.self]
  return try Forge(.github, server: "https://github.com", project: "a/b", token: "fixture",
    session: URLSession(configuration: config), remoteFallback: { remote })
}

@Test func deniedLabelChangesUseHostAccount() async throws {
  let label = RepositoryLabel(id: 1, name: "needs review/ui")
  for adding in [true, false] {
    let forge = try linkedForge(GitHubCLI(run: { _, args, stdin in
      #expect(!args.joined().contains("fixture"))
      if adding {
        #expect(args.contains("POST"))
        #expect(args.last == "/repos/a/b/issues/11/labels")
        let fields = try JSONDecoder().decode([String: [String]].self, from: Data((stdin ?? "").utf8))
        #expect(fields == ["labels": [label.name]])
      } else {
        #expect(args.contains("DELETE"))
        #expect(args.last == "/repos/a/b/issues/11/labels/needs%20review%2Fui")
        #expect(stdin == nil)
      }
      return "inline:2:W10="
    }, transfer: { _, _, _ in throw ForgeError.invalidResponse }))
    let ticket = try forge.ticket(["number": 11, "title": "Fix"], board: adding ? .issues : .pulls)
    try await forge.setLabel(label, on: ticket, enabled: adding)
  }
}

@Test func deniedPRCommentUsesHostAccount() async throws {
  let forge = try linkedForge(GitHubCLI(run: { _, args, stdin in
    #expect(args.contains("POST"))
    #expect(args.last == "/repos/a/b/issues/14/comments")
    let fields = try JSONDecoder().decode([String: String].self, from: Data((stdin ?? "").utf8))
    #expect(fields == ["body": "Looks good"])
    return "inline:8:eyJpZCI6NX0="
  }, transfer: { _, _, _ in throw ForgeError.invalidResponse }))
  let pull = try forge.ticket(["number": 14, "title": "Fix"], board: .pulls)
  try await forge.comment(pull, body: "Looks good")
}

@Test func deniedTicketMetadataChangesPreservePatch() async throws {
  for closing in [true, false] {
    let forge = try linkedForge(GitHubCLI(run: { _, args, stdin in
      #expect(args.contains("PATCH"))
      #expect(args.last == "/repos/a/b/issues/11")
      let fields = try JSONSerialization.jsonObject(with: Data((stdin ?? "").utf8)) as? [String: Any]
      #expect(fields?.count == 1)
      if closing { #expect(fields?["state"] as? String == "closed") }
      else { #expect(fields?["milestone"] is NSNull) }
      return "inline:2:e30="
    }, transfer: { _, _, _ in throw ForgeError.invalidResponse }))
    let ticket = try forge.ticket(["number": 11, "title": "Fix"], board: closing ? .issues : .pulls)
    if closing { try await forge.setClosed(true, for: ticket) }
    else { try await forge.setMilestone(nil, on: ticket) }
  }
}

@Test func rateLimitsAndAmbiguousWritesStayOnSelectedAccount() async throws {
  let forge = try linkedForge(GitHubCLI(run: { _, _, _ in
    Issue.record("Unexpected retry through gh")
    return "inline:2:W10="
  }, transfer: { _, _, _ in throw ForgeError.invalidResponse }))
  for number in [12, 13] {
    let item = try forge.ticket(["number": number, "title": "Fix"], board: .issues)
    let expected = number == 12 ? ForgeError.githubForbidden(message: "You have exceeded a secondary rate limit.", rateLimited: true) : .http(503)
    await #expect(throws: expected) {
      try await forge.setLabel(.init(id: 1, name: "feature"), on: item, enabled: true)
    }
  }
}

@Test func forbiddenMergeRechecksHeadBeforeUsingRemoteCLI() async throws {
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [Fixture.self]
  let forge = try Forge(.github, server: "https://github.com", project: "a/b", token: "fixture",
    session: URLSession(configuration: config))
  let original = try forge.ticket(["number": 9, "title": "Ready"], board: .pulls)
  let pull = try await forge.detail(original)
  for head in ["abc", "different"] {
    let remote = GitHubCLI(run: { _, args, stdin in
      let response: String
      if args.last == "/repos/a/b/pulls/9" {
        response = #"{"number":9,"node_id":"P9","title":"Ready","state":"open","draft":false,"base":{"ref":"main"},"head":{"sha":"\#(head)"}}"#
      } else {
        #expect(head == "abc")
        #expect(args.last == "/repos/a/b/pulls/9/merge")
        let fields = try JSONDecoder().decode([String: String].self, from: Data((stdin ?? "").utf8))
        #expect(fields == ["sha":"abc", "merge_method":"squash", "commit_title":"Ship", "commit_message":"Notes"])
        response = #"{"merged":true}"#
      }
      return "inline:\(response.utf8.count):\(Data(response.utf8).base64EncodedString())"
    }, transfer: { _, _, _ in throw ForgeError.invalidResponse })
    do {
      try await forge.mergePull(pull, method: .squash, title: "Ship", message: "Notes", fallback: { remote })
      #expect(head == "abc")
    } catch {
      #expect(head == "different")
      #expect(error.localizedDescription.contains(ForgeError.changed.localizedDescription))
    }
  }
}

@Test func toggleOnlyOwnReaction() async throws {
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [Fixture.self]
  let forge = try Forge(.github, server: "https://github.com", project: "a/b", token: "fixture", session: URLSession(configuration: config))
  let note = Reply(kind: .discussion, id: "81", author: "alex", body: "Test", location: nil)
  let inline = Reply(kind: .inline, id: "81", author: "alex", body: "Test", location: nil)
  #expect(try await forge.toggleReaction(.like, on: note) == false)
  #expect(try await forge.toggleReaction(.heart, on: inline))
}

@Test func replyToNestedReviewComment() async throws {
  let forge = try fixture(.github)
  let item = try forge.ticket(["number": 7, "title": "Fix"], board: .pulls)
  let thread = try await forge.reviewHistory(item, inline: true)
  let note = try #require(thread.items.first)
  try await forge.replyInline(note, on: item, body: "Done")
}

@Test func editMatchingCommentAndRejectStaleSource() async throws {
  let forge = try fixture(.github)
  let pr = try forge.ticket(["number": 7, "title": "Fix"], board: .pulls)
  for (kind, body) in [(Reply.Kind.discussion, "Updated"), (.inline, "Inline"), (.review, "Review")] {
    let note = Reply(kind: kind, id: "81", author: "alex", body: "Old", location: nil)
    let saved = try await forge.updateReply(note, on: pr, body: body)
    #expect(saved.body == body)
    await #expect(throws: ForgeError.edited) {
      try await forge.updateReply(saved, on: pr, body: "Overwrite")
    }
  }
}

@Test func milestoneShowsIssuesAndPullsAcrossStates() async throws {
  let forge = try fixture(.github)
  let release = try #require(try await forge.milestones().items.first)
  let github = try await forge.tickets(in: release)
  #expect(github.map(\.board) == [.issues, .pulls])
  #expect(github.map(\.state) == ["open", "merged"])
  let gitlab = try await fixture(.gitlab).tickets(in: release)
  #expect(gitlab.map(\.board) == [.issues, .pulls])
  #expect(gitlab.map(\.id) == ["1", "1"])
  let gitea = try await fixture(.gitea).tickets(in: release)
  #expect(gitea.map(\.id) == ["7"])
  #expect(gitea.first?.state == "merged")
}

@Test func assignPullMilestone() async throws {
  let forge = try fixture(.github)
  let pull = try #require(try await forge.list(.pulls, state: .closed).items.first)
  let release = try #require(try await forge.milestones().items.first)
  #expect(release.dueDay == "2027-01-03")
  try await forge.setMilestone(release, on: pull)
}

@Test func repositoryDescriptionAndReadme() async throws {
  let forge = try fixture(.github)
  let info = try await forge.repository()
  #expect(info.stars == 12)
  #expect(try await forge.readme(for: info) == "# Hello")
  await #expect(throws: ForgeError.edited) {
    _ = try await forge.updateDescription("Updated", replacing: "Stale")
  }
  #expect(try await forge.updateDescription("Updated", replacing: info.description).description == "Updated")
}

@Test func closeAndDeleteMilestoneByNumber() async throws {
  let forge = try fixture(.github)
  let release = try #require(try await forge.milestones().items.first)
  let closed = try await forge.setClosed(true, for: release)
  #expect(closed.closed)
  try await forge.deleteMilestone(closed)
}

@Test func releaseFromAlert() async throws {
  let release = try await fixture(.github).release(tag: "build/v1")
  #expect(release.body == "**Ready**")
  #expect(release.github?.assets.first?.name == "Editor.zip")
  for kind in [ForgeKind.gitlab, .gitea] {
    let details = try await fixture(kind).release(tag: "v1")
    #expect(details.body == "Fixes")
    #expect(details.downloads.first?.url.absoluteString == "https://example.org/editor.zip")
  }
}

@Test func preserveConcurrentReleaseEdit() async throws {
  let forge = try fixture(.github)
  let page = try await forge.githubReleases()
  let release = try #require(page.items.first)
  await #expect(throws: ForgeError.edited) { try await forge.updateNotes(release, text: "My notes") }
}

@Test func publishedReleaseNotifications() async throws {
  let forge = try fixture(.github)
  let baseline = try await forge.releases(since: nil)
  #expect(baseline.map(\.tag) == ["v1"])
  #expect(baseline.first?.read == true)
  var new = try await forge.releases(since: [])
  let first = try #require(new.first)
  #expect(!first.read)
  new[0].read = true
  let next = try await forge.releases(since: new)
  #expect(next.first?.id == first.id)
  #expect(next.first?.read == true)
}

@Test func commitStyleFromTargetBranch() async throws {
  let forge = try fixture(.github)
  #expect(try await forge.commitGuidelines(branch: "release/stable") == "Prefix with component\n\nUse imperative mood")
}

@Test func unlinkedPullCommit() async throws {
  let forge = try fixture(.github)
  let pull = try forge.ticket(["number": 7, "title": "Fix"], board: .pulls)
  let commits = try await forge.pullCommits(pull)
  let commit = try #require(commits.items.first)
  #expect(commit.subject == "Fix crash")
  #expect(commit.message == "Fix crash\n\nDetails")
  #expect(commit.author == "Sam")
  #expect(commit.date != nil)
}

@Test func githubCommitAuthors() async throws {
  let profiles = try await fixture(.github).githubCommitAuthors(from: "0123456789012345678901234567890123456789")
  #expect(profiles["b"]?.avatar_url == "https://avatars.githubusercontent.com/u/2")
  #expect(profiles["a"]?.name == "kim")
}

@Test func commitStats() async throws {
  let forge = try fixture(.github)
  let stats = try await forge.commitStats("0123456789012345678901234567890123456789")
  #expect(stats.added == 27 && stats.removed == 3)
  await #expect(throws: ForgeError.self) { try await forge.commitStats("../main") }
}

@Test func githubCommitDiff() async throws {
  let forge = try fixture(.github)
  #expect(try await forge.githubCommitDiff("0123456789012345678901234567890123456789") == "diff --git a/test b/test")
  await #expect(throws: ForgeError.self) { try await forge.githubCommitDiff("../main") }
}

@Test func countClosedPullsExcludingMerges() async throws {
  #expect(try await fixture(.github).total(.pulls, state: .closed) == 123)
}

@Test func searchRawJobLog() throws {
  let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: file) }
  let long = String(repeating: "a", count: 2047) + "📦"
  try Data(("build\r\n" + long + "XX ERROR [42]\nlast Error").utf8).write(to: file)
  let log = try JobLog(file: file)
  #expect(log.line(0) == "build")
  #expect(log.line(1) == long)
  #expect(try log.matches("error") == [2, 3])
  #expect(try log.matches("[42]") == [2])
  #expect(try log.matches("📦") == [1])
}

#if os(macOS) || os(Linux)
@Test func remoteCLIUsesHostIdentityAndPreservesBodiesAndDownloads() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: folder) }
  let cli = GitHubCLI(run: { script, args, stdin in
    let mock = #"""
      gh() {
        [ "$1 $2 $3" = "api --hostname github.com" ] || return 1
        case "$5 $8" in
          "GET /user") echo '{"login":"kim"}' ;;
          "GET /repos/a/b") echo '{"description":"old"}' ;;
          "PATCH --input") [ "$9" = "-" ] && [ "${10}" = /repos/a/b ] && cat ;;
          "GET /repos/a/b/actions/jobs/7/logs") head -c 25000 /dev/zero ;;
          *) return 1 ;;
        esac
      }
      """#
    let process = Process(), input = Pipe(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.currentDirectoryURL = folder
    process.arguments = ["-c", mock + "\n" + script, "test"] + args
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    input.fileHandleForWriting.write(Data((stdin ?? "").utf8))
    try input.fileHandleForWriting.close()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    return String(decoding: data, as: UTF8.self)
  }, transfer: { path, size, destination in
    let data = try Data(contentsOf: folder.appendingPathComponent(path))
    #expect(data.count == size)
    try data.write(to: #require(destination))
    return Data()
  })
  let forge = try Forge(.github, server: "https://github.com", project: "a/b", cli: cli)
  #expect(try await forge.githubLogin() == "kim")
  let text = "Kim's $(echo hello) 🏔\nNext line"
  #expect(try await forge.updateDescription(text, replacing: "old").description == text)
  let log = try await forge.jobLog(7)
  defer { try? FileManager.default.removeItem(at: log) }
  #expect(try Data(contentsOf: log) == Data(count: 25000))
  #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
}
#endif

@Test func inlineSuggestionCommitsOnlyReviewedLinesToPullBranch() async throws {
  let comment = #"{"id":81,"commit_id":"abc","path":"src/a b","start_line":2,"line":3,"side":"RIGHT","body":"Try this\n```suggestion\n  new\n```"}"#
  for head in ["abc", "def"] {
    let cli = GitHubCLI(run: { _, args, stdin in
      let response: String
      switch args.last {
      case "/repos/a/b/pulls/7/comments?page=1&per_page=30": response = "[\(comment)]"
      case "/repos/a/b/pulls/7":
        response = #"{"number":7,"title":"Fix","state":"open","head":{"sha":"\#(head)","ref":"fix","repo":{"full_name":"fork/b"}}}"#
      case "/repos/a/b/pulls/comments/81": response = comment
      case "/repos/a/b/contents/src/a%20b?ref=abc": response = "before\r\nold\r\nlines\r\nafter"
      case "/graphql":
        #expect(head == "abc")
        let body = try JSONSerialization.jsonObject(with: Data((stdin ?? "").utf8)) as? Object
        let input = try #require((body?["variables"] as? Object)?["input"] as? Object)
        #expect(input["expectedHeadOid"] as? String == "abc")
        #expect(input["branch"] as? [String: String] == ["repositoryNameWithOwner": "fork/b", "branchName": "fix"])
        let changes = input["fileChanges"] as? Object
        #expect(changes?["additions"] as? [[String: String]] ==
          [["path": "src/a b", "contents": Data("before\r\n  new\r\nafter".utf8).base64EncodedString()]])
        response = #"{"data":{"createCommitOnBranch":{"commit":{"oid":"123"}}}}"#
      default: throw ForgeError.invalidResponse
      }
      return "inline:\(response.utf8.count):\(Data(response.utf8).base64EncodedString())"
    }, transfer: { _, _, _ in throw ForgeError.invalidResponse })
    let forge = try Forge(.github, server: "https://github.com", project: "a/b", cli: cli)
    let pull = try forge.ticket(["number": 7, "title": "Fix", "state": "open",
      "head": ["sha": "abc", "ref": "fix", "repo": ["full_name": "fork/b"]]], board: .pulls)
    let history = try await forge.reviewHistory(pull, inline: true)
    let note = try #require(history.items.first)
    let suggestion = try #require(note.suggestions.first)
    if head == "abc" {
      try await forge.applySuggestion(suggestion, from: note, on: pull)
    } else {
      await #expect(throws: ForgeError.changed) {
        try await forge.applySuggestion(suggestion, from: note, on: pull)
      }
    }
  }
}

@Test func pullChecksDistinguishMissingRunsFromFailuresAndPendingChecks() async throws {
  let cli = GitHubCLI(run: { _, args, _ in
    #expect(args.last == "/graphql")
    let nodes: [Object] = ["FAILURE", "ERROR", "SUCCESS", "PENDING", "EXPECTED", "none"].map { state in
      let rollup: Any = state == "none" ? NSNull() : ["state": state] as Any
      return ["commits": ["nodes": [["commit": ["oid": state, "statusCheckRollup": rollup]]]]]
    }
    let data = try JSONSerialization.data(withJSONObject: ["data": ["nodes": nodes]])
    return "inline:\(data.count):\(data.base64EncodedString())"
  }, transfer: { _, _, _ in throw ForgeError.invalidResponse })
  let forge = try Forge(.github, server: "https://github.com", project: "a/b", cli: cli)
  let pulls = try (1...6).map { try forge.ticket(["number": $0, "title": "Fix", "node_id": "P\($0)"], board: .pulls) }
  let checks = try await forge.pullChecks(pulls)
  #expect(checks == ["FAILURE": .failed, "ERROR": .failed, "SUCCESS": .passed,
    "PENDING": .running, "EXPECTED": .running, "none": .notRun])
}

@Test func inboxStatusUsesHumanTurnsAndCurrentApproval() {
  func status(_ node: Object) -> TicketAction { InboxStatus(node, viewer: "me").action }
  let mine: Object = ["author": ["login": "me"], "createdAt": "02"]
  let theirs: Object = ["author": ["login": "dev"], "createdAt": "03"]
  let bot: Object = ["author": ["login": "ci", "__typename": "Bot"], "createdAt": "04"]
  var row: Object = ["__typename": "Issue", "author": ["login": "dev"]]
  #expect(status(row) == .new)
  row["comments"] = ["nodes": [mine, bot]]
  #expect(status(row) == .waiting)
  row["comments"] = ["nodes": [mine, theirs, bot]]
  #expect(status(row) == .reply)

  let approval: Object = ["state": "APPROVED", "author": ["login": "me"], "submittedAt": "02", "commit": ["oid": "a"]]
  func commits(_ sha: String, _ ci: String) -> Object {
    ["nodes": [["commit": ["oid": sha, "statusCheckRollup": ["state": ci]]]]]
  }
  row["__typename"] = "PullRequest"
  row["commits"] = commits("a", "SUCCESS")
  row["isDraft"] = false
  row["mergeable"] = "MERGEABLE"
  row["mergeStateStatus"] = "CLEAN"
  row["reviews"] = ["nodes": [approval]]
  #expect(status(row) == .reply)
  row["comments"] = nil
  #expect(status(row) == .merge)
  row["reviewDecision"] = "REVIEW_REQUIRED"
  #expect(status(row) != .merge)
  row["reviewDecision"] = "APPROVED"
  row["commits"] = commits("a", "FAILURE")
  #expect(status(row) == .reviewed)
  row["commits"] = commits("b", "SUCCESS")
  #expect(status(row) == .again)
  row["isDraft"] = true
  #expect(status(row) == .draft)
  row["isDraft"] = false
  row["reviews"] = ["nodes": [["state": "PENDING", "author": ["login": "me"]]]]
  #expect(status(row) == .unsent)
  row["reviews"] = nil
  row["reviewDecision"] = "CHANGES_REQUESTED"
  #expect(status(row) == .waiting)
  row["author"] = ["login": "me"]
  #expect(status(row) == .changes)
}

@Test func inboxStatusBatchesByNodeNotCommit() async throws {
  let cli = GitHubCLI(run: { _, args, _ in
    #expect(args.last == "/graphql")
    let data = Data(#"{"data":{"viewer":{"login":"me"},"nodes":[{"id":"I","__typename":"Issue","comments":{"nodes":[{"author":{"login":"me"}}]}},null,{"id":"P","__typename":"PullRequest","commits":{"nodes":[{"commit":{"oid":"a","statusCheckRollup":{"state":"PENDING"}}}]}}]}}"#.utf8)
    return "inline:\(data.count):\(data.base64EncodedString())"
  }, transfer: { _, _, _ in throw ForgeError.invalidResponse })
  let forge = try Forge(.github, server: "https://github.com", project: "a/b", cli: cli)
  let issue = try forge.ticket(["number": 1, "title": "Issue", "node_id": "I"], board: .issues)
  let pull = try forge.ticket(["number": 2, "title": "PR", "node_id": "P"], board: .pulls)
  let results = try await forge.inboxStatuses([issue, pull])
  #expect(results["I"]?.action == .waiting)
  #expect(results["P"]?.action == .new)
  #expect(results["P"]?.check == .running)
}

@Test func deleteGitHubCommentChecksSourceAndUsesTheSelectedReply() async throws {
  for (board, kind, path) in [(Board.issues, Reply.Kind.discussion, "issues"), (.pulls, .discussion, "issues"),
    (.pulls, .inline, "pulls")] {
    try await confirmation("Only the unchanged comment is deleted") { deleted in
      let cli = GitHubCLI(run: { _, args, stdin in
        #expect(args.last == "/repos/a/b/\(path)/comments/81")
        if args.contains("DELETE") {
          #expect(stdin == nil)
          deleted()
          return "inline:0:"
        }
        #expect(args.contains("GET"))
        let field = path == "issues" ? "issue_url" : "pull_request_url"
        let data = try JSONSerialization.data(withJSONObject: ["id": 81, "body": "Original",
          field: "https://api.github.com/repos/a/b/\(path)/7"] as Object)
        return "inline:\(data.count):\(data.base64EncodedString())"
      }, transfer: { _, _, _ in throw ForgeError.invalidResponse })
      let forge = try Forge(.github, server: "https://github.com", project: "a/b", cli: cli)
      let item = try forge.ticket(["number": 7, "title": "Fix"], board: board)
      let other = try forge.ticket(["number": 8, "title": "Other"], board: board)
      let note = Reply(kind: kind, rootCommentID: "42", id: "81", author: "alex", body: "Original", location: nil)
      try await forge.deleteReply(note, on: item)
      await #expect(throws: ForgeError.invalidResponse) { try await forge.deleteReply(note, on: other) }
      let stale = Reply(kind: kind, id: "81", author: "alex", body: "Old", location: nil)
      await #expect(throws: ForgeError.edited) { try await forge.deleteReply(stale, on: item) }
      let review = Reply(kind: .review, id: "81", author: "alex", body: "Original", location: nil)
      await #expect(throws: ForgeError.unsupported) { try await forge.deleteReply(review, on: item) }
    }
  }
}
