#if !os(iOS)
import Foundation
import MaiCore
import MaiStandardTools

extension LocalGitWorkspace {
  package func createGitHubPullRequest() async throws -> String {
    let lease = try checkoutChangeLease(activityError: "Stop running agents in this checkout before publishing a branch.")
    defer { withExtendedLifetime(lease) {} }
    guard let metadata = try administrativeDirectory(), !gitOperationInProgress(in: metadata) else {
      throw WorkspaceFileError("Finish the Git operation in progress before creating a pull request.")
    }

    let symbolicHead = ["symbolic-ref", "--quiet", "HEAD"]
    let current = try await gitProcess(symbolicHead, checkExit: false)
    let ref = Self.gitLine(current.stdout)
    guard current.exitCode == 0, ref.hasPrefix("refs/heads/") else {
      throw WorkspaceFileError("Check out a topic branch before creating a pull request.")
    }
    let branch = String(ref.dropFirst("refs/heads/".count))
    guard !["main", "master"].contains(branch.lowercased()) else {
      throw WorkspaceFileError("Create a topic branch before opening a pull request from \(branch).")
    }
    let revision = ["rev-parse", "--verify", "HEAD^{commit}"]
    let head = Self.gitLine(try await gitProcess(revision).stdout)

    let remote = try await pullRequestPushRemote(branch: branch)
    let pushURL = ["remote", "get-url", "--push", "--all", "--", remote]
    let urls = try await gitProcess(pushURL).stdout
    let url = Self.gitLine(urls)
    guard let repository = Self.githubPushRepository(url) else {
      throw WorkspaceFileError("The push remote \(remote) must have one GitHub.com repository URL.")
    }
    let github = PullRequestGitHub(directory: directory, environment: environment)
    let source = try await github.repository(repository)
    let target: PullRequestGitHub.Repository
    if source.fork == true {
      guard let parent = source.parent else {
        throw WorkspaceFileError("GitHub did not return the upstream repository for this fork.")
      }
      target = .init(fullName: parent.fullName, defaultBranch: parent.defaultBranch)
    } else {
      target = source
    }
    let crossRepository = source.fullName != target.fullName
    guard crossRepository || branch != target.defaultBranch else {
      throw WorkspaceFileError("Create a topic branch before opening a pull request against \(target.defaultBranch).")
    }
    let qualifiedHead = "\(source.owner):\(branch)"
    try await github.requireAvailableHead(qualifiedHead, in: target)
    if crossRepository { try await github.requireAvailableHead(qualifiedHead, in: source) }

    let message = try await gitProcess(["show", "--no-patch", "--no-notes", "--no-show-signature",
      "--encoding=UTF-8", "--format=%s%x00%b", "-z", head, "--"]).stdout
    let parts = message.dropLast().split(separator: 0, maxSplits: 1, omittingEmptySubsequences: false)
    guard message.last == 0, parts.count == 2 else {
      throw WorkspaceFileError("Git did not return the commit message for the pull request.")
    }
    let subject = String(decoding: parts[0], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let payload = PullRequestGitHub.Create(
      title: subject.isEmpty ? branch : subject,
      body: String(decoding: parts[1], as: UTF8.self).trimmingCharacters(in: .newlines),
      head: crossRepository ? qualifiedHead : branch, base: target.defaultBranch,
      headRepo: crossRepository && source.owner == target.owner ? source.name : nil)

    guard !gitOperationInProgress(in: metadata),
      try await gitProcess(symbolicHead, checkExit: false).stdout == current.stdout,
      Self.gitLine(try await gitProcess(revision).stdout) == head,
      try await gitProcess(pushURL).stdout == urls
    else {
      throw WorkspaceFileError("The branch or push destination changed. Run /git pr create again.")
    }
    _ = try await gitProcess(["push", "--no-force", "--no-follow-tags", "--recurse-submodules=no",
      "--", remote, "\(head):\(ref)"], overrides: ["GIT_TERMINAL_PROMPT": "0"])
    do {
      return try await github.create(payload, in: target)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw WorkspaceFileError("Pushed \(branch) to \(remote), but GitHub did not confirm PR creation.\n\(error.localizedDescription)")
    }
  }

  private func pullRequestPushRemote(branch: String) async throws -> String {
    for key in ["branch.\(branch).pushRemote", "remote.pushDefault", "branch.\(branch).remote"] {
      let output = try await gitProcess(["config", "--default=", "--get", key]).stdout
      let value = Self.gitLine(output)
      if !value.isEmpty { return value }
    }
    return "origin"
  }

  private static func gitLine(_ output: Data) -> String {
    String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
  }

  private static func githubPushRepository(_ url: String) -> String? {
    guard !url.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
    let path: String
    if url.lowercased().hasPrefix("git@github.com:") {
      path = String(url.dropFirst("git@github.com:".count))
    } else {
      guard let components = URLComponents(string: url), let scheme = components.scheme?.lowercased(),
        ["https", "ssh"].contains(scheme), let host = components.host?.lowercased(),
        host == "github.com" || (scheme == "ssh" && host == "ssh.github.com"),
        components.query == nil, components.fragment == nil else { return nil }
      path = components.path
    }
    return PullRequestGitHub.repositoryPath(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
  }
}

private struct PullRequestGitHub {
  struct Repository: Decodable {
    let fullName: String
    let defaultBranch: String
    var fork: Bool? = nil
    var parent: Parent? = nil

    struct Parent: Decodable {
      let fullName: String
      let defaultBranch: String
    }

    var owner: String { String(fullName.prefix { $0 != "/" }) }
    var name: String { String(fullName.dropFirst(owner.count + 1)) }
    var pulls: String { "repos/\(fullName)/pulls" }
  }

  struct Create: Encodable {
    let title: String
    let body: String
    let head: String
    let base: String
    let headRepo: String?
  }

  private struct PullRequest: Decodable {
    let htmlUrl: String
  }

  let directory: URL
  let environment: [String: String]

  static func repositoryPath(_ path: String) -> String? {
    guard path.split(separator: "/", omittingEmptySubsequences: false).count == 2,
      let repo = MaiGitHubTool.repoPath(path),
      repo.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }) else { return nil }
    return repo
  }

  func repository(_ name: String) async throws -> Repository {
    let repo: Repository = try await request(["repos/\(name)"])
    guard Self.repositoryPath(repo.fullName) == repo.fullName, !repo.defaultBranch.isEmpty else {
      throw WorkspaceFileError("GitHub did not return the repository's default branch.")
    }
    if let parent = repo.parent,
      Self.repositoryPath(parent.fullName) != parent.fullName || parent.defaultBranch.isEmpty
    {
      throw WorkspaceFileError("GitHub did not return the upstream repository's default branch.")
    }
    return repo
  }

  func requireAvailableHead(_ head: String, in repo: Repository) async throws {
    let pulls: [PullRequest] = try await request([repo.pulls, "--method", "GET",
      "--raw-field", "head=\(head)", "--raw-field", "state=all", "--raw-field", "per_page=1"])
    if let existing = pulls.first {
      throw WorkspaceFileError("This branch already has a pull request. \(existing.htmlUrl)")
    }
  }

  func create(_ payload: Create, in repo: Repository) async throws -> String {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let pull: PullRequest = try await request([repo.pulls, "--method", "POST", "--input", "-"],
      input: encoder.encode(payload))
    return pull.htmlUrl
  }

  private func request<Value: Decodable>(_ arguments: [String], input: Data? = nil) async throws -> Value {
    let result = try await CapturedProcess.run("gh", arguments: ["api", "--hostname", "github.com"] + arguments,
      input: input, environment: LocalProcess.mergedEnvironment(environment, overrides: ["GH_PROMPT_DISABLED": "1"]),
      directory: directory, outputLimit: 2 * 1024 * 1024)
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(Value.self, from: result.stdout)
  }
}
#endif
