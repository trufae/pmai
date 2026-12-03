import Foundation
import MaiACP
import MaiStandardTools

struct WorkspaceChange: Equatable, Identifiable {
  enum Version: String, CaseIterable, Identifiable {
    case workingTree = "Working Tree"
    case staged = "Staged"
    var id: Self { self }
  }

  let path: String
  let indexStatus: Character
  let worktreeStatus: Character

  var id: String { path }
  var isUntracked: Bool { indexStatus == "?" }
  var versions: [Version] {
    Version.allCases.filter { version in
      version == .workingTree ? worktreeStatus != " " : indexStatus != " " && !isUntracked
    }
  }

  var status: String {
    switch isUntracked ? "?" : (worktreeStatus == " " ? indexStatus : worktreeStatus) {
    case "?": "Untracked"
    case "A": "Added"
    case "D": "Deleted"
    case "U": "Conflict"
    case "T": "Type Changed"
    default: "Modified"
    }
  }
}

struct WorkspaceChanges: Equatable {
  let files: [WorkspaceChange]
  let branch: String?
  let isPartial: Bool

  static func list(on connection: WorkspaceConnection) async throws -> Self {
    // Both Shell backends preserve NULs. Porcelain uses them to delimit paths
    // containing spaces, tabs, or newlines without ambiguous unquoting.
    let result = try await connection.run("""
      prefix=$(git --no-optional-locks rev-parse --show-prefix) || exit $?
      printf '%s\\000' "$prefix"
      LC_ALL=C git --no-optional-locks status --porcelain=v1 -z --branch --no-renames --untracked-files=all -- .
      """)
    guard !result.isError else { throw WorkspaceFileError(result.text) }
    return try parse(result.text)
  }

  static func parse(_ output: String) throws -> Self {
    var records = output.split(separator: "\0", omittingEmptySubsequences: false)
    guard records.count >= 2 else { throw WorkspaceFileError("The host returned an incomplete Git status.") }
    let prefix = records.removeFirst()
    // A clipped record, or the Shell tool's truncation notice, has no delimiter.
    let isPartial = records.removeLast().isEmpty == false
    let branch = records.first.flatMap { header in
      header.hasPrefix("## ") ? String(header.dropFirst(3)) : nil
    }
    if branch != nil { records.removeFirst() }
    let changes = records.compactMap { record -> WorkspaceChange? in
      guard record.count >= 4, record.dropFirst(2).first == " " else { return nil }
      let rawPath = record.dropFirst(3)
      guard rawPath.hasPrefix(prefix) else { return nil }
      let path = String(rawPath.dropFirst(prefix.count))
      guard !path.isEmpty, !path.hasPrefix("/"),
        !path.split(separator: "/").contains("..") else { return nil }
      return WorkspaceChange(path: path, indexStatus: record[record.startIndex],
        worktreeStatus: record[record.index(after: record.startIndex)])
    }
    return Self(files: changes, branch: branch, isPartial: isPartial)
  }

  static func patch(_ file: WorkspaceChange, version: WorkspaceChange.Version,
    root: String, on connection: WorkspaceConnection) async throws -> String
  {
    if file.isUntracked {
      guard let path = RemoteWorkspacePath.resolve(file.path, relativeTo: root) else {
        throw WorkspaceFileError("The file is outside this working folder.")
      }
      let data = try await connection.read(path, maximumSize: 256 * 1_024)
      guard let text = BrowserFile.textContent(data) else { return "Binary file added." }
      if text.isEmpty { return "Empty file added." }
      return text.split(separator: "\n", omittingEmptySubsequences: false)
        .map { "+" + $0 }.joined(separator: "\n")
    }
    let pathspec = ":(literal)" + file.path
    let quoted = "'" + pathspec.replacingOccurrences(of: "'", with: "'\\''") + "'"
    let cached = version == .staged ? " --cached" : ""
    let result = try await connection.run(
      "git --no-pager --no-optional-locks diff --no-ext-diff --no-textconv --no-color --relative\(cached) -- \(quoted)")
    guard !result.isError else { throw WorkspaceFileError(result.text) }
    return result.text == "(no output; exit code 0)" ? "" : result.text
  }
}
