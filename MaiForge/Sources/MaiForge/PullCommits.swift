import Foundation

public struct PullCommit: Identifiable, Sendable {
  public let id: String
  public let message: String
  public var subject: String { String(message.prefix { !$0.isNewline }) }
  public let author: String
  public let avatar: String?
  public let date: Date?
  public let url: URL?
}

extension Forge {
  public func pullCommits(_ item: Ticket, page: Int = 1) async throws -> Page<PullCommit> {
    guard item.board == .pulls else { throw ForgeError.unsupported }
    let path = try route(.pulls, item.id) + "/commits"
    let batch = try await rows(path, page: page)
    let commits = try batch.map { row -> PullCommit in
      let info = row["commit"] as? Object ?? row
      let author = info["author"] as? Object
      let committer = info["committer"] as? Object
      let profile = contributor(row)
      guard let sha = row[gitlab ? "id" : "sha"] as? String, !sha.isEmpty,
        let message = (info["message"] ?? info["title"]) as? String else { throw ForgeError.invalidResponse }
      let stamp = info["committed_date"] ?? committer?["date"] ?? author?["date"]
      let link = (row[gitlab ? "web_url" : "html_url"] as? String).flatMap(URL.init(string:))
      return PullCommit(id: sha, message: message,
        author: (author?["name"] ?? info["author_name"]) as? String ?? profile?.name ?? "",
        avatar: profile?.avatar_url, date: (stamp as? String).flatMap(RepositoryActivity.date),
        url: link?.scheme == "https" ? link : nil)
    }
    return Page(items: commits, hasMore: batch.count == 30)
  }
}

extension Forge {
  /// Use the target branch's guidelines, never instructions added by the proposed change.
  public func commitGuidelines(branch: String) async throws -> String {
    guard kind == .github, !branch.isEmpty,
      let ref = branch.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
      throw ForgeError.invalidProject
    }
    func read(_ path: String) async throws -> String {
      do {
        let data = try await send("contents/\(path)?ref=\(ref)", accept: "application/vnd.github.raw+json")
        return String(String(decoding: data, as: UTF8.self).prefix(8000))
      } catch ForgeError.http(404) { return "" }
    }
    async let agents = read("AGENTS.md")
    var contributing = try await read("CONTRIBUTING.md")
    if contributing.isEmpty { contributing = try await read(".github/CONTRIBUTING.md") }
    return try await [agents, contributing].filter { !$0.isEmpty }.joined(separator: "\n\n")
  }
}
