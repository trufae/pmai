import Foundation
import MaiACP
import MaiCore
import MaiForge

enum PullCheckout: String, CaseIterable {
  case current = "Current checkout"
  case worktree = "New PR worktree"
  case branch = "New PR branch"
  case rebase = "Rebase in new worktree"

  private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

  /// Use the host's Git credentials. Only the worker chooses a worktree path or switches a checkout.
  func prepare(_ item: Ticket, project: Project, host: RemoteHostConnection, target: String) async throws -> String {
    guard self != .current else { return project.cwd }
    guard project.supportsRemoteGH, item.board == .pulls, let number = Int(item.id), number > 0,
      let head = item.revision, [40, 64].contains(head.utf8.count),
      head.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
      throw ForgeError.changed
    }
    let connection = try host.workspace()
    defer { Task { await connection.close() } }
    guard case .remote(let client, let cwd) = connection,
      let repo = try await connection.gitContext()?.repository,
      repo.origin?.github?.caseInsensitiveCompare(project.repo) == .orderedSame,
      let root = repo.root else {
      throw Failure("Use a paired pmai checkout whose origin matches \(project.repo).")
    }

    func run(_ script: String, at path: String, args: [String]) async throws {
      try Task.checkCancellation()
      let result = try await client.runTool(cwd: path, call: .init(id: UUID().uuidString, name: "run_shell",
        arguments: .object(["script": .string(script), "args": .array(args.map(JSONValue.string)), "output": .string("inline")])))
      guard !result.isError else { throw Failure(result.text.isEmpty ? "Git failed on \(host.name)." : result.text) }
    }

    let name = "pr-\(number)-" + UUID().uuidString.prefix(8).lowercased()
    let branch = "pmai/" + name
    try await run(Self.fetch, at: cwd, args: [String(number), head, name, self == .branch ? branch : ""])
    try Task.checkCancellation()
    if self == .branch {
      guard let local = try await connection.gitContext()?.repository?.branches.first(where: { $0.name == branch && $0.canSwitch })
      else { throw Failure("Couldn’t locate the new branch \(branch).") }
      try await WorkspaceGitRepository.switchBranch(local, on: connection)
      return root
    }
    let path = try await connection.createWorktree(name: name, base: head)
    if self == .rebase {
      do {
        try await run(Self.rebaseScript, at: path, args: [item.baseBranch ?? target, target, head, branch])
      } catch {
        throw Failure("Rebase failed in \(path). The agent did not start.\n\(error.localizedDescription)")
      }
    }
    return path
  }

  // Fetch into a unique temporary ref. Leave the user's FETCH_HEAD and tracking branches alone.
  private static let fetch = #"""
    set -eu
    export GIT_TERMINAL_PROMPT=0
    ref="refs/forgemai/$3"
    if [ -n "$4" ]; then
      changes=$(git status --porcelain)
      [ -z "$changes" ] || { echo 'Commit or stash local changes, or choose a PR worktree.' >&2; exit 1; }
    fi
    git fetch --quiet --no-tags --no-recurse-submodules --no-write-fetch-head --refmap= origin "refs/pull/$1/head:$ref" 2>/dev/null ||
      { echo 'Unable to fetch this PR. Check origin access on the pmai host.' >&2; exit 1; }
    trap 'git update-ref -d "$ref"' EXIT
    [ "$(git rev-parse --verify "$ref")" = "$2" ] || { echo 'PR changed. Reload the pull request.' >&2; exit 1; }
    if [ -n "$4" ]; then git branch --no-track "$4" "$2"; fi
    """#

  // FETCH_HEAD here belongs to the new worktree. Replay only the commits beyond the PR's fork point.
  private static let rebaseScript = #"""
    set -eu
    export GIT_TERMINAL_PROMPT=0 GIT_EDITOR=true
    [ "$(git symbolic-ref --short HEAD)" = "$4" ] && [ "$(git rev-parse HEAD)" = "$3" ] || exit 1
    fetch_base() {
      git check-ref-format "refs/heads/$1"
      git fetch --quiet --no-tags --no-recurse-submodules --refmap= origin "refs/heads/$1" 2>/dev/null ||
        { echo "Cannot fetch base branch $1." >&2; exit 1; }
    }
    fetch_base "$1"
    fork=$(git merge-base HEAD FETCH_HEAD)
    if [ "$1" != "$2" ]; then fetch_base "$2"; fi
    target=$(git rev-parse --verify FETCH_HEAD)
    if ! git -c rebase.updateRefs=false -c rebase.autoStash=false -c rerere.enabled=false rebase --onto "$target" "$fork"; then
      git rebase --abort || echo 'Check git status in this worktree.' >&2
      exit 1
    fi
    """#
}
