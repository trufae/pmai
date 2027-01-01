import Foundation
import MaiStandardTools

public struct WorkspaceChanges: Sendable {
  public let root: String
  public let patch: String
  public let files: [File]

  public struct File: Identifiable, Sendable {
    public let id: Int
    public fileprivate(set) var oldPath: String?
    public fileprivate(set) var newPath: String?
    public fileprivate(set) var lines: [Line] = []

    public var path: String? { newPath ?? oldPath }

    /// Refer to the post-image when possible, and the original file for deletions.
    public func reference(for line: Line) -> String? {
      if let number = line.newNumber, let path = newPath { return "\(path):\(number)" }
      if let number = line.oldNumber, let path = oldPath { return "\(path):\(number)" }
      return nil
    }
  }

  public struct Line: Identifiable, Sendable {
    public enum Kind: Sendable { case fileHeader, hunk, metadata, context, addition, deletion }

    public let id: Int
    public let raw: String
    public let kind: Kind
    public fileprivate(set) var code: String?
    public fileprivate(set) var oldNumber: Int?
    public fileprivate(set) var newNumber: Int?
    public fileprivate(set) var changedRanges: [Range<String.Index>] = []
  }

  /// Keep original line numbers for navigation and the complete patch for review.
  public func matching(_ query: String) -> Self? {
    guard !query.isEmpty else { return self }
    let matches = files.compactMap { file -> File? in
      if file.oldPath?.localizedCaseInsensitiveContains(query) == true
        || file.newPath?.localizedCaseInsensitiveContains(query) == true { return file }
      var result = file
      result.lines = file.lines.filter { line in
        line.kind != .fileHeader && line.raw.localizedCaseInsensitiveContains(query)
      }
      return result.lines.isEmpty ? nil : result
    }
    return matches.isEmpty ? nil : Self(root: root, patch: patch, files: matches)
  }

  private static let diffOptions = """
    --no-ext-diff --no-textconv --no-color --no-relative --src-prefix=a/ --dst-prefix=b/
    """

  public static func load(on connection: WorkspaceConnection, commit: WorkspaceGitCommit? = nil,
    contextLines: Int32 = .max
  ) async throws -> Self {
    let options = "\(diffOptions) --unified=\(max(0, contextLines))"
    guard let commit else {
      let git = """
        git rev-parse --show-toplevel &&
        printf '\\000' &&
        git -c core.quotePath=true --no-pager --no-optional-locks diff \(options)
        """
      return try parse(await WorkspaceCommandOutput.read(git, on: connection))
    }
    guard WorkspaceGitCommit.isObjectID(commit.id) else { throw WorkspaceFileError("Invalid Git commit ID.") }
    let data = try await WorkspaceCommandOutput.read("""
      git -c core.quotePath=true --no-pager show --format= --no-notes --no-show-signature \
        --root --diff-merges=first-parent --patch \(options) \(commit.id) --
      """, on: connection)
    return parsePatch(String(decoding: data, as: UTF8.self), root: "")
  }

  public static func parse(_ data: Data) throws -> Self {
    guard let separator = data.firstIndex(of: 0) else {
      throw WorkspaceFileError("The host returned an invalid Git diff.")
    }
    let root = String(decoding: data[..<separator], as: UTF8.self)
    guard root.hasSuffix("\n") else { throw WorkspaceFileError("The Git diff has no repository root.") }
    return parsePatch(String(decoding: data[(separator + 1)...], as: UTF8.self), root: String(root.dropLast()))
  }

  public static func parsePatch(_ patch: String, root: String = "") -> Self {
    var files: [File] = []
    var file = File(id: 0)
    var hunk: Hunk?
    let rows = patch.utf8.split(separator: 10, omittingEmptySubsequences: false)
    for (index, row) in rows.enumerated() {
      if index == rows.count - 1 && row.isEmpty { break }
      let raw = String(decoding: row, as: UTF8.self)
      if raw.hasPrefix("diff ") {
        if !file.lines.isEmpty { files.append(file) }
        file = File(id: index)
        hunk = nil
        let names = headerPaths(raw)
        file.oldPath = names?.0
        file.newPath = names?.1
        file.lines.append(Line(id: index, raw: raw, kind: .fileHeader))
      } else if let ranges = Hunk(raw) {
        hunk = ranges
        file.lines.append(Line(id: index, raw: raw, kind: .hunk))
      } else if let line = hunk?.read(index, raw) {
        file.lines.append(line)
      } else {
        if raw.hasPrefix("--- ") { file.oldPath = path(raw.dropFirst(4), prefix: "a/") }
        if raw.hasPrefix("+++ ") { file.newPath = path(raw.dropFirst(4), prefix: "b/") }
        if raw.hasPrefix("rename from ") || raw.hasPrefix("copy from ") {
          file.oldPath = path(raw.dropFirst(raw.hasPrefix("copy") ? 10 : 12))
        }
        if raw.hasPrefix("rename to ") || raw.hasPrefix("copy to ") {
          file.newPath = path(raw.dropFirst(raw.hasPrefix("copy") ? 8 : 10))
        }
        if raw.hasPrefix("deleted file mode ") { file.newPath = nil }
        if raw.hasPrefix("new file mode ") { file.oldPath = nil }
        file.lines.append(Line(id: index, raw: raw, kind: .metadata))
      }
    }
    if !file.lines.isEmpty { files.append(file) }
    for index in files.indices { files[index].highlightEdits() }
    return Self(root: root, patch: patch, files: files)
  }

  private struct Hunk {
    var old: Int
    var new: Int
    var remainingOld: Int
    var remainingNew: Int
    var parents: Int

    init?(_ header: String) {
      guard header.hasPrefix("@@") else { return nil }
      let fields = header.split(separator: " ")
      guard let marker = fields.first, marker.allSatisfy({ $0 == "@" }) else { return nil }
      parents = marker.count - 1
      guard parents > 0, fields.count >= parents + 3,
        fields[parents + 2] == marker, fields[1].first == "-", fields[parents + 1].first == "+",
        let old = Self.range(fields[1]), let new = Self.range(fields[parents + 1])
      else { return nil }
      (self.old, remainingOld) = old
      (self.new, remainingNew) = new
    }

    private static func range(_ field: Substring) -> (Int, Int)? {
      let parts = field.dropFirst().split(separator: ",")
      guard let first = parts.first.flatMap({ Int($0) }),
        let count = parts.count == 1 ? 1 : Int(parts[1]), first >= 0, count >= 0,
        first < Int.max - count else { return nil }
      return (first, count)
    }

    mutating func read(_ id: Int, _ raw: String) -> Line? {
      let columns = raw.prefix(parents)
      guard columns.count == parents,
        columns.allSatisfy({ $0 == " " || $0 == "+" || $0 == "-" })
      else { return nil }
      let kind: Line.Kind = columns.contains("-") ? .deletion
        : columns.contains("+") ? .addition : .context
      // In a combined diff, the first column describes the first parent.
      // Deletion rows are absent from the result; spaces in those rows
      // indicate absence from the corresponding parent, too.
      let hasOld = remainingOld > 0 && columns.first == (kind == .deletion ? "-" : " ")
      let hasNew = remainingNew > 0 && kind != .deletion
      guard hasOld || hasNew || (parents > 1 && kind == .deletion) else { return nil }
      let line = Line(id: id, raw: raw, kind: kind, code: String(raw.dropFirst(parents)),
        oldNumber: hasOld ? old : nil, newNumber: hasNew ? new : nil)
      if hasOld { old += 1; remainingOld -= 1 }
      if hasNew { new += 1; remainingNew -= 1 }
      return line
    }
  }

  private static func headerPaths(_ raw: String) -> (String?, String?)? {
    guard raw.hasPrefix("diff --git ") else {
      if raw.hasPrefix("diff --cc ") || raw.hasPrefix("diff --combined ") {
        let name = path(raw.dropFirst(raw.hasPrefix("diff --cc ") ? 10 : 16))
        return (name, name)
      }
      return nil
    }
    let header = raw.dropFirst(11)
    // Git leaves spaces unquoted. For same-path changes, try each separator
    // and match both names. Renames and copies also have explicit path lines.
    var rest = header
    while let boundary = rest.firstIndex(of: " ") {
      let lhs = path(header[..<boundary], prefix: "a/")
      let rhs = path(header[header.index(after: boundary)...], prefix: "b/")
      if let lhs, lhs == rhs { return (lhs, rhs) }
      rest = rest[rest.index(after: boundary)...]
    }
    return nil
  }

  private static func path(_ field: Substring, prefix: String = "") -> String? {
    var field = field
    // Git appends a tab delimiter to an unquoted filename containing spaces.
    if let tab = field.firstIndex(of: "\t") { field = field[..<tab] }
    let name: String
    if field.first == "\"" {
      guard field.count >= 2, field.last == "\"" else { return nil }
      var input = Array(field.dropFirst().dropLast().utf8)[...]
      var decoded: [UInt8] = []
      while let byte = input.popFirst() {
        guard byte == 92 else { decoded.append(byte); continue }
        guard let escape = input.popFirst() else { return nil }
        switch escape {
        case 34, 92: decoded.append(escape)
        case 97: decoded.append(7)
        case 98: decoded.append(8)
        case 116: decoded.append(9)
        case 110: decoded.append(10)
        case 118: decoded.append(11)
        case 102: decoded.append(12)
        case 114: decoded.append(13)
        case 48...51:
          guard let middle = input.popFirst(), let low = input.popFirst(),
            (48...55).contains(middle), (48...55).contains(low) else { return nil }
          decoded.append((escape - 48) * 64 + (middle - 48) * 8 + low - 48)
        default: return nil
        }
      }
      guard let text = String(bytes: decoded, encoding: .utf8) else { return nil }
      name = text
    } else {
      name = String(field)
    }
    guard name.hasPrefix(prefix) else { return nil }
    let relative = String(name.dropFirst(prefix.count))
    guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\0"),
      !relative.split(separator: "/").contains("..") else { return nil }
    return relative
  }
}

private extension WorkspaceChanges.File {
  // Compare before filtering so a search cannot pair unrelated lines.
  mutating func highlightEdits() {
    var index = 0
    while index < lines.count {
      guard lines[index].kind == .deletion else { index += 1; continue }
      let start = index
      while index < lines.count, lines[index].kind == .deletion { index += 1 }
      let middle = index
      if index < lines.count, lines[index].raw.hasPrefix("\\ ") { index += 1 }
      let added = index
      while index < lines.count, lines[index].kind == .addition { index += 1 }
      guard added < index else { continue }
      let old = start..<middle, new = added..<index
      // Keep paired rows aligned. For insertions or splits, match across the block.
      if old.count == new.count {
        for (a, b) in zip(old, new) { compare(a..<(a + 1), b..<(b + 1)) }
      } else {
        compare(old, new)
      }
    }
  }

  typealias Token = (row: Int, text: Substring)

  func tokens(_ rows: Range<Int>) -> [Token]? {
    var result: [Token] = []
    for row in rows {
      guard let code = lines[row].code, code.utf8.count <= 4096 else { return nil }
      var rest = code[...]
      while !rest.isEmpty {
        // Bound the worst-case cost of difference(from:) on generated code.
        guard result.count < 256 else { return nil }
        let start = rest.startIndex
        rest = rest.drop(while: \.isWhitespace)
        let word = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        rest = word.isEmpty ? rest.dropFirst() : rest[word.endIndex...]
        result.append((row, code[start..<rest.startIndex]))
      }
    }
    return result
  }

  mutating func compare(_ old: Range<Int>, _ new: Range<Int>) {
    guard let a = tokens(old), let b = tokens(new), !a.isEmpty, !b.isEmpty else { return }
    let diff = b.difference(from: a) { $0.text == $1.text }
    var removed = IndexSet(), inserted = IndexSet()
    for change in diff {
      switch change {
      case .remove(let i, _, _): removed.insert(i)
      case .insert(let i, _, _): inserted.insert(i)
      }
    }
    var i = 0, j = 0
    while i < a.count || j < b.count {
      let left = i, right = j
      while removed.contains(i) { i += 1 }
      while inserted.contains(j) { j += 1 }
      if i != left || j != right {
        mark(a[left..<i], against: b[right..<j])
        mark(b[right..<j], against: a[left..<i])
      }
      i += 1
      j += 1
    }
  }

  mutating func mark(_ edits: ArraySlice<Token>, against other: ArraySlice<Token>) {
    guard let first = edits.first, let last = edits.last, let code = lines[first.row].code else { return }
    if first.row != last.row {
      // Interior rows already have a full-line tint. Only the two edges can be partial.
      if first.text.startIndex != code.startIndex {
        lines[first.row].changedRanges.append(first.text.startIndex..<code.endIndex)
      }
      if let tail = lines[last.row].code, last.text.endIndex != tail.endIndex {
        lines[last.row].changedRanges.append(tail.startIndex..<last.text.endIndex)
      }
      return
    }
    var span = code[first.text.startIndex..<last.text.endIndex]
    if let left = other.first, let right = other.last, left.row == right.row,
      let opposite = lines[left.row].code {
      var match = opposite[left.text.startIndex..<right.text.endIndex]
      while !span.isEmpty && span.first == match.first { span.removeFirst(); match.removeFirst() }
      while !span.isEmpty && span.last == match.last { span.removeLast(); match.removeLast() }
    }
    if !span.isEmpty && span.utf8.count != code.utf8.count {
      lines[first.row].changedRanges.append(span.startIndex..<span.endIndex)
    }
  }
}

public enum WorkspaceUntrackedFiles {
  public static func load(on connection: WorkspaceConnection) async throws -> [String] {
    let data = try await WorkspaceCommandOutput.read(
      "git --no-pager --no-optional-locks ls-files --others --exclude-standard -z", on: connection)
    guard data.isEmpty || data.last == 0 else {
      throw WorkspaceFileError("The host returned an incomplete list of untracked files.")
    }
    return data.split(separator: 0).compactMap { String(bytes: $0, encoding: .utf8) }
  }
}

enum WorkspaceCommandOutput {
  static func read(_ command: String, on connection: WorkspaceConnection) async throws -> Data {
    if case .remote = connection { return try await readACP(command, on: connection) }
    let result = try await connection.run(command)
    guard !result.isError else { throw WorkspaceFileError(result.text) }
    return Data(result.text.utf8)
  }

  // ACP inline results are capped and normalize line endings and escape
  // sequences. Read one snapshot in byte ranges so large patches stay intact.
  private static func readACP(_ command: String, on connection: WorkspaceConnection) async throws -> Data {
    let setup = "file=\"${TMPDIR:-/tmp}/pmai-workspace-output-\(UUID().uuidString)\""
    let pageSize = 12_288
    do {
      let result = try await connection.run("""
        \(setup)
        (umask 077; set -C; (\(command)) > "$file") && wc -c < "$file" &&
        head -c \(pageSize) "$file" | base64
        """)
      guard !result.isError else { throw WorkspaceFileError(result.text) }
      let fields = result.text.split(separator: "\n", maxSplits: 1)
      guard let first = fields.first, let count = Int(first.trimmingCharacters(in: .whitespaces)),
        count >= 0 else { throw WorkspaceFileError("The host returned an invalid workspace response.") }
      if count == 0 {
        _ = try? await connection.run("\(setup)\nrm -f -- \"$file\"")
        return Data()
      }
      guard count <= 32 * 1024 * 1024 else { throw WorkspaceFileError("The workspace response exceeds 32 MB.") }
      guard fields.count == 2, var data = Data(base64Encoded: String(fields[1]), options: .ignoreUnknownCharacters),
        data.count == min(count, pageSize)
      else { throw WorkspaceFileError("The host shortened the workspace response.") }
      while data.count < count {
        try Task.checkCancellation()
        let offset = data.count / pageSize
        let result = try await connection.run("""
          \(setup)
          dd if="$file" bs=\(pageSize) skip=\(offset) count=1 2>/dev/null | base64
          """)
        guard !result.isError,
          let page = Data(base64Encoded: result.text, options: .ignoreUnknownCharacters),
          page.count == min(count - data.count, pageSize)
        else { throw WorkspaceFileError("The workspace download was interrupted.") }
        data.append(page)
      }
      _ = try? await connection.run("\(setup)\nrm -f -- \"$file\"")
      return data
    } catch {
      _ = await Task { try? await connection.run("\(setup)\nrm -f -- \"$file\"") }.value
      throw error
    }
  }
}
