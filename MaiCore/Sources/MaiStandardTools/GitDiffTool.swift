import Foundation
import MaiCore

struct MaiGitDiffTool: AgentTool {
  static let name = "git_diff"
  let configuration: MaiFileWorkspaceConfiguration

  let definition = ToolDefinition(
    name: Self.name,
    description: "Read the staged or unstaged patch for tracked files in the local Git workspace.",
    parameters: [
      .init(name: "scope", type: "string", description: "unstaged (default) or staged.", required: false),
      .init(name: "path", type: "string", description: "Literal workspace-relative file or folder. Omit for the whole workspace.", required: false),
    ],
    annotations: .init(readOnly: true, idempotent: true, openWorld: false, approval: .confirm))

  func approvalEnvironment(arguments: JSONValue) throws -> ToolApprovalEnvironment {
    let root = configuration.effectiveRootURL.path
    return .init(workingDirectory: root, allowedPaths: [root],
      sandbox: "Git diff output is limited to files allowed by the workspace's Files policy.")
  }

  func call(arguments: JSONValue, context: ToolExecutionContext) async throws -> ToolOutput {
    #if os(macOS) || os(Linux) || os(Android) || os(Windows)
    let arguments = arguments.objectValue ?? [:]
    let scope = arguments["scope"]?.stringValue ?? "unstaged"
    guard scope == "unstaged" || scope == "staged" else {
      throw WorkspaceFileError("scope must be unstaged or staged.")
    }
    let root = configuration.effectiveRootURL
    let path = arguments["path"]?.stringValue ?? "."
    let target = root.appendingPathComponent(path).standardizedFileURL
    guard !path.isEmpty, !path.contains("\0"), !NSString(string: path).isAbsolutePath,
      !path.split(separator: "/").contains(".."), MaiFileAccessPolicy.contains(target, in: root)
    else { throw WorkspaceFileError("Use a literal path inside the Git workspace.") }
    let authorized = try await configuration.authorizing(paths: [target.path], operation: Self.name)
    guard authorized.permits(target) else { throw WorkspaceFileError("The path is outside the permitted workspace.") }

    // Ignore inherited repository overrides and prevent lazy object fetching.
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
    environment["GIT_NO_LAZY_FETCH"] = "1"
    environment["GIT_ALLOW_PROTOCOL"] = ""
    let directories = LocalExecutable.searchPath(in: environment).filter { path in
      #if os(Windows)
      path.hasPrefix("\\\\") || path.range(of: #"^[a-zA-Z]:[\\/]"#, options: .regularExpression) != nil
      #else
      path.hasPrefix("/")
      #endif
    }
    let git = try LocalExecutable.resolve("git", environment: environment, searchPath: directories)
    let options = ["--no-pager", "--no-optional-locks", "-c", "core.fsmonitor=false"]
    if scope == "unstaged" {
      // Git can apply clean filters when comparing worktree data, even with textconv disabled.
      let filters = try await CapturedProcess.run(git, arguments: options + [
        "config", "--includes", "--null", "--name-only", "--get-regexp", #"^filter\..*\.(clean|process|required)$"#,
      ], environment: environment, directory: root, timeout: 10, outputLimit: 16_384, checkExit: false)
      guard filters.exitCode == 0 || (filters.exitCode == 1 && filters.stderr.isEmpty) else {
        throw WorkspaceFileError("Could not read the Git filter configuration.")
      }
      let keys = Set(String(decoding: filters.stdout, as: UTF8.self).split(separator: "\0"))
      environment["GIT_CONFIG_COUNT"] = String(keys.count)
      for (index, key) in keys.enumerated() {
        environment["GIT_CONFIG_KEY_\(index)"] = String(key)
        environment["GIT_CONFIG_VALUE_\(index)"] = key.hasSuffix(".required") ? "false" : ""
      }
    }
    var diff = options + ["diff", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames",
      "--ignore-submodules=all", "--relative"]
    if scope == "staged" { diff.append("--cached") }
    let listing = try await CapturedProcess.run(git, arguments: diff + ["--name-only", "-z", "--", ":(literal)" + path],
      environment: environment, directory: root, timeout: 10)
    let names = listing.stdout.split(separator: 0)
    func allowedPath(_ name: Data.SubSequence) -> String? {
      guard let path = String(bytes: name, encoding: .utf8) else { return nil }
      let file = root.appendingPathComponent(path).standardizedFileURL
      return MaiFileAccessPolicy.contains(file, in: root) && authorized.permits(file) ? path : nil
    }
    let paths = names.compactMap(allowedPath)
    let omitted = paths.count < names.count ? "\nSome paths were omitted by workspace access rules." : ""
    guard !paths.isEmpty else { return ToolOutput(text: "No accessible \(scope) changes." + omitted) }
    let allowedNames = Set(paths)
    // A literal pathspec can match descendants when a file becomes a directory.
    let excluded = names.compactMap { String(bytes: $0, encoding: .utf8) }
      .filter { !allowedNames.contains($0) }.map { ":(exclude,literal)" + $0 }
    let pathspecs = paths.map { ":(literal)" + $0 } + excluded
    guard pathspecs.reduce(0, { $0 + $1.utf8.count + 1 }) <= 24_000 else {
      throw WorkspaceFileError("Too many changed paths. Supply a narrower path.")
    }
    let result = try await CapturedProcess.run(git, arguments: diff + ["--raw", "-z", "--patch", "--"] + pathspecs,
      environment: environment, directory: root, timeout: 10)
    guard !result.stdout.isEmpty else { return ToolOutput(text: "No accessible \(scope) changes." + omitted) }
    // Validate the paths from the patch invocation itself in case the index or
    // worktree changed after the listing. --no-renames gives one path per record.
    guard let separator = result.stdout.range(of: Data([0, 0])) else {
      throw WorkspaceFileError("Git returned an incomplete diff.")
    }
    let records = result.stdout[..<separator.lowerBound].split(separator: 0)
    guard !records.isEmpty, records.count.isMultiple(of: 2),
      stride(from: 1, to: records.count, by: 2).allSatisfy({ index in
        guard let path = allowedPath(records[index]) else { return false }
        return allowedNames.contains(path)
      })
    else { throw WorkspaceFileError("The diff paths changed during inspection. Retry with a narrower path.") }
    let limit = min(30_000, context.suggestedOutputBytes ?? 30_000)
    let content = String(decoding: result.stdout[separator.upperBound...], as: UTF8.self)
    let preview = String(content.prefix(limit))
    let truncated = preview == content ? "" : "\n[Diff truncated. Supply a narrower path.]"
    return ToolOutput(text: (preview.isEmpty ? "No accessible \(scope) changes." : preview) + truncated + omitted)
    #else
    throw WorkspaceFileError("Local Git diffs are unavailable on this platform.")
    #endif
  }
}
