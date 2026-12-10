#if !os(iOS)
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

    var text: String { String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines) }

    func checked() throws -> Data {
      guard status == 0 else {
        throw WorkspaceFileError(diagnostic.isEmpty ? "Git exited with status \(status)." : diagnostic)
      }
      return data
    }
  }

  private func git(_ arguments: [String], diagnostics: Bool = true) throws -> Output {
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
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let diagnostic = diagnostics ? String(decoding: try Data(contentsOf: errorFile), as: UTF8.self) : ""
    return Output(status: process.terminationStatus, data: data,
      diagnostic: diagnostic.trimmingCharacters(in: .newlines))
  }
}
#endif
