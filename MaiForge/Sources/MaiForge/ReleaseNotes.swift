import Foundation

public struct GitHubRelease: Decodable, Identifiable, Sendable {
  public struct Asset: Decodable, Identifiable, Sendable {
    public let id: Int
    public let name: String
    public let size: Int64
  }

  public let id: Int
  public let author: ForgeContributor?
  public let tag_name: String
  public let name: String?
  public let html_url: URL?
  public let body: String?
  public let draft: Bool
  public let prerelease: Bool
  public let assets: [Asset]
}

extension Forge {
  public func githubReleases(page: Int = 1) async throws -> Page<GitHubRelease> {
    guard kind == .github else { throw ForgeError.unsupported }
    let data = try await send("releases?per_page=30&page=\(page)")
    let items = try JSONDecoder().decode([GitHubRelease].self, from: data)
    return Page(items: items, hasMore: items.count == 30)
  }

  public func generateNotes(tag: String, previous: String) async throws -> String {
    guard kind == .github else { throw ForgeError.unsupported }
    var body = ["tag_name": tag]
    if !previous.isEmpty { body["previous_tag_name"] = previous }
    let response = try await send("releases/generate-notes", "POST", body)
    guard let text = try object(response)["body"] as? String else { throw ForgeError.invalidResponse }
    return text
  }

  public func updateNotes(_ release: GitHubRelease, text: String) async throws -> GitHubRelease {
    guard kind == .github else { throw ForgeError.unsupported }
    let path = "releases/\(release.id)"
    let decoder = JSONDecoder()
    let fresh = try decoder.decode(GitHubRelease.self, from: await send(path))
    guard fresh.id == release.id, fresh.tag_name == release.tag_name, fresh.body == release.body,
      fresh.draft == release.draft else { throw ForgeError.edited }
    let data = try await send(path, "PATCH", ["body": text])
    return try decoder.decode(GitHubRelease.self, from: data)
  }

  public func assetDownload(_ asset: GitHubRelease.Asset) async throws -> URL {
    try await downloadGitHub("releases/assets/\(asset.id)", accept: "application/octet-stream")
  }
}
