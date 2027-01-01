import Foundation
@testable import MaiACP
import MaiCore
import Testing

@Test func forwirohReconnectUsesTypedFailures() {
  #expect(!RemoteConnectionRecovery.shouldRetry(CancellationError()))
  #expect(RemoteConnectionRecovery.shouldRetry(InternetAccessError.offline))
  #expect(RemoteConnectionRecovery.shouldRetry(JSONRPCTransportError.closed))
  #expect(RemoteConnectionRecovery.shouldRetry(JSONRPCTransportError.timedOut("initialize")))
  #expect(RemoteConnectionRecovery.shouldRetry(ForwirohConnectionError(
    stage: .peerDial, retryable: true, detail: "Dial timed out")))
  #expect(!RemoteConnectionRecovery.shouldRetry(ForwirohConnectionError(
    stage: .peerNotPaired, retryable: false, detail: "Peer not paired")))
  #expect(!RemoteConnectionRecovery.shouldRetry(ACPClientError.gatewayUnauthorized))
  #expect(!RemoteConnectionRecovery.shouldRetry(ACPClientError.sessionRestoreFailed("Chat missing")))
}

@Test func forwirohRetriesThroughAnExtendedOutage() throws {
  let url = try #require(URL(string: "forwiroh://host/acp"))
  var delay = 1
  for next in [2, 4, 8, 16, 16, 16] {
    delay = try #require(RemoteConnectionRecovery.nextReconnectDelay(after: delay, for: url))
    #expect(delay == next)
  }
  let direct = try #require(URL(string: "wss://host/acp"))
  #expect(RemoteConnectionRecovery.nextReconnectDelay(after: 4, for: direct) == nil)
}

#if os(macOS) || os(Linux)
  @Test(arguments: [true, false]) func webSocketKeepsHTTP401DistinctFromTransportFailure(overForwiroh: Bool) async throws {
    let server = Process()
    let ready = Pipe()
    let path = overForwiroh ? "/acp" : "/my%20gateway/acp/"
    server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    server.standardOutput = ready
    server.arguments = ["-u", "-c", #"""
      import socket, sys
      with socket.socket() as server:
          server.bind(('127.0.0.1', 0))
          server.listen()
          server.settimeout(10)
          print(server.getsockname()[1], flush=True)
          connection, _ = server.accept()
          with connection:
              connection.settimeout(10)
              request = b''
              while not request.endswith(b'\r\n\r\n'):
                  data = connection.recv(8192)
                  if not data:
                      raise RuntimeError('WebSocket request closed prematurely')
                  request += data
              assert request.split(b'\r\n', 1)[0].split(b' ')[1] == sys.argv[1].encode()
              connection.sendall(b'HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n')
      """#, path]
    try server.run()
    defer {
      if server.isRunning { server.terminate() }
      server.waitUntilExit()
    }
    let port = try #require(Int(String(decoding: ready.fileHandleForReading.availableData, as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)))
    let transport = try NIOWebSocketTransport(
      url: #require(URL(string: "ws://127.0.0.1:\(port)\(path)")), bearerToken: "fixture", overForwiroh: overForwiroh)
    defer { transport.close() }
    await #expect(throws: ACPClientError.gatewayUnauthorized) {
      try await transport.waitForUpgrade()
    }
  }
#endif

#if os(macOS) || os(iOS) || os(Linux) || os(Android)
  @Test func forwirohHandshakeRetriesDoNotFloodTheTerminalOrMaskOtherErrors() throws {
    var log = ForwirohServerLog()
    let start = ContinuousClock.now
    let detail = "incoming handshake failed: protocol compliance: authentication failed: authentication failed"
    let warning = log.message(stage: "handshake", peer: nil, detail: detail, now: start)
    let first = try #require(warning)
    #expect(first.contains("authentication"))
    #expect(!first.contains("protocol compliance"))
    #expect(log.message(stage: "handshake", peer: nil, detail: detail, now: start + .seconds(1)) == nil)
    #expect(log.message(stage: "handshake", peer: nil, detail: "timeout", now: start + .seconds(2)) != nil)
    #expect(log.message(stage: "handshake", peer: "device", detail: detail, now: start + .seconds(3)) != nil)
    #expect(log.message(stage: "handshake", peer: nil, detail: detail, now: start + .seconds(60)) != nil)
  }

  private let peerID = String(repeating: "a", count: 64)

  @Test func forwirohConnectionProfileRoundTripsAndPersistsStableAddress() throws {
    let url = try #require(URL(string: "forwiroh://\(peerID)/acp"))
    var profile = try ACPRemoteConnection(
      name: "Workstation", url: url, token: "invitation-token", cwd: "/work",
      connectionProtocol: .forwiroh)
    profile.forwirohInvitation = "forwiroh:single-use-invitation"
    profile.requiresApproval = true
    #expect(try ACPRemoteConnection.parse(profile.uri()) == profile)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = ACPRemoteHostStore(directory: directory)
    profile.token = "approved-token"
    profile.requiresApproval = false
    let host = try store.pair(profile)
    #expect(host.url == url)
    #expect(store.provider(for: host).options["url"] == .string(url.absoluteString))
    #expect(try store.hosts().first?.connectionProtocol == .forwiroh)
    let index = try String(
      contentsOf: directory.appendingPathComponent("hosts.json"), encoding: .utf8)
    #expect(!index.contains("single-use-invitation"))
    #expect(!index.contains("approved-token"))
  }

  @Test func sameNamedForwirohHostsRemainIndependentlySelectable() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = ACPRemoteHostStore(directory: directory)
    var profile = try ACPRemoteConnection(name: "Studio",
      url: #require(URL(string: "forwiroh://\(peerID)/acp")), token: "first", cwd: "/work",
      connectionProtocol: .forwiroh)
    let first = try store.pair(profile)
    profile.url = try #require(URL(string: "forwiroh://\(String(repeating: "b", count: 64))/acp"))
    profile.token = "second"
    let second = try store.pair(profile)
    #expect(first.id != second.id)
    #expect(try store.host("Studio-2").url == profile.url)
    try store.rename(second, to: "Laptop")
    profile.token = "renewed"
    #expect(try store.pair(profile).id == second.id)
    #expect(try store.hosts().count == 2)
    #expect(try store.connection(for: store.host("Laptop")).token == "renewed")
    #expect(try store.connection(for: store.host("Studio")).token == "first")
  }

  @Test func forwirohRejectsMalformedOrConflictingProfiles() throws {
    for raw in [
      "forwiroh://short/acp", "forwiroh://\(peerID):80/acp",
      "forwiroh://user@\(peerID)/acp", "forwiroh://\(peerID)/other",
      "forwiroh://\(peerID)/acp?token=secret", "forwiroh://\(peerID)/acp#fragment",
    ] {
      #expect(throws: JSONRPCError.self) {
        try ACPRemoteConnection.validate(url: #require(URL(string: raw)))
      }
    }
    let url = try #require(URL(string: "forwiroh://\(peerID)/acp"))
    #expect(throws: JSONRPCError.self) {
      try ACPRemoteConnection(
        name: "bad", url: url, token: "t", cwd: "/", connectionProtocol: .local)
    }
    #expect(throws: JSONRPCError.self) {
      try ACPRemoteConnection(
        name: "bad", url: #require(URL(string: "ws://127.0.0.1/acp")), token: "t", cwd: "/",
        connectionProtocol: .forwiroh)
    }
    #expect(throws: JSONRPCError.self) { try WebSocketJSONRPCTransport(url: url) }
  }

  #if canImport(Forwiroh)
    @Test func forwirohRejectsWrongQRTargetBeforeOpeningTheEndpoint() async throws {
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: directory) }
      let remote = ForwirohRemote(directory: directory)
      let url = try #require(URL(string: "forwiroh://\(peerID)/acp"))
      let otherID = String(repeating: "b", count: 64)
      let data = try JSONEncoder().encode(["addr": ["id": otherID]])
      let invitation = "forwiroh://pair?data=" + data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")

      await #expect(throws: JSONRPCError.invalidParams("The invitation belongs to a different Forwiroh host")) {
        try await remote.pair(url: url, invitation: invitation)
      }
      #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
  #endif

#endif
