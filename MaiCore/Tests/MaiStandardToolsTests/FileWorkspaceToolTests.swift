import Foundation
import Testing

@testable import MaiCore
@testable import MaiStandardTools

@Test("Files catalogs require an explicit opt-in for line-range edits",
  arguments: [false, true], [false, true])
func fileWorkspaceRangeEditingRequiresOptIn(writeEnabled: Bool, includeAdvancedTools: Bool) {
  let configuration = MaiFileWorkspaceConfiguration(
    rootURL: FileManager.default.temporaryDirectory, writeEnabled: writeEnabled)
  let defaults = MaiFileWorkspaceTool.makeTools(
    configuration: configuration, includeAdvancedTools: includeAdvancedTools)
  let names = Set(defaults.map(\.operation))
  #expect(!names.contains(.replaceRange))
  #expect(names.contains(.readRange) == includeAdvancedTools)
  #expect(names.contains(.patch) == (writeEnabled && includeAdvancedTools))
  #expect(names.contains(.setFunction) == (writeEnabled && includeAdvancedTools))
  #expect(names.contains(.zip) == writeEnabled)
  #expect(names.contains(.unzip) == writeEnabled)
  #expect(names.contains(.mkdir) == writeEnabled)
  #expect(names.contains(.delete) == writeEnabled)

  let optedIn = MaiFileWorkspaceTool.makeTools(
    configuration: configuration, includeAdvancedTools: includeAdvancedTools,
    includeLineRangeEdits: true)
  #expect(optedIn.contains { $0.operation == .replaceRange } == (writeEnabled && includeAdvancedTools))
}

@Test("The standard Files catalog exposes text and function edits without line-range edits")
func standardFilesCatalogPrefersMatchedEdits() async throws {
  let factory = MaiStandardToolFactory()
  let context = PluginFactoryContext(id: "standard")
  let tools = try await factory.makeTools(context: context)
  let group = try #require(
    try await factory.toolGroups(context: context).first { $0.id == "files" })
  for names in [Set(tools.map(\.definition.name)), group.toolNames] {
    #expect(names.contains("files_patch"))
    #expect(names.contains("files_set_function"))
    #expect(names.contains("files_read_range"))
    #expect(!names.contains("files_replace_range"))
  }
}

@Test("Files tools allow only explicitly approved external files and folders")
func fileWorkspaceToolsAllowApprovedExternalPaths() async throws {
  let base = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-files-approved-\(UUID().uuidString)", isDirectory: true)
  let root = base.appendingPathComponent("workspace", isDirectory: true)
  let external = base.appendingPathComponent("external", isDirectory: true)
  let exact = base.appendingPathComponent("exact.txt")
  let denied = base.appendingPathComponent("denied.txt")
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: base) }
  try Data("folder access".utf8).write(to: external.appendingPathComponent("inside.txt"))
  try Data("file access".utf8).write(to: exact)
  try Data("private".utf8).write(to: denied)

  let tools = MaiFileWorkspaceTool.makeTools(configuration: .init(
    rootURL: root, additionalAllowedURLs: [external, exact]))
  let read = tool(tools, .read)
  let folderFile = try await call(read, ["path": .string(external.appendingPathComponent("inside.txt").path)])
  #expect(fileReadBody(folderFile) == "folder access")
  let exactFile = try await call(read, ["path": .string(exact.path)])
  #expect(fileReadBody(exactFile) == "file access")
  let outside = try await call(read, ["path": .string(denied.path)])
  #expect(outside.isError)
  #expect(outside.text.contains("outside the configured workspace"))
}

@Test("Shared Files tools manage a root-scoped text workspace")
func fileWorkspaceToolsManageFiles() async throws {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-files-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }

  let configuration = MaiFileWorkspaceConfiguration(
    rootURL: root,
    displayName: "test-workspace")
  let tools = MaiFileWorkspaceTool.makeTools(configuration: configuration)
  #expect(Set(tools.map(\.definition.name)) ==
    Set(MaiFileWorkspaceTool.toolNames).subtracting(["files_replace_range"]))
  #expect(tool(tools, .delete).definition.annotations.approval == .dangerous)
  #expect(tool(tools, .delete).definition.annotations.destructive)

  let write = try await call(
    tool(tools, .write),
    ["path": .string("notes/todo.md"), "content": .string("one")])
  #expect(!write.isError)
  #expect(write.structuredContent?.objectValue?["bytes"] == .integer(3))

  _ = try await call(
    tool(tools, .write),
    [
      "path": .string("notes/todo.md"),
      "content": .string("\ntwo"),
      "mode": .string("append"),
    ])
  let read = try await call(tool(tools, .read), ["path": .string("notes/todo.md")])
  #expect(fileReadBody(read) == "one\ntwo")
  #expect(read.structuredContent?.objectValue?["truncated"] == .bool(false))

  // JSON stays raw: a model editing a config file wants the bytes it will patch.
  _ = try await call(
    tool(tools, .write),
    ["path": .string("record.json"), "content": .string("{\"name\":\"Mai\"}")])
  let json = try await call(tool(tools, .read), ["path": .string("record.json")])
  #expect(fileReadBody(json) == "{\"name\":\"Mai\"}")

  // Word and PDF files are converted by the same read tool.
  let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
  try FileManager.default.copyItem(
    at: fixtures.appendingPathComponent("sample.docx"),
    to: root.appendingPathComponent("sample.docx"))
  let document = try await call(
    tool(tools, .read), ["path": .string("sample.docx"), "max_bytes": .integer(40)])
  #expect(document.text.contains("Fixture Report"))
  #expect(document.structuredContent?.objectValue?["truncated"] == .bool(true))
  #expect(document.structuredContent?.objectValue?["conversion"] != nil)

  let listing = try await call(tool(tools, .list), ["path": .string("notes")])
  let entries = listing.structuredContent?.objectValue?["entries"]?.arrayValue
  #expect(entries?.first?.objectValue?["path"] == .string("notes/todo.md"))

  let found = try await call(tool(tools, .find), ["query": .string("tdmd")])
  #expect(
    found.structuredContent?.objectValue?["matches"]?.arrayValue?.first?.objectValue?["path"]
      == .string("notes/todo.md"))
  let grepped = try await call(tool(tools, .grep), ["query": .string("two")])
  let grepMatch = grepped.structuredContent?.objectValue?["matches"]?.arrayValue?.first
  #expect(grepMatch?.objectValue?["path"] == .string("notes/todo.md"))
  #expect(grepMatch?.objectValue?["line"] == .integer(2))

  let greppedFile = try await call(
    tool(tools, .grep),
    ["path": .string("notes/todo.md"), "query": .string("one")])
  let fileMatches = greppedFile.structuredContent?.objectValue?["matches"]?.arrayValue
  #expect(fileMatches?.count == 1)
  #expect(fileMatches?.first?.objectValue?["path"] == .string("notes/todo.md"))
  #expect(fileMatches?.first?.objectValue?["line"] == .integer(1))
  #expect(greppedFile.structuredContent?.objectValue?["scannedFiles"] == .integer(1))

  // Regex queries must have their backslashes doubled in the JSON call so one
  // survives JSON decoding and reaches NSRegularExpression. A pattern that
  // arrives with a bare metacharacter (e.g. the user wrote "\\*" in chat,
  // which decodes to "*") gets a helpful error instead of a raw regex error.
  _ = try await call(
    tool(tools, .write),
    [
      "path": .string("main.c"),
      "content": .string("int main(int argc, char *argv[]) { return 0; }\n"),
    ])
  let regexGrep = try await call(
    tool(tools, .grep),
    [
      "path": .string("main.c"), "regex": .bool(true),
      "query": .string("char \\*argv\\[\\]"),
    ])
  #expect(regexGrep.text.contains("main.c:1:"))
  let badRegexGrep = try await call(
    tool(tools, .grep),
    [
      "path": .string("main.c"), "regex": .bool(true),
      // After JSON decoding this becomes "char *argv[]", which is invalid regex.
      "query": .string("char *argv[]"),
    ])
  #expect(badRegexGrep.isError)
  #expect(badRegexGrep.text.contains("backslashes must be doubled"))

  let regexPatch = try await call(
    tool(tools, .patch),
    [
      "path": .string("main.c"), "regex": .bool(true),
      "find": .string("char \\*argv\\[\\]"),
      "replace": .string("char **args"),
    ])
  #expect(regexPatch.text.contains("Patched 1 match"))
  let badRegexPatch = try await call(
    tool(tools, .patch),
    [
      "path": .string("main.c"), "regex": .bool(true),
      // After JSON decoding this becomes "char *argv[]", which is invalid regex.
      "find": .string("char *argv[]"),
      "replace": .string("char **args"),
    ])
  #expect(badRegexPatch.isError)
  #expect(badRegexPatch.text.contains("backslashes must be doubled"))

  _ = try await call(
    tool(tools, .rename),
    ["path": .string("notes/todo.md"), "new_path": .string("notes/done.md")])
  #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("notes/done.md").path))

  _ = try await call(tool(tools, .delete), ["path": .string("notes/done.md")])
  #expect(
    !FileManager.default.fileExists(atPath: root.appendingPathComponent("notes/done.md").path))
}

@Test("Files search covers source paths and offers only the arguments a model needs")
func fileWorkspaceSearchUsesCodingFriendlyDefaults() async throws {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-files-search-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(
    at: root.appendingPathComponent("Sources/Nested"), withIntermediateDirectories: true)
  try FileManager.default.createDirectory(
    at: root.appendingPathComponent("node_modules/package"), withIntermediateDirectories: true)
  try FileManager.default.createDirectory(
    at: root.appendingPathComponent("build"), withIntermediateDirectories: true)
  try FileManager.default.createDirectory(
    at: root.appendingPathComponent(".cache"), withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }

  for path in [
    "Sources/Needle.swift", "Sources/Nested/Needle.swift",
    "node_modules/package/Needle.swift", "build/Needle.swift", ".cache/Needle.swift",
  ] {
    try Data("needle\n".utf8).write(to: root.appendingPathComponent(path))
  }

  let tools = MaiFileWorkspaceTool.makeTools(
    configuration: MaiFileWorkspaceConfiguration(rootURL: root))
  let find = tool(tools, .find)
  let grep = tool(tools, .grep)
  // Only the arguments a model needs are offered; the rest are fixed defaults.
  #expect(Set(find.definition.parameters.map(\.name)) == ["query", "filter", "path"])

  let normal = try await call(find, ["query": .string("Needle.swift")])
  let normalPaths = Set(
    normal.structuredContent?.objectValue?["matches"]?.arrayValue?.compactMap {
      $0.objectValue?["path"]?.stringValue
    } ?? [])
  #expect(normalPaths.contains("Sources/Needle.swift"))
  #expect(normalPaths.contains("Sources/Nested/Needle.swift"))
  #expect(!normalPaths.contains("node_modules/package/Needle.swift"))
  #expect(!normalPaths.contains("build/Needle.swift"))
  #expect(!normalPaths.contains(".cache/Needle.swift"))
  #expect(
    normal.structuredContent?.objectValue?["searchMethod"] == .string("filtered-filesystem"))

  let filtered = try await call(find, [
    "query": .string("Needle.swift"), "filter": .string("nested"),
  ])
  #expect(filtered.text == "Sources/Nested/Needle.swift")
  #expect(filtered.structuredContent?.objectValue?["filter"] == .string("nested"))
  let filterOnly = try await call(find, ["filter": .string("NEEDLE")])
  let filterOnlyPaths = filterOnly.structuredContent?.objectValue?["matches"]?.arrayValue?
    .compactMap { $0.objectValue?["path"]?.stringValue } ?? []
  #expect(Set(filterOnlyPaths) == ["Sources/Needle.swift", "Sources/Nested/Needle.swift"])
  #expect(filterOnlyPaths.allSatisfy { $0.localizedCaseInsensitiveContains("NEEDLE") })
  let noFilteredMatch = try await call(find, ["filter": .string("absent")])
  #expect(noFilteredMatch.text.contains("filter 'absent'"))
  #expect(noFilteredMatch.structuredContent?.objectValue?["matches"] == .array([]))

  let normalGrep = try await call(grep, ["query": .string("needle")])
  #expect(normalGrep.structuredContent?.objectValue?["scannedFiles"] == .integer(2))
  let literalAlternatives = try await call(grep, ["query": .string("needle|other")])
  #expect(literalAlternatives.structuredContent?.objectValue?["matches"] == .array([]))
  #expect(literalAlternatives.text.contains("literal text"))
  #expect(literalAlternatives.text.contains("regex=true"))
  let alternatives = try await call(grep, [
    "query": .string("needle|other"), "regex": .bool(true),
  ])
  let alternativePaths = Set(
    alternatives.structuredContent?.objectValue?["matches"]?.arrayValue?.compactMap {
      $0.objectValue?["path"]?.stringValue
    } ?? [])
  #expect(alternativePaths == ["Sources/Needle.swift", "Sources/Nested/Needle.swift"])

  // A search that stops at the match limit says so in the text the model reads.
  try Data(String(repeating: "needle here\n", count: 150).utf8)
    .write(to: root.appendingPathComponent("Sources/Many.swift"))
  let capped = try await call(grep, ["query": .string("needle")])
  #expect(capped.text.contains("100 matching lines; more may exist."))
  #expect(capped.structuredContent?.objectValue?["truncated"] == .bool(true))
}

@Test("Files find reports incomplete searches in its text, including empty results",
  arguments: [101, 10_001])
func fileWorkspaceFindReportsTruncation(entryCount: Int) async throws {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-find-limits-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  for index in 0..<entryCount {
    try Data("report\n".utf8).write(to: root.appendingPathComponent("report-\(index).md"))
  }
  let tools = MaiFileWorkspaceTool.makeTools(configuration: .init(rootURL: root))
  let find = tool(tools, .find)
  let matches = try await call(find, ["query": .string("*.md")])
  #expect(!matches.isError)
  #expect(matches.structuredContent?.objectValue?["truncated"] == .bool(true))
  if entryCount > 10_000 {
    #expect(matches.text.contains("Search incomplete: stopped after 10000 entries"))
    let missing = try await call(find, ["query": .string("absent.txt")])
    #expect(missing.structuredContent?.objectValue?["matches"] == .array([]))
    #expect(missing.structuredContent?.objectValue?["truncated"] == .bool(true))
    #expect(missing.text.contains("No matches found in the scanned portion."))
    #expect(missing.text.contains("Search incomplete:"))
    #expect(!missing.text.contains("No files matched"))
    let grep = try await call(tool(tools, .grep), ["query": .string("absent")])
    #expect(grep.structuredContent?.objectValue?["matches"] == .array([]))
    #expect(grep.structuredContent?.objectValue?["truncated"] == .bool(true))
    #expect(grep.text.contains("Search incomplete:"))
    #expect(grep.text.contains("0 matching lines"))
    #expect(!grep.text.contains("100 matching lines"))
  } else {
    #expect(matches.text.contains("Truncated: showing 100 of 101 matches"))
    let missing = try await call(find, ["query": .string("absent.txt")])
    #expect(missing.structuredContent?.objectValue?["truncated"] == .bool(false))
    #expect(missing.text.contains("No files matched"))
    #expect(!missing.text.contains("Search incomplete:"))
  }
  // A known path remains directly readable even when discovery is truncated.
  let read = try await call(tool(tools, .read), ["path": .string("report-0.md")])
  #expect(!read.isError)
  #expect(read.text.contains("report"))
}

@Test("Files grep preserves line numbers, Unicode matching, and trailing empty lines",
  arguments: [
    ("needle", false, [2, 4]),
    ("Needle", false, []),
    ("café", false, [5, 6]),
    ("^$", true, [1, 3, 7]),
    ("^needle$", true, [2, 4]),
    ("needle\nNEEDLE", false, []),
  ])
func fileWorkspaceGrepLineMatching(query: String, regex: Bool, lines: [Int]) async throws {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-files-grep-lines-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  try Data("\nneedle\n\nNEEDLE\ncafé\nCAFE\u{301}\n".utf8)
    .write(to: root.appendingPathComponent("sample.txt"))
  let grep = MaiFileWorkspaceTool(operation: .grep, configuration: .init(rootURL: root))
  let output = try await call(grep, [
    "path": .string("sample.txt"), "query": .string(query), "regex": .bool(regex),
  ])
  #expect(!output.isError)
  let matches = try #require(output.structuredContent?.objectValue?["matches"]?.arrayValue)
  #expect(matches.compactMap { $0.objectValue?["line"]?.intValue } == lines)
}

@Test("Files grep clips long matching lines at 500 characters")
func fileWorkspaceGrepClipsLongLines() async throws {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-files-grep-long-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let line = "needle " + String(repeating: "👩🏽‍💻", count: 10_000)
  try Data(line.utf8).write(to: root.appendingPathComponent("sample.txt"))
  let grep = MaiFileWorkspaceTool(operation: .grep, configuration: .init(rootURL: root))
  let output = try await call(grep, ["path": .string("sample.txt"), "query": .string("needle")])
  let matches = try #require(output.structuredContent?.objectValue?["matches"]?.arrayValue)
  #expect(matches.count == 1)
  #expect(matches.first?.objectValue?["text"] == .string(String(line.prefix(500)) + "…"))
}

#if os(macOS) || os(Linux)
  @Test("Files search includes tracked and new non-ignored Git files")
  func fileWorkspaceSearchUsesGitIgnoreRules() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let git = try? MaiHostProcess.resolve("git", environment: environment) else { return }
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("mai-files-git-\(UUID().uuidString)", isDirectory: true)
    for directory in ["Sources", "Drafts", "scratch"] {
      try FileManager.default.createDirectory(
        at: root.appendingPathComponent(directory), withIntermediateDirectories: true)
    }
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("scratch/\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
    try Data("tracked\n".utf8).write(
      to: root.appendingPathComponent("Sources/TrackedNeedle.swift"))
    try Data("new\n".utf8).write(
      to: root.appendingPathComponent("Drafts/UntrackedNeedle.swift"))
    try Data("ignored\n".utf8).write(
      to: root.appendingPathComponent("scratch/IgnoredNeedle.swift"))
    try runProcess(git, arguments: ["init", "-q"], at: root, environment: environment)
    try runProcess(
      git, arguments: ["add", ".gitignore", "Sources/TrackedNeedle.swift"], at: root,
      environment: environment)

    let find = MaiFileWorkspaceTool(
      operation: .find, configuration: MaiFileWorkspaceConfiguration(rootURL: root))
    let result = try await call(find, ["query": .string("Needle.swift")])
    let paths = Set(
      result.structuredContent?.objectValue?["matches"]?.arrayValue?.compactMap {
        $0.objectValue?["path"]?.stringValue
      } ?? [])
    #expect(paths.contains("Sources/TrackedNeedle.swift"))
    #expect(paths.contains("Drafts/UntrackedNeedle.swift"))
    #expect(!paths.contains("scratch/IgnoredNeedle.swift"))
    #expect(result.structuredContent?.objectValue?["searchMethod"] == .string("git"))

    // A workspace rooted in a folder the repository ignores is not empty to
    // the model: git lists nothing there, so the filtered walk takes over.
    let ignoredRoot = root.appendingPathComponent("scratch")
    let grep = MaiFileWorkspaceTool(
      operation: .grep, configuration: MaiFileWorkspaceConfiguration(rootURL: ignoredRoot))
    let inside = try await call(grep, ["query": .string("ignored")])
    #expect(inside.text.contains("IgnoredNeedle.swift:1: ignored"))
    #expect(
      inside.structuredContent?.objectValue?["searchMethod"] == .string("filtered-filesystem"))
  }

  @Test("Files search includes tracked and new non-ignored Mercurial files")
  func fileWorkspaceSearchUsesMercurialIgnoreRules() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let hg = try? MaiHostProcess.resolve("hg", environment: environment) else { return }
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("mai-files-hg-\(UUID().uuidString)", isDirectory: true)
    for directory in ["Sources", "Drafts", "scratch"] {
      try FileManager.default.createDirectory(
        at: root.appendingPathComponent(directory), withIntermediateDirectories: true)
    }
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("syntax: glob\nscratch/**\n".utf8).write(to: root.appendingPathComponent(".hgignore"))
    try Data("tracked\n".utf8).write(
      to: root.appendingPathComponent("Sources/TrackedNeedle.swift"))
    try Data("new\n".utf8).write(
      to: root.appendingPathComponent("Drafts/UntrackedNeedle.swift"))
    try Data("ignored\n".utf8).write(
      to: root.appendingPathComponent("scratch/IgnoredNeedle.swift"))
    try runProcess(hg, arguments: ["init"], at: root, environment: environment)
    try runProcess(
      hg, arguments: ["add", ".hgignore", "Sources/TrackedNeedle.swift"], at: root,
      environment: environment)

    let find = MaiFileWorkspaceTool(
      operation: .find, configuration: MaiFileWorkspaceConfiguration(rootURL: root))
    let result = try await call(find, ["query": .string("Needle.swift")])
    let paths = Set(
      result.structuredContent?.objectValue?["matches"]?.arrayValue?.compactMap {
        $0.objectValue?["path"]?.stringValue
      } ?? [])
    #expect(paths.contains("Sources/TrackedNeedle.swift"))
    #expect(paths.contains("Drafts/UntrackedNeedle.swift"))
    #expect(!paths.contains("scratch/IgnoredNeedle.swift"))
    #expect(result.structuredContent?.objectValue?["searchMethod"] == .string("mercurial"))
  }

  private func runProcess(
    _ executable: (executable: URL, arguments: [String]),
    arguments: [String],
    at directory: URL,
    environment: [String: String]
  ) throws {
    let process = Process()
    process.executableURL = executable.executable
    process.arguments = executable.arguments + arguments
    process.currentDirectoryURL = directory
    process.environment = environment
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw NSError(
        domain: "FileWorkspaceToolTests", code: Int(process.terminationStatus))
    }
  }
#endif

@Test("Shared Files tools index, read, and replace source line ranges")
func fileWorkspaceToolsSupportAdvancedSourceNavigation() async throws {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-files-advanced-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }

  let tools = MaiFileWorkspaceTool.makeTools(
    configuration: MaiFileWorkspaceConfiguration(rootURL: root, displayName: "test-workspace"),
    includeLineRangeEdits: true)
  _ = try await call(
    tool(tools, .write),
    [
      "path": .string("example.swift"),
      "content": .string("struct Greeter {\n  func hello() {}\n}\n"),
    ])

  let index = try await call(tool(tools, .readIndex), ["path": .string("example.swift")])
  #expect(index.text.contains("1: struct Greeter"))
  #expect(index.text.contains("2: hello"))

  let range = try await call(
    tool(tools, .readRange),
    ["path": .string("example.swift"), "start_line": .integer(2), "end_line": .integer(2)])
  #expect(range.text.contains("2:   func hello() {}"))

  // A range passed to files_read must not silently return the whole file,
  // including when the runtime supplies its usual byte-output suggestion.
  for limit in [nil, 1024] as [Int?] {
    let rangedRead = try await call(tool(tools, .read), [
      "path": .string("example.swift"), "start_line": .integer(2), "end_line": .integer(2),
    ], suggestedOutputBytes: limit)
    #expect(!rangedRead.isError)
    #expect(rangedRead.text == range.text)
  }
  for paging in ["offset", "max_bytes"] {
    let mixed = try await call(tool(tools, .read), [
      "path": .string("example.swift"), "start_line": .integer(2), paging: .integer(10),
    ])
    #expect(mixed.isError)
  }

  for start in [Int.max, Int.min, 0] {
    let invalid = try await call(tool(tools, .readRange), [
      "path": .string("example.swift"), "start_line": .integer(start),
    ])
    #expect(invalid.isError)
  }
  let last = try await call(tool(tools, .readRange), [
    "path": .string("example.swift"), "start_line": .integer(3), "end_line": .integer(Int.max),
  ])
  #expect(!last.isError)
  #expect(last.text.contains("3: }"))

  let replaced = try await call(
    tool(tools, .replaceRange),
    [
      "path": .string("example.swift"), "start_line": .integer(2), "end_line": .integer(2),
      "content": .string("  func goodbye() {}"),
    ])
  #expect(replaced.text.contains("--- a/example.swift"))
  #expect(replaced.text.contains("-  func hello() {}"))
  #expect(replaced.text.contains("+  func goodbye() {}"))
  let read = try await call(tool(tools, .read), ["path": .string("example.swift")])
  #expect(read.text.contains("goodbye"))

  let patchedResult = try await call(
    tool(tools, .patch),
    [
      "path": .string("example.swift"), "find": .string("func\\s+goodbye"),
      "replace": .string("func farewell"), "regex": .bool(true),
    ])
  #expect(patchedResult.text.contains("-  func goodbye() {}"))
  #expect(patchedResult.text.contains("+  func farewell() {}"))
  let patched = try await call(tool(tools, .read), ["path": .string("example.swift")])
  #expect(patched.text.contains("farewell"))
}

@Test("Files function tools locate large HolyC sources and replace one body safely")
func fileWorkspaceFunctionToolsSupportHolyC() async throws {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-functions-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }

  let filler = String(repeating: "// filler outside the normal read window\n", count: 4_000)
  let source =
    filler + """
      U0 print_gvars(I64 count)
      {
        for (I64 i = 0; i < count; i++) {
          Print("{still text}");
        }
      }

      U0 untouched()
      {
        Print("same");
      }
      """
  try Data(source.utf8).write(to: root.appendingPathComponent("debug.HC"))
  let tools = MaiFileWorkspaceTool.makeTools(
    configuration: MaiFileWorkspaceConfiguration(rootURL: root, displayName: "test-workspace"))

  let get = try await call(
    tool(tools, .getFunction),
    ["path": .string("debug.HC"), "name": .string("print_gvars")])
  #expect(!get.isError)
  #expect(get.text.contains("U0 print_gvars(I64 count)"))
  #expect(get.structuredContent?.objectValue?["byteOffset"]?.intValue ?? 0 > 120_000)
  #expect(get.structuredContent?.objectValue?["bodyByteSize"]?.intValue ?? 0 > 0)
  let revision = try #require(
    get.structuredContent?.objectValue?["revision"]?.stringValue)
  let untouchedGet = try await call(
    tool(tools, .getFunction),
    ["path": .string("debug.HC"), "name": .string("untouched")])
  let untouchedRevision = try #require(
    untouchedGet.structuredContent?.objectValue?["revision"]?.stringValue)

  let set = try await call(
    tool(tools, .setFunction),
    [
      "path": .string("debug.HC"),
      "name": .string("print_gvars"),
      "body": .string("\n  Print(\"updated\");\n"),
      "revision": .string(revision),
    ])
  #expect(!set.isError)
  #expect(set.text.contains("--- a/debug.HC"))
  #expect(set.text.contains("-  for (I64 i = 0; i < count; i++) {"))
  #expect(set.text.contains("+  Print(\"updated\");"))
  let updated = try String(contentsOf: root.appendingPathComponent("debug.HC"), encoding: .utf8)
  #expect(updated.contains("Print(\"updated\");"))
  #expect(updated.contains("U0 untouched()\n{\n  Print(\"same\");\n}"))

  // This revision was read before the first update. A separate function edit
  // still succeeds and starts from the latest complete file contents.
  let parallelSet = try await call(
    tool(tools, .setFunction),
    [
      "path": .string("debug.HC"),
      "name": .string("untouched"),
      "body": .string("\n  Print(\"also updated\");\n"),
      "revision": .string(untouchedRevision),
    ])
  #expect(!parallelSet.isError)
  let parallelUpdated = try String(
    contentsOf: root.appendingPathComponent("debug.HC"), encoding: .utf8)
  #expect(parallelUpdated.contains("Print(\"updated\");"))
  #expect(parallelUpdated.contains("Print(\"also updated\");"))

  let stale = try await call(
    tool(tools, .setFunction),
    [
      "path": .string("debug.HC"),
      "name": .string("print_gvars"),
      "body": .string("\n  Print(\"stale\");\n"),
      "revision": .string(revision),
    ])
  #expect(stale.isError)
  #expect(stale.text.contains("changed since it was read"))
}

@Test("Files function tools understand indentation-delimited Python functions")
func fileWorkspaceFunctionToolsSupportPython() async throws {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-python-functions-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let source = """
    def greet(name):
        if name:
            return f"hi {name}"
        return "hi"

    def untouched():
        return 1
    """
  try Data(source.utf8).write(to: root.appendingPathComponent("hello.py"))
  let tools = MaiFileWorkspaceTool.makeTools(
    configuration: MaiFileWorkspaceConfiguration(rootURL: root))

  let get = try await call(
    tool(tools, .getFunction),
    ["path": .string("hello.py"), "name": .string("greet")])
  #expect(!get.isError)
  #expect(get.structuredContent?.objectValue?["startLine"] == .integer(1))
  #expect(get.structuredContent?.objectValue?["endLine"] == .integer(5))
  #expect(get.text.contains("return f\"hi {name}\""))
  #expect(!get.text.contains("def untouched"))

  let wrongLine = try await call(tool(tools, .getFunction), [
    "path": .string("hello.py"), "name": .string("greet"), "line": .integer(300),
  ])
  #expect(!wrongLine.isError && wrongLine.text == get.text)
  let revision = try #require(get.structuredContent?.objectValue?["revision"])
  let rejected = try await call(tool(tools, .setFunction), [
    "path": .string("hello.py"), "name": .string("greet"), "line": .integer(300),
    "body": .string("    return 0\n"), "revision": revision,
  ])
  #expect(rejected.isError)
  let url = root.appendingPathComponent("hello.py")
  #expect(try String(contentsOf: url, encoding: .utf8) == source)

  try Data("def greet():\n    return 1\n\ndef greet():\n    return 2\n".utf8).write(to: url)
  let ambiguous = try await call(tool(tools, .getFunction), [
    "path": .string("hello.py"), "name": .string("greet"), "line": .integer(300),
  ])
  #expect(ambiguous.isError && ambiguous.text.contains("1, 4"))
  let disambiguated = try await call(tool(tools, .getFunction), [
    "path": .string("hello.py"), "name": .string("greet"), "line": .integer(4),
  ])
  #expect(!disambiguated.isError && disambiguated.text.contains("return 2"))
}

@Test("Shared Files tools reject traversal and symlink escapes")
func fileWorkspaceToolsStayInsideRoot() async throws {
  let base = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-files-boundary-\(UUID().uuidString)", isDirectory: true)
  let root = base.appendingPathComponent("root", isDirectory: true)
  let outside = base.appendingPathComponent("outside", isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
  try Data("private".utf8).write(to: outside.appendingPathComponent("secret.txt"))
  try FileManager.default.createSymbolicLink(
    at: root.appendingPathComponent("escape"),
    withDestinationURL: outside)
  defer { try? FileManager.default.removeItem(at: base) }

  let tools = MaiFileWorkspaceTool.makeTools(
    configuration: MaiFileWorkspaceConfiguration(rootURL: root))
  let traversal = try await call(
    tool(tools, .write),
    ["path": .string("../outside/new.txt"), "content": .string("no")])
  #expect(traversal.isError)
  #expect(traversal.text.contains("outside the configured workspace"))
  #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("new.txt").path))

  let symlink = try await call(
    tool(tools, .read),
    ["path": .string("escape/secret.txt")])
  #expect(symlink.isError)
  #expect(symlink.text.contains("outside the configured workspace"))

  let grep = try await call(tool(tools, .grep), ["query": .string("private")])
  #expect(grep.text == "No matching lines.")
}

@Test("Files group can expose a read-only workspace")
func fileWorkspaceCanDisableChanges() async throws {
  let root = FileManager.default.temporaryDirectory
  let context = PluginFactoryContext(
    id: "standard",
    options: [
      "filesRoot": .string(root.path),
      "filesWriteEnabled": .bool(false),
    ])
  let factory = MaiStandardToolFactory()
  let tools = try await factory.makeTools(context: context)
  let names = Set(tools.map(\.definition.name))
  #expect(names.contains(MaiFileWorkspaceTool.Operation.list.rawValue))
  #expect(names.contains(MaiFileWorkspaceTool.Operation.read.rawValue))
  #expect(names.contains(MaiFileWorkspaceTool.Operation.getFunction.rawValue))
  #expect(!names.contains(MaiFileWorkspaceTool.Operation.write.rawValue))
  #expect(!names.contains(MaiFileWorkspaceTool.Operation.setFunction.rawValue))
  #expect(!names.contains(MaiFileWorkspaceTool.Operation.rename.rawValue))
  #expect(!names.contains(MaiFileWorkspaceTool.Operation.delete.rawValue))

  let group = try #require(
    try await factory.toolGroups(context: context).first { $0.id == "files" })
  #expect(group.toolNames.contains(MaiFileWorkspaceTool.Operation.read.rawValue))
  #expect(!group.toolNames.contains(MaiFileWorkspaceTool.Operation.write.rawValue))
  #expect(group.options.contains { $0.id == "filesWriteEnabled" })
}

@Test("Files tools propagate task cancellation")
func fileWorkspaceToolsPropagateCancellation() async throws {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-files-cancel-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let grep = MaiFileWorkspaceTool(
    operation: .grep,
    configuration: MaiFileWorkspaceConfiguration(rootURL: root))
  let (stream, continuation) = AsyncStream<Void>.makeStream()
  let task = Task {
    for await _ in stream { break }
    return try await call(grep, ["query": .string("needle")])
  }

  task.cancel()
  continuation.yield()
  continuation.finish()
  do {
    _ = try await task.value
    Issue.record("Expected files_grep to propagate cancellation")
  } catch is CancellationError {
    // Expected: the runtime can return to the REPL instead of treating cancellation as tool output.
  }
}

private func tool(
  _ tools: [MaiFileWorkspaceTool],
  _ operation: MaiFileWorkspaceTool.Operation
) -> MaiFileWorkspaceTool {
  tools.first { $0.operation == operation }!
}

private func call(
  _ tool: MaiFileWorkspaceTool,
  _ arguments: [String: JSONValue],
  suggestedOutputBytes: Int? = nil
) async throws -> ToolOutput {
  try await tool.call(
    arguments: .object(arguments),
    context: ToolExecutionContext(
      run: AgentEventContext(
        runID: UUID(),
        parentRunID: nil,
        agentID: "files-test",
        depth: 0),
      modelTurn: 1, suggestedOutputBytes: suggestedOutputBytes))
}

@Test("Shared Files tools require overwrite to replace an existing file")
func fileWorkspaceWriteRequiresOverwrite() async throws {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-files-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }

  let tools = MaiFileWorkspaceTool.makeTools(
    configuration: MaiFileWorkspaceConfiguration(rootURL: root, displayName: "test-workspace"))
  let write = tool(tools, .write)
  #expect(write.definition.parameters.contains { $0.name == "mode" })

  let created = try await call(write, ["path": .string("main.c"), "content": .string("int a;\n")])
  #expect(!created.isError)

  let refused = try await call(write, ["path": .string("main.c"), "content": .string("int b;\n")])
  #expect(refused.isError)
  #expect(refused.text.contains("files_patch"))
  #expect(refused.text.contains("mode"))
  let unchanged = try await call(tool(tools, .read), ["path": .string("main.c")])
  #expect(fileReadBody(unchanged) == "int a;\n")

  let appended = try await call(
    write,
    ["path": .string("main.c"), "content": .string("int c;\n"), "mode": .string("append")])
  #expect(!appended.isError)

  let replaced = try await call(
    write,
    ["path": .string("main.c"), "content": .string("int b;\n"), "mode": .string("overwrite")])
  #expect(!replaced.isError)
  let read = try await call(tool(tools, .read), ["path": .string("main.c")])
  #expect(fileReadBody(read) == "int b;\n")

  try Data().write(to: root.appendingPathComponent("empty.txt"))
  let filledEmpty = try await call(
    write,
    ["path": .string("empty.txt"), "content": .string("now full"), "mode": .string("overwrite")])
  #expect(!filledEmpty.isError)
}

@Test(
  "Globs follow shell rules: * within a folder, ** across folders, classes, alternatives, smart case"
)
func globSemantics() throws {
  let star = try #require(MaiGlob("*.c"))
  #expect(star.matches("a.c") && star.matches("src/deep/a.c") && !star.matches("a.h"))
  #expect(!star.matchesPath)
  let path = try #require(MaiGlob("src/*.c"))
  #expect(path.matchesPath)
  #expect(path.matches("src/a.c") && !path.matches("src/sub/a.c") && !path.matches("a.c"))
  let deep = try #require(MaiGlob("src/**/*.c"))
  #expect(deep.matches("src/a.c") && deep.matches("src/x/y/a.c") && !deep.matches("lib/a.c"))
  let any = try #require(MaiGlob("**/*.md"))
  #expect(any.matches("README.md") && any.matches("docs/x/README.md"))
  let below = try #require(MaiGlob("src/**"))
  #expect(below.matches("src/a.c") && below.matches("src/x/a.c") && !below.matches("lib/a.c"))
  let cls = try #require(MaiGlob("[!m]*.c"))
  #expect(cls.matches("a.c") && !cls.matches("main.c"))
  let alt = try #require(MaiGlob("*.{c,h}"))
  #expect(alt.matches("a.h") && alt.matches("a.c") && !alt.matches("a.m"))
  #expect(try #require(MaiGlob("?ain.c")).matches("main.c"))
  #expect(try #require(MaiGlob("./*.c")).matches("./a.c"))
  #expect(try #require(MaiGlob("*.c")).matches("A.C"))
  #expect(!(try #require(MaiGlob("*.C")).matches("a.c")))
  #expect(try #require(MaiGlob("a+b.c")).matches("a+b.c"))
  #expect(MaiGlob.isPattern("src/*.c"))
  #expect(!MaiGlob.isPattern("Parser.swift"))
  #expect(MaiGlob.splitPath("src/lib/*.c")?.directory == "src/lib")
  #expect(MaiGlob.splitPath("src/lib/*.c")?.pattern == "*.c")
  #expect(MaiGlob.splitPath("src/**/x/*.c")?.pattern == "**/x/*.c")
  #expect(MaiGlob.splitPath("*.c")?.directory == "")
  #expect(MaiGlob.splitPath("plain/name") == nil)

  #if os(Windows)
  let native = try #require(MaiGlob(#".\src\*.c"#))
  #expect(native.matches("src/a.c") && native.matches(#".\src\a.c"#))
  #expect(!native.matches(#"src\sub\a.c"#) && !native.matches("a.c"))
  #expect(try #require(MaiGlob(#"src\**\*.{c,h}"#)).matches(#"src\x\y\a.h"#))
  #expect(star.matches(#"src\deep\a.c"#))
  #expect(MaiGlob.splitPath(#"src\lib\*.c"#)?.directory == "src/lib")
  #expect(MaiGlob.splitPath(#"src\**\x\*.c"#)?.pattern == "**/x/*.c")
  #expect(MaiGlob.splitPath(#"C:\*.c"#)?.directory == "C:/")
  #expect(MaiGlob.splitPath(#"\\server\share\*.c"#)?.directory == "//server/share")
  #else
  let literal = try #require(MaiGlob(#"a\*.c"#))
  #expect(literal.matches("a*.c") && !literal.matches("abc.c"))
  #endif
}

private var globPathSeparators: [String] {
  #if os(Windows)
  ["/", "\\"]
  #else
  ["/"]
  #endif
}

@Test(
  "Files tools take glob patterns: find by pattern, grep narrowed by glob or path, list by name pattern",
  arguments: globPathSeparators
)
func fileToolsAcceptGlobs(separator: String) async throws {
  func pattern(_ path: String) -> String { path.replacingOccurrences(of: "/", with: separator) }
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("mai-glob-\(UUID().uuidString)", isDirectory: true)
  defer { try? FileManager.default.removeItem(at: root) }
  for folder in ["src/sub", "docs"] {
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
  }
  for path in ["a.c", "src/main.c", "src/util.h", "src/sub/deep.c"] {
    try Data("needle\n".utf8).write(to: root.appendingPathComponent(path))
  }
  try Data("prose\n".utf8).write(to: root.appendingPathComponent("docs/README.md"))

  let tools = MaiFileWorkspaceTool.makeTools(
    configuration: MaiFileWorkspaceConfiguration(rootURL: root))
  let find = tool(tools, .find)
  let grep = tool(tools, .grep)
  let list = tool(tools, .list)
  #expect(grep.definition.parameters.contains { $0.name == "glob" })
  func paths(_ output: ToolOutput) -> [String] {
    output.structuredContent?.objectValue?["matches"]?.arrayValue?.compactMap {
      $0.objectValue?["path"]?.stringValue
    } ?? []
  }

  #expect(
    paths(try await call(find, ["query": .string("*.c")])) == [
      "a.c", "src/main.c", "src/sub/deep.c",
    ])
  #expect(paths(try await call(find, ["query": .string(pattern("src/*.c"))])) == ["src/main.c"])
  #expect(
    paths(try await call(find, ["query": .string(pattern("src/**/*.c"))])) == [
      "src/main.c", "src/sub/deep.c",
    ])
  #expect(
    Set(paths(try await call(find, ["query": .string("*.{c,h}")])))
      == ["a.c", "src/main.c", "src/util.h", "src/sub/deep.c"])
  #expect(paths(try await call(find, ["query": .string("?ain.c")])) == ["src/main.c"])
  #expect(
    paths(try await call(find, ["query": .string("*.c"), "path": .string("src")]))
      == ["src/main.c", "src/sub/deep.c"])
  // A pattern with a slash applies below the search folder, or from the root.
  #expect(
    paths(try await call(find, ["query": .string(pattern("sub/*.c")), "path": .string("src")]))
      == ["src/sub/deep.c"])
  #expect(
    paths(try await call(find, ["query": .string(pattern("src/sub/*.c")), "path": .string("src")]))
      == ["src/sub/deep.c"])
  let none = try await call(find, ["query": .string(pattern("docs/*.c"))])
  #expect(none.text.hasPrefix("No files matched '\(pattern("docs/*.c"))'."))
  #expect(none.text.contains("**/"))
  // Plain names still match fuzzily.
  #expect(paths(try await call(find, ["query": .string("deep")])).first == "src/sub/deep.c")

  #expect(
    paths(try await call(grep, ["query": .string("needle"), "glob": .string("*.h")])) == [
      "src/util.h"
    ])
  #expect(
    paths(try await call(grep, ["query": .string("needle"), "path": .string(pattern("src/*.c"))]))
      == ["src/main.c"])
  #expect(
    Set(paths(try await call(grep, ["query": .string("needle"), "glob": .string(pattern("src/**/*.c"))])))
      == ["src/main.c", "src/sub/deep.c"])
  let grepNone = try await call(grep, ["query": .string("needle"), "glob": .string("*.rs")])
  #expect(grepNone.text.contains("No file matched '*.rs'"))
  #expect(grepNone.structuredContent?.objectValue?["glob"] == .array([.string("*.rs")]))

  let listed = try await call(list, ["path": .string(pattern("src/*.c"))])
  let entries = listed.structuredContent?.objectValue?["entries"]?.arrayValue?.compactMap {
    $0.objectValue?["path"]?.stringValue
  }
  #expect(entries == ["src/main.c"])
  #expect(listed.structuredContent?.objectValue?["pattern"] == .string("*.c"))
  let empty = try await call(list, ["path": .string(pattern("docs/*.c"))])
  #expect(empty.text == "(no entries match '*.c')")
  let deepList = try await call(list, ["path": .string(pattern("src/**/*.c"))])
  #expect(deepList.isError)
  #expect(deepList.text.hasPrefix("Error: Invalid pattern: '**/*.c' spans folders"))
  #expect(deepList.text.contains("files_find"))
}

@Test("Files read uses the runtime page hint without overriding an explicit size")
func fileWorkspaceReadContextBudget() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  try Data(String(repeating: "x", count: 30_000).utf8).write(to: root.appendingPathComponent("large.txt"))
  let tool = MaiFileWorkspaceTool(operation: .read, configuration: MaiFileWorkspaceConfiguration(rootURL: root))
  let context = ToolExecutionContext(
    run: AgentEventContext(runID: UUID(), parentRunID: nil, agentID: "test", depth: 0),
    modelTurn: 1, suggestedOutputBytes: 1024)
  let small = try await tool.call(arguments: .object(["path": .string("large.txt")]), context: context)
  #expect(fileReadBody(small).utf8.count == 1024)
  #expect(small.text.contains("offset 1024"))
  #expect(small.structuredContent?.objectValue?["nextOffset"] == .integer(1024))
  let explicit = try await tool.call(arguments: .object(["path": .string("large.txt"), "max_bytes": .integer(20_000)]), context: context)
  #expect(fileReadBody(explicit).utf8.count == 20_000)
}

@Test("Only a complete plain-text read from zero carries a separate EOF receipt")
func fileWorkspaceCompleteReadReceipt() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let url = root.appendingPathComponent("source.txt")
  let tool = MaiFileWorkspaceTool(operation: .read, configuration: .init(rootURL: root))
  let marker = ContentPart.text("[Complete file. End of file reached.]")
  for source in ["first\ncafé", "first\ncafé\n", ""] {
    try Data(source.utf8).write(to: url)
    let whole = try await call(tool, ["path": .string("source.txt"), "max_bytes": .integer(128)])
    #expect(fileReadBody(whole).utf8.elementsEqual(source.utf8))
    #expect(whole.content.last == marker)
  }
  try Data("first\nsecond\n".utf8).write(to: url)
  let partial = try await call(tool, ["path": .string("source.txt"), "max_bytes": .integer(6)])
  #expect(partial.text.contains("offset 6") && !partial.content.contains(marker))
  let tail = try await call(tool, ["path": .string("source.txt"), "offset": .integer(6)])
  #expect(fileReadBody(tail) == "second\n" && !tail.content.contains(marker))
  let lines = try await call(tool, ["path": .string("source.txt"), "start_line": .integer(1)])
  #expect(!lines.content.contains(marker))
}

@Test("Tiny UTF-8 file pages advance and invalid bytes do not discard a page suffix")
func fileWorkspacePagesAdvance() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let body = "🦊é\n}\n}\n"
  let file = root.appendingPathComponent("utf8.txt")
  try Data(body.utf8).write(to: file)
  let tool = MaiFileWorkspaceTool(operation: .read, configuration: MaiFileWorkspaceConfiguration(rootURL: root))
  var offset = 0
  var reconstructed = ""
  while offset < body.utf8.count {
    let result = try await call(tool, ["path": .string("utf8.txt"), "offset": .integer(offset), "max_bytes": .integer(1)])
    try #require(!result.isError)
    let next = try #require(result.structuredContent?.objectValue?["nextOffset"]?.intValue)
    try #require(next > offset)
    if next < body.utf8.count { #expect(result.text.contains("offset \(next)")) }
    reconstructed += fileReadBody(result)
    offset = next
  }
  #expect(reconstructed == body)
  try (Data("prefix".utf8) + Data([0xFF]) + Data(repeating: 0x78, count: 100_000)).write(to: file)
  let invalid = try await call(tool, ["path": .string("utf8.txt")])
  #expect(invalid.isError)
  #expect(invalid.text.contains("UTF-8"))
}

@Test("Patch failures diagnose literal escapes and preserve the file until corrected")
func fileWorkspacePatchEscapes() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let source = "bool valid_flag_name() {\n  return true;\n}\n"
  let file = root.appendingPathComponent("source.cpp")
  try Data(source.utf8).write(to: file)
  let patch = MaiFileWorkspaceTool(operation: .patch, configuration: .init(rootURL: root))
  let bad = try await call(patch, [
    "path": .string("source.cpp"),
    "find": .string(source.replacingOccurrences(of: "\n", with: "\\n")),
    "replace": .string(""),
  ])
  #expect(bad.isError)
  #expect(bad.text.contains("found 0 in 'source.cpp'"))
  #expect(bad.text.contains("literal backslash escape sequences"))
  #expect(bad.text.contains("files_read"))
  #expect(bad.text.contains("Do not retry the identical call"))
  #expect(try Data(contentsOf: file) == Data(source.utf8))
  let fixed = try await call(patch, [
    "path": .string("source.cpp"), "find": .string(source), "replace": .string(""),
  ])
  #expect(!fixed.isError)
  #expect(try Data(contentsOf: file).isEmpty)

  // Literal escapes in source code are valid search text, not an instruction to unescape.
  let literal = #"const char *s = "\n";"#
  try Data(literal.utf8).write(to: file)
  let exact = try await call(patch, [
    "path": .string("source.cpp"), "find": .string(#"\n"#), "replace": .string(#"\t"#),
  ])
  #expect(!exact.isError)
  #expect(try String(contentsOf: file, encoding: .utf8) == #"const char *s = "\t";"#)
}

@Test("Patch failures diagnose over-escaped quotes without changing literal source escapes")
func fileWorkspacePatchQuoteEscapes() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let file = root.appendingPathComponent("tables_io_maps.cpp")
  let source = #"xsql::set_vtab_error("io_maps: name must be [A-Za-z0-9._$] (no spaces)");"#
  let replacement = #"xsql::set_vtab_error("io_maps: name must be a valid flag name");"#
  let overescaped = source.replacingOccurrences(of: "\"", with: "\\\"")
  try Data(source.utf8).write(to: file)
  let patch = MaiFileWorkspaceTool(operation: .patch, configuration: .init(rootURL: root))
  let bad = try await call(patch, [
    "path": .string(file.lastPathComponent), "find": .string(overescaped),
    "replace": .string(replacement.replacingOccurrences(of: "\"", with: "\\\"")),
  ])
  #expect(bad.isError)
  #expect(bad.text.contains("literal backslashes before double quotes"))
  #expect(bad.text.contains("find and replace"))
  #expect(try Data(contentsOf: file) == Data(source.utf8))
  let corrected = try await call(patch, [
    "path": .string(file.lastPathComponent), "find": .string(source), "replace": .string(replacement),
  ])
  #expect(!corrected.isError)
  #expect(try String(contentsOf: file, encoding: .utf8) == replacement)

  // Source can legitimately contain escaped quotes, which must still match literally.
  let literal = #"const char *s = "\"quoted\"";"#
  try Data(literal.utf8).write(to: file)
  let exact = try await call(patch, [
    "path": .string(file.lastPathComponent), "find": .string(#"\"quoted\""#),
    "replace": .string(#"\"renamed\""#),
  ])
  #expect(!exact.isError)
  #expect(try String(contentsOf: file, encoding: .utf8) == #"const char *s = "\"renamed\"";"#)
}

@Test("Patch mismatch guidance distinguishes line endings, regexes and ambiguous matches")
func fileWorkspacePatchMismatchGuidance() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let file = root.appendingPathComponent("source.txt")
  let source = Data("one\r\ntwo\r\none\r\n".utf8)
  try source.write(to: file)
  let patch = MaiFileWorkspaceTool(operation: .patch, configuration: .init(rootURL: root))
  for (find, regex, hint) in [
    ("one\ntwo", false, "CRLF/LF"),
    ("one\n two", false, "including whitespace"),
    (#"missing\ntext"#, true, "files_read"),
    ("one", false, "expected_matches to 2"),
    ("one", true, "expected_matches to 2"),
  ] {
    let result = try await call(patch, [
      "path": .string("source.txt"), "find": .string(find), "replace": .string(""),
      "regex": .bool(regex),
    ])
    #expect(result.isError)
    #expect(result.text.contains(hint))
    #expect(result.text.contains("No changes were made"))
    #expect(!result.text.contains("literal backslash escape sequences"))
    #expect(try Data(contentsOf: file) == source)
  }
}

@Test("Patch failures identify the extra separator space copied from numbered file output")
func fileWorkspacePatchIndentationGuidance() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let file = root.appendingPathComponent("source.swift")
  let source = "      values.append(\"/model -compact\")\n      values.append(\"/model -tool\")\n"
  try Data(source.utf8).write(to: file)
  let patch = MaiFileWorkspaceTool(operation: .patch, configuration: .init(rootURL: root))
  let bad = try await call(patch, [
    "path": .string(file.lastPathComponent),
    "find": .string(" " + source.replacingOccurrences(of: "\n      ", with: "\n       ")),
    "replace": .string(""),
  ])
  #expect(bad.isError)
  #expect(bad.text.contains("correct the indentation"))
  #expect(bad.text.contains("one separator space after the colon"))
  let candidates = try #require(bad.structuredContent?.objectValue?["candidates"]?.arrayValue)
  #expect(candidates.first?.objectValue?["text"] == .string(source))
  #expect(try String(contentsOf: file, encoding: .utf8) == source)
  let fixed = try await call(patch, [
    "path": .string(file.lastPathComponent), "find": .string(source), "replace": .string(""),
  ])
  #expect(!fixed.isError)
  #expect(try Data(contentsOf: file).isEmpty)
}

@Test("A patch batch saves ordered edits across files and returns their combined changes")
func fileWorkspacePatchBatch() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let first = root.appendingPathComponent("first.txt")
  let second = root.appendingPathComponent("second.txt")
  try Data("old old\nremove\n".utf8).write(to: first)
  try Data("value=1\n".utf8).write(to: second)
  let patch = MaiFileWorkspaceTool(operation: .patch, configuration: .init(rootURL: root))
  let runtime = AgentRuntime(approvalHandler: AllowAllApprovals())
  try await runtime.register(tool: patch)
  let arguments: JSONValue = .object([
    "path": .string("first.txt"), "edits": .array([
      .object(["find": .string("old"), "replace": .string("new"), "expected_matches": .integer(2)]),
      .object(["find": .string("new new"), "replace": .string("🐱")]),
      .object(["path": .string("./first.txt"), "find": .string("remove\n"), "replace": .string("")]),
      .object(["path": .string("second.txt"), "find": .string("value=(\\d+)"),
        "replace": .string("number=$1"), "regex": .bool(true)]),
    ]),
  ])
  let output = try await runtime.runTool(
    .init(id: "batch", name: "files_patch", arguments: arguments),
    for: AgentDefinition(id: "main", provider: "fixture", model: "fixture", toolNames: ["files_patch"]))
  #expect(!output.isError)
  #expect(try String(contentsOf: first, encoding: .utf8) == "🐱\n")
  #expect(try String(contentsOf: second, encoding: .utf8) == "number=1\n")
  let files = try #require(output.structuredContent?.objectValue?["files"]?.arrayValue)
  #expect(files.count == 2)
  #expect(output.text.contains("+🐱"))
  #expect(output.text.contains("+number=1"))
  let deletion = AgentTooling.normalizeArguments([
    "path": .string("first.txt"), "find": .string("🐱\n"), "replace": .string(""),
  ], for: patch.definition)
  let deleted = try await call(patch, deletion)
  #expect(!deleted.isError)
  #expect(try Data(contentsOf: first).isEmpty)
}

@Test("Invalid later patches leave all files unchanged",
  arguments: ["missing", "ambiguous", "regex", "outside", "denied", "already_applied"])
func fileWorkspacePatchBatchRejectsBeforeWriting(failure: String) async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let first = root.appendingPathComponent("first.txt")
  let second = root.appendingPathComponent("second.txt")
  try Data("old\n".utf8).write(to: first)
  try Data("old old\n".utf8).write(to: second)
  var configuration = MaiFileWorkspaceConfiguration(rootURL: root)
  if failure == "denied" {
    let policy = MaiFileAccessPolicy { _, _ in
      Issue.record("A denied path must not request access")
      return true
    }
    policy.set(.init(url: second, access: .deny))
    configuration.pathAccessPolicy = policy
  }
  let path = failure == "outside" ? "../outside.txt" : failure == "already_applied" ? "first.txt" : "second.txt"
  let output = try await call(MaiFileWorkspaceTool(operation: .patch, configuration: configuration), [
    "edits": .array([
      .object(["path": .string("first.txt"), "find": .string("old"), "replace": .string("new")]),
      .object(["path": .string(path),
        "find": .string(failure == "regex" ? "(" : failure == "missing" ? "absent" : "old"),
        "replace": .string("new"), "regex": .bool(failure == "regex")]),
    ])
  ])
  #expect(output.isError)
  #expect(try String(contentsOf: first, encoding: .utf8) == "old\n")
  #expect(try String(contentsOf: second, encoding: .utf8) == "old old\n")
  if ["missing", "ambiguous", "regex", "already_applied"].contains(failure) {
    #expect(output.text.contains("Edit 2 of 2"))
    #expect(output.structuredContent?.objectValue?["changed_paths"] == .array([]))
  }
  if failure == "already_applied" {
    #expect(output.structuredContent?.objectValue?["replacement_present"] == .bool(true))
  }
}

@Test("Batch reads retain successful ranges, errors and per-file paging")
func fileWorkspaceReadBatch() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  try Data("one\ntwo\nthree\n".utf8).write(to: root.appendingPathComponent("source.txt"))
  let read = MaiFileWorkspaceTool(operation: .read, configuration: .init(rootURL: root))
  let output = try await call(read, ["reads": .array([
    .object(["path": .string("source.txt"), "start_line": .integer(2), "end_line": .integer(2)]),
    .object(["path": .string("../outside.txt")]),
    .object(["path": .string("source.txt"), "offset": .integer(4), "max_bytes": .integer(4)]),
    .object(["path": .string("missing.txt")]),
  ])], suggestedOutputBytes: 32)
  #expect(output.isError)
  #expect(output.text.contains("2: two"))
  #expect(fileReadBody(output) == "two\n")
  let results = try #require(output.structuredContent?.objectValue?["reads"]?.arrayValue)
  #expect(results.map { $0.objectValue?["isError"] } == [.bool(false), .bool(true), .bool(false), .bool(true)])
  #expect(results[2].objectValue?["metadata"]?.objectValue?["nextOffset"] == .integer(8))
  #expect(output.text.contains("offset 8"))
}

@Test("Literal search alternatives preserve punctuation, smart case and matching line numbers")
func fileWorkspaceGrepQueries() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  try Data("lowercase UPPER\nLOWERCASE upper\nliteral|value\nupper\n".utf8)
    .write(to: root.appendingPathComponent("source.txt"))
  let grep = MaiFileWorkspaceTool(operation: .grep, configuration: .init(rootURL: root))
  let output = try await call(grep, [
    "path": .string("source.txt"),
    "queries": .array([.string("lowercase"), .string("UPPER"), .string("literal|value")]),
  ])
  #expect(!output.isError)
  let matches = try #require(output.structuredContent?.objectValue?["matches"]?.arrayValue)
  #expect(matches.compactMap { $0.objectValue?["line"]?.intValue } == [1, 2, 3])
}

func fileReadBody(_ output: ToolOutput) -> String {
  output.content.compactMap { part in
    if case .file(let file) = part { return file.text }
    return nil
  }.joined()
}

@Test("Basic Files tools create directories and preserve empty file contents through normalization")
func fileWorkspaceDirectoryAndEmptyFileCreation() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let tools = MaiFileWorkspaceTool.makeTools(
    configuration: .init(rootURL: root), includeAdvancedTools: false)
  for _ in 0..<2 {
    let result = try await call(tool(tools, .mkdir), ["path": .string("notes/reports")])
    #expect(!result.isError)
  }
  let legacy = try await call(tool(tools, .write), [
    "path": .string("legacy/nested"), "create_directory": .bool(true),
  ])
  #expect(!legacy.isError)
  #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("legacy/nested").path))

  for content in ["", " \n\t", "", "ordinary text"] {
    let write = tool(tools, .write)
    let normalized = AgentTooling.normalizeArguments([
      "path": .string("notes/reports/empty.txt"), "content": .string(content),
      "mode": .string("overwrite"),
    ], for: write.definition)
    let result = try await call(write, normalized)
    #expect(!result.isError)
    #expect(try Data(contentsOf: root.appendingPathComponent("notes/reports/empty.txt")) == Data(content.utf8))
  }
  let collision = try await call(tool(tools, .mkdir), ["path": .string("notes/reports/empty.txt")])
  #expect(collision.isError)
  #expect(try String(contentsOf: root.appendingPathComponent("notes/reports/empty.txt"), encoding: .utf8) == "ordinary text")
}

@Test("Files deletion handles binary files, empty directories and explicit recursive removal")
func fileWorkspaceDirectoryDeletion() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let tools = MaiFileWorkspaceTool.makeTools(configuration: .init(rootURL: root))
  _ = try await call(tool(tools, .mkdir), ["path": .string("nested/empty")])
  let empty = try await call(tool(tools, .delete), ["path": .string("nested/empty")])
  #expect(!empty.isError)
  let file = root.appendingPathComponent("nested/binary.dat")
  let bytes = Data([0x00, 0xFF, 0x80])
  try bytes.write(to: file)
  let denied = try await call(tool(tools, .delete), ["path": .string("nested")])
  #expect(denied.isError)
  #expect(denied.text.contains("recursive"))
  #expect(try Data(contentsOf: file) == bytes)
  let binary = try await call(tool(tools, .delete), ["path": .string("nested/binary.dat")])
  #expect(!binary.isError)
  #expect(!FileManager.default.fileExists(atPath: file.path))
  try bytes.write(to: file)
  for path in [".", root.path, "../outside"] {
    let result = try await call(tool(tools, .delete), ["path": .string(path), "recursive": .bool(true)])
    #expect(result.isError)
    #expect(try Data(contentsOf: file) == bytes)
  }
  let recursive = try await call(tool(tools, .delete), ["path": .string("nested"), "recursive": .bool(true)])
  #expect(!recursive.isError)
  #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test("Files list, rename and delete operate on symlink entries and preserve their targets")
func fileWorkspaceSymlinkMutations() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let tools = MaiFileWorkspaceTool.makeTools(configuration: .init(rootURL: root))
  let file = root.appendingPathComponent("target.txt")
  try Data("keep".utf8).write(to: file)
  // Absolute and relative calls, including a link to the workspace root and
  // a dangling link, must unlink only the requested directory entry.
  for target in [file, root, root.appendingPathComponent("missing")] {
    for absolute in [false, true] {
      let link = root.appendingPathComponent("link")
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
      let listing = try await call(tool(tools, .list), [:])
      let entries = listing.structuredContent?.objectValue?["entries"]?.arrayValue ?? []
      #expect(entries.contains { $0.objectValue?["path"] == .string("link") }, "Target: \(target.path), listing: \(listing.text)")
      let renamed = try await call(tool(tools, .rename), [
        "path": .string(absolute ? link.path : "link"), "new_path": .string("renamed"),
      ])
      #expect(!renamed.isError)
      #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent("renamed").path) == target.path)
      let deleted = try await call(tool(tools, .delete), [
        "path": .string(absolute ? root.appendingPathComponent("renamed").path : "renamed"),
      ])
      #expect(!deleted.isError)
      #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent("renamed").path)) == nil)
      #expect(try String(contentsOf: file, encoding: .utf8) == "keep")
    }
  }
}
