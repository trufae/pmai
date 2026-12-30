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

  func fileURL(_ path: String, in repository: WorkspaceGitRepository?, folder: Bool = false) -> URL? {
    guard let tree = repository?.currentWorktree, let sha = tree.commit, !sha.isEmpty else { return nil }
    let prefix = tree.path.hasSuffix("/") ? tree.path : tree.path + "/"
    guard path.hasPrefix(prefix) else { return nil }
    let relative = path.dropFirst(prefix.count)
    guard !relative.isEmpty, !relative.split(separator: "/").contains("..") else { return nil }
    return githubURL("\(folder ? "tree" : "blob")/\(sha)/\(relative)")
  }

  func commitURL(_ sha: String) -> URL? { githubURL("commit/\(sha)") }
}
