import Foundation
import MaiCore
import MaiDocuments
import MaiVisionOCR

/// Configuration for the portable Files tool group. Every path supplied by a
/// model is interpreted relative to `rootURL`; external access requires a
/// host-approved path or policy, including for symbolic links.
public struct MaiFileWorkspaceConfiguration: Equatable, Sendable {
  public var rootURL: URL
  public var temporaryDirectoryURL: URL
  public var displayName: String
  public var writeEnabled: Bool
  public var followsProcessWorkingDirectory: Bool
  public var isSecurityScoped: Bool
  public var hiddenRootEntryNames: Set<String>
  /// Extra paths the host approved for this conversation. Directories permit
  /// their descendants; files permit that one resolved file only.
  public var additionalAllowedURLs: [URL]
  /// Optional live, host-owned policy shared by all Files tools and child agents.
  public var pathAccessPolicy: MaiFileAccessPolicy?
  /// Host-owned project storage for generated indexes. This does not grant
  /// the Files tools access to other projects or the user's home.
  public var projectHomeURL: URL?
  var confirmedPathURLs: [URL] = []
  struct FollowedSymlink: Equatable, Sendable {
    var source: URL
    var target: URL
  }
  var followedSymlinks: [FollowedSymlink] = []
  var confirmedPolicyRevision: Int?

  public init(
    rootURL: URL,
    temporaryDirectoryURL: URL? = nil,
    displayName: String? = nil,
    writeEnabled: Bool = true,
    followsProcessWorkingDirectory: Bool = false,
    isSecurityScoped: Bool = false,
    hiddenRootEntryNames: Set<String> = [],
    additionalAllowedURLs: [URL] = [],
    pathAccessPolicy: MaiFileAccessPolicy? = nil
  ) {
    self.rootURL = rootURL.standardizedFileURL
    self.temporaryDirectoryURL =
      (temporaryDirectoryURL ?? FileManager.default.temporaryDirectory).standardizedFileURL
    self.displayName = displayName ?? rootURL.lastPathComponent
    self.writeEnabled = writeEnabled
    self.followsProcessWorkingDirectory = followsProcessWorkingDirectory
    self.isSecurityScoped = isSecurityScoped
    self.hiddenRootEntryNames = hiddenRootEntryNames
    self.additionalAllowedURLs = additionalAllowedURLs.map(\.standardizedFileURL)
    self.pathAccessPolicy = pathAccessPolicy
  }
}

/// One operation in the shared, workspace-scoped Files tool group.
public struct MaiFileWorkspaceTool: AgentTool {
  public enum Operation: String, CaseIterable, Sendable {
    case list = "files_list"
    case find = "files_find"
    case grep = "files_grep"
    case read = "files_read"
    case readIndex = "files_read_index"
    case getFunction = "files_get_function"
    case setFunction = "files_set_function"
    case readRange = "files_read_range"
    case replaceRange = "files_replace_range"
    case patch = "files_patch"
    case mkdir = "files_mkdir"
    case write = "files_write"
    case rename = "files_rename"
    case delete = "files_delete"
    case zip = "files_zip"
    case unzip = "files_unzip"

    var changesFiles: Bool {
      switch self {
      case .list, .find, .grep, .read, .readIndex, .getFunction, .readRange:
        false
      case .setFunction, .replaceRange, .patch, .mkdir, .write, .rename, .delete, .zip, .unzip: true
      }
    }
  }

  public static let toolNames = Operation.allCases.map(\.rawValue)
  public static let advancedOperations: Set<Operation> = [
    .readIndex, .getFunction, .setFunction, .readRange, .replaceRange, .patch,
  ]

  public let operation: Operation
  public let configuration: MaiFileWorkspaceConfiguration
  public let definition: ToolDefinition
  private let ocrProvider: (any OCRProvider)?

  public init(
    operation: Operation, configuration: MaiFileWorkspaceConfiguration,
    ocrProvider: (any OCRProvider)? = nil
  ) {
    self.operation = operation
    self.configuration = configuration
    self.ocrProvider = ocrProvider
    definition = Self.definition(for: operation, workspaceName: configuration.displayName)
  }

  /// Line-range mutations require an explicit host opt-in; normal editing uses
  /// text matches or revision-checked function bodies instead of line numbers.
  public static func makeTools(
    configuration: MaiFileWorkspaceConfiguration,
    includeAdvancedTools: Bool = true,
    includeLineRangeEdits: Bool = false,
    ocrProvider: (any OCRProvider)? = nil
  ) -> [MaiFileWorkspaceTool] {
    Operation.allCases.compactMap { operation in
      guard includeAdvancedTools || !advancedOperations.contains(operation),
        includeLineRangeEdits || operation != .replaceRange,
        configuration.writeEnabled || !operation.changesFiles
      else { return nil }
      return MaiFileWorkspaceTool(
        operation: operation, configuration: configuration, ocrProvider: ocrProvider)
    }
  }

  public func approvalEnvironment(arguments: JSONValue) throws -> ToolApprovalEnvironment {
    let root =
      configuration.followsProcessWorkingDirectory
      ? AgentExecutionScope.directory : configuration.rootURL
    var allowedPaths = [root.path]
    allowedPaths.append(contentsOf: configuration.additionalAllowedURLs.map(\.path))
    var sandbox = "File paths are checked by the Files tool against its workspace and approved paths, including symlinks. Write enabled: \(configuration.writeEnabled). Approval never bypasses those checks."
    if let policy = configuration.pathAccessPolicy {
      let state = policy.snapshot()
      allowedPaths.append(contentsOf: policy.defaultAllowedURLs.map(\.path))
      for rule in state.rules where rule.access == .allow {
        allowedPaths.append(rule.url.path)
      }
      sandbox += " Outside paths: \(state.outside.rawValue). Hidden paths: \(state.hidden.rawValue). Workspace symlinks: \(state.symlinks.rawValue). Path rules: "
      sandbox += state.rules.map { "\($0.access.rawValue) \($0.url.path)" }.joined(separator: ", ")
    }
    return .init(workingDirectory: root.path, allowedPaths: allowedPaths, sandbox: sandbox)
  }

  public func call(arguments: JSONValue, context: ToolExecutionContext) async throws -> ToolOutput {
    var arguments = arguments.objectValue ?? [:]
    let indexWholeFile = IndexedSourceScope.current != nil && arguments["offset"] == nil
      && arguments["max_bytes"] == nil && arguments["start_line"] == nil && arguments["end_line"] == nil
    if operation == .read, arguments["reads"] == nil,
      arguments["start_line"] == nil, arguments["end_line"] == nil,
      arguments["max_bytes"] == nil, let limit = context.suggestedOutputBytes {
      arguments["max_bytes"] = .integer(max(4, limit))
    }
    #if os(macOS) || os(iOS)
      let didStartAccess =
        configuration.isSecurityScoped
        ? configuration.rootURL.startAccessingSecurityScopedResource() : false
      defer {
        if didStartAccess { configuration.rootURL.stopAccessingSecurityScopedResource() }
      }
    #endif
    do {
      try Task.checkCancellation()
      if operation == .read, arguments["reads"] != nil {
        return try await readBatch(arguments, context: context)
      }
      var path = arguments["path"]?.stringValue ?? "."
      if operation == .list, let split = MaiGlob.splitPath(path) { path = split.directory }
      var paths = [path]
      let edits = operation == .patch ? try Self.patchEdits(arguments) : []
      if operation == .patch { paths = try edits.map { try Self.patchPath($0) } }
      if [.rename, .zip, .unzip].contains(operation),
        let destination = arguments[operation == .rename ? "new_path" : "destination"]?.stringValue
      {
        paths.append(destination)
      }
      let authorized = try await configuration.authorizing(
        paths: paths, operation: operation.rawValue,
        recursive: [.list, .find, .grep].contains(operation),
        mutatingTree: [.rename, .delete].contains(operation),
        movingTo: operation == .rename ? arguments["new_path"]?.stringValue : nil)
      let workspace = try MaiFileWorkspace(configuration: authorized)
      switch operation {
      case .list:
        return try workspace.list(arguments)
      case .find:
        return try await workspace.find(arguments)
      case .grep:
        return try await workspace.grep(arguments)
      case .read:
        var output = try await workspace.read(
          arguments, ocrProvider: ocrProvider, indexWholeFile: indexWholeFile)
        if let page = output.structuredContent?.objectValue,
          page["truncated"]?.boolValue == true, let next = page["nextOffset"]?.intValue {
          let path = page["path"]?.compactJSONString ?? "the same path"
          let format = arguments["format"].map { ", format \($0.compactJSONString)" } ?? ""
          output.content.append(.text(
            "[Partial file: more content is available. Continue with files_read path \(path)\(format), offset \(next). Offsets refer to the returned text.]"))
        }
        return output
      case .readIndex:
        return try workspace.readIndex(arguments)
      case .getFunction:
        return try workspace.getFunction(arguments)
      case .setFunction:
        return try workspace.setFunction(arguments)
      case .readRange:
        return try workspace.readRange(arguments)
      case .replaceRange:
        return try workspace.replaceRange(arguments)
      case .patch:
        return try workspace.patch(edits, batch: arguments["edits"] != nil)
      case .mkdir:
        return try workspace.createDirectory(arguments)
      case .write:
        return try workspace.write(arguments)
      case .rename:
        return try workspace.rename(arguments)
      case .delete:
        return try workspace.delete(arguments)
      case .zip, .unzip:
        return try await workspace.archive(arguments, extracting: operation == .unzip)
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as MaiFilePatchError {
      return ToolOutput(
        content: [.text("Error: " + error.localizedDescription)],
        structuredContent: .object(error.details), isError: true)
    } catch let error as MaiFileWorkspaceError {
      let root =
        configuration.followsProcessWorkingDirectory
        ? AgentExecutionScope.directory.path : configuration.rootURL.path
      return ToolOutput(
        text: "Error: \(error.localizedDescription)\(error.pathHint(root: root))", isError: true)
    } catch {
      return ToolOutput(text: "Error: \(error.localizedDescription)", isError: true)
    }
  }

  private func readBatch(_ arguments: [String: JSONValue], context: ToolExecutionContext) async throws
    -> ToolOutput
  {
    guard let reads = arguments["reads"]?.arrayValue, (1...20).contains(reads.count),
      arguments.keys.allSatisfy({ $0 == "reads" })
    else { throw MaiFileWorkspaceError.invalidArguments("Use reads:[{path,…},…] with 1-20 reads and no top-level file arguments.") }
    var childContext = context
    childContext.suggestedOutputBytes = max(4, (context.suggestedOutputBytes ?? 120_000) / reads.count)
    var content: [ContentPart] = []
    var results: [JSONValue] = []
    var isError = false
    for (index, value) in reads.enumerated() {
      try Task.checkCancellation()
      guard let read = value.objectValue, read["reads"] == nil else {
        throw MaiFileWorkspaceError.invalidArguments("Read \(index + 1) must be a file request, without nested reads.")
      }
      // Each request uses the ordinary path policy, conversion and paging path.
      let output = try await call(arguments: .object(read), context: childContext)
      content.append(.text("Read \(index + 1): \(read["path"]?.compactJSONString ?? "(missing path)")"))
      content += output.content
      results.append(.object([
        "path": read["path"] ?? .null, "isError": .bool(output.isError),
        "metadata": output.structuredContent ?? .null,
      ]))
      isError = isError || output.isError
    }
    return ToolOutput(content: content, structuredContent: .object(["reads": .array(results)]), isError: isError)
  }

  private static func patchPath(_ edit: [String: JSONValue]) throws -> String {
    guard let path = edit["path"]?.stringValue,
      !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { throw MaiFileWorkspaceError.missingArgument("path (on each edit or at the top level)") }
    return path
  }

  private static func patchEdits(_ arguments: [String: JSONValue]) throws -> [[String: JSONValue]] {
    guard let value = arguments["edits"] else { return [arguments] }
    guard let edits = value.arrayValue, (1...100).contains(edits.count) else {
      throw MaiFileWorkspaceError.invalidArguments("edits must be an array of 1-100 patch objects.")
    }
    guard ["find", "replace", "regex", "expected_matches"].allSatisfy({ arguments[$0] == nil }) else {
      throw MaiFileWorkspaceError.invalidArguments("Use either edits or top-level find/replace/regex/expected_matches. Only path may be shared with edits.")
    }
    return try edits.enumerated().map { index, value in
      guard var edit = value.objectValue else {
        throw MaiFileWorkspaceError.invalidArguments("Edit \(index + 1) must be a patch object.")
      }
      if edit["path"] == nil { edit["path"] = arguments["path"] }
      _ = try patchPath(edit)
      return edit
    }
  }

  private static func definition(
    for operation: Operation,
    workspaceName: String
  ) -> ToolDefinition {
    let path = ToolParameterDef(
      name: "path", type: "string",
      description: "Exact file or folder path, relative to the working folder or absolute inside it. Wildcards are not expanded.",
      required: true)
    switch operation {
    case .list:
      return ToolDefinition(
        name: operation.rawValue,
        description:
          "List one folder of the workspace '\(workspaceName)' directly, without a recursive search or shell ls. Use this when the folder path is known. Paths are relative to the current directory or absolute inside it. The last component may be a pattern such as src/*.c. Use files_find only to locate unknown paths below a folder.",
        parameters: [
          ToolParameterDef(
            name: "path",
            type: "string",
            description: "Folder to list. Omit for the current directory.",
            required: false)
        ],
        annotations: ToolAnnotations(
          readOnly: true, idempotent: true, openWorld: false, approval: .confirm))
    case .find:
      return ToolDefinition(
        name: operation.rawValue,
        description:
          "Locate unknown file or folder paths by approximate name or glob. If a path is already given, use files_read or files_list directly. Set path to the narrowest known folder; searches stop after 10000 entries and return at most 100 matches. Skips hidden and common build/dependency paths, and uses VCS ignore rules when available; does not descend through directory symlinks. An optional filter keeps only paths containing that literal text.",
        parameters: [
          ToolParameterDef(
            name: "query",
            type: "string",
            description: "File name, partial path, or glob: *.swift at any depth, src/*.c directly in src, src/**/*.c below it. Omit when using filter alone.",
            required: false),
          ToolParameterDef(
            name: "filter",
            type: "string",
            description: "Literal substring that every returned path must contain, case insensitive. Can be used alone or with query.",
            required: false),
          ToolParameterDef(
            name: "path",
            type: "string",
            description: "Folder to search. Omit for the current directory.",
            required: false),
        ],
        annotations: ToolAnnotations(
          readOnly: true, idempotent: true, openWorld: false, approval: .confirm))
    case .grep:
      var definition = ToolDefinition(
        name: operation.rawValue,
        description:
          "Search text in a known file or folder. Batch literal alternatives with queries:[\"nameA\",\"nameB\"] to scan once without regex escaping, or supply one query. A query containing | is literal unless regex=true. Set path to the narrowest relevant location and glob to limit files. Scans at most 10000 files and returns up to 100 matching lines. Skips hidden and common build/dependency paths, and uses VCS ignore rules when available. Each literal is case-insensitive unless it contains uppercase. Read a matching function with files_get_function or surrounding lines with files_read. For shell searches, prefer rg -n, then git grep -n --untracked in Git worktrees if rg is unavailable. Avoid recursive grep over build outputs.",
        parameters: [
          ToolParameterDef(
            name: "query",
            type: "string",
            description:
              "Text to find. When regex is true, write the regular expression here; backslashes must be double-escaped in the JSON string so one survives to the regex engine (e.g. '\\\\*' for a literal *, '\\\\(' for a literal parenthesis, '\\\\b' for a word boundary).",
            required: false),
          ToolParameterDef(
            name: "path",
            type: "string",
            description: "File or folder. Default: current directory.",
            required: false),
          ToolParameterDef(
            name: "glob",
            type: "string",
            description: "Optional file filter, e.g. *.swift.",
            required: false),
          ToolParameterDef(
            name: "regex",
            type: "boolean",
            description: "true for regex, false for literal text (default). Never put the pattern here.",
            required: false),
        ],
        annotations: ToolAnnotations(
          readOnly: true, idempotent: true, openWorld: false, approval: .confirm))
      var schema = definition.inputSchema.objectValue ?? [:]
      var properties = schema["properties"]?.objectValue ?? [:]
      properties["queries"] = .object([
        "type": .string("array"), "minItems": .integer(1), "maxItems": .integer(20),
        "description": .string("Match any of these literal strings. Use instead of query; do not set regex=true."),
        "items": .object(["type": .string("string")]),
      ])
      schema["properties"] = .object(properties)
      schema["additionalProperties"] = .bool(false)
      schema["examples"] = .array([.object(["query": .string("text")])])
      definition.inputSchema = .object(schema)
      return definition
    case .read:
      var definition = ToolDefinition(
        name: operation.rawValue,
        description: "Read known files directly by path. Batch independent files or ranges with reads:[{path,start_line,end_line},…] (up to 20); each item accepts the single-read fields and reports its own errors and paging metadata. For a single read, use path directly. Use start_line/end_line for an inclusive line range, or offset/max_bytes for byte paging; do not mix the two. Line reads include line numbers and return up to 1000 lines. Read a coherent range or function rather than many tiny overlapping sections. PDF, DOCX and EPUB convert to Markdown; images use OCR. Use format=markdown to convert HTML too, or format=text for original UTF-8 source. For large source files, locate the relevant section with files_grep or files_read_index, or use files_get_function for a known function.",
        parameters: [
          path,
          ToolParameterDef(
            name: "start_line", type: "integer",
            description: "First line, 1-based. Omit for line 1 when end_line is given. Do not combine with offset or max_bytes.",
            required: false),
          ToolParameterDef(
            name: "end_line", type: "integer",
            description: "Absolute last line, inclusive, at least start_line. Omit to read up to 200 lines from start_line.",
            required: false),
          ToolParameterDef(
            name: "format",
            type: "string",
            description: "auto (default): convert PDF/DOCX/EPUB and OCR images, keep other text as source. markdown: detect and convert documents, HTML and images to readable Markdown; other text stays unchanged. text: read original UTF-8 source without conversion (binary files are rejected). Conversion happens in memory and never changes the file.",
            required: false),
          ToolParameterDef(
            name: "max_bytes",
            type: "integer",
            description: "Byte paging only: maximum bytes to return, up to 500000. Default: up to 120000, reduced to fit the runtime's context budget.",
            required: false),
          ToolParameterDef(
            name: "offset",
            type: "integer",
            description: "UTF-8 byte offset in the returned text, after conversion if any. Continue using the same format. Default: 0.",
            required: false),
        ],
        annotations: ToolAnnotations(
          readOnly: true, idempotent: true, openWorld: false, approval: .confirm))
      var schema = definition.inputSchema.objectValue ?? [:]
      var properties = schema["properties"]?.objectValue ?? [:]
      var item = schema
      item["additionalProperties"] = .bool(false)
      properties["reads"] = .object([
        "type": .string("array"), "minItems": .integer(1), "maxItems": .integer(20),
        "description": .string("Independent file/range reads. Use instead of all top-level file arguments."),
        "items": .object(item),
      ])
      schema["properties"] = .object(properties)
      schema["required"] = .array([])
      schema["additionalProperties"] = .bool(false)
      schema["examples"] = .array([.object(["path": .string("source.txt")])])
      definition.inputSchema = .object(schema)
      return definition
    case .readIndex:
      return ToolDefinition(
        name: operation.rawValue,
        description:
          "List the functions and types of a source file, or the headings of a document, with line numbers.",
        parameters: [path],
        annotations: ToolAnnotations(
          readOnly: true, idempotent: true, openWorld: false, approval: .confirm))
    case .getFunction:
      return ToolDefinition(
        name: operation.rawValue,
        description:
          "Read one function of a source file with its line bounds and the revision files_set_function needs.",
        parameters: [
          path,
          ToolParameterDef(
            name: "name", type: "string",
            description: "Function or method name. Unqualified names also match qualified names.",
            required: true),
          ToolParameterDef(
            name: "line", type: "integer",
            description: "1-based declaration line to disambiguate overloads. Omit for a unique name.",
            required: false),
        ],
        annotations: ToolAnnotations(
          readOnly: true, idempotent: true, openWorld: false, approval: .confirm))
    case .setFunction:
      return ToolDefinition(
        name: operation.rawValue,
        description:
          "Replace the body of one function read with files_get_function, rejecting a stale revision, and return a unified diff.",
        parameters: [
          path,
          ToolParameterDef(
            name: "name", type: "string",
            description: "Function or method name used with files_get_function.",
            required: true),
          ToolParameterDef(
            name: "body", type: "string",
            description:
              "Complete new body between the existing delimiters, with its indentation.",
            required: true),
          ToolParameterDef(
            name: "revision", type: "string",
            description: "Revision returned by files_get_function.",
            required: true),
          ToolParameterDef(
            name: "line", type: "integer",
            description: "Exact 1-based declaration line to disambiguate overloads.",
            required: false),
        ],
        annotations: ToolAnnotations(
          readOnly: false, idempotent: false, openWorld: false, approval: .confirm,
          resultImportance: .important))
    case .readRange:
      return ToolDefinition(
        name: operation.rawValue,
        description:
          "Read specific lines of a known file directly, instead of shell sed or head. Uses absolute, 1-based line numbers, including both endpoints. Requires end_line >= start_line. To read 100 lines starting at line 2600, use start_line=2600 and end_line=2699. Returns at most 1000 lines, stopping at the end of the file.",
        parameters: [
          path,
          ToolParameterDef(
            name: "start_line", type: "integer",
            description: "Absolute first line number, at least 1. Default: 1.",
            required: false),
          ToolParameterDef(
            name: "end_line", type: "integer",
            description:
              "Absolute last line number, inclusive; must be >= start_line. For N lines, use start_line + N - 1. Omit to read up to 200 lines from start_line.",
            required: false),
        ],
        annotations: ToolAnnotations(
          readOnly: true, idempotent: true, openWorld: false, approval: .confirm))
    case .replaceRange:
      return ToolDefinition(
        name: operation.rawValue,
        description:
          "Replace a 1-based inclusive line range. Set end_line to start_line - 1 to insert; omit content to delete. Prefer files_patch when the text to change is known.",
        parameters: [
          path,
          ToolParameterDef(
            name: "start_line", type: "integer", description: "First line to replace, 1-based.",
            required: true),
          ToolParameterDef(
            name: "end_line", type: "integer",
            description: "Last line, inclusive. Default: start_line.", required: false),
          ToolParameterDef(
            name: "content", type: "string",
            description: "Replacement text; may contain multiple lines. Omit to delete.",
            required: false),
        ],
        annotations: ToolAnnotations(
          readOnly: false, idempotent: false, openWorld: false, approval: .confirm,
          resultImportance: .important))
    case .patch:
      var definition = ToolDefinition(
        name: operation.rawValue,
        description:
          "Batch text changes with edits:[{path,find,replace},…], or use path/find/replace for one edit. A top-level path supplies the default for edits. Edits run in order against the staged result of earlier edits; all paths and matches are checked before any file is written. Returns one combined diff per file. For renames, prefer short unique literals without leading indentation. Otherwise copy find exactly from a fresh read, preserving whitespace and line endings. JSON-escape once. On mismatch, use the returned candidate text to correct the call. Disk write failures report any files already changed.",
        parameters: [
          path,
          ToolParameterDef(
            name: "find", type: "string",
            description:
              "Exact text to find, or a regular expression when regex is true. Must match exactly expected_matches times (default once). In literal mode, JSON \\n represents a newline; JSON \\\\n searches for a literal backslash followed by n. When regex is true, backslashes must be double-escaped in the JSON string so one survives to the regex engine (e.g. '\\\\(' to match a literal parenthesis, '\\\\b' for a word boundary).",
            required: true),
          ToolParameterDef(
            name: "replace", type: "string",
            description: "Replacement text. Use an empty string to delete the match.",
            required: true),
          ToolParameterDef(
            name: "regex", type: "boolean",
            description: "Interpret find as a regular expression. Default: false.", required: false),
          ToolParameterDef(
            name: "expected_matches", type: "integer",
            description: "Required number of matches, 1-100. Default: 1.", required: false),
        ],
        annotations: ToolAnnotations(
          readOnly: false, idempotent: false, openWorld: false, approval: .confirm,
          resultImportance: .important))
      var schema = definition.inputSchema.objectValue ?? [:]
      let properties = schema["properties"]?.objectValue ?? [:]
      var editSchema = schema
      editSchema["required"] = .array([.string("find"), .string("replace")])
      editSchema["additionalProperties"] = .bool(false)
      schema["properties"] = .object(properties.merging([
        "edits": .object([
          "type": .string("array"), "minItems": .integer(1), "maxItems": .integer(100),
          "description": .string("Ordered patches, each with find and replace, plus optional path, regex and expected_matches. path defaults to the top-level path. Do not combine with top-level find/replace/regex/expected_matches."),
          "items": .object(editSchema),
        ])
      ]) { _, new in new })
      schema["required"] = .array([])
      schema["additionalProperties"] = .bool(false)
      schema["examples"] = .array([.object([
        "path": .string("source.txt"), "find": .string("old_name"), "replace": .string("new_name"),
      ])])
      definition.inputSchema = .object(schema)
      return definition
    case .mkdir:
      return ToolDefinition(
        name: operation.rawValue,
        description: "Create a folder and any missing parent folders in the working folder. Only path is needed, for example {\"path\":\"notes/reports\"}. Succeeds if the directory already exists; never replaces a file.",
        parameters: [path],
        annotations: ToolAnnotations(
          readOnly: false, idempotent: true, openWorld: false, approval: .confirm,
          resultImportance: .important))
    case .write:
      return ToolDefinition(
        name: operation.rawValue,
        description:
          "Create a file, append to an existing file, or overwrite it. "
          + "Use mode: 'create' to create a new file (default, fails if it already exists), "
          + "mode: 'append' to add content to the end, or mode: 'overwrite' to replace the entire contents. "
          + "To edit part of a file, use files_patch instead. "
          + "Use files_mkdir to create folders; create_directory: true is also supported. Missing parent folders are created automatically.",
        parameters: [
          path,
          ToolParameterDef(
            name: "content",
            type: "string",
            description: "The complete contents, or the text to append. Required for a file; an empty string creates an empty file. Omit only when create_directory is true.",
            required: false),
          ToolParameterDef(
            name: "mode",
            type: "string",
            description: "How to handle existing files: 'create' (fail if exists), 'append' (add to end), 'overwrite' (replace contents). Default: 'create'.",
            required: false),
          ToolParameterDef(
            name: "create_directory",
            type: "boolean",
            description: "Create a directory instead of writing a file. Default: false.",
            required: false),
        ],
        annotations: ToolAnnotations(
          readOnly: false, idempotent: false, openWorld: false, approval: .confirm,
          resultImportance: .important))
    case .rename:
      return ToolDefinition(
        name: operation.rawValue,
        description: "Rename or move a file or folder.",
        parameters: [
          path,
          ToolParameterDef(name: "new_path", type: "string", description: "New path.", required: true),
        ],
        annotations: ToolAnnotations(
          readOnly: false, idempotent: false, openWorld: false, approval: .confirm,
          resultImportance: .important))
    case .zip, .unzip:
      return ToolDefinition(
        name: operation.rawValue,
        description: operation == .zip
          ? "Pack a file or a folder's contents into a new ZIP archive (including .xdc). Folder contents go at the archive root. Uses stored compression; preserves binary data. Packs regular files; empty folders and file permissions are not retained. Rejects symbolic links. Limited to 50 MB and 10,000 entries."
          : "Extract a ZIP or .xdc archive into a new folder. Never overwrites an existing destination. Rejects unsafe entry paths. Archives are limited to 50 MB, expanding to 100 MB and 10,000 files.",
        parameters: [
          path,
          ToolParameterDef(name: "destination", type: "string",
            description: operation == .zip ? "New archive path, e.g. app.xdc." : "New folder path, e.g. app.",
            required: true),
        ],
        annotations: ToolAnnotations(
          readOnly: false, idempotent: false, openWorld: false, approval: .confirm,
          resultImportance: .important))
    case .delete:
      return ToolDefinition(
        name: operation.rawValue,
        description: "Delete a file of any type (including binary files), a symbolic link, or an empty folder at an exact path. To delete a folder and all its contents, pass recursive=true. Use files_list/files_find to locate paths first; wildcards and lists of paths are not supported. Cannot delete the workspace root. A symbolic link is removed without deleting its target.",
        parameters: [
          path,
          ToolParameterDef(
            name: "recursive",
            type: "boolean",
            description: "Set true to delete a folder and everything inside it. Not needed for files, symbolic links or empty folders. Default: false.",
            required: false),
        ],
        annotations: ToolAnnotations(
          readOnly: false,
          destructive: true,
          idempotent: false,
          openWorld: false,
          approval: .dangerous,
          resultImportance: .important))
    }
  }
}

struct MaiFileWorkspace: Sendable {
  private enum RepositoryKind: String {
    case git
    case mercurial

    var marker: String {
      switch self {
      case .git: ".git"
      case .mercurial: ".hg"
      }
    }
  }

  private enum FileWriteMode: String, Codable {
    case create    = "create"
    case append    = "append"
    case overwrite = "overwrite"
  }

  private struct VersionControlledEntries {
    var name: String
    var entries: [(URL, URLResourceValues)]
    var truncated: Bool
  }

  private static let defaultReadLimit = 120_000
  private static let maximumReadLimit = 500_000
  private static let maximumWriteBytes = 1_000_000
  private static let maximumEditableFileBytes = 10_000_000
  private static let maximumSourceFileBytes = 50_000_000
  private static let maximumListEntries = 500
  /// Matches returned by find and grep; a model that needs more narrows the query.
  static let searchLimit = 100
  private static let searchResourceKeys: Set<URLResourceKey> = [
    .fileSizeKey, .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
  ]
  private static let commonNonSourceDirectories: Set<String> = [
    "__pycache__", "bower_components", "build", "carthage", "cmakefiles", "coverage",
    "deriveddata", "dist", "node_modules", "obj", "out", "pods", "target", "vendor", "venv",
  ]
  private static let functionMutationLock = NSLock()

  let configuration: MaiFileWorkspaceConfiguration
  let rootURL: URL
  let additionalDirectoryURLs: [URL]
  let additionalFileURLs: Set<URL>
  private let searchEntryLimit: Int

  init(configuration: MaiFileWorkspaceConfiguration, searchEntryLimit: Int = 10_000) throws {
    let configuredRoot =
      configuration.followsProcessWorkingDirectory
      ? AgentExecutionScope.directory
      : configuration.rootURL
    var isDirectory: ObjCBool = false
    guard
      FileManager.default.fileExists(
        atPath: configuredRoot.path,
        isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      throw MaiFileWorkspaceError.invalidRoot(configuredRoot.path)
    }
    self.configuration = configuration
    self.searchEntryLimit = searchEntryLimit
    rootURL = configuredRoot.resolvingSymlinksInPath().standardizedFileURL
    var directories: [URL] = []
    var files = Set<URL>()
    for url in configuration.additionalAllowedURLs {
      let resolved = url.resolvingSymlinksInPath().standardizedFileURL
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory) else {
        throw MaiFileWorkspaceError.invalidRoot(resolved.path)
      }
      if isDirectory.boolValue {
        directories.append(resolved)
      } else {
        files.insert(resolved)
      }
    }
    additionalDirectoryURLs = directories
    additionalFileURLs = files
  }

  func list(_ arguments: [String: JSONValue]) throws -> ToolOutput {
    var rawPath = arguments["path"]?.stringValue ?? ""
    var glob: MaiGlob?
    if let split = MaiGlob.splitPath(rawPath) {
      guard !split.pattern.contains("/") else {
        throw MaiFileWorkspaceError.invalidGlob(
          "'\(split.pattern)' spans folders; files_list takes a pattern for the last component only, files_find searches deeper."
        )
      }
      let pattern = try requiredGlob(split.pattern)
      rawPath = split.directory
      glob = pattern
    }
    let directory = try resolve(rawPath, allowRoot: true, mustExist: true)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      throw MaiFileWorkspaceError.notDirectory(displayPath(rawPath))
    }
    let entries = try FileManager.default.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: configuration.pathAccessPolicy == nil
        ? [.fileSizeKey, .isDirectoryKey, .isSymbolicLinkKey] : [],
      options: [.skipsHiddenFiles]
    )
    // Foundation may return /private/var aliases even when directory uses
    // /var. Rebuild entries from that checked parent, including broken links
    // whose standardizedFileURL cannot normalize the alias on its own.
    .map { directory.appendingPathComponent($0.lastPathComponent) }
    .filter { isInside($0) }
    .filter {
      directory.path != rootURL.path
        || !configuration.hiddenRootEntryNames.contains($0.lastPathComponent)
    }
    .filter { glob?.matches($0.lastPathComponent) ?? true }
    .sorted {
      $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
    }
    let visible = Array(entries.prefix(Self.maximumListEntries))
    let rows: [JSONValue] = visible.map { entry in
      let values = try? entry.resourceValues(
        forKeys: [.fileSizeKey, .isDirectoryKey, .isSymbolicLinkKey])
      let isSymbolicLink = values?.isSymbolicLink
        ?? ((try? FileManager.default.destinationOfSymbolicLink(atPath: entry.path)) != nil)
      return .object([
        "path": .string(relativePath(entry)),
        "kind": .string(
          isSymbolicLink
            ? "symlink" : values?.isDirectory == true ? "directory" : "file"),
        "bytes": .integer(values?.fileSize ?? 0),
      ])
    }
    var lines = visible.map { entry in
      let values = try? entry.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
      let suffix = values?.isDirectory == true ? "/" : " (\(values?.fileSize ?? 0) bytes)"
      return relativePath(entry) + suffix
    }
    if lines.isEmpty {
      lines = [glob.map { "(no entries match '\($0.pattern)')" } ?? "(no files)"]
    }
    if entries.count > visible.count {
      lines.append("Truncated: showing \(visible.count) of \(entries.count) entries.")
    }
    var structured: [String: JSONValue] = [
      "workspace": .string(configuration.displayName),
      "path": .string(displayPath(rawPath)),
      "entries": .array(rows),
      "truncated": .bool(entries.count > visible.count),
    ]
    if let glob { structured["pattern"] = .string(glob.pattern) }
    return ToolOutput(
      content: [.text(lines.joined(separator: "\n"))],
      structuredContent: .object(structured))
  }

  func find(_ arguments: [String: JSONValue]) async throws -> ToolOutput {
    let filter: String?
    if arguments["filter"] != nil {
      filter = try requiredText(arguments, key: "filter")
    } else {
      filter = nil
    }
    let query = arguments["query"] == nil && filter != nil
      ? "*" : try requiredText(arguments, key: "query")
    let rawPath = arguments["path"]?.stringValue ?? ""
    let directory = try resolve(rawPath, allowRoot: true, mustExist: true)
    try requireDirectory(directory, displayPath: displayPath(rawPath))
    let glob = try globPattern(query)
    let base = relativePath(directory)
    let limit = Self.searchLimit
    var matches: [(url: URL, score: Int, kind: String)] = []
    var scanned = 0
    var hitScanLimit = false
    let visit: (URL, URLResourceValues, FileManager.DirectoryEnumerator?) throws -> Bool = {
      url, values, enumerator in
      scanned += 1
      guard scanned <= searchEntryLimit else {
        hitScanLimit = true
        enumerator?.skipDescendants()
        return false
      }
      let relative = relativePath(url)
      if let filter, !relative.localizedCaseInsensitiveContains(filter) { return true }
      let score: Int
      if let glob {
        guard glob.matches(relative) || glob.matches(Self.path(relative, below: base)) else {
          return true
        }
        score = 0
      } else {
        guard let fuzzy = fuzzyScore(relative, query: query) else { return true }
        score = fuzzy
      }
      let kind = values.isDirectory == true ? "directory" : "file"
      matches.append((url, score, kind))
      return true
    }
    let searchMethod: String
    if let controlled = try await versionControlledEntries(
      at: directory, includeDirectories: true,
      limit: searchEntryLimit + 1)
    {
      searchMethod = controlled.name
      hitScanLimit = controlled.truncated
      for (url, values) in controlled.entries {
        try Task.checkCancellation()
        guard try visit(url, values, nil) else { break }
      }
    } else {
      searchMethod = "filtered-filesystem"
      try enumerateFiles(at: directory) { url, values, enumerator in
        try visit(url, values, enumerator)
      }
    }
    matches.sort {
      $0.score == $1.score
        ? relativePath($0.url).localizedStandardCompare(relativePath($1.url)) == .orderedAscending
        : $0.score < $1.score
    }
    let selected = Array(matches.prefix(limit))
    let rows = selected.map { match in
      JSONValue.object([
        "path": .string(relativePath(match.url)),
        "kind": .string(match.kind),
        "score": .integer(match.score),
      ])
    }
    var text = selected.isEmpty
      ? filter.map { "No files matched '\(query)' with filter '\($0)'." }
        ?? "No files matched '\(query)'."
      : selected.map { relativePath($0.url) + ($0.kind == "directory" ? "/" : "") }
        .joined(separator: "\n")
    if hitScanLimit {
      if selected.isEmpty { text = "No matches found in the scanned portion." }
      text += "\nSearch incomplete: stopped after \(searchEntryLimit) entries. Set path to a narrower folder, or use files_read/files_list directly for a known path."
    } else if matches.count > selected.count {
      text += "\nTruncated: showing \(selected.count) of \(matches.count) matches. Narrow path, query, or filter."
    }
    if selected.isEmpty, let glob, glob.matchesPath, !glob.pattern.contains("**") {
      text +=
        " A pattern with a slash must match the whole relative path below \(base == "." ? "the search folder" : base); **/ matches any depth, as in **/*.c."
    }
    var structured: [String: JSONValue] = [
      "query": .string(query),
      "matches": .array(rows),
      "scanned": .integer(min(scanned, searchEntryLimit)),
      "searchMethod": .string(searchMethod),
      "truncated": .bool(matches.count > selected.count || hitScanLimit),
    ]
    if let filter { structured["filter"] = .string(filter) }
    return ToolOutput(
      content: [.text(text)],
      structuredContent: .object(structured))
  }

  /// A glob for a query holding metacharacters; nil for a plain name.
  private func globPattern(_ text: String) throws -> MaiGlob? {
    MaiGlob.isPattern(text) ? try requiredGlob(text) : nil
  }

  private func requiredGlob(_ text: String, anchored: Bool = false) throws -> MaiGlob {
    guard let glob = MaiGlob(text, anchored: anchored) else {
      throw MaiFileWorkspaceError.invalidGlob("'\(text)' cannot be used as a pattern.")
    }
    return glob
  }

  /// A workspace-relative path as seen from a folder inside the workspace,
  /// so a pattern given for a search folder applies below that folder.
  private static func path(_ relative: String, below base: String) -> String {
    guard base != ".", relative.hasPrefix(base + "/") else { return relative }
    return String(relative.dropFirst(base.count + 1))
  }

  /// Compile a regular expression and, on failure, detect the common case where
  /// a backslash intended to escape a metacharacter was consumed by JSON decoding.
  /// In the tool-call JSON a single backslash is an escape for the string itself,
  /// so regex escapes must be doubled (e.g. "\\\\*") for a literal "*" to reach
  /// the NSRegularExpression parser.
  private static func compiledRegex(
    pattern: String,
    options: NSRegularExpression.Options = []
  ) throws -> NSRegularExpression {
    do {
      return try NSRegularExpression(pattern: pattern, options: options)
    } catch {
      let bareMetacharacters = CharacterSet(charactersIn: "*+?{}[]()|^$.")
      let hasBareMeta = pattern.unicodeScalars.enumerated().contains { index, scalar in
        guard bareMetacharacters.contains(scalar) else { return false }
        // A metacharacter is "bare" if it is not preceded by an odd number of backslashes.
        let prefix = pattern.prefix(index)
        let backslashCount = prefix.reversed().prefix(while: { $0 == "\\" }).count
        return backslashCount % 2 == 0
      }
      let detail: String
      if hasBareMeta {
        detail =
          "\(error.localizedDescription). The pattern contains an unescaped regex metacharacter; "
          + "in the JSON tool call backslashes must be doubled so one survives decoding "
          + "(e.g. '\\\\*' to match a literal '*', '\\\\(' for a literal '(')."
      } else {
        detail = error.localizedDescription
      }
      throw MaiFileWorkspaceError.invalidPattern(detail)
    }
  }

  func grep(_ arguments: [String: JSONValue]) async throws -> ToolOutput {
    let queries: [String]
    if let value = arguments["queries"] {
      guard let values = value.arrayValue, (1...20).contains(values.count),
        arguments["query"] == nil, arguments["regex"]?.coercedBoolValue != true,
        values.allSatisfy({ !($0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) })
      else { throw MaiFileWorkspaceError.invalidArguments("queries must contain 1-20 nonempty literal strings; do not combine with query or regex=true.") }
      queries = values.compactMap(\.stringValue)
    } else {
      queries = [try requiredText(arguments, key: "query")]
    }
    let query = queries.joined(separator: " | ")
    let literals = queries.map { (text: $0, caseSensitive: $0.contains(where: \.isUppercase)) }
    func containsLiteral(_ text: String) -> Bool {
      literals.contains { literal in
        literal.caseSensitive ? text.contains(literal.text) : text.localizedCaseInsensitiveContains(literal.text)
      }
    }
    var rawPath = arguments["path"]?.stringValue ?? ""
    var globs: [MaiGlob] = []
    if let split = MaiGlob.splitPath(rawPath) {
      rawPath = split.directory
      globs.append(try requiredGlob(split.pattern, anchored: true))
    }
    if let pattern = arguments["glob"]?.stringValue?.trimmingCharacters(
      in: .whitespacesAndNewlines), !pattern.isEmpty
    {
      globs.append(try requiredGlob(pattern))
    }
    let target = try resolve(rawPath, allowRoot: true, mustExist: true)
    let base = relativePath(target)
    let limit = Self.searchLimit
    let caseSensitive = query.contains(where: \.isUppercase)
    let useRegex = arguments["regex"]?.coercedBoolValue == true
    let expression: NSRegularExpression?
    if useRegex {
      expression = try Self.compiledRegex(
        pattern: query,
        options: caseSensitive ? [] : [.caseInsensitive])
    } else {
      expression = nil
    }
    var rows: [JSONValue] = []
    var rendered: [String] = []
    var scannedFiles = 0
    var hitLimit = false
    let scanFile: (URL, URLResourceValues) throws -> Bool = { url, values in
      guard rows.count < limit, scannedFiles < searchEntryLimit else {
        hitLimit = true
        return false
      }
      guard values.isRegularFile == true, values.isSymbolicLink != true else { return true }
      if !globs.isEmpty {
        let relative = relativePath(url)
        let below = Self.path(relative, below: base)
        guard globs.allSatisfy({ $0.matches(relative) || $0.matches(below) }) else { return true }
      }
      scannedFiles += 1
      guard (values.fileSize ?? 0) <= 5_000_000,
        let data = try? readData(at: url),
        !looksBinary(data),
        let text = String(data: data, encoding: .utf8)
      else { return true }
      // Most files do not match. Search them once rather than invoking the
      // literal matcher separately for every line.
      if expression == nil {
        guard containsLiteral(text) else { return true }
      }
      var start = text.startIndex
      var index = 0
      var matchedPath: String?
      // Split incrementally: reaching the match limit must not split the
      // remainder of a large file or allocate an array containing every line.
      while rows.count < limit {
        if index.isMultiple(of: 64) { try Task.checkCancellation() }
        let end = text[start...].firstIndex(of: "\n") ?? text.endIndex
        let line = text[start..<end]
        let matched: Bool
        if let expression {
          let line = String(line)
          matched =
            expression.firstMatch(
              in: line,
              range: NSRange(line.startIndex..<line.endIndex, in: line)) != nil
        } else {
          matched = containsLiteral(String(line))
        }
        if matched {
          let prefix = line.prefix(501)
          let clipped = prefix.count > 500 ? String(prefix.prefix(500)) + "…" : String(prefix)
          let path = matchedPath ?? relativePath(url)
          matchedPath = path
          rendered.append("\(path):\(index + 1): \(clipped)")
          rows.append(
            .object([
              "path": .string(path),
              "line": .integer(index + 1),
              "text": .string(clipped),
            ]))
        }
        guard end != text.endIndex else { break }
        start = text.index(after: end)
        index += 1
      }
      if rows.count == limit { hitLimit = true }
      return rows.count < limit
    }
    let targetValues = try target.resourceValues(forKeys: [
      .fileSizeKey, .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
    ])
    var searchMethod = "file"
    if targetValues.isDirectory == true {
      if let controlled = try await versionControlledEntries(
        at: target, includeDirectories: false,
        limit: searchEntryLimit + 1)
      {
        searchMethod = controlled.name
        if controlled.truncated { hitLimit = true }
        for (url, values) in controlled.entries {
          try Task.checkCancellation()
          guard try scanFile(url, values) else { break }
        }
      } else {
        searchMethod = "filtered-filesystem"
        try enumerateFiles(at: target) { url, values, enumerator in
          let shouldContinue = try scanFile(url, values)
          if !shouldContinue { enumerator.skipDescendants() }
          return shouldContinue
        }
      }
    } else {
      _ = try scanFile(target, targetValues)
    }
    var structured: [String: JSONValue] = [
      "query": .string(query),
      "matches": .array(rows),
      "scannedFiles": .integer(scannedFiles),
      "searchMethod": .string(searchMethod),
      "truncated": .bool(hitLimit),
    ]
    if !globs.isEmpty { structured["glob"] = .array(globs.map { .string($0.pattern) }) }
    if arguments["queries"] != nil { structured["queries"] = .array(queries.map(JSONValue.string)) }
    var text = rendered.isEmpty ? "No matching lines." : rendered.joined(separator: "\n")
    if rendered.isEmpty, scannedFiles == 0, !globs.isEmpty {
      text += " No file matched \(globs.map { "'\($0.pattern)'" }.joined(separator: " and "))."
    }
    if rendered.isEmpty, !useRegex, arguments["queries"] == nil, query.contains("|") {
      text += " The query was treated as literal text. For alternatives separated by |, set regex=true, or use queries:[\"nameA\",\"nameB\"] for literal alternatives without regex escaping."
    }
    if hitLimit {
      // File discovery and matching have separate limits. Reaching a scan
      // limit does not prove that more matches exist (or that 100 were found).
      if rows.count >= limit {
        text += "\nSearch incomplete: stopped after \(limit) matching lines; more may exist. Narrow the query."
      } else {
        text += "\nSearch incomplete: file discovery or scanning reached its limit after \(scannedFiles) files (\(rows.count) matching lines). Narrow path or glob before searching again."
      }
    }
    return ToolOutput(content: [.text(text)], structuredContent: .object(structured))
  }

  private enum ReadFormat: String {
    case auto, markdown, text
  }

  private struct FileVersion: Equatable, Sendable {
    let modified: Date
    let size: UInt64
    let inode: UInt64?

    init?(_ file: URL) {
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
        let date = attributes[.modificationDate] as? Date,
        let bytes = attributes[.size] as? NSNumber else { return nil }
      modified = date
      size = bytes.uint64Value
      inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }
  }

  func read(
    _ arguments: [String: JSONValue], ocrProvider: (any OCRProvider)?, indexWholeFile: Bool = false
  ) async throws -> ToolOutput {
    let lineRead = arguments["start_line"] != nil || arguments["end_line"] != nil
    if lineRead && (arguments["offset"] != nil || arguments["max_bytes"] != nil) {
      throw MaiFileWorkspaceError.mixedReadWindows
    }
    guard let formatName = (arguments["format"] ?? .string("auto")).stringValue,
      let format = ReadFormat(rawValue: formatName)
    else { throw MaiFileWorkspaceError.invalidReadFormat }
    let rawPath = try requiredPath(arguments, key: "path")
    let file = try resolve(rawPath, allowRoot: false, mustExist: true)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory),
      !isDirectory.boolValue
    else {
      throw MaiFileWorkspaceError.notFile(displayPath(rawPath))
    }
    let version = indexWholeFile ? FileVersion(file) : nil
    let attachment = try await convertedDocument(at: file, format: format, ocrProvider: ocrProvider)
    try Task.checkCancellation()
    let content: FileContent
    let data: Data
    if let attachment, case .file(let converted) = attachment.content, let text = converted.text {
      content = converted
      data = Data(text.utf8)
    } else {
      content = FileContent(name: file.lastPathComponent, mimeType: "text/plain")
      data = try readData(at: file)
    }
    guard !looksBinary(data) else { throw MaiFileWorkspaceError.binary(displayPath(rawPath)) }
    if lineRead {
      guard let text = String(data: data, encoding: .utf8) else {
        throw MaiFileWorkspaceError.invalidUTF8(displayPath(rawPath))
      }
      return try readLines(text, path: rawPath, arguments: arguments)
    }
    // A caller asking for an explicit range authorizes only that range.
    // Revalidate the path, policy revision and file version before each recall.
    var page = arguments
    var indexedID: String?
    if let version, let scope = IndexedSourceScope.current,
      data.count > min(scope.byteBudget, 2048), data.count <= 32_000_000,
      let fullText = String(data: data, encoding: .utf8), FileVersion(file) == version {
      let revision = configuration.confirmedPolicyRevision
      indexedID = await scope.retain(label: file.path, text: fullText) {
        configuration.pathAccessPolicy?.snapshot().revision == revision
          && (try? resolve(rawPath, allowRoot: false, mustExist: true)) == file
          && FileManager.default.isReadableFile(atPath: file.path)
          && FileVersion(file) == version
      }
      if indexedID != nil {
        page["max_bytes"] = .integer(min(640, arguments["max_bytes"]?.intValue ?? 640))
      }
    }
    let window = try textWindow(data, arguments: page, path: rawPath)
    var metadata: [String: JSONValue] = [
      "path": .string(displayPath(rawPath)),
      "format": .string(format.rawValue),
      "totalBytes": .integer(data.count),
      "offset": .integer(window.offset),
      "nextOffset": .integer(window.nextOffset),
      "truncated": .bool(window.nextOffset < data.count),
    ]
    if let attachment {
      metadata["name"] = .string(attachment.name)
      metadata["characters"] = .integer(attachment.characterCount)
      metadata["conversion"] = attachment.note.map(JSONValue.string) ?? .null
    }
    var parts: [ContentPart] = [.file(FileContent(name: content.name, mimeType: content.mimeType, text: window.text))]
    if let indexedID {
      metadata["indexed_source"] = .string(indexedID)
      parts.insert(.text("File: \(displayPath(rawPath)), \(data.count) bytes. Search the full text with context_recall source_id \(indexedID) and batched queries."), at: 0)
    }
    if attachment == nil, (arguments["offset"]?.intValue ?? 0) == 0,
      window.offset == 0, window.nextOffset == data.count
    {
      parts.append(.text("[Complete file. End of file reached.]"))
    }
    return ToolOutput(content: parts, structuredContent: .object(metadata))
  }

  private func convertedDocument(
    at file: URL, format: ReadFormat, ocrProvider: (any OCRProvider)?
  ) async throws -> DocumentAttachment?
  {
    guard format != .text else { return nil }
    let filename = file.lastPathComponent
    let kind = DocumentAttachmentImporter.kind(forFilename: filename)
    guard format == .markdown || [.pdf, .word, .epub, .image].contains(kind) else { return nil }
    let data = try DocumentAttachmentImporter.data(at: file)
    FileAccessLog.current?.record(file)
    switch DocumentAttachmentImporter.kind(for: data, filename: filename) {
    case .image:
      let provider: any OCRProvider
      if let ocrProvider {
        provider = ocrProvider
      } else {
        #if canImport(Vision)
          provider = VisionOCRProvider()
        #elseif os(macOS) || os(Linux) || os(Android) || os(Windows)
          provider = TesseractOCRProvider()
        #else
          throw OCRProviderError.unavailable("Image OCR is not available on this platform.")
        #endif
      }
      let mimeTypes = [
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
        "gif": "image/gif", "webp": "image/webp", "heic": "image/heic",
        "heif": "image/heif", "bmp": "image/bmp", "tif": "image/tiff", "tiff": "image/tiff",
      ]
      let content = try await ImageAttachmentImporter.content(
        data: data, mimeType: mimeTypes[file.pathExtension.lowercased()] ?? "application/octet-stream",
        filename: filename, mode: .ocr, ocrProvider: provider)
      try Task.checkCancellation()
      guard case .file(let converted) = content, let text = converted.text,
        text.contains(where: { !$0.isWhitespace })
      else { throw OCRProviderError.noText }
      guard text.utf8.count <= DocumentAttachmentImporter.maximumTextBytes else {
        throw DocumentImportError.textTooLarge(limit: DocumentAttachmentImporter.maximumTextBytes)
      }
      return DocumentAttachment(
        name: converted.name, content: content,
        note: "converted from image to Markdown using OCR", characterCount: text.count)
    case .pdf, .word, .epub, .html:
      return try DocumentAttachmentImporter.attachment(
        data: data, filename: filename, htmlMode: format == .markdown ? .markdown : .source)
    case .text, .json:
      // Source and JSON files retain their original text, including whitespace.
      return nil
    }
  }

  func readIndex(_ arguments: [String: JSONValue]) throws -> ToolOutput {
    let rawPath = try requiredPath(arguments, key: "path")
    let file = try resolve(rawPath, allowRoot: false, mustExist: true)
    let display = displayPath(rawPath)
    let extension_ = file.pathExtension.lowercased()
    let text: String
    let conversion: String?
    let entries: [MaiDocumentIndexer.Entry]
    if extension_ == "json" {
      let rendered = try JSONDocumentImporter.render(
        data: readData(at: file))
      text = rendered.text
      conversion = "converted from JSON to an indented outline"
      entries = rendered.sections.map {
        MaiDocumentIndexer.Entry(
          line: $0.line, title: String(repeating: "  ", count: $0.depth) + $0.title)
      }
    } else {
      let attachment = try DocumentAttachmentImporter.attachment(at: file)
      FileAccessLog.current?.record(file)
      guard case .file(let content) = attachment.content, let contentText = content.text else {
        throw MaiFileWorkspaceError.invalidUTF8(display)
      }
      text = contentText
      conversion = attachment.note
      entries =
        conversion == nil
        ? (MaiDocumentIndexer.sourceIndex(text: text, fileExtension: extension_)
          ?? MaiDocumentIndexer.markdownIndex(text: text))
        : MaiDocumentIndexer.markdownIndex(text: text)
    }
    guard !entries.isEmpty else {
      return ToolOutput(text: "No index entries found in \(display).")
    }
    var lines = [
      "Index of \(display)\(conversion.map { " (\($0))" } ?? ""): \(entries.count) entries"
    ]
    lines.append(contentsOf: entries.prefix(400).map { "\($0.line): \($0.title)" })
    if entries.count > 400 { lines.append("Truncated: showing 400 of \(entries.count) entries.") }
    return ToolOutput(
      content: [.text(lines.joined(separator: "\n"))],
      structuredContent: .object([
        "path": .string(display),
        "entries": .array(
          entries.prefix(400).map {
            .object(["line": .integer($0.line), "title": .string($0.title)])
          }),
        "truncated": .bool(entries.count > 400),
      ]))
  }

  func getFunction(_ arguments: [String: JSONValue]) throws -> ToolOutput {
    let rawPath = try requiredPath(arguments, key: "path")
    let name = try requiredText(arguments, key: "name")
    let file = try resolve(rawPath, allowRoot: false, mustExist: true)
    let source = try sourceText(at: file, path: rawPath)
    let match = try functionMatch(
      named: name,
      line: arguments["line"]?.intValue,
      text: source.text,
      file: file,
      path: rawPath,
      recoverLineMismatch: true)
    return functionOutput(match, data: source.data, path: rawPath)
  }

  func setFunction(_ arguments: [String: JSONValue]) throws -> ToolOutput {
    try requireWriteAccess()
    let rawPath = try requiredPath(arguments, key: "path")
    let name = try requiredText(arguments, key: "name")
    guard let body = arguments["body"]?.stringValue else {
      throw MaiFileWorkspaceError.missingArgument("body")
    }
    let expectedRevision = try requiredText(arguments, key: "revision")
    let bodyData = Data(body.utf8)
    guard bodyData.count <= Self.maximumWriteBytes else {
      throw MaiFileWorkspaceError.writeTooLarge(Self.maximumWriteBytes)
    }
    let file = try resolve(rawPath, allowRoot: false, mustExist: true)
    let requestedLine = arguments["line"]?.intValue

    return try Self.functionMutationLock.withLock {
      let source = try sourceText(at: file, path: rawPath)
      let match = try functionMatch(
        named: name,
        line: requestedLine,
        text: source.text,
        file: file,
        path: rawPath)
      let bodyRange = match.bodyByteOffset..<(match.bodyByteOffset + match.bodyByteSize)
      let currentRevision = MaiSourceFunctionLocator.revision(of: source.data[bodyRange])
      guard currentRevision == expectedRevision else {
        throw MaiFileWorkspaceError.functionChanged(name, currentRevision)
      }

      var updated = Data()
      updated.reserveCapacity(source.data.count - match.bodyByteSize + bodyData.count)
      updated.append(source.data[..<match.bodyByteOffset])
      updated.append(bodyData)
      updated.append(source.data[(match.bodyByteOffset + match.bodyByteSize)...])
      guard updated.count <= Self.maximumSourceFileBytes else {
        throw MaiFileWorkspaceError.fileTooLarge(Self.maximumSourceFileBytes)
      }
      guard let updatedText = String(data: updated, encoding: .utf8) else {
        throw MaiFileWorkspaceError.invalidUTF8(displayPath(rawPath))
      }
      let validated = try functionMatch(
        named: name,
        line: match.declarationLine,
        text: updatedText,
        file: file,
        path: rawPath)
      guard validated.bodyByteOffset == match.bodyByteOffset,
        validated.bodyByteSize == bodyData.count
      else {
        throw MaiFileWorkspaceError.invalidFunctionBody(name)
      }

      let diff = MaiUnifiedDiff.render(
        old: source.text, new: updatedText, path: displayPath(rawPath))
      if updated != source.data { try updated.write(to: file, options: [.atomic]) }
      let newRevision = MaiSourceFunctionLocator.revision(
        of: updated[validated.bodyByteOffset..<(validated.bodyByteOffset + validated.bodyByteSize)])
      return mutationOutput(
        "Replaced body of \(name) in \(displayPath(rawPath)).",
        path: rawPath,
        diff: diff,
        extra: functionMetadata(validated, revision: newRevision))
    }
  }

  func readRange(_ arguments: [String: JSONValue]) throws -> ToolOutput {
    let rawPath = try requiredPath(arguments, key: "path")
    let file = try resolve(rawPath, allowRoot: false, mustExist: true)
    let text: String
    switch file.pathExtension.lowercased() {
    case "docx", "pdf", "epub", "json":
      let attachment = try DocumentAttachmentImporter.attachment(at: file)
      FileAccessLog.current?.record(file)
      guard case .file(let content) = attachment.content, let contentText = content.text else {
        throw MaiFileWorkspaceError.invalidUTF8(displayPath(rawPath))
      }
      text = contentText
    default:
      text = try plainText(at: file, path: rawPath)
    }
    return try readLines(text, path: rawPath, arguments: arguments)
  }

  private func readLines(_ text: String, path: String, arguments: [String: JSONValue]) throws
    -> ToolOutput
  {
    let lines = Self.documentLines(text)
    let start = arguments["start_line"]?.intValue ?? 1
    guard start >= 1 else { throw MaiFileWorkspaceError.invalidReadStartLine(start) }
    guard start <= lines.count else {
      throw MaiFileWorkspaceError.lineOutOfRange(start, lines.count)
    }
    let end = arguments["end_line"]?.intValue ?? start + min(199, lines.count - start)
    guard end >= start else { throw MaiFileWorkspaceError.invalidReadLineRange(start, end) }
    let finalEnd = min(end, start + min(999, lines.count - start))
    let rendered = (start...finalEnd).map { "\($0): \(lines[$0 - 1])" }
    return ToolOutput(content: [
      .text(
        (["File: \(displayPath(path)), lines \(start)-\(finalEnd) of \(lines.count)"] + rendered)
          .joined(separator: "\n"))
    ])
  }

  func replaceRange(_ arguments: [String: JSONValue]) throws -> ToolOutput {
    try requireWriteAccess()
    let rawPath = try requiredPath(arguments, key: "path")
    let file = try resolve(rawPath, allowRoot: false, mustExist: true)
    let text = try plainText(at: file, path: rawPath)
    let start = try requiredInteger(arguments, key: "start_line")
    let end = arguments["end_line"]?.intValue ?? start
    let replacement = arguments["content"]?.stringValue ?? ""
    guard replacement.utf8.count <= Self.maximumWriteBytes else {
      throw MaiFileWorkspaceError.writeTooLarge(Self.maximumWriteBytes)
    }
    let edit = try Self.replacingLineRange(
      in: text, startLine: start, endLine: end, replacement: replacement)
    try Data(edit.text.utf8).write(to: file, options: .atomic)
    let action =
      edit.removedLineCount == 0 ? "Inserted" : edit.insertedLineCount == 0 ? "Deleted" : "Replaced"
    // The new numbering is what the next edit needs; without it models
    // re-read the whole file to find out where their lines ended up.
    let placed =
      edit.insertedLineCount == 0
      ? "lines \(start)-\(max(start, end)) removed"
      : edit.insertedLineCount == 1
        ? "now line \(start)" : "now lines \(start)-\(start + edit.insertedLineCount - 1)"
    return mutationOutput(
      "\(action) in \(displayPath(rawPath)): \(placed) of \(edit.totalLineCount).",
      path: rawPath,
      diff: MaiUnifiedDiff.render(old: text, new: edit.text, path: displayPath(rawPath)))
  }

  private struct PatchedFile {
    var url: URL
    var path: String
    var original: String
    var text: String
    var matches = 0
  }

  func patch(_ edits: [[String: JSONValue]], batch: Bool) throws -> ToolOutput {
    try requireWriteAccess()
    var files: [PatchedFile] = []
    var indices: [URL: Int] = [:]
    var totalBytes = 0
    for (index, edit) in edits.enumerated() {
      try Task.checkCancellation()
      do {
        let rawPath = try requiredPath(edit, key: "path")
        let file = try resolve(rawPath, allowRoot: false, mustExist: true)
        let fileIndex: Int
        if let existing = indices[file] {
          fileIndex = existing
        } else {
          let text = try plainText(at: file, path: rawPath)
          totalBytes += text.utf8.count
          guard totalBytes <= 50_000_000 else {
            throw MaiFileWorkspaceError.invalidArguments("A patch batch is limited to 50000000 total file bytes. Split the batch.")
          }
          fileIndex = files.count
          indices[file] = fileIndex
          files.append(PatchedFile(url: file, path: rawPath, original: text, text: text))
        }
        let result = try patchedText(files[fileIndex].text, arguments: edit)
        totalBytes += max(0, result.text.utf8.count - files[fileIndex].text.utf8.count)
        guard totalBytes <= 50_000_000 else {
          throw MaiFileWorkspaceError.invalidArguments("A patch batch is limited to 50000000 total file bytes. Split the batch.")
        }
        files[fileIndex].text = result.text
        files[fileIndex].matches += result.matches
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        var details = (error as? MaiFilePatchError)?.details ?? [:]
        details["changed"] = .bool(false)
        details["changed_paths"] = .array([])
        if batch { details["edit"] = .integer(index + 1) }
        let prefix = batch ? "Edit \(index + 1) of \(edits.count): " : ""
        throw MaiFilePatchError(
          message: prefix + error.localizedDescription
            + (batch ? " No files were changed; the entire batch was rejected. Candidates reflect earlier staged edits; correct the failing edit and resubmit the batch." : ""),
          details: details)
      }
    }
    // Verify the snapshots before committing. Individual file replacements are
    // atomic; an I/O failure during commit must report earlier successful writes.
    for file in files {
      let current = try plainText(at: file.url, path: file.path)
      guard current.utf8.elementsEqual(file.original.utf8) else {
        throw MaiFilePatchError(
          message: "'\(displayPath(file.path))' changed while preparing the patch. No files were changed. Read it again before retrying.",
          details: ["path": .string(displayPath(file.path)), "changed": .bool(false), "changed_paths": .array([])])
      }
    }
    try Task.checkCancellation()
    var changed: [JSONValue] = []
    var outputs: [ToolOutput] = []
    for file in files {
      let didChange = !file.original.utf8.elementsEqual(file.text.utf8)
      do {
        if didChange {
          // Recheck policy and link resolution at the write boundary too.
          guard try resolve(file.path, allowRoot: false, mustExist: true) == file.url else {
            throw MaiFileWorkspaceError.invalidArguments("Path '\(displayPath(file.path))' changed while preparing the patch.")
          }
          guard try plainText(at: file.url, path: file.path).utf8.elementsEqual(file.original.utf8) else {
            throw MaiFileWorkspaceError.invalidArguments("The file changed while preparing the patch; read it again before retrying.")
          }
          try Data(file.text.utf8).write(to: file.url, options: [.atomic])
          changed.append(.string(displayPath(file.path)))
        }
      } catch {
        let state = changed.isEmpty ? "No files were changed."
          : "Files already changed: " + changed.map(\.compactJSONString).joined(separator: ", ") + ". Do not retry the entire batch."
        throw MaiFilePatchError(
          message: "Could not write '\(displayPath(file.path))': \(error.localizedDescription). \(state)",
          details: ["path": .string(displayPath(file.path)), "changed": .bool(!changed.isEmpty),
            "changed_paths": .array(changed), "files": .array(outputs.compactMap(\.structuredContent))])
      }
      let diff = MaiUnifiedDiff.render(old: file.original, new: file.text, path: displayPath(file.path))
      let preview = diff.utf8.prefix(4_096)
      let truncated = preview.count < diff.utf8.count
      let completeLines = truncated ? preview.lastIndex(of: 0x0A).map { preview[..<$0] } ?? preview.prefix(0) : preview
      let lines = completeLines.isEmpty ? [] : String(decoding: completeLines, as: UTF8.self).components(separatedBy: "\n")
      outputs.append(mutationOutput(
        "Patched \(file.matches) match\(file.matches == 1 ? "" : "es") in \(displayPath(file.path)).",
        path: file.path,
        diff: diff,
        extra: ["matches": .integer(file.matches), "changed": .bool(didChange),
          "diff_lines": didChange && diff.isEmpty ? .null : .array(lines.map(JSONValue.string)),
          "diff_truncated": .bool(truncated)]))
    }
    if !batch { return outputs[0] }
    return ToolOutput(
      content: [.text(outputs.map(\.text).joined(separator: "\n\n"))],
      structuredContent: .object([
        "edits": .integer(edits.count), "changed": .bool(!changed.isEmpty),
        "changed_paths": .array(changed),
        "files": .array(outputs.compactMap(\.structuredContent)),
      ]))
  }

  private func patchedText(_ text: String, arguments: [String: JSONValue]) throws
    -> (text: String, matches: Int)
  {
    let rawPath = try requiredPath(arguments, key: "path")
    let find = try requiredText(arguments, key: "find")
    guard let replacement = arguments["replace"]?.stringValue else {
      throw MaiFileWorkspaceError.missingArgument("replace")
    }
    let expected = arguments["expected_matches"]?.intValue ?? 1
    guard (1...100).contains(expected) else { throw MaiFileWorkspaceError.invalidMatchCount }
    let patched: String
    let matchCount: Int
    if arguments["regex"]?.coercedBoolValue == true {
      let expression = try Self.compiledRegex(pattern: find)
      let range = NSRange(text.startIndex..<text.endIndex, in: text)
      let matches = expression.matches(in: text, range: range)
      guard matches.allSatisfy({ $0.range.length > 0 }) else {
        throw MaiFileWorkspaceError.emptyPatchMatch
      }
      matchCount = matches.count
      guard matchCount == expected else {
        throw patchMatchError(
          expected: expected, actual: matchCount, path: rawPath, text: text, find: find,
          replacement: replacement, regex: true)
      }
      patched = expression.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
    } else {
      matchCount = text.components(separatedBy: find).count - 1
      guard matchCount == expected else {
        throw patchMatchError(
          expected: expected, actual: matchCount, path: rawPath, text: text, find: find,
          replacement: replacement, regex: false)
      }
      patched = text.replacingOccurrences(of: find, with: replacement)
    }
    guard patched.utf8.count <= Self.maximumEditableFileBytes else {
      throw MaiFileWorkspaceError.fileTooLarge(Self.maximumEditableFileBytes)
    }
    return (patched, matchCount)
  }

  private func patchMatchError(
    expected: Int, actual: Int, path: String, text: String, find: String,
    replacement: String, regex: Bool
  ) -> MaiFilePatchError {
    var hint = "No changes were made. "
    var details: [String: JSONValue] = [
      "path": .string(displayPath(path)), "expected_matches": .integer(expected),
      "actual_matches": .integer(actual),
    ]
    if actual == 0 {
      if !regex {
        let unindentedText = text.replacingOccurrences(of: "\r\n", with: "\n")
          .replacingOccurrences(of: #"(?m)^[ \t]+"#, with: "", options: .regularExpression)
        let unindentedReplacement = replacement.replacingOccurrences(of: "\r\n", with: "\n")
          .replacingOccurrences(of: #"(?m)^[ \t]+"#, with: "", options: .regularExpression)
        if !unindentedReplacement.isEmpty, unindentedText.contains(unindentedReplacement) {
          hint += "The replacement already occurs in the current/staged file (ignoring leading indentation). Check for an overlapping or already-applied edit. "
          details["replacement_present"] = .bool(true)
        }
        if ["\\n", "\\r", "\\t"].contains(where: { find.contains($0) }) {
          hint += "find contains literal backslash escape sequences. If you intended newlines or tabs, "
            + "encode them once in JSON (\\n, \\r, \\t), not twice (\\\\n, \\\\r, \\\\t). "
        }
        if find.contains("\\\"") {
          hint += "find contains literal backslashes before double quotes. If the source has ordinary quotes, "
            + "JSON-escape those quotes only once in find and replace; the decoded arguments must contain no added backslashes. "
        }
        let normalizedText = text.replacingOccurrences(of: "\r\n", with: "\n")
        let normalizedFind = find.replacingOccurrences(of: "\r\n", with: "\n")
        if normalizedText.contains(normalizedFind) {
          hint += "The text matches after normalizing CRLF/LF line endings; preserve the file's line endings in find. "
        } else {
          let unindentedText = normalizedText.replacingOccurrences(
            of: #"(?m)^[ \t]+"#, with: "", options: .regularExpression)
          let unindentedFind = normalizedFind.replacingOccurrences(
            of: #"(?m)^[ \t]+"#, with: "", options: .regularExpression)
          if !unindentedFind.isEmpty, unindentedText.contains(unindentedFind) {
            hint += "The text matches after removing leading spaces/tabs; correct the indentation in find. "
              + "Numbered file output adds one separator space after the colon; that space is not part of the file. "
          }
        }
      }
      hint += "Read this same path with files_read or files_read_range (use files_grep to locate the text), "
        + "then correct find to match the current content, including whitespace. Do not retry the identical call."
      if !regex {
        let candidates = patchCandidates(text: text, find: find)
        if !candidates.isEmpty {
          details["candidates"] = .array(candidates)
          hint += "\nCurrent candidate text (JSON strings preserve exact whitespace; check replacement indentation too):"
          for candidate in candidates {
            if let row = candidate.objectValue {
              let clipped = row["truncated"]?.boolValue == true ? " (truncated; read this range for the full text)" : ""
              hint += "\nLine \(row["line"]?.intValue ?? 0)\(clipped): \(row["text"]?.compactJSONString ?? "")"
            }
          }
        }
      }
    } else if actual <= 100 {
      hint += "Make find more specific, or set expected_matches to \(actual) if you intend to replace every match (maximum 100)."
    } else {
      hint += "Make find more specific; expected_matches cannot exceed 100."
    }
    return MaiFilePatchError(
      message: "Expected \(expected) patch matches, found \(actual) in '\(displayPath(path))'. \(hint)",
      details: details)
  }

  /// Return a few actual source spans, never a fuzzy replacement. These let a
  /// model repair whitespace or stale context without another file read.
  private func patchCandidates(text: String, find: String) -> [JSONValue] {
    let lines = text.components(separatedBy: "\n")
    var sought = find.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    let trailingNewline = sought.last == ""
    if trailingNewline { sought.removeLast() }
    guard !sought.isEmpty, sought.count <= 40, sought.count <= lines.count else { return [] }
    func unindent(_ line: String) -> String {
      String(line.drop(while: { $0 == " " || $0 == "\t" })).trimmingCharacters(in: .newlines)
    }
    let normalized = sought.map(unindent)
    var starts: [Int] = []
    for start in 0...(lines.count - sought.count) {
      if normalized.indices.allSatisfy({ unindent(lines[start + $0]) == normalized[$0] }) {
        starts.append(start)
        if starts.count == 3 { break }
      }
    }
    if starts.isEmpty {
      // Stale lines often retain their beginning (e.g. an API call with a
      // renamed argument). Require a meaningful prefix and label as candidates.
      let anchor = normalized.max(by: { $0.count < $1.count }) ?? ""
      let prefix = String(anchor.prefix(32))
      if prefix.count >= 12 {
        starts = Array(lines.indices.filter { unindent(lines[$0]).hasPrefix(prefix) }.prefix(3))
      }
    }
    return starts.map { start in
      let end = min(lines.count, start + sought.count)
      let candidate = lines[start..<end].joined(separator: "\n")
        + (trailingNewline && end < lines.count ? "\n" : "")
      return .object([
        "line": .integer(start + 1), "text": .string(String(candidate.prefix(2_000))),
        "truncated": .bool(candidate.count > 2_000),
      ])
    }
  }

  func createDirectory(_ arguments: [String: JSONValue]) throws -> ToolOutput {
    try requireWriteAccess()
    let rawPath = try requiredPath(arguments, key: "path")
    let destination = try resolve(rawPath, allowRoot: false, mustExist: false)
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory) {
      guard isDirectory.boolValue else {
        throw MaiFileWorkspaceError.notDirectory(displayPath(rawPath))
      }
      return mutationOutput("Directory already exists: \(displayPath(rawPath))", path: rawPath)
    }
    try requireCreatedParentsAllowed(destination)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    return mutationOutput("Created directory \(displayPath(rawPath))", path: rawPath)
  }

  func write(_ arguments: [String: JSONValue]) throws -> ToolOutput {
    try requireWriteAccess()
    if arguments["create_directory"]?.coercedBoolValue == true {
      return try createDirectory(arguments)
    }
    let rawPath = try requiredPath(arguments, key: "path")
    let destination = try resolve(rawPath, allowRoot: false, mustExist: false)
    guard let content = arguments["content"]?.stringValue else {
      throw MaiFileWorkspaceError.missingArgument("content")
    }
    let data = Data(content.utf8)
    guard data.count <= Self.maximumWriteBytes else {
      throw MaiFileWorkspaceError.writeTooLarge(Self.maximumWriteBytes)
    }
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    {
      throw MaiFileWorkspaceError.notFile(displayPath(rawPath))
    }
    try requireCreatedParentsAllowed(destination.deletingLastPathComponent())
    try FileManager.default.createDirectory(
      at: destination.deletingLastPathComponent(),
      withIntermediateDirectories: true)
    let mode: FileWriteMode
    if let modeString = arguments["mode"]?.stringValue,
       let parsed = FileWriteMode(rawValue: modeString) {
      mode = parsed
    } else {
      mode = .create
    }

    let fileExists = FileManager.default.fileExists(atPath: destination.path)

    switch mode {
    case .create:
      if fileExists {
        throw MaiFileWorkspaceError.fileAlreadyExists(displayPath(rawPath))
      }
      try data.write(to: destination, options: [.atomic])
    case .append:
      if fileExists {
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
      } else {
        try data.write(to: destination, options: [.atomic])
      }
    case .overwrite:
      try data.write(to: destination, options: [.atomic])
    }

    FileAccessLog.current?.record(destination)
    return mutationOutput(
      "\(mode == .append ? "Appended" : "Wrote") \(data.count) bytes to \(displayPath(rawPath))",
      path: rawPath,
      extra: ["bytes": .integer(data.count), "appended": .bool(mode == .append)])
  }

  func rename(_ arguments: [String: JSONValue]) throws -> ToolOutput {
    try requireWriteAccess()
    let rawPath = try requiredPath(arguments, key: "path")
    let newPath = try requiredPath(arguments, key: "new_path")
    let source = try resolve(rawPath, allowRoot: false, mustExist: true, followFinalSymlink: false)
    let destination = try resolve(newPath, allowRoot: false, mustExist: false)
    guard !FileManager.default.fileExists(atPath: destination.path) else {
      throw MaiFileWorkspaceError.alreadyExists(displayPath(newPath))
    }
    var parentIsDirectory: ObjCBool = false
    guard
      FileManager.default.fileExists(
        atPath: destination.deletingLastPathComponent().path,
        isDirectory: &parentIsDirectory),
      parentIsDirectory.boolValue
    else {
      throw MaiFileWorkspaceError.notDirectory(
        relativePath(destination.deletingLastPathComponent()))
    }
    try FileManager.default.moveItem(at: source, to: destination)
    FileAccessLog.current?.record(source)
    FileAccessLog.current?.record(destination)
    return mutationOutput(
      "Renamed \(displayPath(rawPath)) to \(displayPath(newPath))",
      path: newPath,
      extra: ["previousPath": .string(displayPath(rawPath))])
  }

  private static let maximumArchiveBytes = 50_000_000
  private static let maximumArchiveOutputBytes = 100_000_000
  private static let maximumArchiveEntries = 10_000

  func archive(_ arguments: [String: JSONValue], extracting: Bool) async throws -> ToolOutput {
    try requireWriteAccess()
    let path = try requiredPath(arguments, key: "path")
    let destinationPath = try requiredPath(arguments, key: "destination")
    let source = try resolve(path, allowRoot: !extracting, mustExist: true, followFinalSymlink: false)
    guard (try? FileManager.default.destinationOfSymbolicLink(atPath: source.path)) == nil else {
      throw MaiFileWorkspaceError.outsideWorkspace(path)
    }
    let destination = try resolve(destinationPath, allowRoot: false, mustExist: false)
    let manager = FileManager.default
    guard !manager.fileExists(atPath: destination.path),
      (try? manager.destinationOfSymbolicLink(atPath: destination.path)) == nil
    else { throw MaiFileWorkspaceError.alreadyExists(destinationPath) }
    let operation = extracting ? "files_unzip" : "files_zip"
    let entries: [ZipArchiveEntry]
    if extracting {
      let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
      guard values.isRegularFile == true else { throw MaiFileWorkspaceError.notFile(path) }
      guard (values.fileSize ?? 0) <= Self.maximumArchiveBytes else { throw ZipArchiveError.tooLarge }
      let data = try readData(at: source)
      guard data.count <= Self.maximumArchiveBytes else { throw ZipArchiveError.tooLarge }
      entries = try ZipArchiveReader.entries(
        in: data, maximumUncompressedBytes: Self.maximumArchiveOutputBytes)
    } else {
      let sourceIsDirectory = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
      var files = [source]
      if sourceIsDirectory {
        var enumerationError: Error?
        guard let enumerator = manager.enumerator(
          at: source, includingPropertiesForKeys: Array(Self.searchResourceKeys),
          errorHandler: { _, error in
            enumerationError = error
            return false
          })
        else { throw MaiFileWorkspaceError.notDirectory(path) }
        files = []
        var visited = 0
        while let url = enumerator.nextObject() as? URL {
          try Task.checkCancellation()
          visited += 1
          guard visited <= Self.maximumArchiveEntries else { throw ZipArchiveError.tooLarge }
          guard !isInHiddenRootEntry(url) else {
            enumerator.skipDescendants()
            continue
          }
          let values = try url.resourceValues(forKeys: Self.searchResourceKeys)
          guard values.isSymbolicLink != true else {
            throw MaiFileWorkspaceError.outsideWorkspace(url.path)
          }
          if values.isDirectory != true { files.append(url) }
        }
        if let enumerationError { throw enumerationError }
      }
      let authorized = try await configuration.authorizing(paths: files.map(\.path), operation: operation)
      let workspace = try MaiFileWorkspace(configuration: authorized)
      var packed: [ZipArchiveEntry] = []
      var total = 0
      for file in files.sorted(by: { $0.path < $1.path }) {
        try Task.checkCancellation()
        let checked = try workspace.resolve(file.path, allowRoot: false, mustExist: true)
        let values = try checked.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw MaiFileWorkspaceError.notFile(file.path) }
        guard (values.fileSize ?? 0) <= Self.maximumArchiveBytes - total else {
          throw ZipArchiveError.tooLarge
        }
        let data = try readData(at: checked)
        guard data.count <= Self.maximumArchiveBytes - total else { throw ZipArchiveError.tooLarge }
        total += data.count
        let name = sourceIsDirectory
          ? String(checked.path.dropFirst(source.path == "/" ? 1 : source.path.count + 1)) : file.lastPathComponent
        packed.append(ZipArchiveEntry(path: name, data: data))
      }
      entries = packed
    }
    guard entries.count <= Self.maximumArchiveEntries else { throw ZipArchiveError.tooLarge }
    var names = Set<String>()
    for entry in entries {
      let components = entry.path.components(separatedBy: "/")
      guard !entry.path.hasPrefix("~"), !entry.path.contains("\0"), !entry.path.contains("\\"), !entry.path.contains(":"),
        !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
        entry.path.utf8.count <= Int(UInt16.max), names.insert(entry.path).inserted
      else { throw ZipArchiveError.corruptEntry(entry.path) }
    }
    if extracting {
      let paths = entries.map { destination.appendingPathComponent($0.path).path }
      let authorized = try await configuration.authorizing(paths: paths, operation: operation)
      let workspace = try MaiFileWorkspace(configuration: authorized)
      for path in paths { _ = try workspace.resolve(path, allowRoot: false, mustExist: false) }
    }
    try requireCreatedParentsAllowed(destination.deletingLastPathComponent())
    try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    if extracting {
      let staging = destination.deletingLastPathComponent().appendingPathComponent(".unzip-\(UUID().uuidString)")
      try manager.createDirectory(at: staging, withIntermediateDirectories: false)
      defer { try? manager.removeItem(at: staging) }
      for entry in entries {
        try Task.checkCancellation()
        let file = staging.appendingPathComponent(entry.path)
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try entry.data.write(to: file, options: [.withoutOverwriting])
      }
      try manager.moveItem(at: staging, to: destination)
    } else {
      let data = ZipArchiveWriter.archive(entries: entries.map { (path: $0.path, data: $0.data) })
      guard data.count <= Self.maximumArchiveBytes else { throw ZipArchiveError.tooLarge }
      try data.write(to: destination, options: [.withoutOverwriting])
    }
    FileAccessLog.current?.record(destination)
    return mutationOutput(
      "\(extracting ? "Extracted" : "Packed") \(entries.count) files to \(displayPath(destinationPath))",
      path: destinationPath, extra: ["files": .integer(entries.count)])
  }

  private func requireCreatedParentsAllowed(_ directory: URL) throws {
    var ancestor = directory
    while !FileManager.default.fileExists(atPath: ancestor.path) {
      guard isInside(ancestor) else { throw MaiFileWorkspaceError.outsideWorkspace(ancestor.path) }
      let parent = ancestor.deletingLastPathComponent()
      guard parent != ancestor else { break }
      ancestor = parent
    }
  }

  func delete(_ arguments: [String: JSONValue]) throws -> ToolOutput {
    try requireWriteAccess()
    let rawPath = try requiredPath(arguments, key: "path")
    let target = try resolve(rawPath, allowRoot: false, mustExist: true, followFinalSymlink: false)
    let isSymbolicLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: target.path)) != nil
    var isDirectory: ObjCBool = false
    _ = FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory)
    if !isSymbolicLink, isDirectory.boolValue, arguments["recursive"]?.coercedBoolValue != true {
      let entries = try FileManager.default.contentsOfDirectory(atPath: target.path)
      guard entries.isEmpty else {
        throw MaiFileWorkspaceError.recursiveRequired(displayPath(rawPath))
      }
    }
    try FileManager.default.removeItem(at: target)
    FileAccessLog.current?.record(target)
    return mutationOutput("Deleted \(displayPath(rawPath))", path: rawPath)
  }

  private func readData(at file: URL) throws -> Data {
    let data = try Data(contentsOf: file, options: [.mappedIfSafe])
    FileAccessLog.current?.record(file)
    return data
  }

  private func plainText(at file: URL, path: String) throws -> String {
    let data = try readData(at: file)
    guard data.count <= Self.maximumEditableFileBytes else {
      throw MaiFileWorkspaceError.fileTooLarge(Self.maximumEditableFileBytes)
    }
    guard !looksBinary(data) else { throw MaiFileWorkspaceError.binary(displayPath(path)) }
    guard let text = String(data: data, encoding: .utf8) else {
      throw MaiFileWorkspaceError.invalidUTF8(displayPath(path))
    }
    return text
  }

  private func sourceText(at file: URL, path: String) throws -> (data: Data, text: String) {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory),
      !isDirectory.boolValue
    else { throw MaiFileWorkspaceError.notFile(displayPath(path)) }
    let data = try readData(at: file)
    guard data.count <= Self.maximumSourceFileBytes else {
      throw MaiFileWorkspaceError.fileTooLarge(Self.maximumSourceFileBytes)
    }
    guard !looksBinary(data) else { throw MaiFileWorkspaceError.binary(displayPath(path)) }
    guard let text = String(data: data, encoding: .utf8) else {
      throw MaiFileWorkspaceError.invalidUTF8(displayPath(path))
    }
    return (data, text)
  }

  private func functionMatch(
    named name: String,
    line: Int?,
    text: String,
    file: URL,
    path: String,
    recoverLineMismatch: Bool = false
  ) throws -> MaiSourceFunctionLocator.Match {
    var matches = MaiSourceFunctionLocator.matches(
      named: name,
      in: text,
      fileExtension: file.pathExtension)
    if let line {
      let atLine = matches.filter { $0.declarationLine == line }
      if !recoverLineMismatch || !atLine.isEmpty { matches = atLine }
    }
    guard !matches.isEmpty else {
      throw MaiFileWorkspaceError.functionNotFound(name, displayPath(path))
    }
    guard matches.count == 1 else {
      throw MaiFileWorkspaceError.functionAmbiguous(name, matches.map(\.declarationLine))
    }
    return matches[0]
  }

  private func functionOutput(
    _ match: MaiSourceFunctionLocator.Match,
    data: Data,
    path: String
  ) -> ToolOutput {
    let functionRange = match.byteOffset..<(match.byteOffset + match.byteSize)
    let bodyRange = match.bodyByteOffset..<(match.bodyByteOffset + match.bodyByteSize)
    let revision = MaiSourceFunctionLocator.revision(of: data[bodyRange])
    let source = String(decoding: data[functionRange], as: UTF8.self)
    let heading = [
      "Function \(match.name) in \(displayPath(path))",
      "Lines: \(match.startLine)-\(match.endLine); UTF-8 bytes: \(match.byteOffset)-\(match.byteOffset + match.byteSize) (\(match.byteSize) bytes)",
      "Body lines: \(match.bodyStartLine)-\(match.bodyEndLine); UTF-8 bytes: \(match.bodyByteOffset)-\(match.bodyByteOffset + match.bodyByteSize) (\(match.bodyByteSize) bytes)",
      "Revision: \(revision)",
    ].joined(separator: "\n")
    var metadata = functionMetadata(match, revision: revision)
    metadata["path"] = .string(displayPath(path))
    return ToolOutput(
      content: [.text(heading + "\n\n" + source)],
      structuredContent: .object(metadata))
  }

  private func functionMetadata(
    _ match: MaiSourceFunctionLocator.Match,
    revision: String
  ) -> [String: JSONValue] {
    [
      "name": .string(match.name),
      "declarationLine": .integer(match.declarationLine),
      "startLine": .integer(match.startLine),
      "endLine": .integer(match.endLine),
      "byteOffset": .integer(match.byteOffset),
      "byteSize": .integer(match.byteSize),
      "bodyStartLine": .integer(match.bodyStartLine),
      "bodyEndLine": .integer(match.bodyEndLine),
      "bodyByteOffset": .integer(match.bodyByteOffset),
      "bodyByteSize": .integer(match.bodyByteSize),
      "revision": .string(revision),
    ]
  }

  private static func documentLines(_ text: String) -> [String] {
    guard !text.isEmpty else { return [] }
    var lines = text.components(separatedBy: "\n")
    if lines.last == "" { lines.removeLast() }
    return lines
  }

  private static func replacingLineRange(
    in text: String,
    startLine: Int,
    endLine: Int,
    replacement: String
  ) throws -> (text: String, removedLineCount: Int, insertedLineCount: Int, totalLineCount: Int) {
    guard startLine >= 1, endLine >= startLine - 1 else {
      throw MaiFileWorkspaceError.invalidLineRange
    }
    let lines = documentLines(text)
    guard startLine <= lines.count + 1, endLine <= lines.count else {
      throw MaiFileWorkspaceError.lineOutOfRange(max(startLine, endLine), lines.count)
    }
    var replacementLines = replacement.components(separatedBy: "\n")
    if replacementLines.last == "" { replacementLines.removeLast() }
    var result = Array(lines[0..<(startLine - 1)])
    result.append(contentsOf: replacementLines)
    result.append(contentsOf: lines[endLine...])
    var newText = result.joined(separator: "\n")
    if text.hasSuffix("\n"), !newText.isEmpty { newText += "\n" }
    return (newText, endLine - startLine + 1, replacementLines.count, result.count)
  }

  func resolve(
    _ rawPath: String,
    allowRoot: Bool,
    mustExist: Bool,
    preserveWhitespace: Bool = false,
    followFinalSymlink: Bool = true
  ) throws -> URL {
    let trimmed =
      preserveWhitespace ? rawPath : rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    var candidate: URL
    if NSString(string: trimmed).isAbsolutePath || trimmed.hasPrefix("~") {
      // An absolute path is fine as long as it points inside the workspace:
      // models often repeat the directory a shell command just printed.
      candidate =
        URL(fileURLWithPath: AgentHome.expandUserPath(trimmed))
        .standardizedFileURL
      if !isInside(candidate) {
        if !followFinalSymlink {
          candidate = candidate.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent(candidate.lastPathComponent).standardizedFileURL
        } else {
          candidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        }
      }
    } else {
      candidate =
        rootURL.appendingPathComponent(trimmed.isEmpty ? "." : trimmed)
        .standardizedFileURL
    }
    guard isInside(candidate) else { throw MaiFileWorkspaceError.outsideWorkspace(rawPath) }
    // Rename/delete operate on the directory entry itself, including dangling
    // symlinks. Resolve its parents, but never turn unlink into target deletion.
    if !followFinalSymlink,
      (try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path)) != nil
    {
      let entry = candidate.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        .appendingPathComponent(candidate.lastPathComponent).standardizedFileURL
      guard isInside(entry) else { throw MaiFileWorkspaceError.outsideWorkspace(rawPath) }
      return entry
    }
    guard allowRoot || !isWorkspaceRoot(candidate) else {
      throw MaiFileWorkspaceError.rootNotAllowed
    }
    if FileManager.default.fileExists(atPath: candidate.path) {
      let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
      guard isInside(resolved) else { throw MaiFileWorkspaceError.outsideWorkspace(rawPath) }
      guard allowRoot || !isWorkspaceRoot(resolved) else {
        throw MaiFileWorkspaceError.rootNotAllowed
      }
      return resolved
    }
    guard !mustExist else { throw MaiFileWorkspaceError.notFound(displayPath(rawPath)) }

    var ancestor = candidate.deletingLastPathComponent()
    while !isWorkspaceRoot(ancestor), !FileManager.default.fileExists(atPath: ancestor.path) {
      ancestor.deleteLastPathComponent()
    }
    let resolvedAncestor = ancestor.resolvingSymlinksInPath().standardizedFileURL
    // An exact file grant need not grant its parent. Check the reconstructed
    // destination after resolving the existing ancestor's symlinks instead.
    let suffix = candidate.path.dropFirst(ancestor.path == "/" ? 1 : ancestor.path.count + 1)
    let resolvedDestination = resolvedAncestor.appendingPathComponent(String(suffix))
      .standardizedFileURL
    guard isInside(resolvedDestination) else {
      throw MaiFileWorkspaceError.outsideWorkspace(rawPath)
    }
    return resolvedDestination
  }

  // VDB uses the same path checks and source traversal as the Files tools.
  func vectorPath(_ path: String, mustExist: Bool = true) throws -> URL {
    let url = try resolve(path, allowRoot: true, mustExist: mustExist)
    guard !isInHiddenRootEntry(url),
      !MaiVectorDatabase.contains(source: relativePath(url), in: ".pmai")
    else {
      throw MaiFileWorkspaceError.outsideWorkspace(path)
    }
    return url
  }

  func vectorSource(_ url: URL) -> String { relativePath(url) }

  func vectorIndexURL() throws -> URL {
    if let homeURL = configuration.projectHomeURL,
      !FileManager.default.fileExists(atPath: rootURL.appendingPathComponent(".pmai").path) {
      let home = AgentHome(rootURL: homeURL)
      let project = try home.loadProject(atWorkingDirectory: rootURL)
        ?? home.openProject(atWorkingDirectory: rootURL)
      let directory = home.storageDirectory(for: project)
      let snapshot = directory.appendingPathComponent("vdb.json")
      for item in [directory, snapshot, snapshot.appendingPathExtension("lock")] {
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: item.path)) == nil else {
          throw MaiVectorDatabaseError.invalidIndex("the index storage cannot be a symbolic link")
        }
      }
      return snapshot
    }
    let directory = rootURL.appendingPathComponent(".pmai")
    let snapshot = rootURL.appendingPathComponent(MaiVectorDatabaseStore.relativePath)
    for item in [directory, snapshot] {
      guard (try? FileManager.default.destinationOfSymbolicLink(atPath: item.path)) == nil else {
        throw MaiVectorDatabaseError.invalidIndex(
          "the index file and its .pmai directory cannot be symbolic links")
      }
    }
    let url = try resolve(MaiVectorDatabaseStore.relativePath, allowRoot: false, mustExist: false)
    guard isInside(url, directory: rootURL) else {
      throw MaiFileWorkspaceError.outsideWorkspace(MaiVectorDatabaseStore.relativePath)
    }
    return url
  }

  func vectorFiles(at target: URL) async throws -> [URL] {
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: target.path, isDirectory: &directory) else {
      throw MaiFileWorkspaceError.notFound(relativePath(target))
    }
    if !directory.boolValue { return [target] }
    let maximum = 2000
    if let entries = try await versionControlledEntries(at: target, includeDirectories: false, limit: maximum + 1) {
      guard !entries.truncated, entries.entries.count <= maximum else {
        throw MaiVectorDatabaseError.invalidIndex("index at most 2,000 files at a time; select a smaller folder")
      }
      return try entries.entries.map { try vectorPath($0.0.path) }.sorted { $0.path < $1.path }
    }
    var files: [URL] = []
    var visited = 0
    try enumerateFiles(at: target) { url, values, _ in
      visited += 1
      guard visited <= 20_000, files.count < maximum || values.isDirectory == true else {
        throw MaiVectorDatabaseError.invalidIndex("index at most 2,000 files at a time; select a smaller folder")
      }
      if values.isRegularFile == true { files.append(try vectorPath(url.path)) }
      return true
    }
    return files.sorted { $0.path < $1.path }
  }

  private func enumerateFiles(
    at directory: URL,
    _ visit: (URL, URLResourceValues, FileManager.DirectoryEnumerator) throws -> Bool
  ) throws {
    guard
      let enumerator = FileManager.default.enumerator(
        at: directory,
        includingPropertiesForKeys: configuration.pathAccessPolicy == nil
          ? Array(Self.searchResourceKeys) : [],
        options: [.skipsHiddenFiles, .skipsPackageDescendants])
    else {
      throw MaiFileWorkspaceError.notDirectory(relativePath(directory))
    }
    while let url = enumerator.nextObject() as? URL {
      try Task.checkCancellation()
      guard isInside(url) else {
        enumerator.skipDescendants()
        continue
      }
      let values = try url.resourceValues(forKeys: Self.searchResourceKeys)
      if shouldExcludeFromSourceSearch(url, values: values, below: directory) {
        if values.isDirectory == true { enumerator.skipDescendants() }
        continue
      }
      if values.isSymbolicLink == true {
        if values.isDirectory == true { enumerator.skipDescendants() }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard isInside(resolved) else { continue }
      }
      if directory.path == rootURL.path,
        configuration.hiddenRootEntryNames.contains(url.lastPathComponent),
        url.deletingLastPathComponent().standardizedFileURL.path == rootURL.path
      {
        if values.isDirectory == true { enumerator.skipDescendants() }
        continue
      }
      guard try visit(url, values, enumerator) else { break }
    }
  }

  /// Returns tracked and untracked-but-not-ignored files. Directories are
  /// reconstructed from those paths so files_find retains its folder matches.
  /// Failure to detect or invoke a VCS is intentionally a cache miss: callers
  /// use the portable filtered filesystem walk instead.
  private func versionControlledEntries(
    at directory: URL,
    includeDirectories: Bool,
    limit: Int
  ) async throws -> VersionControlledEntries? {
    // VCS enumeration can inspect paths before our per-entry checks. A filtered
    // filesystem walk prunes protected subtrees before visiting their contents.
    if let policy = configuration.pathAccessPolicy, (policy.snapshot().hidden != .allow || policy.snapshot().sensitive != .allow) {
      return nil
    }
    if configuration.pathAccessPolicy?.snapshot().rules.contains(where: {
      $0.access != .allow
        && ($0.contains(directory) || MaiFileAccessPolicy.contains($0.url, in: directory))
    }) == true
    {
      return nil
    }
    #if os(macOS) || os(Linux)
      guard let repository = repository(containing: directory) else { return nil }
      let environment = ProcessInfo.processInfo.environment
      let command = repository.kind == .git ? "git" : "hg"
      guard let executable = try? MaiHostProcess.resolve(command, environment: environment) else {
        return nil
      }
      let relativeDirectory = path(relativeTo: repository.url, child: directory) ?? "."
      var arguments: [String]
      switch repository.kind {
      case .git:
        arguments = [
          "ls-files", "--cached", "--others", "--exclude-standard", "--deduplicate", "-z",
          "--",
        ]
      case .mercurial:
        arguments = [
          "status", "--modified", "--added", "--clean", "--unknown", "--no-status",
          "--print0",
        ]
      }
      if relativeDirectory != "." { arguments.append(relativeDirectory) }

      let outcome: MaiHostProcessOutcome
      do {
        outcome = try await MaiHostProcess.run(
          executable: executable.executable,
          arguments: executable.arguments + arguments,
          workingDirectory: repository.url,
          environment: environment,
          stdin: nil,
          timeout: 5,
          outputLimit: 8_000_000,
          outputMode: .inline)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        return nil
      }
      guard outcome.exitCode == 0, !outcome.timedOut, outcome.stdoutDropped == 0 else {
        return nil
      }

      var candidates = Set<URL>()
      for bytes in outcome.stdout.split(separator: 0, omittingEmptySubsequences: true) {
        let relative = String(decoding: bytes, as: UTF8.self)
        let file = repository.url.appendingPathComponent(relative).standardizedFileURL
        guard isInside(file), isInside(file, directory: directory) else { continue }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory),
          !isDirectory.boolValue,
          let values = try? file.resourceValues(forKeys: Self.searchResourceKeys),
          !isInHiddenRootEntry(file),
          !shouldExcludeFromSourceSearch(file, values: values, below: directory)
        else { continue }
        candidates.insert(file)
        if includeDirectories {
          var parent = file.deletingLastPathComponent().standardizedFileURL
          while parent.path != directory.path, isInside(parent, directory: directory) {
            candidates.insert(parent)
            parent = parent.deletingLastPathComponent().standardizedFileURL
          }
        }
      }

      // A folder the VCS lists nothing for (ignored by a parent repository, say)
      // is searched like any other folder rather than reported empty.
      guard !candidates.isEmpty else { return nil }
      let eligible = candidates.sorted {
        $0.path.localizedStandardCompare($1.path) == .orderedAscending
      }
      let selected = eligible.prefix(limit)
      let entries = selected.compactMap { url -> (URL, URLResourceValues)? in
        guard let values = try? url.resourceValues(forKeys: Self.searchResourceKeys) else {
          return nil
        }
        return (url, values)
      }
      return VersionControlledEntries(
        name: repository.kind.rawValue,
        entries: entries,
        truncated: eligible.count > selected.count)
    #else
      return nil
    #endif
  }

  private func repository(containing directory: URL) -> (kind: RepositoryKind, url: URL)? {
    var candidate = directory.standardizedFileURL
    while true {
      for kind in [RepositoryKind.git, .mercurial]
      where FileManager.default.fileExists(
        atPath: candidate.appendingPathComponent(kind.marker).path)
      {
        return (kind, candidate)
      }
      let parent = candidate.deletingLastPathComponent().standardizedFileURL
      guard parent.path != candidate.path else { break }
      candidate = parent
    }
    return nil
  }

  private func shouldExcludeFromSourceSearch(
    _ url: URL,
    values: URLResourceValues,
    below directory: URL
  ) -> Bool {
    guard let relative = path(relativeTo: directory, child: url) else { return true }
    let components = relative.split(separator: "/").map(String.init)
    guard !components.contains(where: { $0.hasPrefix(".") }) else { return true }
    let directoryNames = values.isDirectory == true ? components : Array(components.dropLast())
    return directoryNames.contains {
      Self.commonNonSourceDirectories.contains($0.lowercased())
    }
  }


  private func path(relativeTo directory: URL, child: URL) -> String? {
    let parentPath = directory.standardizedFileURL.path
    let childPath = child.standardizedFileURL.path
    guard childPath.hasPrefix(parentPath + "/") else { return nil }
    return String(childPath.dropFirst(parentPath.count + 1))
  }

  private func isInside(_ url: URL, directory: URL) -> Bool {
    let parentPath = directory.standardizedFileURL.path
    let childPath = url.standardizedFileURL.path
    return childPath.hasPrefix(parentPath + "/")
  }

  private func isInsideOrEqual(_ url: URL, directory: URL) -> Bool {
    url.standardizedFileURL.path == directory.standardizedFileURL.path || isInside(url, directory: directory)
  }

  private func isWorkspaceRoot(_ url: URL) -> Bool {
    let resolved = url.resolvingSymlinksInPath().standardizedFileURL
    return resolved.path == rootURL.path || additionalDirectoryURLs.contains { $0.path == resolved.path }
  }

  private func isInHiddenRootEntry(_ url: URL) -> Bool {
    guard let relative = path(relativeTo: rootURL, child: url),
      let first = relative.split(separator: "/").first
    else { return false }
    return configuration.hiddenRootEntryNames.contains(String(first))
  }

  private func requireDirectory(_ url: URL, displayPath: String) throws {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      throw MaiFileWorkspaceError.notDirectory(displayPath)
    }
  }

  private func textWindow(
    _ data: Data,
    arguments: [String: JSONValue],
    path: String
  ) throws -> (text: String, offset: Int, nextOffset: Int) {
    let requestedOffset = min(max(arguments["offset"]?.intValue ?? 0, 0), data.count)
    let limit = min(
      max(arguments["max_bytes"]?.intValue ?? Self.defaultReadLimit, 1),
      Self.maximumReadLimit)
    var offset = requestedOffset
    while offset < data.count, data[offset] & 0xC0 == 0x80 { offset += 1 }
    var end = offset + min(limit, data.count - offset)
    while end > offset, end < data.count, data[end] & 0xC0 == 0x80 { end -= 1 }
    // A tiny page must still consume one complete scalar, or nextOffset stalls.
    if end == offset, offset < data.count {
      end += 1
      while end < data.count, end - offset < 4, data[end] & 0xC0 == 0x80 { end += 1 }
    }
    // Decode once. Invalid bytes inside a page are an error, not a reason to
    // repeatedly decode shorter prefixes and silently lose the rest of the file.
    guard let text = String(data: data[offset..<end], encoding: .utf8) else {
      throw MaiFileWorkspaceError.invalidUTF8(displayPath(path))
    }
    return (text, offset, end)
  }

  private func fuzzyScore(_ candidate: String, query: String) -> Int? {
    let candidate = candidate.lowercased()
    let query = query.lowercased()
    let name = (candidate as NSString).lastPathComponent
    if name == query { return 0 }
    if candidate == query { return 1 }
    if let range = name.range(of: query) {
      return 10 + name.distance(from: name.startIndex, to: range.lowerBound) + name.count
        - query.count
    }
    if let range = candidate.range(of: query) {
      return 30 + candidate.distance(from: candidate.startIndex, to: range.lowerBound)
    }
    var queryIndex = query.startIndex
    var gaps = 0
    var lastMatch: String.Index?
    for index in candidate.indices where queryIndex < query.endIndex {
      guard candidate[index] == query[queryIndex] else { continue }
      if let lastMatch { gaps += candidate.distance(from: lastMatch, to: index) - 1 }
      lastMatch = index
      query.formIndex(after: &queryIndex)
    }
    return queryIndex == query.endIndex ? 100 + gaps + candidate.count - query.count : nil
  }

  private func isInside(_ url: URL) -> Bool {
    if configuration.pathAccessPolicy != nil { return configuration.permits(url) }
    return isInsideOrEqual(url, directory: rootURL)
      || additionalDirectoryURLs.contains { isInsideOrEqual(url, directory: $0) }
      || additionalFileURLs.contains(url.resolvingSymlinksInPath().standardizedFileURL)
  }

  private func relativePath(_ url: URL) -> String {
    // Listings must name the entry itself so deleting a listed link cannot
    // accidentally turn into deleting its target.
    var resolvedPath = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
      .appendingPathComponent(url.lastPathComponent).standardizedFileURL.path
    // Keep subsequent tool calls on the authorized workspace spelling, including
    // paths returned by listings and continuation hints for partial reads.
    if let link = configuration.followedSymlinks
      .filter({ MaiFileAccessPolicy.contains(URL(fileURLWithPath: resolvedPath), in: $0.target) })
      .max(by: { $0.target.path.count < $1.target.path.count })
    {
      let suffix = resolvedPath.dropFirst(link.target.path == "/" ? 1 : link.target.path.count + 1)
      resolvedPath = link.source.appendingPathComponent(String(suffix)).standardizedFileURL.path
    }
    if resolvedPath == rootURL.path { return "." }
    if resolvedPath.hasPrefix(rootURL.path + "/") {
      return String(resolvedPath.dropFirst(rootURL.path.count + 1))
    }
    if additionalDirectoryURLs.contains(where: { isInsideOrEqual(url, directory: $0) }) {
      return url.path
    }
    if additionalFileURLs.contains(url.resolvingSymlinksInPath().standardizedFileURL) {
      return url.path
    }
    if configuration.pathAccessPolicy != nil { return resolvedPath }
    let lexicalRoot = configuration.rootURL.standardizedFileURL.path
    let lexicalPath = url.standardizedFileURL.path
    if lexicalPath == lexicalRoot { return "." }
    if lexicalPath.hasPrefix(lexicalRoot + "/") {
      return String(lexicalPath.dropFirst(lexicalRoot.count + 1))
    }
    return url.lastPathComponent
  }

  private func displayPath(_ path: String) -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty || trimmed == "." ? configuration.displayName : trimmed
  }

  private func requiredPath(
    _ arguments: [String: JSONValue],
    key: String
  ) throws -> String {
    guard let value = arguments[key]?.stringValue,
      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      throw MaiFileWorkspaceError.missingArgument(key)
    }
    return value
  }

  private func requiredText(
    _ arguments: [String: JSONValue],
    key: String
  ) throws -> String {
    guard let value = arguments[key]?.stringValue,
      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      throw MaiFileWorkspaceError.missingArgument(key)
    }
    return value
  }

  private func requiredInteger(_ arguments: [String: JSONValue], key: String) throws -> Int {
    guard let value = arguments[key]?.intValue else {
      throw MaiFileWorkspaceError.missingArgument(key)
    }
    return value
  }

  private func requireWriteAccess() throws {
    guard configuration.writeEnabled else { throw MaiFileWorkspaceError.writeDisabled }
  }

  private func looksBinary(_ data: Data) -> Bool {
    data.prefix(8_192).contains(0)
  }

  private func mutationOutput(
    _ text: String,
    path: String,
    diff: String? = nil,
    extra: [String: JSONValue] = [:]
  ) -> ToolOutput {
    var values: [String: JSONValue] = ["path": .string(displayPath(path))]
    values.merge(extra) { _, new in new }
    let rendered = diff.map { $0.isEmpty ? text : text + "\n" + $0 } ?? text
    if let diff, values["changed"] == nil { values["changed"] = .bool(!diff.isEmpty) }
    return ToolOutput(content: [.text(rendered)], structuredContent: .object(values))
  }
}

private struct MaiFilePatchError: LocalizedError {
  var message: String
  var details: [String: JSONValue]
  var errorDescription: String? { message }
}

private enum MaiFileWorkspaceError: LocalizedError {
  case invalidArguments(String)
  case invalidRoot(String)
  case missingArgument(String)
  case outsideWorkspace(String)
  case rootNotAllowed
  case notFound(String)
  case notFile(String)
  case notDirectory(String)
  case binary(String)
  case invalidUTF8(String)
  case invalidReadFormat
  case mixedReadWindows
  case alreadyExists(String)
  case fileAlreadyExists(String)
  case recursiveRequired(String)
  case writeTooLarge(Int)
  case fileTooLarge(Int)
  case invalidReadStartLine(Int)
  case invalidReadLineRange(Int, Int)
  case invalidLineRange
  case lineOutOfRange(Int, Int)
  case writeDisabled
  case invalidPattern(String)
  case invalidGlob(String)
  case invalidMatchCount
  case emptyPatchMatch
  case invalidPath(String)
  case functionNotFound(String, String)
  case functionAmbiguous(String, [Int])
  case functionChanged(String, String)
  case invalidFunctionBody(String)

  var errorDescription: String? {
    switch self {
    case .invalidArguments(let message): message
    case .invalidRoot(let path): "Files workspace '\(path)' is not an accessible directory."
    case .missingArgument(let name): "\(name) is required."
    case .outsideWorkspace(let path): "Path '\(path)' is outside the configured workspace."
    case .rootNotAllowed: "This operation cannot target the workspace root."
    case .notFound(let path): "'\(path)' does not exist."
    case .notFile(let path): "'\(path)' is not a file; files_list lists a folder."
    case .notDirectory(let path): "'\(path)' is not a folder; files_read reads a file."
    case .binary(let path): "'\(path)' appears to be binary; text files only."
    case .invalidUTF8(let path): "'\(path)' is not valid UTF-8 text."
    case .invalidReadFormat: "format must be auto, markdown, or text."
    case .mixedReadWindows:
      "Use start_line/end_line for a line range or offset/max_bytes for byte paging, not both."
    case .alreadyExists(let path): "'\(path)' already exists."
    case .fileAlreadyExists(let path):
      "'\(path)' already exists. Use mode: .append to add to the end, or mode: .overwrite to replace the whole file; use files_patch to edit part of it."
    case .recursiveRequired(let path):
      "Directory '\(path)' is not empty; set recursive=true to delete it."
    case .writeTooLarge(let limit): "A single write is limited to \(limit) bytes."
    case .fileTooLarge(let limit):
      "The file is larger than \(limit) bytes; use files_read with offsets instead."
    case .invalidReadStartLine(let start):
      "start_line=\(start) is invalid: line reads require start_line >= 1."
    case .invalidReadLineRange(let start, let end):
      "end_line=\(end) is before start_line=\(start). Line reads require end_line >= start_line. end_line is an absolute, inclusive line number. To read N lines, use end_line=start_line+N-1, or omit end_line to read up to 200 lines."
    case .invalidLineRange:
      "Line ranges must be 1-based and inclusive. Use end_line=start_line-1 to insert."
    case .lineOutOfRange(let line, let count): "Line \(line) is outside this file's \(count) lines."
    case .writeDisabled: "File changes are disabled for this tool source."
    case .invalidPattern(let detail): "Invalid regular expression: \(detail)"
    case .invalidGlob(let message): "Invalid pattern: \(message)"
    case .invalidMatchCount: "expected_matches must be between 1 and 100."
    case .emptyPatchMatch: "The regular expression must not match an empty range."
    case .invalidPath(let path): "Could not change the current directory to '\(path)'."
    case .functionNotFound(let name, let path):
      "Could not find a complete function named '\(name)' in '\(path)'. Use files_read_index to inspect the available declarations."
    case .functionAmbiguous(let name, let lines):
      "Function '\(name)' is ambiguous; pass one of these declaration lines: \(lines.map(String.init).joined(separator: ", "))."
    case .functionChanged(let name, let revision):
      "Function '\(name)' changed since it was read. Call files_get_function again and use revision '\(revision)'."
    case .invalidFunctionBody(let name):
      "The replacement body changes the structural bounds of '\(name)'; check delimiters and indentation."
    }
  }
}

extension MaiFileWorkspaceError {
  /// Where paths are resolved from, for the errors a wrong path produces, so
  /// a model can correct itself instead of guessing.
  func pathHint(root: String) -> String {
    switch self {
    case .outsideWorkspace, .notFound, .notDirectory, .notFile:
      " The workspace is \(root): give paths relative to it, or absolute paths inside it."
    default:
      ""
    }
  }
}
