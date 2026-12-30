import Foundation

public struct Milestone: Identifiable, Hashable, Codable, Sendable {
  public let id: Int
  public let title: String
  public let description: String
  public let closed: Bool
  /// A calendar day, independent of the viewing device's time zone.
  public let dueDay: String?
}

extension Forge {
  func milestone(_ row: Object) throws -> Milestone {
    guard let id = row[kind == .github ? "number" : "id"] as? Int, let title = row["title"] as? String
    else { throw ForgeError.invalidResponse }
    let due = row[gitlab ? "due_date" : "due_on"] as? String
    return Milestone(id: id, title: title, description: row["description"] as? String ?? "",
      closed: row["state"] as? String == "closed", dueDay: due.map { String($0.prefix(10)) })
  }

  public func milestones(page: Int = 1) async throws -> Page<Milestone> {
    let values = try await withGitHubFallback {
      try await $0.rows(gitlab ? "milestones" : "milestones?state=all", page: page)
    }
    return Page(items: try values.map(milestone), hasMore: values.count == 30)
  }

  public func tickets(in milestone: Milestone) async throws -> [Ticket] {
    // GitHub and Gitea return both types on issue pages. GitLab has separate
    // milestone endpoints, where an issue and a merge request can share an IID.
    let paths = gitlab
      ? ["milestones/\(milestone.id)/issues", "milestones/\(milestone.id)/merge_requests"]
      : ["issues?state=all&\(kind == .gitea ? "milestones" : "milestone")=\(milestone.id)"]
    var tickets: [Ticket] = []
    for path in paths {
      var page = 1
      var seen = Set<String>()
      while true {
        try Task.checkCancellation()
        let rows = try await withGitHubFallback { try await $0.rows(path, page: page) }
        let previous = seen.count
        for var row in rows {
          let pull = row["pull_request"] as? Object
          let board: Board = pull != nil || path.hasSuffix("/merge_requests") ? .pulls : .issues
          if let merged = pull?["merged_at"] as? String { row["merged_at"] = merged }
          if pull?["merged"] as? Bool == true { row["merged"] = true }
          let item = try ticket(row, board: board)
          guard seen.insert(item.id).inserted else { continue }
          // Gitea can ignore unknown milestone filters.
          if kind == .gitea && item.milestone?.id != milestone.id { continue }
          tickets.append(item)
        }
        guard rows.count == 30, seen.count > previous else { break }
        page += 1
      }
    }
    return tickets
  }

  public func saveMilestone(_ existing: Milestone?, title: String, description: String,
    dueDay: String?, closed: Bool) async throws -> Milestone {
    var fields: Object = ["title": title, "description": description]
    if let dueDay {
      fields[gitlab ? "due_date" : "due_on"] = gitlab ? dueDay : dueDay + "T23:59:59Z"
    } else if existing?.dueDay != nil {
      if kind == .gitea { fields["unset_due_date"] = true }
      else { fields[gitlab ? "due_date" : "due_on"] = NSNull() }
    }
    let path: String
    let method: String
    if let existing {
      path = "milestones/\(existing.id)"
      method = gitlab ? "PUT" : "PATCH"
      if existing.closed != closed {
        if gitlab { fields["state_event"] = closed ? "close" : "activate" }
        else { fields["state"] = closed ? "closed" : "open" }
      }
    } else {
      path = "milestones"
      method = "POST"
    }
    let data = try await withGitHubFallback { try await $0.send(path, method, fields) }
    return try milestone(object(data))
  }

  public func setClosed(_ closed: Bool, for milestone: Milestone) async throws -> Milestone {
    let fields = gitlab ? ["state_event": closed ? "close" : "activate"] : ["state": closed ? "closed" : "open"]
    let data = try await withGitHubFallback {
      try await $0.send("milestones/\(milestone.id)", gitlab ? "PUT" : "PATCH", fields)
    }
    return try self.milestone(object(data))
  }

  public func deleteMilestone(_ milestone: Milestone) async throws {
    _ = try await send("milestones/\(milestone.id)", "DELETE")
  }

  public func setMilestone(_ value: Milestone?, on item: Ticket) async throws {
    guard item.board != .advisories else { throw ForgeError.unsupported }
    let path = try route(gitlab ? item.board : .issues, item.id)
    var fields: Object = [:]
    let key = gitlab ? "milestone_id" : "milestone"
    if let value { fields[key] = value.id }
    else if kind == .github { fields[key] = NSNull() }
    else { fields[key] = 0 }
    _ = try await withGitHubFallback { try await $0.send(path, gitlab ? "PUT" : "PATCH", fields) }
  }
}
