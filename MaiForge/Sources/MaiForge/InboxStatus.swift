import Foundation

public enum TicketAction: String, Sendable {
  case new = "New"
  case review = "Review"
  case again = "Re-review"
  case reply = "Reply"
  case waiting = "Waiting on author"
  case waitingReply = "Waiting for reply"
  case waitingReview = "Waiting on reviewer"
  case reviewed = "Reviewed"
  case unsent = "Review not sent"
  case merge = "Ready to merge"
  case changes = "Make changes"
  case draft = "Draft"
  case triage = "Triage"
}

public struct InboxStatus: Sendable {
  public let action: TicketAction
  public let head: String?
  public let check: PullCheck?

  init(_ node: Object, viewer: String) {
    let commit = ((node["commits"] as? Object)?["nodes"] as? [Object])?.first?["commit"] as? Object
    head = commit?["oid"] as? String
    check = commit.flatMap(Forge.rollup)
    action = Self.next(node, viewer: viewer, head: head, date: commit?["committedDate"] as? String, check: check)
  }

  private static func next(_ node: Object, viewer: String, head: String?, date: String?, check: PullCheck?) -> TicketAction {
    func author(_ row: Object) -> String? { (row["author"] as? Object)?["login"] as? String }
    func human(_ row: Object) -> Bool {
      author(row) != nil && (row["author"] as? Object)?["__typename"] as? String != "Bot"
    }
    func recent(_ key: String) -> [Object] {
      ((node[key] as? Object)?["nodes"] as? [Object] ?? []).filter(human)
    }
    let mine = author(node) == viewer
    let comment = recent("comments").last
    let waiting: TicketAction = mine ? .waitingReply : .waiting
    guard node["__typename"] as? String == "PullRequest" else {
      guard let comment else { return mine ? .waitingReply : .new }
      return author(comment) == viewer ? waiting : .reply
    }
    if node["isDraft"] as? Bool == true { return .draft }
    let reviews = recent("reviews")
    if reviews.contains(where: { author($0) == viewer && $0["state"] as? String == "PENDING" }) {
      return .unsent
    }
    let posted = reviews.filter { $0["submittedAt"] is String && $0["state"] as? String != "DISMISSED" }
    let review = posted.max { ($0["submittedAt"] as? String ?? "") < ($1["submittedAt"] as? String ?? "") }
    let decision = node["reviewDecision"] as? String
    let opinions = posted.filter { ["APPROVED", "CHANGES_REQUESTED"].contains($0["state"] as? String ?? "") }
    let outstanding = Dictionary(grouping: opinions, by: author).values.contains { $0.last?["state"] as? String == "CHANGES_REQUESTED" }
    func current(_ row: Object) -> Bool { head != nil && (row["commit"] as? Object)?["oid"] as? String == head }
    if !mine, let comment, author(comment) == viewer,
      let date, date > (comment["createdAt"] as? String ?? ""),
      (review?["submittedAt"] as? String ?? "") < date { return .again }
    if let comment, (comment["createdAt"] as? String ?? "") > (review?["submittedAt"] as? String ?? "") {
      return author(comment) == viewer ? waiting : .reply
    }
    if let review, !current(review), !mine { return .again }
    if decision == "CHANGES_REQUESTED" || outstanding {
      return mine ? .changes : .waiting
    }
    if let review, current(review), review["state"] as? String == "APPROVED",
      decision == nil || decision == "APPROVED",
      node["mergeable"] as? String == "MERGEABLE", node["mergeStateStatus"] as? String == "CLEAN",
      node["isDraft"] as? Bool == false, check == .passed {
      return .merge
    }
    if mine { return review?["state"] as? String == "COMMENTED" ? .reply : .waitingReview }
    if let review, author(review) == viewer {
      return review["state"] as? String == "COMMENTED" ? .waiting : .reviewed
    }
    return review == nil ? .new : .review
  }
}

extension Forge {
  /// One request per inbox batch. Fetch activity metadata only, never comment bodies.
  public func inboxStatuses(_ items: [Ticket]) async throws -> [String: InboxStatus] {
    guard kind == .github else { throw ForgeError.unsupported }
    let ids = items.compactMap(\.nodeID)
    guard !ids.isEmpty else { return [:] }
    let discussion = """
      id __typename author { login }
      comments(last: 5) { nodes { createdAt author { __typename login } } }
      """
    let fields = try await graphQL("""
      query($ids: [ID!]!) {
        viewer { login }
        nodes(ids: $ids) {
          ... on Issue { \(discussion) }
          ... on PullRequest {
            \(discussion)
            isDraft reviewDecision mergeable mergeStateStatus
            reviews(last: 10) { nodes { state submittedAt author { __typename login } commit { oid } } }
            commits(last: 1) { nodes { commit { oid committedDate statusCheckRollup { state } } } }
          }
        }
      }
      """, variables: ["ids": ids])
    guard let nodes = fields["nodes"] as? [Any], let viewer = (fields["viewer"] as? Object)?["login"] as? String
    else { throw ForgeError.invalidResponse }
    var result: [String: InboxStatus] = [:]
    for case let node as Object in nodes {
      if let id = node["id"] as? String { result[id] = InboxStatus(node, viewer: viewer) }
    }
    return result
  }
}
