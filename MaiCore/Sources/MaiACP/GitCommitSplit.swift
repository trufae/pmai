#if !os(iOS)
import Foundation
import MaiStandardTools

package struct GitSplitGroup: Decodable, Sendable {
  package let changes: [Int]
  package let message: String
}

package struct GitCommitSplit: Sendable {
  fileprivate struct FilePatch: Sendable {
    let firstID: Int
    let header: Data
    let hunks: [Data]

    var title: String {
      let firstLine = header.prefix(while: { $0 != 10 })
      return String(decoding: firstLine.dropFirst("diff --git ".utf8.count), as: UTF8.self)
    }

    var isBinary: Bool { hunks.isEmpty && header.range(of: Data("\nGIT binary patch\n".utf8)) != nil }
  }

  fileprivate let branch: String
  fileprivate let original: String
  fileprivate let parent: String?
  fileprivate let newerCommits: [String]
  fileprivate let files: [FilePatch]
  private let changeCount: Int
  package let subject: String

  package var shortID: String { String(original.prefix(12)) }
  package var replayCount: Int { newerCommits.count }

  fileprivate init(branch: String, original: String, parent: String?, newerCommits: [String],
    subject: String, patch: Data)
  {
    self.branch = branch
    self.original = original
    self.parent = parent
    self.newerCommits = newerCommits
    self.subject = subject
    var nextID = 1
    files = Self.sections(patch, at: "diff --git ").map { section in
      let parts = Self.sections(section, at: "@@ ")
      let header = parts[0]
      let regular = header.split(separator: 10).contains {
        $0.starts(with: "index ".utf8) && ($0.suffix(7).elementsEqual(" 100644".utf8)
          || $0.suffix(7).elementsEqual(" 100755".utf8))
      }
      let hunks = regular && parts.count > 2 ? Array(parts.dropFirst()) : []
      let file = FilePatch(firstID: nextID, header: hunks.isEmpty ? section : header, hunks: hunks)
      nextID += max(1, hunks.count)
      return file
    }
    changeCount = nextID - 1
  }

  private static func sections(_ data: Data, at marker: String) -> [Data] {
    var sections: [Data] = []
    var start = data.startIndex
    var line = start
    while line < data.endIndex {
      if line > start, data[line...].starts(with: marker.utf8) {
        sections.append(data[start..<line])
        start = line
      }
      guard let newline = data[line...].firstIndex(of: 10) else { break }
      line = newline + 1
    }
    if start < data.endIndex { sections.append(data[start...]) }
    return sections
  }

  fileprivate func patch(including ids: Set<Int>) -> Data {
    var patch = Data()
    for file in files {
      if file.hunks.isEmpty {
        if ids.contains(file.firstID) { patch.append(file.header) }
      } else {
        let selected = file.hunks.indices.filter { ids.contains(file.firstID + $0) }
        if selected.isEmpty { continue }
        patch.append(file.header)
        for index in selected { patch.append(file.hunks[index]) }
      }
    }
    return patch
  }

  package func validate(_ groups: [GitSplitGroup]) throws {
    let ids = groups.flatMap(\.changes)
    guard changeCount >= 2, groups.count >= 2, ids.count == changeCount, Set(ids) == Set(1...changeCount),
      groups.allSatisfy({ !$0.changes.isEmpty &&
        !$0.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.message.contains("\0") })
    else {
      throw WorkspaceFileError("The split needs at least two nonempty commits and must assign each change exactly once.")
    }
  }

  package func description(for id: Int) -> String {
    guard id <= changeCount, let file = files.last(where: { $0.firstID <= id }) else { return "Change \(id)" }
    if file.hunks.isEmpty { return file.title }
    let hunk = file.hunks[id - file.firstID]
    return "\(file.title) \(String(decoding: hunk.prefix(while: { $0 != 10 }), as: UTF8.self))"
  }

  package func evidence() throws -> String {
    guard changeCount >= 2 else {
      throw WorkspaceFileError("This commit has fewer than two independently selectable file changes or hunks.")
    }
    let limit = min(3_000, max(180, 36_000 / changeCount))
    var evidence: [String] = []
    for file in files {
      let changes = file.hunks.isEmpty ? [file.header] : file.hunks
      for (offset, change) in changes.enumerated() {
        let id = file.firstID + offset
        let excerpt = file.isBinary ? "Binary file change" : String(decoding: change.prefix(limit), as: UTF8.self)
        let truncated = (!file.isBinary && change.count > limit) ? "\n[excerpt truncated]" : ""
        evidence.append("Change \(id) · \(file.title)\n\(excerpt)\(truncated)")
      }
    }
    return evidence.joined(separator: "\n\n")
  }
}

extension LocalGitWorkspace {
  package func prepareGitSplit(_ ref: String) async throws -> GitCommitSplit {
    let branch = try await splitBranch()
    let head = try await gitCommitID("HEAD")
    let original = try await gitCommitID(ref)
    try await requireUnpublishedCommit(original)
    let first = try await gitProcess(["rev-list", "--parents", "-n", "1", original, "--"]).stdout
    let parents = Self.gitFields(first).dropFirst()
    guard parents.count <= 1 else {
      throw WorkspaceFileError("Choose a non-merge commit to split.")
    }
    if parents.isEmpty,
      try await gitProcess(["rev-parse", "--is-shallow-repository"]).stdout == Data("true\n".utf8)
    {
      throw WorkspaceFileError("This commit is at the shallow history boundary. Fetch its history before splitting it.")
    }
    let descendants = try await gitProcess(["rev-list", "--reverse", "--parents", "\(original)..\(head)", "--"]).stdout
    var newerCommits: [String] = []
    var previous = original
    for line in String(decoding: descendants, as: UTF8.self).split(whereSeparator: \.isNewline) {
      let fields = line.split(whereSeparator: \.isWhitespace)
      guard fields.count == 2, fields[1] == previous else {
        throw WorkspaceFileError("Choose a commit in a linear stretch ending at the current branch tip.")
      }
      previous = String(fields[0])
      newerCommits.append(previous)
    }
    guard previous == head else {
      throw WorkspaceFileError("Choose a commit on the current branch.")
    }
    let patch = try await gitProcess(["-c", "core.quotePath=true", "diff-tree", "--root", "--no-commit-id", "-r", "-p",
      "--binary", "--full-index", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames",
      "--src-prefix=a/", "--dst-prefix=b/", "--submodule=short", "--ignore-submodules=none", "--unified=3",
      original, "--"]).stdout
    let subject = try await gitProcess(["show", "--no-patch", "--no-notes", "--no-show-signature",
      "--format=%s", original, "--"]).stdout
    return GitCommitSplit(branch: branch, original: original, parent: parents.first,
      newerCommits: newerCommits, subject: String(decoding: subject, as: UTF8.self)
        .trimmingCharacters(in: .newlines), patch: patch)
  }

  package func applyGitSplit(_ split: GitCommitSplit, groups: [GitSplitGroup]) async throws -> String {
    try split.validate(groups)
    let lease = try checkoutChangeLease(activityError: "Stop running agents in this checkout before splitting commits.")
    defer { withExtendedLifetime(lease) {} }
    let oldHead = split.newerCommits.last ?? split.original
    guard try await splitBranch() == split.branch, try await gitCommitID("HEAD") == oldHead else {
      throw WorkspaceFileError("The branch changed while preparing the split. Run /git split again.")
    }
    try await requireUnpublishedCommit(split.original)
    let source = try await splitCommitDetails(split.original)
    let sign = try await gitCommitSigningEnabled()
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("pmai-split-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let index = ["GIT_INDEX_FILE": temporary.appendingPathComponent("index").path]
    let indexOptions = ["-c", "core.splitIndex=false", "-c", "core.sparseCheckout=false"]
    let readTree = indexOptions + ["read-tree", split.parent ?? "--empty"]
    var parent = split.parent
    var included: Set<Int> = []
    var previousTree: String?
    if let parent { previousTree = try await gitCommitID(parent, kind: "tree") }
    for group in groups {
      included.formUnion(group.changes)
      // Reapply each cumulative selection to the original parent in a private index.
      _ = try await gitProcess(readTree, overrides: index)
      do {
        _ = try await gitProcess(indexOptions + ["apply", "--cached", "--whitespace=nowarn", "-"],
          input: split.patch(including: included), overrides: index)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw WorkspaceFileError("The proposed grouping cannot be applied independently. Keep dependent changes together.\n\(error.localizedDescription)")
      }
      let output = try await gitProcess(indexOptions + ["write-tree"], overrides: index).stdout
      let tree = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
      guard tree != previousTree else { throw WorkspaceFileError("The split contains an empty commit.") }
      previousTree = tree
      let message = group.message.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
      parent = try await createGitCommit(tree: tree, parent: parent, message: Data(message.utf8),
        author: source.author, sign: sign)
    }
    guard previousTree == source.tree, var tip = parent else {
      throw WorkspaceFileError("The split did not reproduce the original commit's tree.")
    }
    // The replacement has the same tree, so newer commits only need new parents.
    for original in split.newerCommits {
      let details = try await splitCommitDetails(original)
      tip = try await createGitCommit(tree: details.tree, parent: tip, message: details.message,
        author: details.author, sign: sign)
    }
    guard try await splitBranch() == split.branch else {
      throw WorkspaceFileError("The branch changed while preparing the split. Run /git split again.")
    }
    try await requireUnpublishedCommit(split.original)
    _ = try await gitProcess(["update-ref", "--no-deref", "-m",
      "split: replace \(split.shortID) with \(groups.count) commits", split.branch, tip, oldHead])
    return tip
  }

  private func splitBranch() async throws -> String {
    guard let metadata = try administrativeDirectory(), !gitOperationInProgress(in: metadata),
      try await gitProcess(["ls-files", "--unmerged", "-z"]).stdout.isEmpty
    else {
      throw WorkspaceFileError("Finish the Git operation in progress before splitting commits. Use git status to inspect it.")
    }
    let result = try await gitProcess(["symbolic-ref", "--quiet", "HEAD"], checkExit: false)
    let branch = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
    guard result.exitCode == 0, branch.hasPrefix("refs/heads/") else {
      throw WorkspaceFileError("Check out a local branch before splitting commits.")
    }
    return branch
  }

  private func requireUnpublishedCommit(_ commit: String) async throws {
    let published = try await gitProcess(["for-each-ref", "--count=1", "--contains", commit, "refs/remotes/"]).stdout
    guard published.isEmpty else {
      throw WorkspaceFileError("The selected commit is already on a remote-tracking branch.")
    }
  }

  private func gitCommitID(_ ref: String, kind: String = "commit") async throws -> String {
    let output = try await gitProcess(["rev-parse", "--verify", "--end-of-options", "\(ref)^{\(kind)}"]).stdout
    return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
  }

  private static func gitFields(_ data: Data) -> [String] {
    String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init)
  }

  private func splitCommitDetails(_ commit: String) async throws -> (tree: String, author: [String: String], message: Data) {
    let output = try await gitProcess(["show", "--no-patch", "--no-notes", "--no-show-signature",
      "--encoding=UTF-8", "--format=%T%x00%an%x00%ae%x00%aI%x00%B", "-z", commit, "--"]).stdout
    let fields = output.dropLast().split(separator: 0, maxSplits: 4, omittingEmptySubsequences: false)
    guard output.last == 0, fields.count == 5 else {
      throw WorkspaceFileError("Git did not return the original commit metadata.")
    }
    let author = ["GIT_AUTHOR_NAME": String(decoding: fields[1], as: UTF8.self),
      "GIT_AUTHOR_EMAIL": String(decoding: fields[2], as: UTF8.self),
      "GIT_AUTHOR_DATE": String(decoding: fields[3], as: UTF8.self)]
    return (String(decoding: fields[0], as: UTF8.self), author, fields[4])
  }
}
#endif
