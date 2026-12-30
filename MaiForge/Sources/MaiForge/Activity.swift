import Foundation

public struct TicketActivity: Codable, Identifiable, Sendable {
  public let id: UUID
  public let ticket: Ticket
  public let message: String
  public let date: Date
  public var read: Bool
}

public struct ReleaseActivity: Codable, Identifiable, Sendable {
  public let id: UUID
  public let author: ForgeContributor?
  public let tag: String
  public let name: String
  public let date: Date
  public let url: URL?
  public let prerelease: Bool
  public var read: Bool
}

public struct RepositoryActivity: Codable, Sendable {
  struct Version: Codable, Sendable {
    let head: String?
    let comments: Int?
  }

  private var versions: [String: Version] = [:]
  public private(set) var checked: Date?
  public var notices: [TicketActivity] = []
  public var releases: [ReleaseActivity]?

  public init() {}

  mutating func record(_ items: [Ticket], inline: Set<String>, now: Date) {
    var current: [String: Version] = [:]
    for item in items {
      let pull = item.board == .pulls
      let key = (pull ? "pr" : "issue") + item.id
      guard current[key] == nil else { continue }
      current[key] = Version(head: item.revision, comments: item.comments)
      let created = item.createdAt.flatMap(Self.date)
      var changes: [String] = []
      if let previous = versions[key] {
        if let head = item.revision, let old = previous.head, old != head {
          changes.append("New commits")
        }
        if let count = item.comments, let old = previous.comments, count > old {
          changes.append("New comments")
        }
      } else if let checked {
        if (created ?? now) >= checked { changes.append(pull ? "New pull request" : "New issue") }
      } else {
        changes.append(pull ? "Open pull request" : "Open issue")
      }
      if pull && inline.contains(item.id) { changes.append("Review comments") }
      guard !changes.isEmpty else { continue }
      let date = item.updatedAt.flatMap(Self.date) ?? created ?? now
      notices.append(TicketActivity(id: UUID(), ticket: item, message: changes.joined(separator: " · "),
        date: date, read: checked == nil))
    }
    versions = current
    checked = now
    notices = Array(notices.sorted { $0.date > $1.date }.prefix(100))
  }

  static func date(_ value: String) -> Date? {
    (try? Date(value, strategy: .iso8601)) ?? (try? Date(value, strategy: .iso8601.time(includingFractionalSeconds: true)))
  }
}

extension Forge {
  /// An empty baseline is distinct from a repository we have never checked.
  public func releases(since previous: [ReleaseActivity]?) async throws -> [ReleaseActivity] {
    let path = kind == .gitea ? "releases?limit=30" : "releases?per_page=30"
    let data = try await send(path)
    guard let rows = try JSONSerialization.jsonObject(with: data) as? [Object] else {
      throw ForgeError.invalidResponse
    }
    let now = Date()
    return rows.compactMap { row in
      guard row["draft"] as? Bool != true, let tag = row["tag_name"] as? String,
        let stamp = row[gitlab ? "released_at" : "published_at"] as? String,
        let date = RepositoryActivity.date(stamp), date <= now else { return nil }
      let old = previous?.first { $0.tag == tag && $0.date == date }
      let link = gitlab ? (row["_links"] as? Object)?["self"] : row["html_url"]
      let url = (link as? String).flatMap(URL.init(string:))
      return ReleaseActivity(id: old?.id ?? UUID(), author: contributor(row), tag: tag, name: row["name"] as? String ?? "",
        date: date, url: url?.scheme == "https" ? url : nil, prerelease: row["prerelease"] as? Bool == true,
        read: old?.read ?? (previous == nil))
    }
  }

  // GitHub's issues list includes PR discussion counts, while the pulls list supplies head SHAs.
  public func activity(since previous: RepositoryActivity = .init()) async throws -> RepositoryActivity {
    let now = Date()
    var items: [Ticket] = []
    var counts: [String: Int] = [:]
    var inline = Set<String>()
    for board in [Board.issues, .pulls] {
      var path = try route(board) + (gitlab ? "?state=opened" : "?state=open")
      if board == .issues {
        if gitlab { path += "&confidential=false" }
        if kind == .gitea { path += "&type=issues" }
      }
      try await activityRows(path) { row in
        if row["confidential"] as? Bool == true { return }
        if board == .issues && row["pull_request"] is Object {
          if let id = row["number"] as? Int { counts[String(id)] = row["comments"] as? Int }
          return
        }
        var summary = row
        summary.removeValue(forKey: gitlab ? "description" : "body")
        if kind == .github && board == .pulls, let number = row["number"] as? Int {
          summary["comments"] = counts[String(number)]
        }
        items.append(try ticket(summary, board: board))
      }
    }
    if kind == .github, let checked = previous.checked, items.contains(where: { $0.board == .pulls }) {
      try await activityRows("pulls/comments?since=" + checked.ISO8601Format()) { row in
        guard let value = row["created_at"] as? String, let date = RepositoryActivity.date(value), date >= checked,
          let url = row["pull_request_url"] as? String, let number = url.split(separator: "/").last else { return }
        inline.insert(String(number))
      }
    }
    var result = previous
    result.record(items, inline: inline, now: now)
    return result
  }

  private func activityRows(_ path: String, visit: (Object) throws -> Void) async throws {
    let limit = kind == .gitea ? "limit=30" : "per_page=100"
    var page = 1
    while true {
      try Task.checkCancellation()
      let data = try await send("\(path)&page=\(page)&\(limit)")
      guard let rows = try JSONSerialization.jsonObject(with: data) as? [Object] else { throw ForgeError.invalidResponse }
      try rows.forEach(visit)
      if rows.count < (kind == .gitea ? 30 : 100) { return }
      page += 1
    }
  }
}
