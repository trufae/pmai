import Foundation
import MaiACP
import MaiCore
import MaiForge

/// Keep one sessionless ACP client for concurrent repository work on a machine.
final class RemoteGitHub: Sendable {
  private let client: ACPClient

  init(_ host: RemoteHostConnection) throws {
    guard case .remote(let client, _) = try host.workspace() else {
      throw JSONRPCError.invalidParams("GitHub CLI requires a pmai ACP host.")
    }
    self.client = client
  }

  deinit {
    Task { [client] in await client.disconnect() }
  }

  func transport(cwd: String) -> GitHubCLI {
    GitHubCLI(run: { [self] script, args, stdin in
      var fields: [String: JSONValue] = [
        "script": .string(script), "args": .array(args.map(JSONValue.string)), "output": .string("inline")
      ]
      if let stdin { fields["stdin"] = .string(stdin) }
      let result = try await client.runTool(cwd: cwd, call: .init(id: UUID().uuidString,
        name: "run_shell", arguments: .object(fields)))
      guard !result.isError else {
        throw JSONRPCError.invalidParams("Check run_shell access and write permissions on the pmai host.")
      }
      return result.text
    }, transfer: { [self] path, size, destination in
      let workspace = WorkspaceConnection.remote(client, cwd: cwd)
      guard let destination else {
        let data = try await workspace.read(path, maximumSize: 64 * 1024 * 1024)
        guard data.count == size else { throw ForgeError.invalidResponse }
        return data
      }
      try Data().write(to: destination)
      let handle = try FileHandle(forWritingTo: destination)
      defer { try? handle.close() }
      var version: String?
      var offset = 0
      while offset < size {
        try Task.checkCancellation()
        let response = try await workspace.request(.init(.read, path: path, offset: offset, version: version))
        guard let chunk = response.chunk, chunk.size == size, version == nil || chunk.version == version,
          !chunk.data.isEmpty, chunk.data.count <= size - offset else { throw ForgeError.invalidResponse }
        try handle.write(contentsOf: chunk.data)
        version = chunk.version
        offset += chunk.data.count
      }
      return Data()
    })
  }
}
