import Foundation
import MaiACP
import MaiStandardTools

public enum CodingWorkspace {
  public static func pair(_ uri: String, id: UUID) async throws -> RemoteHostConnection {
    var profile = try ACPRemoteConnection.parse(uri.trimmingCharacters(in: .whitespacesAndNewlines))
    if profile.requiresApproval == true {
      let client = ACPClient(configuration: .init(command: profile.name, webSocketURL: profile.url,
        bearerToken: profile.token, forwirohInvitation: profile.forwirohInvitation))
      profile.token = try await client.requestPairing(clientID: id.uuidString.lowercased(), name: "ForgeMai")
      profile.requiresApproval = false
      profile.forwirohInvitation = nil
    }
    return RemoteHostConnection(profile)
  }

  public static func open(_ path: String, on connection: WorkspaceConnection) async throws -> (String, String) {
    guard let chunk = try await connection.request(.init(.read, path: path)).chunk,
      chunk.size == chunk.data.count, !chunk.data.contains(0),
      let text = String(data: chunk.data, encoding: .utf8) else {
      throw WorkspaceFileError("Open a UTF-8 text file up to 512 KiB.")
    }
    return (text, chunk.version)
  }
}
