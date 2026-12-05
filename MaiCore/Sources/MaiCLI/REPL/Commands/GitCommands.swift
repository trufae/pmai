import Foundation
import MaiACP
import MaiCore

enum GitWorktreeChoice: Equatable {
  case existing(String)
  case new(name: String, base: String)
}

struct REPLRemoteGit: Sendable {
  let host: RemoteHostConnection
  let cwd: String

  func use<Value>(_ operation: (WorkspaceConnection) async throws -> Value) async throws -> Value {
    let connection = try host.workspace(cwd: cwd)
    do {
      let value = try await operation(connection)
      await connection.close()
      return value
    } catch {
      await connection.close()
      throw error
    }
  }
}

extension MaiCLI {
  static func worktreeConversations(_ worktrees: [WorkspaceGitRepository.Worktree], home: AgentHome)
    throws -> [String: [String]]
  {
    let paths = worktrees.map(\.path).sorted { $0.count > $1.count }
    var chats: [String: [String]] = [:]
    for project in try home.loadProjectIndex().orderedProjects {
      guard let path = paths.first(where: { project.workingDirectory == $0 || project.workingDirectory.hasPrefix($0 + "/") }) else { continue }
      let labels = try home.chatStore(for: project).loadSummaries().filter { !$0.isArchived }
        .map { "\($0.displayTitle) · \($0.agentID)" }
      chats[path, default: []].append(contentsOf: labels)
    }
    return chats
  }

  static let gitHelp = """
    /git                          Show the current checkout and Git branch
    /git branch [NAME]            Pick or switch to a local branch
    /git worktree [PATH|BRANCH]    Pick or open an existing checkout
    /git worktree list            List available checkouts and their conversations
    /git worktree new [NAME] [--from REF]
                                  Create and open a worktree (default base HEAD)
    /fork [MESSAGE]                Fork the conversation in the current checkout
    /fork --worktree [NAME] [--from REF] [-- MESSAGE]
                                  Fork the conversation into a new worktree
    /fork --reuse PATH|BRANCH [-- MESSAGE]
                                  Fork the conversation into an existing worktree
    """

  static func newGitWorktree(_ fields: [String]) throws -> GitWorktreeChoice {
    let hasName = fields.first.map { !$0.hasPrefix("-") } ?? false
    let rest = fields.dropFirst(hasName ? 1 : 0)
    guard rest.isEmpty || rest.count == 2 && rest.first == "--from" else {
      throw JSONRPCError.invalidParams("Use an optional worktree name and --from REF.")
    }
    return .new(name: hasName ? fields[0] : "", base: rest.last ?? "HEAD")
  }

  static func gitForkArguments(_ input: String) throws -> (choice: GitWorktreeChoice?, message: String) {
    let first = input.split(maxSplits: 1, whereSeparator: \.isWhitespace).first ?? ""
    guard first == "--worktree" || first.hasPrefix("--worktree=") || first == "--reuse" || first == "--" else {
      return (nil, input)
    }
    let fields = try shellWords(input, stopAtDoubleDash: true)
    let separator = fields.firstIndex(of: "--") ?? fields.endIndex
    let options = fields[..<separator]
    let message = separator == fields.endIndex ? "" : fields.dropFirst(separator + 1).first ?? ""
    if options.isEmpty { return (nil, message) }
    let arguments = Array(options.dropFirst())
    if first == "--reuse" {
      guard arguments.count == 1 else {
        throw JSONRPCError.invalidParams("Usage: /fork --reuse PATH|BRANCH [-- MESSAGE]")
      }
      return (.existing(arguments[0]), message)
    }
    let name = first.hasPrefix("--worktree=") ? [String(options[0].dropFirst("--worktree=".count))] : []
    return (try newGitWorktree(name + arguments), message)
  }
}
