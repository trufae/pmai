import Foundation

public struct RepositoryDetails: Sendable {
  public let description: String
  public let url: URL?
  public let homepage: URL?
  public let stars: Int?
  public let forks: Int?
  public let branch: String?
  public let language: String?
  public let license: String?
  public let visibility: String?
  public let archived: Bool
  public let topics: [String]
  fileprivate let readmeName: String?
}

extension Forge {
  private func details(_ data: Data) throws -> RepositoryDetails {
    let fields = try object(data)
    func link(_ key: String) -> URL? {
      guard let text = fields[key] as? String, let url = URL(string: text),
        url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { return nil }
      return url
    }
    let visibility = fields["visibility"] as? String ?? (fields["private"] as? Bool).map { $0 ? "private" : "public" }
    return RepositoryDetails(description: fields["description"] as? String ?? "",
      url: link(gitlab ? "web_url" : "html_url"), homepage: link(kind == .gitea ? "website" : "homepage"),
      stars: fields[gitlab ? "star_count" : (kind == .gitea ? "stars_count" : "stargazers_count")] as? Int,
      forks: fields["forks_count"] as? Int, branch: fields["default_branch"] as? String,
      language: fields["language"] as? String, license: (fields["license"] as? Object)?["name"] as? String,
      visibility: visibility, archived: fields["archived"] as? Bool == true,
      topics: fields["topics"] as? [String] ?? [], readmeName: link("readme_url")?.lastPathComponent)
  }

  public func repository() async throws -> RepositoryDetails {
    try details(await send(""))
  }

  public func updateDescription(_ text: String, replacing previous: String) async throws -> RepositoryDetails {
    guard try await repository().description == previous else { throw ForgeError.edited }
    let updated = try details(await send("", gitlab ? "PUT" : "PATCH", ["description": text]))
    guard updated.description == text else { throw ForgeError.invalidResponse }
    return updated
  }

  public func readme(for repository: RepositoryDetails) async throws -> String? {
    do {
      switch kind {
      case .github:
        return String(decoding: try await send("readme", accept: "application/vnd.github.raw+json"), as: UTF8.self)
      case .gitlab:
        guard let name = repository.readmeName else { return nil }
        guard let file = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
          !file.isEmpty else { throw ForgeError.invalidResponse }
        return String(decoding: try await send("repository/files/\(file)/raw?ref=HEAD"), as: UTF8.self)
      case .gitea:
        let entries = try JSONSerialization.jsonObject(with: await send("contents")) as? [Object]
        let names = entries?.compactMap { $0["name"] as? String } ?? []
        for candidate in ["readme.md", "readme.markdown", "readme"] {
          if let name = names.first(where: { $0.lowercased() == candidate }) {
            return String(decoding: try await send("raw/" + name), as: UTF8.self)
          }
        }
        return nil
      }
    } catch ForgeError.http(404) { return nil }
  }
}
