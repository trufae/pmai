#if !os(iOS)
import Crypto
import Foundation
import MaiCore
import MaiStandardTools

/// Git operations on the worker, using arguments so that paths and refs remain literal.
public struct LocalGitWorkspace: Sendable {
  public let directory: URL
  public let environment: [String: String]

  public init(directory: URL, environment: [String: String] = ProcessInfo.processInfo.environment) {
    self.directory = directory
    self.environment = environment
  }

  public func repository() throws -> WorkspaceGitRepository? {
    let inside = try git(["rev-parse", "--is-inside-work-tree"])
    if inside.status != 0, inside.diagnostic.hasPrefix("fatal: not a git repository") {
      return nil
    }
    _ = try inside.checked()
    var data = inside.text == "true" ? try git(["rev-parse", "--show-toplevel"]).checked() : Data()
    data.append(0)
    let head = try git(["rev-parse", "--verify", "-q", "HEAD"])
    if head.status != 1 { data.append(try head.checked()) }
    data.append(0)
    data.append(try git([
      "for-each-ref", "--sort=refname", "--format=%(refname)%09%(symref)", "refs/heads/", "refs/remotes/",
    ]).checked())
    data.append(0)
    data.append(try git(["worktree", "list", "--porcelain", "-z"]).checked())
    return try WorkspaceGitRepository.parse(data)
  }

  public func branchLabel() throws -> String? {
    let branch = try git(["symbolic-ref", "--quiet", "--short", "HEAD"], diagnostics: false)
    if branch.status == 0 { return branch.text }
    let head = try git(["rev-parse", "--verify", "-q", "--short", "HEAD"], diagnostics: false)
    return head.status == 0 ? "detached @\(head.text)" : nil
  }

  public func unstagedLineChanges() throws -> GitLineChanges {
    guard try checkoutRoot() != nil else {
      throw WorkspaceFileError("This directory is outside a Git checkout.")
    }
    let result = try git(GitLineChanges.unstagedArguments)
    _ = try result.checked()
    return try GitLineChanges(shortstat: result.text)
  }

  public func switchBranch(_ branch: WorkspaceGitRepository.Branch) throws {
    guard branch.canSwitch else { throw WorkspaceFileError("Choose a local branch to switch to.") }
    let lease = try checkoutChangeLease(activityError: "Stop running agents in this checkout before switching branches.")
    defer { withExtendedLifetime(lease) {} }
    _ = try git(["switch", "--no-guess", "--no-overwrite-ignore", "--", branch.name]).checked()
  }

  func administrativeDirectory() throws -> URL? {
    let result = try git(["rev-parse", "--absolute-git-dir"], diagnostics: false)
    guard result.status == 0 else { return nil }
    return URL(fileURLWithPath: String(decoding: result.data.dropLast(), as: UTF8.self), isDirectory: true)
  }

  func checkoutRoot() throws -> String? {
    let result = try git(["rev-parse", "--show-toplevel"], diagnostics: false)
    guard result.status == 0 else { return nil }
    return String(decoding: result.data.dropLast(), as: UTF8.self)
  }

  /// New worktrees start from a commit. Existing checkout contents stay with their worktree.
  public func createWorktree(name: String = "", base: String = "HEAD", in parent: URL? = nil) throws -> URL {
    let plan = try worktreePlan(name: name, base: base, parent: parent)
    _ = try git(plan.arguments).checked()
    return plan.checkout.resolvingSymlinksInPath().standardizedFileURL
  }

  public static func worktreeDiskUsage(for worktrees: [WorkspaceGitRepository.Worktree],
    in repository: WorkspaceGitRepository
  ) -> [String: Int64] {
    let nested = Set(repository.worktrees.map {
      URL(fileURLWithPath: $0.path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
    })
    var sizes: [String: Int64] = [:]
    for worktree in worktrees where worktree.canBrowse {
      guard !Task.isCancelled else { break }
      let directory = URL(fileURLWithPath: worktree.path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
      sizes[worktree.path] = DiskUsage.allocatedBytes(at: directory, skipping: nested)
    }
    return sizes
  }

  public func removeWorktree(at path: String) throws {
    guard let repository = try repository(),
      let worktree = Self.removableWorktrees(in: repository).first(where: { $0.path == path })
    else { throw WorkspaceFileError("Choose an unlocked linked worktree outside the current checkout.") }
    let lease = try worktreeRemovalLease(for: worktree)
    defer { withExtendedLifetime(lease) {} }
    _ = try git(["worktree", "remove", "--", worktree.path]).checked()
  }

  public static func removableWorktrees(in repository: WorkspaceGitRepository,
    canAccess: (URL) -> Bool = { _ in true }
  ) -> [WorkspaceGitRepository.Worktree] {
    guard let root = repository.root else { return [] }
    var parents = Set<String>()
    for worktree in repository.worktrees {
      var path = worktree.path
      while let parent = RemoteWorkspacePath.parent(of: path), parents.insert(parent).inserted {
        path = parent
      }
    }
    return repository.worktrees.dropFirst().filter { worktree in
      guard worktree.path != repository.currentWorktree?.path, !worktree.isBare, !worktree.isLocked,
        !parents.contains(worktree.path) else { return false }
      let target = URL(fileURLWithPath: worktree.path, isDirectory: true).resolvingSymlinksInPath()
      return target.path != root && canAccess(target)
        && (!worktree.isPrunable || !FileManager.default.fileExists(atPath: target.path))
    }
  }

  static let worktreeRemovalActivityError = "Stop running agents in this worktree before removing it."

  func worktreeRemovalLease(for worktree: WorkspaceGitRepository.Worktree) throws -> MaiFileLock? {
    guard !worktree.isPrunable else { return nil }
    let directory = URL(fileURLWithPath: worktree.path, isDirectory: true).resolvingSymlinksInPath()
    return try LocalGitWorkspace(directory: directory, environment: environment)
      .checkoutChangeLease(activityError: Self.worktreeRemovalActivityError, removing: true)
  }

  public struct CommitChanges: Equatable, Sendable {
    public struct File: Equatable, Sendable {
      public let path: String
      public let status: String
      fileprivate let modified: Date?
      fileprivate let size: Int64?

      public var isUntracked: Bool { status == "??" }
      public var isStaged: Bool { !isUntracked && status.first != " " }
    }

    public let files: [File]
    public let stagedDiff: String
    public let unstagedDiff: String
    public let newFilePreviews: [Int: String]
    fileprivate let head: String
    fileprivate let branch: String
    fileprivate let diffDigests: [SHA256.Digest?]
  }

  /// Collect changes at the checkout root so Git paths can be used literally.
  public func commitChanges() throws -> CommitChanges {
    let status = try git(["status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames"]).checked()
    let files = try status.split(separator: 0).map { record in
      guard record.count > 3, let path = String(bytes: record.dropFirst(3), encoding: .utf8) else {
        throw WorkspaceFileError("Git returned a path that cannot be represented as UTF-8.")
      }
      let codes = String(decoding: record.prefix(2), as: UTF8.self)
      guard !["DD", "AU", "UD", "UA", "DU", "AA", "UU"].contains(codes) else {
        throw WorkspaceFileError("Resolve Git conflicts before running /git commit.")
      }
      let attributes = codes == "??"
        ? try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(path).path) : nil
      return CommitChanges.File(path: path, status: codes, modified: attributes?[.modificationDate] as? Date,
        size: (attributes?[.size] as? NSNumber)?.int64Value)
    }
    let head = try git(["rev-parse", "--verify", "-q", "HEAD"])
    let revision = head.status == 1 ? "" : String(decoding: try head.checked(), as: UTF8.self)
    let ref = try git(["symbolic-ref", "--quiet", "HEAD"])
    let branch = ref.status == 1 ? "" : String(decoding: try ref.checked(), as: UTF8.self)
    let diff = ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames", "--full-index"]
    let stagedDiff = try git(diff + ["--cached"], outputLimit: 12_288)
    let unstagedDiff = try git(diff, outputLimit: 12_288)
    var previews: [Int: String] = [:]
    let untracked = files.indices.lazy.filter { files[$0].isUntracked }
    for index in untracked.prefix(8) where !files[index].path.hasSuffix("/") {
      let file = files[index]
      let url = directory.appendingPathComponent(file.path)
      guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
        values.isRegularFile == true, values.isSymbolicLink != true,
        let handle = try? FileHandle(forReadingFrom: url)
      else { continue }
      defer { try? handle.close() }
      if let data = try? handle.read(upToCount: 1_024), !data.contains(0),
        let preview = String(data: data, encoding: .utf8)
      {
        previews[index] = preview
      }
    }
    return CommitChanges(files: files, stagedDiff: String(decoding: try stagedDiff.checked(), as: UTF8.self),
      unstagedDiff: String(decoding: try unstagedDiff.checked(), as: UTF8.self), newFilePreviews: previews,
      head: revision, branch: branch, diffDigests: [stagedDiff.digest, unstagedDiff.digest])
  }

  public func commit(_ changes: CommitChanges, staging selected: [Int], message: String) throws -> String {
    let lease = try checkoutChangeLease(activityError: "Stop running agents in this checkout before committing.")
    defer { withExtendedLifetime(lease) {} }
    guard try commitChanges() == changes else {
      throw WorkspaceFileError("This checkout was updated while preparing the commit. Run /git commit again.")
    }
    guard Set(selected).count == selected.count, selected.allSatisfy({
      changes.files.indices.contains($0) && !changes.files[$0].isStaged
    }), !selected.isEmpty || changes.files.contains(where: \.isStaged) else {
      throw WorkspaceFileError("The model did not select files available to stage.")
    }
    let paths = selected.map { changes.files[$0].path }
    try Task.checkCancellation()
    if !paths.isEmpty {
      _ = try git(["--literal-pathspecs", "add", "--all", "--"] + paths).checked()
    }
    do {
      let result = try git(["commit", "-m", message])
      _ = try result.checked()
      return result.text
    } catch {
      guard !paths.isEmpty else { throw error }
      throw WorkspaceFileError("\(error.localizedDescription)\nSelected changes are staged. You can retry the commit.")
    }
  }

  func defaultWorktreeParent(in repository: WorkspaceGitRepository) throws -> URL {
    guard let primary = repository.worktrees.first?.path else {
      throw WorkspaceFileError("Open a Git checkout to create a worktree.")
    }
    let primaryURL = URL(fileURLWithPath: primary, isDirectory: true)
    let parent = environment["PMAI_BOX_ID"] == nil
      ? primaryURL.deletingLastPathComponent() : AgentHome.userHomeDirectory(environment: environment)
    return parent.appendingPathComponent(primaryURL.lastPathComponent + ".pmai-worktrees", isDirectory: true)
  }

  func metadataWorktreeParent() throws -> URL {
    let path = try git(["rev-parse", "--path-format=absolute", "--git-common-dir"])
    let data = try path.checked()
    let directory = URL(fileURLWithPath: String(decoding: data.dropLast(), as: UTF8.self), isDirectory: true)
      .resolvingSymlinksInPath().standardizedFileURL
    return directory.appendingPathComponent("pmai-checkouts", isDirectory: true)
  }

  func worktreePlan(name: String, base: String, parent: URL?) throws -> (checkout: URL, arguments: [String]) {
    guard name.isEmpty || name.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z"#,
      options: .regularExpression) != nil
    else { throw WorkspaceFileError("Use up to 64 letters, digits, dots, underscores or hyphens in a worktree name, starting with a letter or digit.") }
    guard let repository = try repository(), repository.root != nil else {
      throw WorkspaceFileError("Open a Git checkout to create a worktree.")
    }
    let commit = try git(["rev-parse", "--verify", "--end-of-options", base + "^{commit}"]).checked()
    let objectID = String(decoding: commit.dropLast(), as: UTF8.self)
    guard WorkspaceGitCommit.isObjectID(objectID) else { throw WorkspaceFileError("Choose a valid Git base commit or branch.") }
    let worktrees = try parent ?? defaultWorktreeParent(in: repository)
    let id = UUID().uuidString.lowercased()
    let checkout = worktrees.appendingPathComponent(name.isEmpty ? id : "\(name)-\(id)", isDirectory: true)
    let branch = "pmai/" + (name.isEmpty ? id : name)
    return (checkout, ["worktree", "add", "--quiet", "-b", branch, "--", checkout.path, objectID])
  }

  private struct Output {
    let status: Int32
    let data: Data
    let diagnostic: String
    let digest: SHA256.Digest?

    var text: String { String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines) }

    func checked() throws -> Data {
      guard status == 0 else {
        throw WorkspaceFileError(diagnostic.isEmpty ? "Git exited with status \(status)." : diagnostic)
      }
      return data
    }
  }

  private func git(_ arguments: [String], diagnostics: Bool = true, outputLimit: Int? = nil) throws -> Output {
    let process = Process()
    try LocalProcess.configure(process, command: "git", arguments: ["--no-pager"] + arguments,
      environment: LocalProcess.mergedEnvironment(environment, overrides: ["LC_ALL": "C"]), workingDirectory: directory)
    let output = Pipe()
    let errorFile = FileManager.default.temporaryDirectory.appendingPathComponent("pmai-git-" + UUID().uuidString)
    if diagnostics {
      try Data().write(to: errorFile, options: .withoutOverwriting)
    }
    defer { if diagnostics { try? FileManager.default.removeItem(at: errorFile) } }
    let errors = diagnostics ? try FileHandle(forWritingTo: errorFile) : .nullDevice
    defer { if diagnostics { try? errors.close() } }
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = errors
    try process.run()
    let reader = output.fileHandleForReading
    var data = Data()
    let digest: SHA256.Digest?
    if let outputLimit {
      var hash = SHA256()
      while let chunk = try reader.read(upToCount: 65_536), !chunk.isEmpty {
        data.append(contentsOf: chunk.prefix(outputLimit - data.count))
        hash.update(data: chunk)
      }
      digest = hash.finalize()
    } else {
      data = reader.readDataToEndOfFile()
      digest = nil
    }
    process.waitUntilExit()
    let diagnostic = diagnostics ? String(decoding: try Data(contentsOf: errorFile), as: UTF8.self) : ""
    return Output(status: process.terminationStatus, data: data,
      diagnostic: diagnostic.trimmingCharacters(in: .newlines), digest: digest)
  }
}
#endif
