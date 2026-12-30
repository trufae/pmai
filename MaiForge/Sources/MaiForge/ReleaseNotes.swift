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
  public let published_at: String?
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

/// The same release can be opened from a repository or a saved alert.
public struct ReleaseContent: Sendable {
  public let tag: String
  public let name: String?
  public let body: String?
  public let url: URL?
  public let published: Date?
  public let github: GitHubRelease?
  public let downloads: [(name: String, url: URL)]
  fileprivate let giteaID: Int?

  public init(_ release: GitHubRelease) {
    tag = release.tag_name
    name = release.name
    body = release.body
    url = release.html_url
    published = release.published_at.flatMap(RepositoryActivity.date)
    github = release
    downloads = []
    giteaID = nil
  }

  fileprivate init(_ row: Object, gitlab: Bool) throws {
    guard let tag = row["tag_name"] as? String else { throw ForgeError.invalidResponse }
    self.tag = tag
    name = row["name"] as? String
    body = row[gitlab ? "description" : "body"] as? String
    github = nil
    giteaID = gitlab ? nil : row["id"] as? Int
    let link = gitlab ? (row["_links"] as? Object)?["self"] : row["html_url"]
    url = Self.https(link)
    published = (row[gitlab ? "released_at" : "published_at"] as? String).flatMap(RepositoryActivity.date)
    let assets = gitlab ? (row["assets"] as? Object)?["links"] : row["assets"]
    downloads = (assets as? [Object] ?? []).compactMap { asset in
      let link = gitlab ? (asset["direct_asset_url"] ?? asset["url"]) : asset["browser_download_url"]
      guard let name = asset["name"] as? String, let url = Self.https(link) else { return nil }
      return (name, url)
    }
  }

  private static func https(_ value: Any?) -> URL? {
    guard let string = value as? String, let url = URL(string: string), url.scheme == "https",
      url.host != nil, url.user == nil, url.password == nil else { return nil }
    return url
  }
}

extension Forge {
  private func releasePath(_ tag: String) throws -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
    guard !tag.isEmpty, tag != ".", tag != "..", let encoded = tag.addingPercentEncoding(withAllowedCharacters: allowed)
    else { throw ForgeError.invalidResponse }
    return (gitlab ? "releases/" : "releases/tags/") + encoded
  }

  public func release(tag: String) async throws -> ReleaseContent {
    let data = try await send(releasePath(tag))
    let result = kind == .github
      ? try ReleaseContent(JSONDecoder().decode(GitHubRelease.self, from: data))
      : try ReleaseContent(object(data), gitlab: gitlab)
    guard result.tag == tag else { throw ForgeError.invalidResponse }
    return result
  }

  public func updateNotes(_ content: ReleaseContent, text: String) async throws -> ReleaseContent {
    if let release = content.github { return try await ReleaseContent(updateNotes(release, text: text)) }
    guard kind != .github else { throw ForgeError.unsupported }
    let fresh = try await release(tag: content.tag)
    guard fresh.body == content.body, fresh.giteaID == content.giteaID else { throw ForgeError.edited }
    let data: Data
    if gitlab {
      data = try await send(releasePath(content.tag), "PUT", ["description": text])
    } else {
      guard let id = fresh.giteaID else { throw ForgeError.invalidResponse }
      data = try await send("releases/\(id)", "PATCH", ["body": text])
    }
    return try ReleaseContent(object(data), gitlab: gitlab)
  }
}
