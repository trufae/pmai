import Foundation
import MaiACP

extension Project {
  private func githubURL(_ path: String) -> URL? {
    guard kind == .github, !repo.isEmpty, var parts = URLComponents(string: server),
      parts.scheme == "https", parts.host != nil, parts.user == nil, parts.password == nil else { return nil }
    parts.path = "/\(repo)/\(path)"
    parts.query = nil
    parts.fragment = nil
    return parts.url
  }

  func commitURL(_ sha: String) -> URL? { githubURL("commit/\(sha)") }
}
