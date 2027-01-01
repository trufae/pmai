import Foundation

public struct ActionEntry: Decodable, Identifiable, Sendable {
  public let id: Int
  public let name: String?
  public let actor: ForgeContributor?
  public let display_title: String?
  public let head_branch: String?
  public let status: String
  public let conclusion: String?
  public let html_url: URL?
  public let created_at: String?
  public let started_at: String?
}

extension Forge {
  public func actions(run: Int? = nil, page: Int = 1) async throws -> Page<ActionEntry> {
    guard kind == .github else { throw ForgeError.unsupported }
    let path = run.map { "runs/\($0)/jobs" } ?? "runs"
    let data = try await send("actions/\(path)?per_page=30&page=\(max(page, 1))")
    struct Response: Decodable {
      let workflow_runs: [ActionEntry]?
      let jobs: [ActionEntry]?
      let total_count: Int
    }
    let response = try JSONDecoder().decode(Response.self, from: data)
    guard let items = run == nil ? response.workflow_runs : response.jobs else { throw ForgeError.invalidResponse }
    return Page(items: items, hasMore: !items.isEmpty && page * 30 < response.total_count)
  }

  public func retryJob(_ job: Int) async throws {
    guard kind == .github else { throw ForgeError.unsupported }
    _ = try await send("actions/jobs/\(job)/rerun", "POST")
  }

  public func jobLog(_ job: Int) async throws -> URL {
    try await downloadGitHub("actions/jobs/\(job)/logs", accept: "application/vnd.github+json")
  }
}

public struct RunArtifact: Decodable, Identifiable, Sendable {
  public let id: Int
  public let name: String
  public let size_in_bytes: Int64
  public let expired: Bool
}

extension Forge {
  public func artifacts(run: Int, page: Int = 1) async throws -> Page<RunArtifact> {
    guard kind == .github else { throw ForgeError.unsupported }
    struct Response: Decodable {
      let total_count: Int
      let artifacts: [RunArtifact]
    }
    let data = try await send("actions/runs/\(run)/artifacts?per_page=100&page=\(page)")
    let response = try JSONDecoder().decode(Response.self, from: data)
    return Page(items: response.artifacts, hasMore: !response.artifacts.isEmpty && page * 100 < response.total_count)
  }

  public func artifactDownload(_ artifact: RunArtifact) async throws -> URL {
    try await downloadGitHub("actions/artifacts/\(artifact.id)/zip", accept: "application/vnd.github+json")
  }
}

public enum PullCheck: Sendable {
  case failed, passed, notRun, running
}

extension Forge {
  /// Fetch checks and legacy commit statuses together, keyed by the commit they describe.
  public func pullChecks(_ items: [Ticket]) async throws -> [String: PullCheck] {
    guard kind == .github else { throw ForgeError.unsupported }
    let ids = items.filter { $0.board == .pulls }.compactMap(\.nodeID)
    guard !ids.isEmpty else { return [:] }
    let fields = try await graphQL("""
      query($ids: [ID!]!) {
        nodes(ids: $ids) {
          ... on PullRequest {
            commits(last: 1) { nodes { commit { oid statusCheckRollup { state } } } }
          }
        }
      }
      """, variables: ["ids": ids])
    guard let nodes = fields["nodes"] as? [Any] else { throw ForgeError.invalidResponse }
    var checks: [String: PullCheck] = [:]
    for case let pull as Object in nodes {
      guard let commits = pull["commits"] as? Object, let latest = (commits["nodes"] as? [Object])?.first,
        let commit = latest["commit"] as? Object, let sha = commit["oid"] as? String else { continue }
      checks[sha] = Self.rollup(commit)
    }
    return checks
  }

  static func rollup(_ commit: Object) -> PullCheck? {
    if commit["statusCheckRollup"] is NSNull { return .notRun }
    switch (commit["statusCheckRollup"] as? Object)?["state"] as? String {
    case "FAILURE", "ERROR": return .failed
    case "SUCCESS": return .passed
    case "PENDING", "EXPECTED": return .running
    default: return nil
    }
  }
}
