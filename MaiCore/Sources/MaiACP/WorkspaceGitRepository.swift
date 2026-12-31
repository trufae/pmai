import Foundation
import MaiStandardTools

public struct WorkspaceGitRepository: Codable, Sendable {
  public struct Branch: Codable, Identifiable, Sendable {
    public let ref: String

    public var id: String { ref }
    public var isRemote: Bool { ref.hasPrefix("refs/remotes/") }
    public var name: String { String(ref.dropFirst(isRemote ? "refs/remotes/".count : "refs/heads/".count)) }
    public var canSwitch: Bool { !isRemote && !name.isEmpty && !name.hasPrefix("-") && !name.contains("\0") }
  }

  public struct Worktree: Codable, Identifiable, Sendable {
    public let path: String
    public let branch: Branch?
    public let commit: String?
    public let isBare: Bool
    public let isLocked: Bool
    public let isPrunable: Bool
    public var diskBytes: Int64? = nil

    public var id: String { path }
    public var canBrowse: Bool { !isBare && !isPrunable }
    public var branchLabel: String {
      branch?.name ?? commit.map { "detached @\($0.prefix(7))" } ?? "No branch"
    }
  }

  public let root: String?
  public let head: String?
  public let branches: [Branch]
  public let worktrees: [Worktree]
  public let currentWorktree: Worktree?

  // Missing on older hosts. A present origin with no GitHub path is a non-GitHub checkout.
  public struct Origin: Codable, Sendable {
    public let github: String?
  }
  public var origin: Origin? = nil

  public func checkout(matching selector: String, relativeTo cwd: String) throws -> Worktree {
    let path = RemoteWorkspacePath.resolve(selector, relativeTo: cwd)
    if let match = worktrees.first(where: { $0.canBrowse && $0.path == path }) { return match }
    let matches = worktrees.filter {
      $0.canBrowse && ($0.branch?.name == selector || $0.branch?.ref == selector)
    }
    guard let match = matches.first, matches.count == 1 else {
      throw WorkspaceFileError("Choose an available worktree by path or branch. No unique match for '\(selector)'.")
    }
    return match
  }

  private static let git = """
    export LC_ALL=C
    if inside=$(git rev-parse --is-inside-work-tree 2>&1); then
      if [ "$inside" = true ]; then git rev-parse --show-toplevel || exit $?; fi
      printf '\\000' &&
      (git rev-parse --verify -q HEAD || [ "$?" = 1 ]) &&
      printf '\\000' &&
      git --no-pager for-each-ref --sort=refname --format='%(refname)%09%(symref)' refs/heads/ refs/remotes/ &&
      printf '\\000' &&
      git --no-pager worktree list --porcelain -z
    else
      case "$inside" in
        "fatal: not a git repository"*) printf 'not-repository\\000' ;;
        *) printf '%s\\n' "$inside" >&2; exit 1 ;;
      esac
    fi
    """

  public static func load(on connection: WorkspaceConnection) async throws -> Self? {
    if case .remote(let client, let cwd) = connection,
      let context = try await client.workspaceGit(cwd: cwd) { return context.repository }
    return try parse(await WorkspaceCommandOutput.read(git, on: connection))
  }

  public static func switchBranch(_ branch: Branch, on connection: WorkspaceConnection) async throws {
    guard branch.canSwitch else { throw WorkspaceFileError("Choose a local branch to switch to.") }
    if case .remote(let client, let cwd) = connection,
      try await client.workspaceGit(cwd: cwd, action: .switchBranch, name: branch.name) != nil { return }
    let name = shellArgument(branch.name)
    let result = try await connection.run("git --no-pager switch --no-guess --no-overwrite-ignore -- \(name)")
    guard !result.isError else { throw WorkspaceFileError(result.text) }
  }

  fileprivate static func shellArgument(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  static func parse(_ data: Data) throws -> Self? {
    if data == Data("not-repository\0".utf8) { return nil }
    let invalid = WorkspaceFileError("The host returned an invalid Git repository listing.")
    let fields = data.split(separator: 0, maxSplits: 3, omittingEmptySubsequences: false)
    guard fields.count == 4, let rawRoot = String(bytes: fields[0], encoding: .utf8),
      rawRoot.isEmpty || fields[0].last == 10, fields[3].suffix(2).elementsEqual([0, 0])
    else { throw invalid }
    let path = rawRoot.isEmpty ? "" : String(decoding: fields[0].dropLast(), as: UTF8.self)
    let root = RemoteWorkspacePath.resolve(path, relativeTo: path)
    guard path.isEmpty || root != nil else { throw invalid }
    let head = String(decoding: fields[1].dropLast(), as: UTF8.self)
    guard fields[1].isEmpty || (fields[1].last == 10 && WorkspaceGitCommit.isObjectID(head)) else { throw invalid }

    var branches = fields[2].split(separator: 10).compactMap { row -> Branch? in
      let columns = row.split(separator: 9, omittingEmptySubsequences: false)
      guard columns.count == 2, columns[1].isEmpty,
        let ref = String(bytes: columns[0], encoding: .utf8),
        ref.hasPrefix("refs/heads/") || ref.hasPrefix("refs/remotes/")
      else { return nil }
      return Branch(ref: ref)
    }

    // Both attributes and record separators are NUL-delimited, so a path
    // containing a newline stays in the same worktree record.
    let records = fields[3].split(separator: 0, omittingEmptySubsequences: false)
      .split(whereSeparator: \.isEmpty)
    let worktrees = try records.map { record -> Worktree in
      guard let first = record.first.flatMap({ String(bytes: $0, encoding: .utf8) }),
        first.hasPrefix("worktree ") else { throw invalid }
      let path = String(first.dropFirst("worktree ".count))
      guard RemoteWorkspacePath.isAbsolute(path) else { throw invalid }

      var attributes: [String: String] = [:]
      for field in record.dropFirst() {
        let parts = String(decoding: field, as: UTF8.self).split(separator: " ", maxSplits: 1)
        if let key = parts.first {
          attributes[String(key)] = parts.dropFirst().first.map(String.init) ?? ""
        }
      }
      let branch = attributes["branch"].flatMap { ref in
        ref.hasPrefix("refs/heads/") ? Branch(ref: ref) : nil
      }
      return Worktree(path: path, branch: branch, commit: attributes["HEAD"],
        isBare: attributes["bare"] != nil, isLocked: attributes["locked"] != nil,
        isPrunable: attributes["prunable"] != nil)
    }
    let currentWorktree = root.flatMap { root in
      worktrees.first { RemoteWorkspacePath.resolve($0.path, relativeTo: $0.path) == root }
    }
    // An unborn branch is reported by worktree list before its ref exists.
    if let current = currentWorktree?.branch,
      !branches.contains(where: { $0.id == current.id }) {
      branches.insert(current, at: 0)
    }
    return Self(root: root, head: head.isEmpty ? nil : head, branches: branches, worktrees: worktrees,
      currentWorktree: currentWorktree)
  }
}

package enum WorkspaceGitStatus {
  static let arguments = [
    "--no-optional-locks", "-c", "color.status=never", "-c", "status.relativePaths=false",
    "status", "--long", "--ahead-behind", "--untracked-files=normal",
  ]

  package static func read(on connection: WorkspaceConnection) async throws -> Data {
    try await WorkspaceCommandOutput.read("LC_ALL=C git --no-pager \(arguments.joined(separator: " "))", on: connection)
  }
}

extension GitLineChanges {
  static let unstagedArguments = [
    "-c", "diff.autoRefreshIndex=false", "diff", "--no-relative", "--no-ext-diff", "--no-textconv",
    "--no-color", "--ignore-submodules=all", "--shortstat", "--",
  ]

  init(shortstat: String) throws {
    let summary = shortstat.trimmingCharacters(in: .whitespacesAndNewlines)
    if summary.isEmpty {
      self.init(additions: 0, deletions: 0)
      return
    }
    guard let match = summary.wholeMatch(of: #/[0-9]+ files? changed(?:, ([0-9]+) insertions?\(\+\))?(?:, ([0-9]+) deletions?\(-\))?/#),
      let additions = Int(match.1 ?? "0"), let deletions = Int(match.2 ?? "0") else {
      throw WorkspaceFileError("Git returned an invalid line summary.")
    }
    self.init(additions: additions, deletions: deletions)
  }

  public static func unstaged(on connection: WorkspaceConnection) async throws -> Self {
    let command = """
      git rev-parse --show-toplevel >/dev/null || exit $?
      summary=$(LC_ALL=C git --no-pager \(unstagedArguments.joined(separator: " "))) || exit $?
      printf '%s\\n' "${summary:-0 files changed}"
      """
    let result = try await connection.run(command)
    guard !result.isError else { throw WorkspaceFileError(result.text) }
    return try Self(shortstat: String(result.text.prefix { !$0.isNewline }))
  }
}

public enum WorkspaceGitAction: String, Sendable {
  case inspect, switchBranch, createWorktree, removeWorktree, deleteBranch
}

public struct WorkspaceGitContext: Codable, Sendable {
  public let repository: WorkspaceGitRepository?
  public let boxID: String?
  public let conversations: [ACPSessionInfo]
  public let newCheckout: String?
  public var activeAgents: [WorkspaceGitActivity]? = nil
  public var removableWorktreePaths: [String]? = nil
  public var deletableBranchRefs: [String]? = nil

  public func agents(in worktree: WorkspaceGitRepository.Worktree) -> [WorkspaceGitActivity] {
    (activeAgents ?? []).filter { $0.checkout == worktree.path }
  }

  public func conversations(in worktree: WorkspaceGitRepository.Worktree) -> [ACPSessionInfo] {
    let paths = (repository?.worktrees ?? []).map(\.path).sorted { $0.count > $1.count }
    return conversations.filter { chat in
      paths.first(where: { chat.cwd == $0 || chat.cwd.hasPrefix($0 + "/") }) == worktree.path
    }.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
  }
}

public struct WorkspaceGitCommit: Identifiable, Sendable {
  public let id: String
  public let subject: String
  public let author: String
  public let date: Date
  public let tags: [String]

  private static let historyCommand = """
    LC_ALL=C git --no-pager log --no-color --no-show-signature --no-notes --no-patch \
      --decorate=full --decorate-refs='refs/tags/*' --encoding=UTF-8 -z --format='%H%x00%an%x00%at%x00%s%x00%D'
    """

  static func isObjectID(_ value: String) -> Bool {
    let bytes = value.utf8
    return (bytes.count == 40 || bytes.count == 64)
      && bytes.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  public static func loadPage(head: String, offset: Int, searchWords: [String] = [], on connection: WorkspaceConnection)
    async throws -> (commits: [Self], hasMore: Bool)
  {
    let pageSize = 50
    let invalid = WorkspaceFileError("The host returned an invalid Git commit listing.")
    guard isObjectID(head), offset >= 0 else { throw invalid }
    guard searchWords.allSatisfy({ !$0.isEmpty && !$0.contains("\0") && !$0.contains(where: \.isNewline) }) else {
      throw WorkspaceFileError("Enter words to search commit messages.")
    }
    let filters = searchWords.map { "--grep=" + WorkspaceGitRepository.shellArgument($0) }.joined(separator: " ")
    let search = searchWords.isEmpty ? "" : "--fixed-strings --regexp-ignore-case --all-match " + filters + " "
    let data = try await WorkspaceCommandOutput.read("""
      \(historyCommand) --date-order --max-count=\(pageSize + 1) --skip=\(offset) \(search)\(head) --
      """, on: connection)
    let commits = try decodeHistory(data, limit: pageSize + 1)
    return (Array(commits.prefix(pageSize)), commits.count > pageSize)
  }

  public static func lookup(_ ids: [String], on connection: WorkspaceConnection) async throws -> [Self] {
    guard !ids.isEmpty, ids.count <= 50, ids.allSatisfy(isObjectID) else {
      throw WorkspaceFileError("Invalid Git commit selection.")
    }
    let data = try await WorkspaceCommandOutput.read("""
      \(historyCommand) --no-walk=unsorted --ignore-missing \(ids.joined(separator: " ")) --
      """, on: connection)
    // Git may fall back to HEAD if all requested objects are missing.
    return try decodeHistory(data, limit: ids.count).filter { ids.contains($0.id) }
  }

  private static func decodeHistory(_ data: Data, limit: Int) throws -> [Self] {
    if data.isEmpty { return [] }
    let invalid = WorkspaceFileError("The host returned an invalid Git commit listing.")
    let fields = data.split(separator: 0, omittingEmptySubsequences: false)
    let count = fields.count - 1
    guard fields.last?.isEmpty == true, count.isMultiple(of: 5), count / 5 <= limit else { throw invalid }
    return try stride(from: 0, to: count, by: 5).map { index -> Self in
      let id = String(decoding: fields[index], as: UTF8.self)
      guard isObjectID(id), let seconds = Int64(String(decoding: fields[index + 2], as: UTF8.self))
      else { throw invalid }
      // Git separates decorations with comma-space. Ref names cannot contain spaces.
      let prefix = "tag: refs/tags/"
      let tags = String(decoding: fields[index + 4], as: UTF8.self).split(separator: ", ").compactMap { ref in
        ref.hasPrefix(prefix) ? String(ref.dropFirst(prefix.count)) : nil
      }
      return Self(id: id, subject: String(decoding: fields[index + 3], as: UTF8.self),
        author: String(decoding: fields[index + 1], as: UTF8.self),
        date: Date(timeIntervalSince1970: TimeInterval(seconds)), tags: tags)
    }
  }
}
