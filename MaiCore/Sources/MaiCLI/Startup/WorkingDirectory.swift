import Foundation
import MaiCore
import MaiACP

extension MaiCLI {
  static func startupDirectory(
    _ path: String, option: String, environment: [String: String]
  ) throws -> URL {
    let expanded = AgentHome.expandUserPath(path, environment: environment)
    let url = URL(fileURLWithPath: expanded, relativeTo: AgentExecutionScope.directory)
      .standardizedFileURL.resolvingSymlinksInPath()
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else { throw CLIError.notDirectory(option, url.path) }
    return url
  }

  static func enterStartupDirectory(_ url: URL) throws {
    guard FileManager.default.changeCurrentDirectoryPath(url.path) else {
      throw CLIError.cannotChangeDirectory(url.path)
    }
  }

  static func selectStartupWorktree(
    _ options: CLIOptions, home: AgentHome, environment: [String: String]
  ) throws -> URL {
    let git = LocalGitWorkspace(directory: AgentExecutionScope.directory, environment: environment)
    if let name = options.worktree { return try git.createWorktree(name: name) }
    guard let selector = options.reuseWorktree, let repository = try git.repository() else {
      throw JSONRPCError.invalidParams("Start inside the Git repository whose worktree you want to open.")
    }
    let checkout = try repository.checkout(matching: selector, relativeTo: git.directory.path)
    let directory = URL(fileURLWithPath: checkout.path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
    #if os(macOS) || os(Linux)
    if environment["PMAI_BOX_ID"] == nil,
      try ProjectBoxes(home: home, environment: environment).find(at: directory)?.enabled == true {
      throw ProjectBoxes.Failure("This checkout is boxed. Start pmai with --cd or --box to enter its environment.")
    }
    #endif
    return directory
  }
}

extension CLIOptions {
  /// Explicit launch paths stay relative to --cd when the REPL moves into the checkout.
  mutating func resolveWorktreeLaunchPaths(home: AgentHome, environment: [String: String]) {
    func resolve(_ path: String) -> String {
      URL(fileURLWithPath: AgentHome.expandUserPath(path, environment: environment)).standardizedFileURL.path
    }
    if homePath != nil || environment[AgentHome.environmentVariable]?
      .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
      homePath = home.rootURL.path
    }
    configPath = configPath.map(resolve)
    statePath = statePath.map(resolve)
    historyPath = historyPath.map(resolve)
    pluginPaths = pluginPaths.map(resolve)
    imagePaths = imagePaths.map(resolve)
  }
}
