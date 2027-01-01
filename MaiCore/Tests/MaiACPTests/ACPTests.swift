import Foundation
import Testing
import MaiStandardTools

@testable import MaiACP
@testable import MaiCore

// Scripted prompts still run the full agent loop while the unit suite runs in parallel.
private let promptReplyTimeout: TimeInterval = 30

@Test("Diff highlights preserve separate edits, columns and original positions after filtering")
func workspaceDiffHighlights() {
  let changes = WorkspaceChanges.parsePatch("""
    @@ -1,3 +1,4 @@
    -#define states1 states /* decision */
    +#define states1 long /* decision, where states is redefined */
     context
    -return "🍊" + value12;
    +log();
    +return "🍊" + value13;
    """)
  func highlights(_ patch: WorkspaceChanges?) -> [[String]] {
    patch?.files.first?.lines.compactMap { line in
      guard let code = line.code else { return nil }
      return line.changedRanges.map { String(code[$0]) }
    } ?? []
  }
  #expect(highlights(changes) == [["states"], ["long", ", where states is redefined"], [], ["2"], [], ["3"]])
  #expect(highlights(changes.matching("value13")) == [["3"]])
}

@Test("Review references use the correct side of a rename even after filtering")
func workspaceReviewReferences() throws {
  let changes = WorkspaceChanges.parsePatch("""
    diff --git a/old.c b/new.c
    --- a/old.c
    +++ b/new.c
    @@ -53,2 +77,2 @@
    -before
    +after
     unchanged
    """)
  let file = try #require(changes.files.first)
  #expect(file.lines.compactMap { file.reference(for: $0) } == ["old.c:53", "new.c:77", "new.c:78"])
  let filtered = try #require(changes.matching("unchanged")?.files.first)
  #expect(filtered.lines.compactMap { filtered.reference(for: $0) } == ["new.c:78"])
}

@Test("ACP state leases report contention and release after their owner leaves scope")
func acpFileLockContention() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent("acp-lock-\(UUID())")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = directory.appendingPathComponent("session.lock")
  func holdLease() throws {
    let owner = try ACPFileLock(url: url)
    _ = withExtendedLifetime(owner) {
      #expect(throws: JSONRPCError.invalidParams("State is in use by another connection.")) {
        _ = try ACPFileLock(url: url)
      }
    }
  }
  try holdLease()
  let acquired = try ACPFileLock(url: url)
  withExtendedLifetime(acquired) {}
}

@Test("Incognito ACP keeps turns in memory and rejects workspace access")
func acpIncognitoChat() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent("acp-incognito-\(UUID())")
  defer { try? FileManager.default.removeItem(at: directory) }
  let runtime = AgentRuntime()
  let provider = ACPSettingsProvider(id: "fixture")
  try await runtime.register(provider)
  await runtime.configureMemory("Saved memory sentinel")
  await runtime.configureWorkingDirectoryContext(true)
  let (transport, worker) = PipeTransport.pair()
  let agent = IncognitoChat.agent(provider: provider.descriptor.id, model: "a")
  let server = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge(),
    sessionDirectory: directory, incognito: true)
  let serving = Task { await server.serve(on: worker) }
  let peer = JSONRPCPeer(transport: transport)
  await peer.start()
  func request(_ method: String, _ fields: [String: JSONValue] = [:]) async throws -> JSONValue {
    try await peer.request(method, params: .object(fields), timeout: promptReplyTimeout)
  }
  do {
    let response = try await request(ACP.Method.initialize, ["protocolVersion": .integer(ACP.protocolVersion)])
    let capabilities = try #require(response.objectValue?["agentCapabilities"]?.objectValue)
    #expect(capabilities["_meta"]?.objectValue?["pmai"]?.objectValue?["incognito"]?.intValue == 1)
    #expect(capabilities["loadSession"]?.boolValue == false)
    let session = try await request(ACP.Method.sessionNew)
    let id = try #require(session.objectValue?["sessionId"])
    await #expect(throws: JSONRPCError.self) { _ = try await request(ACP.Method.sessionList) }
    await #expect(throws: JSONRPCError.self) { _ = try await request(ACP.Method.workspaceFiles) }
    await #expect(throws: JSONRPCError.self) {
      _ = try await request(ACP.Method.sessionSetConfigOption,
        ["sessionId": id, "configId": .string("tools.enabled"), "value": .bool(true)])
    }
    for text in ["Private question", "Private follow-up"] {
      _ = try await request(ACP.Method.sessionPrompt, ["sessionId": id,
        "prompt": .array([.object(["type": .string("text"), "text": .string(text)])])])
    }
    let requests = await provider.requests
    #expect(requests.allSatisfy { $0.tools.isEmpty && $0.toolChoice == .none })
    #expect(requests.last?.messages.map(\.text) == [
      IncognitoChat.instructions, "Private question", "configured", "Private follow-up",
    ])
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  } catch {
    await peer.close()
    await serving.value
    throw error
  }
  await peer.close()
  await serving.value
}

#if os(Windows)
@Test("Windows ACP launches a PATH executable and preserves request data and literal arguments")
func windowsACPStdioRoundTrip() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent("acp ü \(UUID())")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let script = directory.appendingPathComponent("peer.ps1")
  try #"""
    param([string]$Literal)
    [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    while ($null -ne ($line = [Console]::ReadLine())) {
      $request = $line | ConvertFrom-Json
      @{jsonrpc='2.0'; id=$request.id; result=@{value=$request.params; argument=$Literal; cwd=[Environment]::CurrentDirectory}} |
        ConvertTo-Json -Compress -Depth 8 | ForEach-Object { [Console]::WriteLine($_) }
    }
    """#.write(to: script, atomically: false, encoding: .utf8)
  var environment = LocalProcess.mergedEnvironment(ProcessInfo.processInfo.environment)
  let system = try #require(environment["SYSTEMROOT"])
  environment = LocalProcess.mergedEnvironment(environment, overrides: [
    "PATH": system + "\\System32\\WindowsPowerShell\\v1.0"
  ])
  let literal = "spaces ü & | < > ^ % ! $(literal) quoted \"x\" slash\\"
  let transport = try StdioJSONRPCTransport.spawn(
    command: "powershell", arguments: ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script.path, literal],
    environment: environment, workingDirectory: directory)
  let peer = JSONRPCPeer(transport: transport)
  await peer.start()
  do {
    let response = try await peer.request("echo", params: .string(literal), timeout: 30)
    #expect(response.objectValue?["value"]?.stringValue == literal)
    #expect(response.objectValue?["argument"]?.stringValue == literal)
    let cwd = try #require(response.objectValue?["cwd"]?.stringValue)
    #expect(URL(fileURLWithPath: cwd).standardizedFileURL == directory.standardizedFileURL)
  } catch {
    await peer.close()
    throw error
  }
  await peer.close()
}
#endif

#if os(macOS) || os(Linux) || os(Android)
@Test("Remote PTYs retain cwd, have a controlling tty, resize, interrupt jobs and close on disconnect")
func acpInteractiveTerminal() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("acp-pty-\(UUID())")
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let runtime = AgentRuntime()
  try await runtime.register(tool: MaiRunTool(configuration: .init()))
  let (transport, worker) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime,
    agent: .init(id: "terminal", instructions: "", provider: "unused", model: "unused", toolNames: [MaiRunTool.name]),
    bridge: ACPPermissionBridge(), workspaceRoot: root)
  let serving = Task { await server.serve(on: worker) }
  let peer = JSONRPCPeer(transport: transport)
  await peer.start()
  do {
    _ = try await peer.request(ACP.Method.initialize,
      params: .object(["protocolVersion": .integer(ACP.protocolVersion)]), timeout: 10)
    func terminal(_ fields: [String: JSONValue]) async throws -> JSONValue {
      try await peer.request(ACP.Method.workspaceTerminal, params: .object(fields), timeout: 30)
    }
    await #expect(throws: JSONRPCError.self) {
      _ = try await terminal(["action": .string("open"), "cwd": .string("/"), "columns": .integer(80), "rows": .integer(24)])
    }
    let opened = try await terminal(["action": .string("open"), "cwd": .string(root.path), "columns": .integer(80), "rows": .integer(24)])
    let id = try #require(opened.objectValue?["id"]?.stringValue)
    func send(_ text: String) async throws {
      _ = try await terminal(["action": .string("write"), "id": .string(id), "data": .string(Data(text.utf8).base64EncodedString())])
    }
    func receive(until marker: String) async throws -> String {
      var bytes = Data()
      let deadline = ContinuousClock.now + .seconds(30)
      while ContinuousClock.now < deadline {
        let response = try await terminal(["action": .string("read"), "id": .string(id)])
        let chunk = try JSONDecoder().decode(RemoteTerminalChunk.self, from: JSONEncoder().encode(response))
        bytes.append(chunk.data)
        let text = String(decoding: bytes, as: UTF8.self)
        if text.contains(marker) { return text }
        guard chunk.exitCode == nil else { throw WorkspaceFileError("Terminal exited: \(text)") }
      }
      throw WorkspaceFileError("Terminal did not produce \(marker)")
    }
    // Disable echo before sending probe text so echoed commands cannot satisfy markers.
    try await send("stty -echo; printf '\\n%s\\n' 'echo-disabled'\n")
    _ = try await receive(until: "\r\necho-disabled\r\n")
    try await send("test -t 0 && test -t 1 && test -t 2 && test -r /dev/tty && printf 'tty-%s\\n' ready; mkdir sub; cd sub; printf '%s\\n' saved > data; printf 'cwd-%s\\n' retained\n")
    let output = try await receive(until: "cwd-retained")
    #expect(output.contains("tty-ready"))
    #expect(try String(contentsOf: root.appendingPathComponent("sub/data"), encoding: .utf8) == "saved\n")
    _ = try await terminal(["action": .string("resize"), "id": .string(id), "columns": .integer(101), "rows": .integer(37)])
    try await send("stty size; printf 'size-%s\\n' done\n")
    #expect(try await receive(until: "size-done").contains("37 101"))
    try await send("sh -c 'trap \"exit 130\" INT; printf \"job-%s\\n\" ready; read ignored'\n")
    _ = try await receive(until: "job-ready")
    try await send("\u{3}")
    try await send("printf 'interrupt-%s\\n' worked\n")
    _ = try await receive(until: "interrupt-worked")
    let other = try await terminal(["action": .string("open"), "cwd": .string(root.path), "columns": .integer(80), "rows": .integer(24)])
    let otherID = try #require(other.objectValue?["id"]?.stringValue)
    #expect(otherID != id)
    _ = try await terminal(["action": .string("write"), "id": .string(otherID),
      "data": .string(Data("exit 7\n".utf8).base64EncodedString())])
    var otherExit: Int?
    let deadline = ContinuousClock.now + .seconds(30)
    while otherExit == nil, ContinuousClock.now < deadline {
      let response = try await terminal(["action": .string("read"), "id": .string(otherID)])
      otherExit = try JSONDecoder().decode(RemoteTerminalChunk.self, from: JSONEncoder().encode(response)).exitCode
    }
    #expect(otherExit == 7)
    // Reattach layout must not prevent delivery of an offline shell's exit status.
    _ = try await terminal(["action": .string("resize"), "id": .string(otherID), "columns": .integer(90), "rows": .integer(25)])
    _ = try await terminal(["action": .string("close"), "id": .string(otherID)])
    let reliable = try await terminal(["action": .string("open"), "cwd": .string(root.path), "columns": .integer(80), "rows": .integer(24)])
    let reliableID = try #require(reliable.objectValue?["id"]?.stringValue)
    _ = try await terminal(["action": .string("write"), "id": .string(reliableID),
      "data": .string(Data("printf 'output-%s\\n' retained\n".utf8).base64EncodedString())])
    let first = try await terminal(["action": .string("read"), "id": .string(reliableID), "offset": .integer(0)])
    let firstChunk = try JSONDecoder().decode(RemoteTerminalChunk.self, from: JSONEncoder().encode(first))
    #expect(!firstChunk.data.isEmpty)
    let replay = try await terminal(["action": .string("read"), "id": .string(reliableID), "offset": .integer(0)])
    let replayChunk = try JSONDecoder().decode(RemoteTerminalChunk.self, from: JSONEncoder().encode(replay))
    // Until acknowledged, wire bytes must remain replayable after a lost reply.
    #expect(replayChunk.data.prefix(firstChunk.data.count) == firstChunk.data)
    _ = try await terminal(["action": .string("close"), "id": .string(reliableID)])
    try await send("printf '%s\\n' $$ > shell.pid; printf 'pid-%s\\n' saved\n")
    _ = try await receive(until: "pid-saved")
    let pid = try #require(Int32(String(contentsOf: root.appendingPathComponent("sub/shell.pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    await runtime.configureToolsEnabled(false)
    await #expect(throws: JSONRPCError.self) {
      _ = try await terminal(["action": .string("open"), "cwd": .string(root.path), "columns": .integer(80), "rows": .integer(24)])
    }
    await peer.close()
    await serving.value
    #expect(kill(pid, 0) == -1)
    #expect(errno == ESRCH)
  } catch {
    await peer.close()
    await serving.value
    throw error
  }
}
#endif

@Test("Remote native tools reject hosts that are not explicitly enabled")
func remoteWorkspaceAgentAccess() async throws {
  let tools = RemoteWorkspaceTools { [] }
  let result = try await tools.call("remote_hosts", arguments: .object([:]), owner: "chat")
  #expect(result.structuredContent == .array([]))
  for name in ["remote_run", "remote_files", "remote_terminal"] {
    await #expect(throws: WorkspaceFileError.self) {
      _ = try await tools.call(name, arguments: .object([
        "host": .string("unapproved"), "command": .string("touch forbidden"), "action": .string("open"),
      ]), owner: "chat")
    }
  }
}

@Test("Remote tools omit known-offline hosts and refuse both names and IDs")
func remoteWorkspaceUnavailableHost() async throws {
  let connection = RemoteHostConnection(try OpenCodeConnection(
    name: "Worker", url: #require(URL(string: "http://127.0.0.1:1")), token: "test", cwd: "/work"))
  let tools = RemoteWorkspaceTools {
    [.init(id: "offline-id", connection: connection, isUnavailable: true)]
  }
  let result = try await tools.call("remote_hosts", arguments: .object([:]), owner: "chat")
  #expect(result.structuredContent == .array([]))
  for host in ["Worker", "offline-id"] {
    do {
      _ = try await tools.call("remote_run", arguments: .object([
        "host": .string(host), "command": .string("echo ok"),
      ]), owner: "child")
      Issue.record("An unavailable host must not run commands")
    } catch {
      #expect(error.localizedDescription.contains("until the user reconnects it"))
    }
  }
}

@Test("The proxy preserves empty remote writes and terminal input")
func remoteWorkspaceProxyInput() throws {
  for (name, key, value) in [("remote_files", "content", ""), ("remote_terminal", "text", "\n")] {
    let resolved = ToolProxy.resolveCall(arguments: [
      "name": .string(name),
      "arguments": .object(["host": .string("worker"), "action": .string("write"), key: .string(value)]),
    ], definitions: RemoteWorkspaceTools.definitions)
    #expect(resolved.call?.argumentValues[key] == .string(value))
  }
}

@Test("ACP browses and transfers worker files without a chat, within the served root")
func acpWorkspaceFiles() async throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent("acp-browser-\(UUID())")
  let root = base.appendingPathComponent("project")
  let outside = base.appendingPathComponent("outside")
  for folder in [root, outside] {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  }
  defer { try? FileManager.default.removeItem(at: base) }
  let secret = root.appendingPathComponent("secret")
  try Data("private".utf8).write(to: secret)
  let policy = MaiFileAccessPolicy(outside: .allow) { _, _ in false }
  policy.set(.init(url: secret, access: .deny))
  let (transport, workerTransport) = PipeTransport.pair()
  let catalog = PromptCatalog(user: [UserPrompt(name: "review", text: "Review $ARGUMENTS")])
  let server = ACPServer(
    runtime: AgentRuntime(),
    agent: .init(id: "files", instructions: "", provider: "unused", model: "unused"),
    bridge: ACPPermissionBridge(), sessionDirectory: base.appendingPathComponent("sessions"),
    workspaceRoot: root, fileConfiguration: .init(rootURL: root, pathAccessPolicy: policy),
    promptCatalog: { _ in catalog })
  let serving = Task { await server.serve(on: workerTransport) }
  let peer = JSONRPCPeer(transport: transport)
  await peer.start()
  let initialized = try await peer.request(
    ACP.Method.initialize,
    params: .object(["protocolVersion": .integer(1)]), timeout: 5)
  let response = try await peer.request(ACP.Method.workspacePrompts,
    params: .object(["cwd": .string(root.path)]), timeout: 5)
  #expect(try JSONDecoder().decode(PromptCatalog.self, from: JSONEncoder().encode(response)) == catalog)
  await #expect(throws: JSONRPCError.self) {
    _ = try await peer.request(ACP.Method.workspacePrompts,
      params: .object(["cwd": .string(outside.path)]), timeout: 5)
  }
  #expect(
    initialized.objectValue?["agentCapabilities"]?.objectValue?["_meta"]?
      .objectValue?["pmai"]?.objectValue?["workspaceFiles"]?.intValue == 1)
  #expect(
    initialized.objectValue?["agentCapabilities"]?.objectValue?["_meta"]?
      .objectValue?["pmai"]?.objectValue?["permissionEditing"]?.intValue == 1)
  #expect(
    initialized.objectValue?["agentCapabilities"]?.objectValue?["_meta"]?
      .objectValue?["pmai"]?.objectValue?["yolo"]?.intValue == 1)
  func request(_ request: WorkspaceFileRequest, cwd: String? = nil) async throws
    -> WorkspaceFileResponse
  {
    let json = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(request))
    let response = try await peer.request(
      ACP.Method.workspaceFiles,
      params: .object(["cwd": .string(cwd ?? root.path), "request": json]), timeout: 5)
    return try JSONDecoder().decode(
      WorkspaceFileResponse.self, from: JSONEncoder().encode(response))
  }
  _ = try await request(.init(.mkdir, path: "new"))
  let rootListing = try #require(try await request(.init(.list)).listing)
  #expect(rootListing.writeEnabled && rootListing.entries.map(\.name) == ["new"])
  let unregisteredFolder = try #require(rootListing.entries.first?.path)
  let picked = try #require(try await request(.init(.list), cwd: unregisteredFolder).listing)
  // Enumeration can return /private/var on macOS while ACP resolves the same folder to /var.
  let expectedFolder = URL(fileURLWithPath: unregisteredFolder)
    .resolvingSymlinksInPath().standardizedFileURL
  #expect(picked.path == expectedFolder.path)
  #expect(picked.entries.isEmpty)
  await #expect(throws: JSONRPCError.self) { _ = try await request(.init(.read, path: "secret")) }
  policy.set(.init(url: root.appendingPathComponent("ask"), access: .ask))
  await #expect(throws: JSONRPCError.self) { _ = try await request(.init(.mkdir, path: "ask")) }
  let bytes = Data([0, 1, 2, 255, 0])
  let id = try #require(try await request(.init(.uploadBegin, path: "new/file.bin")).transferID)
  _ = try await request(.init(.uploadChunk, transferID: id, data: bytes))
  _ = try await request(.init(.uploadFinish, offset: bytes.count, transferID: id))
  let listing = try #require(try await request(.init(.list, path: "new")).listing)
  #expect(listing.entries.map(\.name) == ["file.bin"])
  #expect(try await request(.init(.read, path: "new/file.bin")).chunk?.data == bytes)
  for path in ["../outside", outside.path] {
    await #expect(throws: JSONRPCError.self) { _ = try await request(.init(.list, path: path)) }
  }
  await #expect(throws: JSONRPCError.self) {
    _ = try await request(.init(.list), cwd: outside.path)
  }
  #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("sessions").path))
  let abandoned = try #require(try await request(.init(.uploadBegin, path: "abandoned")).transferID)
  await peer.close()
  await serving.value
  let temporary = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp")
  #expect(
    !FileManager.default.fileExists(
      atPath: temporary.appendingPathComponent("pmai-upload-\(abandoned)").path))
}

@Test("ACP runs an enabled shell tool in the selected workspace")
func acpRunTool() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("acp-run-tool-\(UUID())")
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }

  let runtime = AgentRuntime()
  try await runtime.register(tool: MaiRunTool(configuration: .init()))
  let (transport, workerTransport) = PipeTransport.pair()
  let server = ACPServer(
    runtime: runtime,
    agent: .init(
      id: "terminal", instructions: "", provider: "unused", model: "unused",
      toolNames: [MaiRunTool.name]),
    bridge: ACPPermissionBridge(), workspaceRoot: root)
  let serving = Task { await server.serve(on: workerTransport) }
  let peer = JSONRPCPeer(transport: transport)
  await peer.start()
  _ = try await peer.request(
    ACP.Method.initialize,
    params: .object(["protocolVersion": .integer(ACP.protocolVersion)]), timeout: 5)

  let response = try await peer.request(
    ACP.Method.sessionRunTool,
    params: .object([
      "cwd": .string(root.path),
      "tool": .object([
        "name": .string(MaiRunTool.name),
        "arguments": .object(["script": .string("printf %s \"$PWD\"")]),
      ]),
    ]), timeout: 5)
  let result = try JSONDecoder().decode(ToolResult.self, from: JSONEncoder().encode(response))
  #expect(!result.isError)
  #expect(URL(fileURLWithPath: result.text).lastPathComponent == root.lastPathComponent)

  await peer.close()
  await serving.value
}

/// An in-memory transport pair, so two peers can talk without spawning a
/// process. Whatever one end sends, the other end receives.
private final class PipeTransport: JSONRPCTransport, @unchecked Sendable {
  private let outbound: AsyncStream<JSONRPCMessage>.Continuation
  private let inbound: AsyncStream<JSONRPCMessage>
  private let peerContinuation: AsyncStream<JSONRPCMessage>.Continuation

  private init(
    inbound: AsyncStream<JSONRPCMessage>,
    outbound: AsyncStream<JSONRPCMessage>.Continuation,
    peerContinuation: AsyncStream<JSONRPCMessage>.Continuation
  ) {
    self.inbound = inbound
    self.outbound = outbound
    self.peerContinuation = peerContinuation
  }

  static func pair() -> (PipeTransport, PipeTransport) {
    let (aStream, aCont) = AsyncStream<JSONRPCMessage>.makeStream(bufferingPolicy: .unbounded)
    let (bStream, bCont) = AsyncStream<JSONRPCMessage>.makeStream(bufferingPolicy: .unbounded)
    // a sends into b's stream and reads from a's stream.
    let a = PipeTransport(inbound: aStream, outbound: bCont, peerContinuation: aCont)
    let b = PipeTransport(inbound: bStream, outbound: aCont, peerContinuation: bCont)
    return (a, b)
  }

  func messages() -> AsyncStream<JSONRPCMessage> { inbound }
  func send(_ message: JSONRPCMessage) throws { outbound.yield(message) }
  func close() {
    outbound.finish()
    peerContinuation.finish()
  }
}

@Test("A JSON-RPC message keeps the 2.0 envelope and result/error shape")
func jsonRPCEncoding() throws {
  let request = JSONRPCMessage.request(id: 7, method: "session/prompt", params: .object([:]))
  let requestJSON = try JSONEncoder().encode(request)
  let requestObject = try JSONDecoder().decode(JSONValue.self, from: requestJSON).objectValue
  #expect(requestObject?["jsonrpc"]?.stringValue == "2.0")
  #expect(requestObject?["id"]?.intValue == 7)
  #expect(request.isRequest)

  // A response always carries a result key, even when null.
  let response = JSONRPCMessage.response(id: .integer(7), result: .null)
  let responseObject = try JSONDecoder().decode(
    JSONValue.self, from: JSONEncoder().encode(response)
  ).objectValue
  #expect(responseObject?.keys.contains("result") == true)
  #expect(responseObject?.keys.contains("method") == false)

  let failure = JSONRPCMessage.failure(id: .integer(7), error: .methodNotFound("x"))
  #expect(failure.error?.code == JSONRPCError.methodNotFound)
}

@Test("Two peers exchange requests, replies, and errors over a transport")
func jsonRPCPeerRoundTrip() async throws {
  let (clientTransport, serverTransport) = PipeTransport.pair()
  let server = JSONRPCPeer(
    transport: serverTransport,
    onRequest: { method, params in
      switch method {
      case "echo": return params ?? .null
      default: throw JSONRPCError.methodNotFound(method)
      }
    })
  await server.start()
  let client = JSONRPCPeer(transport: clientTransport)
  await client.start()

  let echoed = try await client.request("echo", params: .string("hi"), timeout: 5)
  #expect(echoed.stringValue == "hi")

  await #expect(throws: JSONRPCError.self) {
    _ = try await client.request("missing", timeout: 5)
  }
  await client.close()
  await server.close()
}

@Test("Closing a stdio transport finishes its stream before or after reading starts", arguments: [false, true])
func closedStdioTransportFinishesMessages(startReading: Bool) async {
  let input = Pipe()
  let output = Pipe()
  let transport = StdioJSONRPCTransport(
    input: input.fileHandleForReading,
    output: output.fileHandleForWriting)

  if startReading { _ = transport.messages() }
  transport.close()
  try? input.fileHandleForWriting.close()
  var messages = transport.messages().makeAsyncIterator()

  #expect(await messages.next() == nil)
}

@Test("A JSON-RPC request without a reply times out")
func jsonRPCRequestTimeout() async {
  let (clientTransport, serverTransport) = PipeTransport.pair()
  let client = JSONRPCPeer(transport: clientTransport)
  await client.start()

  await #expect(throws: JSONRPCTransportError.timedOut("never")) {
    _ = try await client.request("never", timeout: 0.01)
  }

  await client.close()
  serverTransport.close()
}

@Test("Cancellation cannot overtake JSON-RPC request registration")
func jsonRPCRequestCancellation() async {
  let (clientTransport, serverTransport) = PipeTransport.pair()
  let client = JSONRPCPeer(transport: clientTransport)
  await client.start()
  let request = Task { try await client.request("never") }

  request.cancel()
  await #expect(throws: CancellationError.self) {
    _ = try await request.value
  }

  await client.close()
  serverTransport.close()
}

@Test("ACP content blocks flatten a prompt and read agent updates")
func acpContentBlocks() throws {
  let prompt: JSONValue = .array([
    .object(["type": .string("text"), "text": .string("summarize")]),
    .object(["type": .string("resource_link"), "name": .string("README"), "uri": .string("f.md")]),
  ])
  #expect(ACP.promptText(prompt) == "summarize\n\nREADME: f.md")
  #expect(try ACP.promptContent(prompt).compactMap(\.textValue) == ["summarize", "README: f.md"])
  #expect(throws: JSONRPCError.self) {
    try ACP.promptContent(.array([.object([
      "type": .string("image"), "mimeType": .string("image/png"), "data": .string("invalid base64")
    ])]))
  }

  // Updates carry content as a single block or an array; both read.
  #expect(ACP.ContentBlock.text(from: .object(["text": .string("hi")])) == "hi")
  #expect(
    ACP.ContentBlock.text(
      from: .array([.object(["text": .string("a")]), .object(["text": .string("b")])])) == "ab")

  #expect(ACP.StopReason(.cancelled) == .cancelled)
  #expect(ACP.StopReason.endTurn.providerStopReason == .stop)
  #expect(ACP.ContentBlock.text(from: .object([
    "type": .string("content"), "content": .object(["type": .string("text"), "text": .string("tool output")])
  ])) == "tool output")
}

@Test("The permission policy picks the once option matching the verdict")
func acpPermissionPolicy() {
  let options: [JSONValue] = [
    .object(["optionId": .string("allow_once"), "kind": .string("allow_once")]),
    .object(["optionId": .string("allow_always"), "kind": .string("allow_always")]),
    .object(["optionId": .string("reject_once"), "kind": .string("reject_once")]),
  ]
  #expect(ACPPermissionPolicy.allow.optionID(from: options, kind: "edit") == "allow_once")
  #expect(ACPPermissionPolicy.reject.optionID(from: options, kind: "read") == "reject_once")
  // auto approves read-only kinds and rejects the rest.
  #expect(ACPPermissionPolicy.auto.optionID(from: options, kind: "read") == "allow_once")
  #expect(ACPPermissionPolicy.auto.optionID(from: options, kind: "edit") == "reject_once")
}

@Test("A catalog agent becomes an acp-kind provider record")
func acpCatalog() throws {
  let gemini = ACPCatalog.agent("gemini")
  #expect(gemini?.command == "gemini")
  let provider = gemini?.configuredProvider()
  #expect(provider?.kind == ACPConfiguredProviderFactory.providerKind)
  #expect(provider?.options["command"]?.stringValue == "gemini")
  #expect(provider?.options["args"]?.arrayValue?.first?.stringValue == "--acp")
  #expect(ACPCatalog.agent("nope") == nil)
  let files = FileManager.default
  let root = files.temporaryDirectory.appendingPathComponent("acp-discovery-\(UUID())")
  try files.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? files.removeItem(at: root) }
  #if os(Windows)
  let program = root.appendingPathComponent("acp-fixture.exe")
  let environment = ["pAtH": "\"\(root.path)\""]
  #else
  let program = root.appendingPathComponent("acp-fixture")
  let environment = ["PATH": root.path]
  #endif
  try Data().write(to: program)
  #if !os(Windows)
  try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
  #endif
  let resolved = try #require(ACPCatalog.resolve("acp-fixture", environment: environment))
  #expect(URL(fileURLWithPath: resolved).standardizedFileURL == program.standardizedFileURL)
}

@Test("pmai's ACP server answers initialize, session/new, and session/prompt")
func acpServerServesARuntime() async throws {
  // A scripted provider stands in for a model; the server should stream its
  // reply as agent_message_chunk and answer session/prompt with a stop reason.
  let provider = ACPScriptedProvider(responses: [
    ProviderResponse(message: .assistant("Hello from pmai"), stopReason: .stop),
    ProviderResponse(message: .assistant("Later reply"), stopReason: .stop),
    ProviderResponse(message: .assistant("Regenerated reply"), stopReason: .stop),
  ])
  let runtime = AgentRuntime(approvalHandler: AllowAllApprovals())
  try await runtime.register(provider)
  let agent = AgentDefinition(
    id: "main", instructions: "Be brief.", provider: "scripted", model: "fixture")
  try await runtime.register(agent: agent)

  let (clientTransport, serverTransport) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge())
  let serving = Task { await server.serve(on: serverTransport) }

  let chunks = ChunkRecorder()
  let snapshots = MessageSnapshotRecorder()
  let client = JSONRPCPeer(
    transport: clientTransport,
    onNotification: { method, params in
      guard method == ACP.Method.sessionUpdate else { return }
      let update = params?.objectValue?["update"]?.objectValue
      if update?["sessionUpdate"]?.stringValue == ACP.Update.agentMessageChunk.rawValue {
        await chunks.append(ACP.ContentBlock.text(from: update?["content"]))
      }
      if update?["sessionUpdate"]?.stringValue == "_pmai/message_snapshot" {
        await snapshots.record(update?["messages"]?.arrayValue ?? [])
      }
    })
  await client.start()

  let initialize = try await client.request(
    ACP.Method.initialize, params: .object(["protocolVersion": .integer(1)]), timeout: 5)
  #expect(initialize.objectValue?["protocolVersion"]?.intValue == 1)
  #expect(initialize.objectValue?["agentInfo"]?.objectValue?["name"]?.stringValue == "pmai")
  let capabilities = initialize.objectValue?["agentCapabilities"]?.objectValue
  let pmai = capabilities?["_meta"]?.objectValue?["pmai"]?.objectValue
  #expect(pmai?["messageEditing"]?.intValue == 1)

  let session = try await client.request(
    ACP.Method.sessionNew, params: .object(["cwd": .string("/tmp")]), timeout: 5)
  let sessionID = try #require(session.objectValue?["sessionId"]?.stringValue)

  let result = try await client.request(
    ACP.Method.sessionPrompt,
    params: .object([
      "sessionId": .string(sessionID),
      "prompt": .array(try ACP.promptBlocks(text: "hi", attachments: [
        .image(.init(source: .data(Data([1, 2, 3])), mimeType: "image/png", name: "fixture.png"))
      ])),
    ]),
    timeout: promptReplyTimeout)
  #expect(result.objectValue?["stopReason"]?.stringValue == ACP.StopReason.endTurn.rawValue)
  #expect(await chunks.joined == "Hello from pmai")
  #expect(await provider.requests.last?.messages.contains { message in
    message.role == .user && message.content.contains {
      if case .image(let image) = $0 { return image.source == .data(Data([1, 2, 3])) }
      return false
    }
  } == true)
  let promptID = try #require(
    await snapshots.last.first(where: { $0.objectValue?["role"]?.stringValue == "user" })?
      .objectValue?["remoteID"]?.stringValue)
  let originalAnswerID = try #require(
    await snapshots.last.first(where: { $0.objectValue?["role"]?.stringValue == "assistant" })?
      .objectValue?["remoteID"]?.stringValue)
  let originalPrompt = try #require(await provider.requests.last?.messages.last { $0.role == .user })
  _ = try await client.request(ACP.Method.sessionPrompt, params: .object([
    "sessionId": .string(sessionID), "prompt": .array([ACP.ContentBlock.text("Later prompt").json]),
  ]), timeout: promptReplyTimeout)
  let retried = try await client.request(ACP.Method.sessionReplayPrompt, params: .object([
    "sessionId": .string(sessionID), "messageId": .string(originalAnswerID),
  ]), timeout: promptReplyTimeout)
  #expect(retried.objectValue?["stopReason"]?.stringValue == ACP.StopReason.endTurn.rawValue)
  #expect(await provider.requests.last?.messages.filter { $0.role != .system } == [originalPrompt])
  #expect(await snapshots.last.compactMap { $0.objectValue?["text"]?.stringValue }.last == "Regenerated reply")
  let answerID = try #require(
    await snapshots.last.first(where: { $0.objectValue?["role"]?.stringValue == "assistant" })?
      .objectValue?["remoteID"]?.stringValue)
  _ = try await client.request(
    ACP.Method.sessionEditMessage,
    params: .object([
      "sessionId": .string(sessionID), "messageId": .string(promptID), "text": .string("Edited hi"),
    ]), timeout: 5)
  #expect(await snapshots.last.compactMap { $0.objectValue?["text"]?.stringValue } == ["Edited hi", "Regenerated reply"])
  _ = try await client.request(
    ACP.Method.sessionEditMessage,
    params: .object([
      "sessionId": .string(sessionID), "messageId": .string(answerID), "text": .null,
    ]), timeout: 5)
  #expect(await snapshots.last.compactMap { $0.objectValue?["text"]?.stringValue } == ["Edited hi"])
  _ = try await client.request(
    ACP.Method.sessionRewind,
    params: .object(["sessionId": .string(sessionID), "messageId": .string(promptID)]), timeout: 5)
  #expect(await snapshots.last.isEmpty)

  await client.close()
  serving.cancel()
}

@Test("ACP reports provider retries and tags the final failure for chat clients", arguments: [false, true])
func acpReportsReplyFailure(afterTool: Bool) async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = ACPQuotaProvider(afterTool: afterTool)
  let runtime = AgentRuntime(approvalHandler: AllowAllApprovals())
  try await runtime.register(provider)
  try await runtime.register(tool: ClosureTool(definition: .init(
    name: "fixture_write", description: "Return the fixture tool result",
    inputSchema: .object(["type": .string("object")]), annotations: .init(approval: .automatic))) { _, _ in
      ToolOutput(text: "Fixture tool completed")
    })
  let agent = AgentDefinition(id: "main", instructions: "", provider: provider.descriptor.id,
    model: "fixture", toolNames: ["fixture_write"], retry: .init(attempts: 1, delaySeconds: 0))
  try await runtime.register(agent: agent)
  let (transport, worker) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge())
  let serving = Task { await server.serve(on: worker) }
  defer { serving.cancel() }
  let (updates, receipt) = AsyncStream<[String: JSONValue]>.makeStream()
  let peer = JSONRPCPeer(transport: transport, onNotification: { method, params in
    if method == ACP.Method.sessionUpdate, let update = params?.objectValue?["update"]?.objectValue {
      receipt.yield(update)
    }
  })
  await peer.start()
  _ = try await peer.request(ACP.Method.initialize, params: .object(["protocolVersion": .integer(1)]), timeout: 5)
  let session = try await peer.request(ACP.Method.sessionNew, params: .object(["cwd": .string(directory.path)]), timeout: 5)
  let id = try #require(session.objectValue?["sessionId"]?.stringValue)
  let result = try await peer.request(ACP.Method.sessionPrompt, params: .object([
    "sessionId": .string(id), "prompt": .array([ACP.ContentBlock.text("Try the provider").json]),
  ]), timeout: promptReplyTimeout)
  receipt.finish()
  await peer.close()

  var frames: [[String: JSONValue]] = []
  for await update in updates { frames.append(update) }
  let states = frames.filter { $0["sessionUpdate"]?.stringValue == "_pmai/session_state" }
  let retries = states.compactMap { $0["retry"]?.objectValue }
  let retry = try #require(retries.first)
  #expect(retry["attempt"]?.intValue == 1)
  #expect(retry["limit"]?.intValue == 1)
  #expect(retry["error"]?.stringValue == ACPQuotaProvider.message)
  #expect(states.last?["retry"] == .null)
  #expect(states.last?["running"]?.boolValue == false)
  let failure = try #require(frames.last { $0["sessionUpdate"]?.stringValue == ACP.Update.agentMessageChunk.rawValue })
  #expect(failure["_meta"]?.objectValue?["pmai"]?.objectValue?["replyError"]?.boolValue == true)
  #expect(ACP.ContentBlock.text(from: failure["content"]) == ACPQuotaProvider.message)
  #expect(result.objectValue?["stopReason"]?.stringValue == ACP.StopReason.refusal.rawValue)
  let transcript = frames.last { $0["sessionUpdate"]?.stringValue == "_pmai/message_snapshot" }?["messages"]?.arrayValue
  let texts = try #require(transcript).compactMap { $0.objectValue?["text"]?.stringValue }
  let retryID = failure["_meta"]?.objectValue?["pmai"]?.objectValue?["retryPromptId"]
  if afterTool {
    #expect(texts.contains("Fixture tool completed"))
    #expect(texts.last?.hasPrefix("The previous prompt was interrupted.") == true)
    #expect(retryID == .null)
  } else {
    #expect(texts == ["Try the provider"])
    let promptID = try #require(transcript?.first?.objectValue?["remoteID"]?.stringValue)
    #expect(retryID == .string(promptID))
  }
}

private struct ACPQuotaProvider: ChatProvider {
  let descriptor = ProviderDescriptor(id: "quota-fixture", displayName: "Quota fixture", capabilities: [.nativeToolCalling])
  let afterTool: Bool
  static let message = "Provider returned HTTP 429: Free usage limit reached."

  struct QuotaError: LocalizedError {
    var errorDescription: String? { ACPQuotaProvider.message }
  }

  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws -> ProviderResponse {
    if afterTool, !request.messages.contains(where: { $0.role == .tool }) {
      let call = ToolCall(id: "fixture", name: "fixture_write", arguments: .object([:]))
      return ProviderResponse(message: AgentMessage(role: .assistant, content: [.toolCall(call)]), stopReason: .toolCall)
    }
    throw QuotaError()
  }
}

@Test("Remote approval edits and injected input reach the next model turn during a busy session")
func acpInteractiveRun() async throws {
  let call = ToolCall(id: "review", name: "echo", arguments: .object(["text": .string("original")]))
  let provider = ACPScriptedProvider(responses: [
    .init(message: .init(role: .assistant, content: [.toolCall(call)]), stopReason: .toolCall),
    .init(message: .assistant("done"), stopReason: .stop),
  ])
  let bridge = ACPPermissionBridge()
  let runtime = AgentRuntime(approvalHandler: bridge.approvalHandler)
  try await runtime.register(provider)
  try await runtime.register(tool: ClosureTool(definition: .init(
    name: "echo", description: "Echo text",
    inputSchema: .object(["type": .string("object"), "properties": .object([
      "text": .object(["type": .string("string")]),
    ])]), annotations: .init(approval: .automatic))) { arguments, _ in
      ToolOutput(text: arguments.objectValue?["text"]?.stringValue ?? "")
    })
  let agent = AgentDefinition(id: "main", instructions: "", provider: "scripted", model: "fixture", toolNames: ["echo"])
  try await runtime.register(agent: agent)
  let (clientTransport, serverTransport) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: agent, bridge: bridge)
  let serving = Task { await server.serve(on: serverTransport) }
  defer { clientTransport.close(); serving.cancel() }
  let requests = AsyncStream<JSONValue>.makeStream()
  let replies = AsyncStream<JSONValue>.makeStream()
  let snapshots = MessageSnapshotRecorder()
  let client = JSONRPCPeer(transport: clientTransport, onRequest: { method, params in
    #expect(method == ACP.Method.requestPermission)
    requests.continuation.yield(params ?? .null)
    for await reply in replies.stream { return reply }
    throw CancellationError()
  }, onNotification: { _, params in
    let update = params?.objectValue?["update"]?.objectValue
    if update?["sessionUpdate"]?.stringValue == "_pmai/message_snapshot" {
      await snapshots.record(update?["messages"]?.arrayValue ?? [])
    }
  })
  await client.start()
  _ = try await client.request(ACP.Method.initialize, params: .object(["protocolVersion": .integer(1)]), timeout: 10)
  let created = try await client.request(ACP.Method.sessionNew, params: .object(["cwd": .string("/tmp")]), timeout: 10)
  let id = try #require(created.objectValue?["sessionId"]?.stringValue)
  _ = try await client.request(ACP.Method.sessionSetConfigOption, params: .object([
    "sessionId": .string(id), "configId": .string("tools.review"), "value": .bool(true),
  ]), timeout: 10)
  let turn = Task {
    try await client.request(ACP.Method.sessionPrompt, params: .object([
      "sessionId": .string(id), "prompt": .array([ACP.ContentBlock.text("start").json]),
    ]), timeout: 20)
  }
  var pending = requests.stream.makeAsyncIterator()
  let permission = try #require(await pending.next())
  #expect(permission.objectValue?["toolCall"]?.objectValue?["rawInput"] == call.arguments)
  _ = try await client.request(ACP.Method.sessionSetConfigOption, params: .object([
    "sessionId": .string(id), "configId": .string("tools.review"), "value": .bool(true),
  ]), timeout: 10)
  let messageID = UUID().uuidString
  let injection = JSONValue.object([
    "sessionId": .string(id), "text": .string("steer the run"), "clientMessageId": .string(messageID),
  ])
  _ = try await client.request("_pmai/session/inject", params: injection, timeout: 10)
  _ = try await client.request("_pmai/session/inject", params: injection, timeout: 10)
  // A reconnect loads the same busy session without cancelling its permission.
  _ = try await client.request(ACP.Method.sessionLoad, params: .object([
    "sessionId": .string(id), "cwd": .string("/tmp"),
  ]), timeout: 10)
  replies.continuation.yield(.object(["outcome": .object([
    "outcome": .string("selected"), "optionId": .string("allow_once"),
    "rawInput": .object(["text": .string("edited")]),
  ])]))
  #expect(try await turn.value.objectValue?["stopReason"]?.stringValue == "end_turn")
  let messages = await snapshots.last
  let injected = messages.filter { $0.objectValue?["text"]?.stringValue == "steer the run" }
  #expect(injected.count == 1)
  #expect(injected.first?.objectValue?["remoteID"]?.stringValue == messageID)
  let tool = try #require(messages.first { $0.objectValue?["toolID"]?.stringValue == "review" }?.objectValue)
  #expect(tool["toolName"]?.stringValue == "echo")
  #expect(tool["text"]?.stringValue == "edited")
  #expect(tool["toolInput"] == .object(["text": .string("edited")]))
  #expect(tool["_pmaiToolActivity"]?.stringValue == "Tool 1 · Loop 1")
  await client.close()
  await serving.value
}

@Test("Tool titles and parameters survive partial updates and snapshots")
func acpToolTranscriptDetails() {
  var messages: [ACPConversationMessage] = []
  ACPConversationTranscript.apply(.object([
    "sessionUpdate": .string("tool_call"), "toolCallId": .string("call"),
    "title": .string("run_shell"), "rawInput": .object(["script": .string("pwd")]),
  ]), to: &messages)
  ACPConversationTranscript.apply(.object([
    "sessionUpdate": .string("tool_call_update"), "toolCallId": .string("call"),
    "status": .string("completed"),
    "content": .array([.object(["type": .string("content"), "content": ACP.ContentBlock.text("/work").json])]),
  ]), to: &messages)
  #expect(messages.count == 1)
  #expect(messages.first?.toolName == "run_shell")
  #expect(messages.first?.toolInput == .object(["script": .string("pwd")]))
  #expect(messages.first?.text.contains("/work") == true)
}

@Test("pmai's MCP server exposes the agent as one prompt tool")
func mcpServerExposesAgent() async throws {
  let provider = ACPScriptedProvider(responses: [
    ProviderResponse(message: .assistant("42"), stopReason: .stop)
  ])
  let runtime = AgentRuntime(approvalHandler: AllowAllApprovals())
  try await runtime.register(provider)
  let agent = AgentDefinition(
    id: "oracle", description: "Answers questions.", instructions: "",
    provider: "scripted", model: "fixture")
  try await runtime.register(agent: agent)

  let (clientTransport, serverTransport) = PipeTransport.pair()
  let server = MCPAgentServer(runtime: runtime, agent: agent)
  let serving = Task { await server.serve(on: serverTransport) }
  let client = JSONRPCPeer(transport: clientTransport)
  await client.start()

  _ = try await client.request("initialize", timeout: 5)
  let tools = try await client.request("tools/list", timeout: 5)
  let tool = try #require(tools.objectValue?["tools"]?.arrayValue?.first?.objectValue)
  #expect(tool["name"]?.stringValue == "oracle")
  #expect(tool["description"]?.stringValue == "Answers questions.")

  let call = try await client.request(
    "tools/call",
    params: .object([
      "name": .string("oracle"),
      "arguments": .object(["prompt": .string("what is the answer?")]),
    ]),
    timeout: promptReplyTimeout)
  let text = call.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue
  #expect(text == "42")

  await client.close()
  serving.cancel()
}

@Test("ACP asks how to continue after a run limit and keeps completed work",
  arguments: ACP.RunLimitChoice.offered, [true, false])
func acpRunLimitChoice(choice: ACP.RunLimitChoice, toolLimit: Bool) async throws {
  let call = ToolCall(id: "first", name: "echo", arguments: .object([:]))
  let toolReply = ProviderResponse(
    message: .init(role: .assistant, content: [.toolCall(call)]), stopReason: .toolCall)
  // Continuing must finish past even a doubled allowance without another decision.
  let moreTools: [ProviderResponse] = choice == .yolo ? (2...3).map { index in
    let next = ToolCall(id: "call-\(index)", name: "echo", arguments: .object(["text": .string("\(index)")]))
    return .init(message: .init(role: .assistant, content: [.toolCall(next)]), stopReason: .toolCall)
  } : []
  let final = ProviderResponse(message: .assistant("finished"))
  let provider = ACPScriptedProvider(responses: [toolReply] + moreTools + [final, toolReply, final])
  let runtime = AgentRuntime()
  try await runtime.register(provider)
  try await runtime.register(tool: ClosureTool(definition: .init(
    name: "echo", description: "Echo", annotations: .init(approval: .automatic))) { _, _ in
      ToolOutput(text: "tool evidence")
    })
  let limits = toolLimit ? AgentRunLimits(maxToolCalls: 1) : AgentRunLimits(maxModelTurns: 1)
  let agent = AgentDefinition(
    id: "main", instructions: "", provider: "scripted", model: "fixture",
    toolNames: ["echo"], limits: limits, useToolProxy: false)
  let (clientTransport, serverTransport) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge())
  let serving = Task { await server.serve(on: serverTransport) }
  defer { clientTransport.close(); serving.cancel() }
  let received = ChunkRecorder()
  let expected = toolLimit ? "tool call limit (1) reached" : "model turn limit (1) reached"
  let client = JSONRPCPeer(transport: clientTransport, onRequest: { method, params in
    #expect(method == ACP.Method.requestPermission)
    #expect(ACP.RunLimitChoice.summary(from: params) == expected)
    #expect(params?.objectValue?["options"]?.arrayValue?.compactMap {
      $0.objectValue?["optionId"]?.stringValue
    } == ["yolo", "stop"])
    await received.append(expected)
    #expect(await provider.requests.count == 1)
    return .object(["outcome": .object([
      "outcome": .string("selected"), "optionId": .string(choice.rawValue),
    ])])
  })
  await client.start()
  _ = try await client.request(ACP.Method.initialize, params: .object(["protocolVersion": .integer(1)]), timeout: 10)
  let created = try await client.request(ACP.Method.sessionNew, params: .object(["cwd": .string("/tmp")]), timeout: 10)
  let id = try #require(created.objectValue?["sessionId"]?.stringValue)
  let result = try await client.request(ACP.Method.sessionPrompt, params: .object([
    "sessionId": .string(id), "prompt": .array([ACP.ContentBlock.text("start").json]),
  ]), timeout: 20)
  #expect(await received.joined == expected)
  let requests = await provider.requests
  let stop = choice == .stop && !toolLimit ? ACP.StopReason.maxTurnRequests : .endTurn
  #expect(result.objectValue?["stopReason"]?.stringValue == stop.rawValue)
  if choice == .stop {
    #expect(requests.count == 1)
  } else {
    try #require(requests.count == 4)
    #expect(requests[1].messages.filter { $0.role == .user }.map(\.text) == ["start"])
    #expect(requests[1].messages.flatMap(\.toolResults).map(\.text) == ["tool evidence"])
    #expect(requests[1].tools.contains { $0.name == "echo" })
    #expect(requests.last?.messages.flatMap(\.toolResults).count == 3)
    let followup = try await client.request(ACP.Method.sessionPrompt, params: .object([
      "sessionId": .string(id), "prompt": .array([ACP.ContentBlock.text("followup").json]),
    ]), timeout: 20)
    #expect(followup.objectValue?["stopReason"]?.stringValue == ACP.StopReason.endTurn.rawValue)
    #expect(await provider.requests.count == 6)
    #expect(await received.joined == expected)
  }
}

private actor ACPScriptedProvider: ChatProvider {
  nonisolated let descriptor = ProviderDescriptor(
    id: "scripted", displayName: "Scripted", capabilities: [.streaming, .nativeToolCalling, .imageInput])
  private var responses: [ProviderResponse]
  private(set) var sessionIDs: [String] = []
  private(set) var requests: [ProviderRequest] = []
  init(responses: [ProviderResponse]) { self.responses = responses }

  func complete(
    _ request: ProviderRequest, emit: @escaping ProviderEventHandler
  ) async throws -> ProviderResponse {
    sessionIDs.append(request.sessionID ?? "")
    requests.append(request)
    let response =
      responses.isEmpty ? ProviderResponse(message: .assistant("")) : responses.removeFirst()
    if !response.message.text.isEmpty { await emit(.textDelta(response.message.text)) }
    return response
  }
}

private actor ChunkRecorder {
  private var chunks: [String] = []
  func append(_ chunk: String) { chunks.append(chunk) }
  var joined: String { chunks.joined() }
}

private actor MessageSnapshotRecorder {
  private var snapshots: [[JSONValue]] = []
  func record(_ snapshot: [JSONValue]) { snapshots.append(snapshot) }
  var last: [JSONValue] { snapshots.last ?? [] }
}

@Test("ACP lists CLI projects and resumes their existing chats within the served root")
func acpWorkspaceDiscovery() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(
    "acp-workspace-\(UUID())"
  )
  .resolvingSymlinksInPath()
  let served = root.appendingPathComponent("served")
  let projectURL = served.appendingPathComponent("project")
  let emptyURL = served.appendingPathComponent("empty")
  let outsideURL = root.appendingPathComponent("outside")
  for url in [projectURL, emptyURL, outsideURL] {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }
  defer { try? FileManager.default.removeItem(at: root) }
  let home = AgentHome(rootURL: root.appendingPathComponent("home"))
  let project = try home.openProject(atWorkingDirectory: projectURL)
  let empty = try home.openProject(atWorkingDirectory: emptyURL)
  let outside = try home.openProject(atWorkingDirectory: outsideURL)
  let original = AgentDefinition(
    id: "original", instructions: "Original agent", provider: "scripted", model: "fixture")
  let chat = AgentChat(
    title: "Existing CLI chat", primaryAgent: original,
    messages: [.user("earlier"), .assistant("saved reply")], isArchived: true)
  try home.chatStore(for: project).save(chat)
  try home.chatStore(for: outside).save(
    AgentChat(
      title: "Private project", primaryAgent: original,
      messages: [.user("secret")]))
  let runtime = AgentRuntime()
  let provider = ACPScriptedProvider(responses: [ProviderResponse(message: .assistant("continued"))])
  try await runtime.register(provider)
  let defaultAgent = AgentDefinition(
    id: "default", instructions: "", provider: "scripted", model: "fixture")
  let (clientTransport, serverTransport) = PipeTransport.pair()
  let server = ACPServer(
    runtime: runtime, agent: defaultAgent, bridge: ACPPermissionBridge(),
    sessionDirectory: root.appendingPathComponent("sessions"), workspaceRoot: served,
    workspace: AgentHomeACPWorkspace(home: home))
  let serving = Task { await server.serve(on: serverTransport) }
  let recorder = ChunkRecorder()
  let client = JSONRPCPeer(
    transport: clientTransport,
    onNotification: { _, params in
      await recorder.append(
        ACP.ContentBlock.text(from: params?.objectValue?["update"]?.objectValue?["content"]))
    })
  await client.start()
  let initialized = try await client.request(
    "initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 5)
  #expect(
    initialized.objectValue?["agentCapabilities"]?.objectValue?["sessionCapabilities"]?
      .objectValue?["list"] != nil)
  let listing = try await client.request("session/list", params: .object([:]), timeout: 5)
  let infos = try #require(listing.objectValue?["sessions"]?.arrayValue)
  #expect(infos.count == 1)
  #expect(infos.first?.objectValue?["title"]?.stringValue == "Existing CLI chat")
  let folders = try #require(
    listing.objectValue?["_meta"]?.objectValue?["pmai"]?.objectValue?["folders"]?.arrayValue)
  #expect(
    Set(folders.compactMap { $0.objectValue?["cwd"]?.stringValue })
      == Set([projectURL.path, emptyURL.path]))
  #expect(
    folders.first { $0.objectValue?["cwd"]?.stringValue == emptyURL.path }?
      .objectValue?["updatedAt"]?.stringValue == empty.createdAt.ISO8601Format())
  #expect(
    folders.first { $0.objectValue?["cwd"]?.stringValue == projectURL.path }?
      .objectValue?["updatedAt"]?.stringValue
      == max(project.createdAt, chat.updatedAt).ISO8601Format())
  await #expect(throws: JSONRPCError.self) {
    _ = try await client.request(
      "session/list", params: .object(["cwd": .string(outsideURL.path)]), timeout: 5)
  }
  let id = chat.id.uuidString.lowercased()
  _ = try await client.request(
    "session/load",
    params: .object([
      "sessionId": .string(id), "cwd": .string(projectURL.path), "mcpServers": .array([]),
    ]), timeout: 5)
  #expect(await recorder.joined == "earliersaved reply")
  _ = try await client.request(
    "session/prompt",
    params: .object([
      "sessionId": .string(id), "prompt": .array([ACP.ContentBlock.text("continue").json]),
    ]), timeout: 5)
  let resumed = try #require(try home.chatStore(for: project).loadChat(id: chat.id))
  #expect(resumed.primaryAgent == original)
  #expect(resumed.isArchived)
  #expect(resumed.title == chat.title)
  #expect(await provider.sessionIDs == [chat.sessionID])
  #expect(resumed.messages.contains { $0.role == .user && $0.text == "continue" })
  let created = try await client.request(
    "session/new", params: .object(["cwd": .string(emptyURL.path)]), timeout: 5)
  let newID = try #require(created.objectValue?["sessionId"]?.stringValue)
  let abandoned = try await client.request(
    "session/new", params: .object(["cwd": .string(emptyURL.path)]), timeout: 5)
  let abandonedID = try #require(abandoned.objectValue?["sessionId"]?.stringValue)
  let emptyFolderParams: JSONValue = .object(["cwd": .string(emptyURL.path)])
  let beforePrompt = try await client.request(ACP.Method.sessionList, params: emptyFolderParams, timeout: 5)
  #expect(beforePrompt.objectValue?["sessions"]?.arrayValue == [])
  let emptyProject = try #require(try home.loadProject(atWorkingDirectory: emptyURL))
  let emptyFork = try await client.request(ACP.Method.sessionManage, params: .object([
    "sessionId": .string(newID), "cwd": .string(emptyURL.path), "action": .string("fork"),
  ]), timeout: 5)
  let emptyForkID = try #require(emptyFork.objectValue?["sessionId"]?.stringValue.flatMap(UUID.init(uuidString:)))
  let emptyCopy = try #require(try home.chatStore(for: emptyProject).loadChat(id: emptyForkID))
  #expect(emptyCopy.title == "New chat (fork)" && !emptyCopy.hasConversation)
  #expect(emptyCopy.sessionID != newID)
  _ = try await client.request(
    "session/prompt",
    params: .object([
      "sessionId": .string(newID),
      "prompt": .array([ACP.ContentBlock.text("New remote work").json]),
    ]), timeout: 5)
  let uuid = try #require(UUID(uuidString: newID))
  let newChat = try #require(try home.chatStore(for: emptyProject).loadChat(id: uuid))
  #expect(newChat.title == "New remote work")
  #expect(newChat.sessionID == newID)
  #expect(newChat.messages.contains { $0.role == .user && $0.text == "New remote work" })
  let afterPrompt = try await client.request(ACP.Method.sessionList, params: emptyFolderParams, timeout: 5)
  let listedIDs = try #require(afterPrompt.objectValue?["sessions"]?.arrayValue)
    .compactMap { $0.objectValue?["sessionId"]?.stringValue }
  #expect(Set(listedIDs) == [newID, emptyForkID.uuidString.lowercased()])
  #expect(!listedIDs.contains(abandonedID))
  let management: [String: JSONValue] = [
    "sessionId": .string(newID), "cwd": .string(emptyURL.path),
  ]
  let before = await recorder.joined
  _ = try await client.request(
    ACP.Method.sessionManage,
    params: .object(management.merging(["title": .string("Renamed remotely")]) { _, new in new }),
    timeout: 5)
  let renamed = try #require(try home.chatStore(for: emptyProject).loadChat(id: uuid))
  #expect(renamed.title == "Renamed remotely" && renamed.messages == newChat.messages)
  #expect(await recorder.joined == before)
  // Sidebar operations must survive reloads in the CLI and retain the source
  // transcript; a fork gets independent identity and provider-session state.
  func organize(_ action: String) async throws -> JSONValue {
    try await client.request(ACP.Method.sessionManage,
      params: .object(management.merging(["action": .string(action)]) { _, new in new }), timeout: 5)
  }
  _ = try await organize("pin")
  _ = try await organize("archive")
  let archived = try #require(try home.chatStore(for: emptyProject).loadChat(id: uuid))
  #expect(archived.isPinned && archived.isArchived)
  #expect(archived.messages == renamed.messages)
  let organized = try await client.request(ACP.Method.sessionList, params: .object([:]), timeout: 5)
  #expect(organized.objectValue?["_meta"]?.objectValue?["pmai"]?.objectValue?["canOrganizeSessions"] == .bool(true))
  let info = try #require(organized.objectValue?["sessions"]?.arrayValue?.first {
    $0.objectValue?["sessionId"]?.stringValue == newID
  })
  #expect(info.objectValue?["isPinned"] == .bool(true))
  #expect(info.objectValue?["isArchived"] == .bool(true))
  let fork = try await organize("fork")
  let forkID = try #require(fork.objectValue?["sessionId"]?.stringValue.flatMap(UUID.init(uuidString:)))
  let forked = try #require(try home.chatStore(for: emptyProject).loadChat(id: forkID))
  #expect(forked.id != archived.id && forked.sessionID != archived.sessionID)
  #expect(forked.title == "Renamed remotely (fork)" && forked.messages == archived.messages)
  #expect(!forked.isPinned && !forked.isArchived)
  _ = try await organize("restore")
  _ = try await organize("unpin")
  let restored = try #require(try home.chatStore(for: emptyProject).loadChat(id: uuid))
  #expect(!restored.isPinned && !restored.isArchived)
  for fields in [
    ["title": JSONValue.string(" ")], ["title": .null, "cwd": .string(outsideURL.path)],
    ["action": .string("unknown"), "title": .null],
    ["action": .string("fork"), "cwd": .string(outsideURL.path)],
  ] {
    await #expect(throws: JSONRPCError.self) {
      _ = try await client.request(
        ACP.Method.sessionManage,
        params: .object(management.merging(fields) { _, new in new }), timeout: 5)
    }
  }
  _ = try await client.request(
    ACP.Method.sessionManage,
    params: .object(management.merging(["title": .null]) { _, new in new }), timeout: 5)
  #expect(try home.chatStore(for: emptyProject).loadChat(id: uuid) == nil)
  #expect(
    !FileManager.default.fileExists(
      atPath: root.appendingPathComponent("sessions/\(newID).json").path))
  let refreshed = try await client.request(ACP.Method.sessionList, params: .object([:]), timeout: 5)
  #expect(
    refreshed.objectValue?["sessions"]?.arrayValue?.contains {
      $0.objectValue?["sessionId"]?.stringValue == newID
    } == false)
  await client.close()
  await serving.value
}

@Test("Moving conversations preserves full histories and settings, enforces folder access, and permits deletion at the destination")
func acpMoveConversations() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("acp-move-\(UUID())")
    .resolvingSymlinksInPath()
  defer { try? FileManager.default.removeItem(at: root) }
  let served = root.appendingPathComponent("served")
  let sourceURL = served.appendingPathComponent("source")
  let destinationURL = served.appendingPathComponent("destination")
  let outsideURL = root.appendingPathComponent("outside")
  for url in [sourceURL, destinationURL, outsideURL] {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }
  let home = AgentHome(rootURL: root.appendingPathComponent("home"))
  let source = try home.openProject(atWorkingDirectory: sourceURL)
  let destination = try home.openProject(atWorkingDirectory: destinationURL)
  _ = try home.openProject(atWorkingDirectory: outsideURL)
  let agent = AgentDefinition(id: "test", provider: "scripted", model: "fixture")
  let chats = [
    // 65 messages is the smallest history spanning multiple storage chunks.
    AgentChat(title: "Chunked", primaryAgent: agent,
      messages: (0..<65).map { .user("message \($0)") }, pendingContent: [.text("draft")],
      createdAt: Date(timeIntervalSince1970: 1000), updatedAt: Date(timeIntervalSince1970: 2000),
      isArchived: true, isPinned: true,
      runtimeConfiguration: AgentChatConfiguration(configuration: MaiConfiguration(agents: [agent]))),
    AgentChat(title: "Short", primaryAgent: agent, messages: [.user("question"), .assistant("answer")],
      createdAt: Date(timeIntervalSince1970: 1000), updatedAt: Date(timeIntervalSince1970: 2000)),
  ]
  let sourceStore = home.chatStore(for: source)
  let destinationStore = home.chatStore(for: destination)
  for chat in chats { try sourceStore.save(chat) }
  let runtime = AgentRuntime()
  try await runtime.register(ACPScriptedProvider(responses: []))
  let (clientTransport, serverTransport) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge(),
    sessionDirectory: root.appendingPathComponent("sessions"), workspaceRoot: served,
    workspace: AgentHomeACPWorkspace(home: home))
  let serving = Task { await server.serve(on: serverTransport) }
  let client = JSONRPCPeer(transport: clientTransport)
  await client.start()
  _ = try await client.request("initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 10)
  let listing = try await client.request(ACP.Method.sessionList, params: .object([:]), timeout: 10)
  #expect(listing.objectValue?["_meta"]?.objectValue?["pmai"]?.objectValue?["canMoveSessions"] == .bool(true))

  func move(_ chat: AgentChat, to destination: URL) async throws -> JSONValue {
    try await client.request(ACP.Method.sessionManage, params: .object([
      "sessionId": .string(chat.id.uuidString.lowercased()), "cwd": .string(sourceURL.path),
      "action": .string("move"), "destinationCwd": .string(destination.path),
    ]), timeout: 10)
  }
  for invalid in [sourceURL, outsideURL, served.appendingPathComponent("missing")] {
    await #expect(throws: JSONRPCError.self) { _ = try await move(chats[0], to: invalid) }
    #expect(try sourceStore.loadChat(id: chats[0].id) == chats[0])
  }
  // A stale/duplicate destination must never be overwritten by a batch move.
  var collision = chats[0]
  collision.title = "Keep this copy"
  try destinationStore.save(collision)
  await #expect(throws: JSONRPCError.self) { _ = try await move(chats[0], to: destinationURL) }
  #expect(try destinationStore.loadChat(id: collision.id) == collision)
  #expect(try sourceStore.loadChat(id: chats[0].id) == chats[0])
  try destinationStore.delete(id: collision.id)

  for chat in chats {
    let result = try await move(chat, to: destinationURL)
    let id = chat.id.uuidString.lowercased()
    #expect(result.objectValue?["cwd"]?.stringValue == destinationURL.path)
    #expect(try sourceStore.loadChat(id: chat.id) == nil)
    #expect(try destinationStore.loadChat(id: chat.id) == chat)
    // The ACP checkpoint must not resurrect the old location on reconnect.
    await #expect(throws: JSONRPCError.self) {
      _ = try await client.request(ACP.Method.sessionLoad, params: .object([
        "sessionId": .string(id), "cwd": .string(sourceURL.path),
      ]), timeout: 10)
    }
    _ = try await client.request(ACP.Method.sessionLoad, params: .object([
      "sessionId": .string(id), "cwd": .string(destinationURL.path),
    ]), timeout: 10)
    _ = try await client.request(ACP.Method.sessionManage, params: .object([
      "sessionId": .string(id), "cwd": .string(destinationURL.path), "action": .string("delete"),
    ]), timeout: 10)
    #expect(try destinationStore.loadChat(id: chat.id) == nil)
  }
  let refreshed = try await client.request(ACP.Method.sessionList, params: .object([:]), timeout: 10)
  #expect(refreshed.objectValue?["sessions"]?.arrayValue?.isEmpty == true)
  await client.close()
  await serving.value
}

@Test("Legacy ACP sessions join the project index once and forgetting a project hides its checkpoints")
func acpLegacyWorkspaceMigration() async throws {
  struct LegacySession: Encodable {
    var id: String
    var agentID: String
    var workingDirectory: URL
    var transcript: [AgentMessage]
  }
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("acp-legacy-\(UUID())")
    .resolvingSymlinksInPath()
  defer { try? FileManager.default.removeItem(at: root) }
  let cwd = root.appendingPathComponent("legacy-project")
  let directory = root.appendingPathComponent("sessions")
  try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
  try ACPStateFiles.createDirectory(directory)
  let id = UUID()
  let history: [AgentMessage] = [.user("Original legacy title"), .assistant("Preserved reply")]
  try ACPStateFiles.write(LegacySession(id: id.uuidString.lowercased(), agentID: "main",
    workingDirectory: cwd, transcript: history), to: directory.appendingPathComponent(id.uuidString.lowercased() + ".json"))
  let home = AgentHome(rootURL: root.appendingPathComponent("home"))
  let runtime = AgentRuntime()
  let agent = AgentDefinition(id: "main", instructions: "", provider: .hello, model: "hello")
  let (transport, worker) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge(),
    sessionDirectory: directory, workspace: AgentHomeACPWorkspace(home: home))
  let serving = Task { await server.serve(on: worker) }
  let client = JSONRPCPeer(transport: transport)
  await client.start()
  _ = try await client.request("initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 5)
  _ = try await client.request("session/list", timeout: 5)
  let project = try #require(try home.loadProjectIndex().projects.first)
  let chat = try #require(try home.chatStore(for: project).loadChat(id: id))
  #expect(chat.messages == history)
  #expect(chat.title == "Original legacy title")
  _ = try home.forgetProject(id: project.id)
  let listing = try await client.request("session/list", timeout: 5)
  #expect(listing.objectValue?["sessions"]?.arrayValue?.isEmpty == true)
  #expect(try home.loadProjectIndex().projects.isEmpty)
  await client.close()
  await serving.value
}

#if os(macOS) || os(Linux)
@Test("File listings preserve both sides of a partial stage and summarize nested changes")
func gitListingChanges() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let folder = root.appendingPathComponent("src")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let file = folder.appendingPathComponent("two words")
  try Data("first".utf8).write(to: file)
  for args in [["init", "-q"], ["add", "src"]] {
    let process = Process()
    try LocalProcess.configure(process, command: "git", arguments: args, workingDirectory: root)
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
  }
  try Data("second".utf8).write(to: file)
  try Data().write(to: folder.appendingPathComponent("new"))
  try Data().write(to: folder.appendingPathComponent("excluded"))
  let changes = try LocalGitWorkspace(directory: folder).changes(for: ["two words", "new"])
  #expect(changes == ["two words": [.unstaged, .staged], "new": [.untracked]])
  #expect(try LocalGitWorkspace(directory: root).changes(for: ["src"])["src"] == [.staged, .unstaged, .untracked])
}

@Test("Remote Git creates and forks into a served worktree without exposing sibling checkouts")
func acpWorktreeFork() async throws {
  let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("acp-git-\(UUID())")
  let repo = temporary.appendingPathComponent("repository")
  try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: temporary) }
  func git(_ arguments: [String], at directory: URL? = nil) throws {
    let process = Process()
    try LocalProcess.configure(process, command: "git", arguments: arguments, workingDirectory: directory ?? repo)
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
  }
  try git(["init", "-q", "-b", "main"])
  try git(["-c", "user.name=Test", "-c", "user.email=test@example.test",
    "commit", "--allow-empty", "-qm", "base"])
  try git(["branch", "alternative"])
  let outside = temporary.appendingPathComponent("unserved")
  try git(["worktree", "add", "-qb", "private-branch", "--", outside.path, "HEAD"])

  let home = AgentHome(rootURL: temporary.appendingPathComponent("home"))
  let project = try home.openProject(atWorkingDirectory: repo)
  let agent = AgentDefinition(id: "main", instructions: "", provider: .hello, model: "hello",
    toolNames: [MaiRunTool.name])
  let original = AgentChat(title: "Source discussion", primaryAgent: agent, messages: [.user("Shared context")])
  try home.chatStore(for: project).save(original)
  let runtime = AgentRuntime(approvalHandler: AllowAllApprovals())
  try await runtime.register(tool: MaiRunTool(configuration: .init()))
  let (clientTransport, serverTransport) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge(),
    sessionDirectory: temporary.appendingPathComponent("sessions"), workspaceRoot: repo,
    workspace: AgentHomeACPWorkspace(home: home))
  let serving = Task { await server.serve(on: serverTransport) }
  let client = JSONRPCPeer(transport: clientTransport)
  await client.start()
  _ = try await client.request("initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 10)

  let listing = try await client.request(ACP.Method.workspaceGit, params: .object([
    "cwd": .string(repo.path), "action": .string("createWorktree"), "name": .string("comparison"),
  ]), timeout: 30)
  let context = try JSONDecoder().decode(WorkspaceGitContext.self, from: JSONEncoder().encode(listing))
  let checkout = try #require(context.newCheckout)
  #expect(context.repository?.worktrees.map(\.branchLabel) == ["main", "pmai/comparison"])

  func workspaceGit(_ action: String, cwd: String? = nil, name: String = "alternative", path: String? = nil)
    async throws -> WorkspaceGitContext
  {
    let response = try await client.request(ACP.Method.workspaceGit, params: .object([
      "cwd": .string(cwd ?? checkout), "action": .string(action), "name": .string(name),
      "path": path.map(JSONValue.string) ?? .null,
      "includeConversations": .bool(true),
    ]), timeout: 10)
    return try JSONDecoder().decode(WorkspaceGitContext.self, from: JSONEncoder().encode(response))
  }
  let checkoutURL = URL(fileURLWithPath: checkout, isDirectory: true)
  let root = try #require(context.repository?.root)
  try git(["remote", "add", "origin", "https://fixture:placeholder@github.com/example/editor.git"])
  let inspected = try await workspaceGit("inspect", cwd: repo.path)
  #expect(inspected.repository?.origin?.github == "example/editor")
  #expect(!String(decoding: try JSONEncoder().encode(inspected), as: UTF8.self).contains("placeholder"))
  try git(["remote", "set-url", "origin", "git@github.com:example/tools.git"])
  #expect(try await workspaceGit("inspect").repository?.origin?.github == "example/tools")
  try git(["remote", "set-url", "origin", "https://github.com.example.org/example/editor.git"])
  #expect(try await workspaceGit("inspect").repository?.origin?.github == nil)
  try git(["remote", "remove", "origin"])
  let main = try #require(inspected.repository?.currentWorktree)
  #expect(inspected.conversations(in: main).map(\.sessionID) == [original.id.uuidString.lowercased()])
  #expect(context.removableWorktreePaths == [checkout])
  await #expect(throws: JSONRPCError.self) { try await workspaceGit("removeWorktree", path: checkout) }
  await #expect(throws: JSONRPCError.self) { try await workspaceGit("removeWorktree", path: root) }
  await #expect(throws: JSONRPCError.self) {
    try await workspaceGit("removeWorktree", cwd: root, path: outside.resolvingSymlinksInPath().path)
  }
  await #expect(throws: JSONRPCError.self) {
    try await workspaceGit("deleteBranch", cwd: root, name: "pmai/comparison")
  }
  do {
    let run = try #require(try LocalGitWorkspace(directory: checkoutURL)
      .registerRun(agent: "builder", title: "Building in the fork", conversationID: original.id.uuidString))
    defer { withExtendedLifetime(run) {} }
    let activity = try await workspaceGit("inspect")
    let current = try #require(activity.repository?.currentWorktree)
    #expect(activity.agents(in: current).map(\.agent) == ["builder"])
    await #expect(throws: JSONRPCError.self) { try await workspaceGit("switchBranch") }
    await #expect(throws: JSONRPCError.self) {
      try await workspaceGit("removeWorktree", cwd: root, path: checkout)
    }
  }
  let switched = try await workspaceGit("switchBranch")
  #expect(switched.repository?.currentWorktree?.branchLabel == "alternative")
  #expect(switched.activeAgents?.isEmpty == true)

  func fork(into destination: String) async throws -> JSONValue {
    try await client.request(ACP.Method.sessionForkWorkspace, params: .object([
      "sessionId": .string(original.id.uuidString.lowercased()), "cwd": .string(repo.path),
      "destinationCwd": .string(destination),
    ]), timeout: 10)
  }
  await #expect(throws: JSONRPCError.self) { try await fork(into: outside.path) }
  let result = try await fork(into: checkout)
  let id = try #require(result.objectValue?["sessionId"]?.stringValue.flatMap(UUID.init(uuidString:)))
  let destination = try #require(try home.loadProject(atWorkingDirectory: URL(fileURLWithPath: checkout)))
  let copy = try #require(try home.chatStore(for: destination).loadChat(id: id))
  #expect(copy.messages == original.messages)
  #expect(copy.fork == .init(parentID: original.id, rootID: original.id))
  #expect(copy.sessionID != original.sessionID)
  #expect(try home.chatStore(for: project).loadChat(id: id) == nil)
  #expect(try home.chatStore(for: project).loadChat(id: original.id)?.messages == original.messages)

  let draft = checkoutURL.appendingPathComponent("draft.txt")
  try "Keep this draft".write(to: draft, atomically: true, encoding: .utf8)
  await #expect(throws: JSONRPCError.self) { try await workspaceGit("removeWorktree", cwd: root, path: checkout) }
  #expect(try String(contentsOf: draft, encoding: .utf8) == "Keep this draft")
  try git(["add", "--", "draft.txt"], at: checkoutURL)
  try git(["-c", "user.name=Test", "-c", "user.email=test@example.test", "commit", "-qm", "Worktree changes"],
    at: checkoutURL)
  let removed = try await workspaceGit("removeWorktree", cwd: root, path: checkout)
  #expect(removed.repository?.worktrees.map(\.path) == [root])
  #expect(!FileManager.default.fileExists(atPath: checkout))
  #expect(FileManager.default.fileExists(atPath: outside.path))
  #expect(removed.repository?.branches.contains { $0.name == "alternative" } == true)
  #expect(try home.chatStore(for: destination).loadChat(id: id)?.messages == original.messages)
  await #expect(throws: JSONRPCError.self) { try await workspaceGit("deleteBranch", cwd: root) }
  let deleted = try await workspaceGit("deleteBranch", cwd: root, name: "pmai/comparison")
  #expect(deleted.repository?.branches.contains { $0.name == "pmai/comparison" } == false)
  #expect(deleted.repository?.branches.contains { $0.name == "alternative" } == true)
  await client.close()
  await serving.value
}
#endif

@Test("ACP sessions persist across connections, replay history, and hold exclusive leases")
func acpSessionRecovery() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("acp-session-\(UUID())")
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let runtime = AgentRuntime()
  try await runtime.register(HelloProvider())
  let agent = AgentDefinition(id: "main", instructions: "", provider: .hello, model: "hello")
  func connection() async -> (JSONRPCPeer, Task<Void, Never>, ChunkRecorder, MessageSnapshotRecorder) {
    let (clientTransport, serverTransport) = PipeTransport.pair()
    let server = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge(),
      sessionDirectory: root.appendingPathComponent("sessions"), workspaceRoot: root)
    let serving = Task { await server.serve(on: serverTransport) }
    let recorder = ChunkRecorder()
    let snapshots = MessageSnapshotRecorder()
    let client = JSONRPCPeer(transport: clientTransport, onNotification: { _, params in
      let update = params?.objectValue?["update"]?.objectValue
      await recorder.append(ACP.ContentBlock.text(from: update?["content"]))
      if update?["sessionUpdate"]?.stringValue == "_pmai/message_snapshot" {
        await snapshots.record(update?["messages"]?.arrayValue ?? [])
      }
    })
    await client.start()
    return (client, serving, recorder, snapshots)
  }
  let (first, firstServer, _, firstSnapshots) = await connection()
  let initialized = try await first.request("initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 5)
  #expect(initialized.objectValue?["agentCapabilities"]?.objectValue?["loadSession"] == .bool(true))
  let created = try await first.request("session/new", params: .object(["cwd": .string(root.path)]), timeout: 5)
  let id = try #require(created.objectValue?["sessionId"]?.stringValue)
  _ = try await first.request("session/prompt", params: .object([
    "sessionId": .string(id), "prompt": .array([ACP.ContentBlock.text("remember this").json])
  ]), timeout: promptReplyTimeout)
  let messageID = try #require(await firstSnapshots.last.first?.objectValue?["remoteID"]?.stringValue)
  let replyID = try #require(await firstSnapshots.last.last?.objectValue?["remoteID"]?.stringValue)
  let metrics = try #require(await firstSnapshots.last.last?.objectValue?["_pmaiReplyMetrics"]?.objectValue)
  _ = try await first.request(ACP.Method.sessionRateMessage, params: .object([
    "sessionId": .string(id), "messageId": .string(replyID), "rating": .string("good"),
  ]), timeout: 5)
  let pin = ["sessionId": JSONValue.string(id), "messageId": .string(messageID)]
  _ = try await first.request(ACP.Method.sessionPinMessage,
    params: .object(pin.merging(["pinned": .bool(true)]) { _, new in new }), timeout: 5)
  let (second, secondServer, replay, secondSnapshots) = await connection()
  _ = try await second.request("initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 5)
  let load: JSONValue = .object(["sessionId": .string(id), "cwd": .string(root.path)])
  await #expect(throws: JSONRPCError.self) { try await second.request("session/load", params: load, timeout: 5) }
  await first.close()
  await firstServer.value
  _ = try await second.request("session/load", params: load, timeout: 5)
  #expect(await replay.joined.contains("remember this"))
  #expect(await secondSnapshots.last.first?.objectValue?["pinned"]?.boolValue == true)
  var restored: [ACPConversationMessage] = []
  ACPConversationTranscript.apply(.object([
    "sessionUpdate": .string("_pmai/message_snapshot"), "messages": .array(await secondSnapshots.last),
  ]), to: &restored)
  #expect(restored.last?.rating == .good)
  let restoredMetrics = try #require(restored.last?.replyMetrics)
  #expect(restoredMetrics.elapsedSeconds == metrics["elapsedSeconds"]?.numberValue)
  #expect(restoredMetrics.tokensPerSecond == metrics["tokensPerSecond"]?.numberValue)
  #expect(restored.first?.replyMetrics == nil)
  _ = try await second.request(ACP.Method.sessionPinMessage,
    params: .object(pin.merging(["pinned": .bool(false)]) { _, new in new }), timeout: 5)
  #expect(await secondSnapshots.last.first?.objectValue?["pinned"]?.boolValue == false)
  await #expect(throws: JSONRPCError.self) {
    try await second.request("session/new", params: .object(["cwd": .string("/etc")]), timeout: 5)
  }
  await #expect(throws: JSONRPCError.self) {
    try await second.request("session/load", params: .object(["sessionId": .string("../secret"), "cwd": .string(root.path)]), timeout: 5)
  }
  await second.close()
  await secondServer.value
}

@Test("Concurrent ACP sessions use their own cwd and permission session IDs")
func acpSessionIsolation() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("acp-cwd-\(UUID())")
  let left = root.appendingPathComponent("left"), right = root.appendingPathComponent("right")
  try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: right, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let provider = ACPCwdProvider()
  let bridge = ACPPermissionBridge()
  let runtime = AgentRuntime(approvalHandler: bridge.approvalHandler)
  try await runtime.register(provider)
  try await runtime.register(tool: ClosureTool(definition: ToolDefinition(
    name: "cwd", description: "Report the scoped directory", parameters: [],
    annotations: ToolAnnotations(readOnly: true, approval: .confirm))) { _, _ in
      ToolOutput(text: AgentExecutionScope.directory.path)
    })
  let agent = AgentDefinition(id: "main", instructions: "", provider: "cwd-provider", model: "",
    toolNames: ["cwd"])
  let (clientTransport, serverTransport) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: agent, bridge: bridge)
  let serving = Task { await server.serve(on: serverTransport) }
  let permissions = ACPPermissionRecorder()
  let client = JSONRPCPeer(transport: clientTransport, onRequest: { method, params in
    #expect(method == "session/request_permission")
    let fields = try #require(params?.objectValue)
    let id = try #require(fields["sessionId"]?.stringValue)
    let call = try #require(fields["toolCall"]?.objectValue?["toolCallId"]?.stringValue)
    await permissions.record(id: id, call: call)
    return .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string("allow_once")])])
  })
  await client.start()
  _ = try await client.request("initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 5)
  var ids: [String] = []
  for directory in [left, right] {
    let session = try await client.request("session/new", params: .object(["cwd": .string(directory.path)]), timeout: 5)
    ids.append(try #require(session.objectValue?["sessionId"]?.stringValue))
  }
  try await withThrowingTaskGroup(of: Void.self) { group in
    for id in ids {
      group.addTask {
        _ = try await client.request("session/prompt", params: .object([
          "sessionId": .string(id), "prompt": .array([ACP.ContentBlock.text(id).json])
        ]), timeout: promptReplyTimeout)
      }
    }
    try await group.waitForAll()
  }
  #expect(await permissions.calls == Dictionary(uniqueKeysWithValues: ids.map { ($0, $0) }))
  let outputs = await provider.outputs
  #expect(outputs[ids[0]] == left.resolvingSymlinksInPath().path)
  #expect(outputs[ids[1]] == right.resolvingSymlinksInPath().path)
  await client.close()
  await serving.value
}

private actor ACPPermissionRecorder {
  var calls: [String: String] = [:]
  func record(id: String, call: String) { calls[id] = call }
}

private actor ACPCwdProvider: ChatProvider {
  nonisolated let descriptor = ProviderDescriptor(id: "cwd-provider", displayName: "Cwd", capabilities: [.nativeToolCalling])
  var outputs: [String: String] = [:]
  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws -> ProviderResponse {
    let id = request.messages.last(where: { $0.role == .user })!.text
    if let result = request.messages.flatMap(\.toolResults).last {
      outputs[id] = result.text
      return ProviderResponse(message: .assistant("done"), stopReason: .stop)
    }
    return ProviderResponse(message: AgentMessage(role: .assistant, content: [
      .toolCall(ToolCall(id: id, name: "cwd", arguments: .object([:])))
    ]), stopReason: .toolCall)
  }
}

private actor ACPWaitingProvider: ChatProvider {
  nonisolated let descriptor = ProviderDescriptor(id: "waiting", displayName: "Waiting", capabilities: [.streaming])
  var started = false
  func availableModels() -> [ModelDescriptor] { [] }
  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws -> ProviderResponse {
    started = true
    await emit(.textDelta("partial"))
    try await Task.sleep(for: .seconds(60))
    return ProviderResponse(message: .assistant("finished"), stopReason: .stop)
  }
}

@Test("Graphical subagents share CLI storage, retain results, and cannot stop another chat's work")
func acpGraphicalSubagents() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mac-agents-\(UUID())")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let home = AgentHome(rootURL: directory.appendingPathComponent("home"))
  let runtime = AgentRuntime()
  try await runtime.register(HelloProvider())
  try await runtime.register(ACPWaitingProvider())
  try await runtime.register(agent: .init(id: "configured", instructions: "Configured instructions",
    provider: .hello, model: "configured-model"))
  let agent = AgentDefinition(id: "main", instructions: "", provider: .hello, model: "hello")
  let (transport, worker) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge(),
    sessionDirectory: directory.appendingPathComponent("sessions"), workspaceRoot: directory,
    workspace: AgentHomeACPWorkspace(home: home))
  let serving = Task { await server.serve(on: worker) }
  let client = JSONRPCPeer(transport: transport)
  await client.start()
  do {
    _ = try await client.request("initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 30)
    func create() async throws -> String {
      let result = try await client.request("session/new", params: .object(["cwd": .string(directory.path)]), timeout: 30)
      return try #require(result.objectValue?["sessionId"]?.stringValue)
    }
    func agents(_ id: String, task: String? = nil, stop: AgentPID? = nil) async throws -> [AgentProcessRecord] {
      var fields: [String: JSONValue] = ["sessionId": .string(id)]
      if let task { fields["task"] = .string(task) }
      if let stop { fields["stop"] = .integer(stop.rawValue) }
      let result = try await client.request("_pmai/session/agents", params: .object(fields), timeout: 30)
      return try JSONDecoder().decode([AgentProcessRecord].self, from: JSONEncoder().encode(result))
    }
    let id = try await create()
    let other = try await create()
    _ = try await client.request("session/set_config_option", params: .object([
      "sessionId": .string(id), "configId": .string("agent"), "value": .string("configured"),
    ]), timeout: 30)
    let launched = try await agents(id, task: "A small offline task")
    let pid = try #require(launched.first?.pid)
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    while true {
      let revision = runtime.supervisor.changes.revision
      if await runtime.supervisor.info(pid)?.state.isTerminal == true { break }
      try #require(ContinuousClock.now < deadline, "Subagent did not finish")
      try await runtime.supervisor.changes.wait(after: revision, until: deadline)
    }
    let finished = try await agents(id)
    #expect(finished.first?.conversationRequest?.model == "configured-model")
    #expect(finished.first?.messages.last?.text == "Hello from MaiCore: A small offline task")
    #expect(try await agents(other).isEmpty)
    await #expect(throws: JSONRPCError.self) { _ = try await agents(other, stop: pid) }
    _ = try await client.request("session/set_config_option", params: .object([
      "sessionId": .string(id), "configId": .string("provider"), "value": .string("waiting"),
    ]), timeout: 30)
    let waiting = try await agents(id, task: "Wait until cancelled")
    let waitingPID = try #require(waiting.last?.pid)
    let stopped = try await agents(id, stop: waitingPID)
    #expect(stopped.last?.state == .cancelled)
    await client.close()
    await serving.value
    let project = try #require(try home.loadProject(atWorkingDirectory: directory))
    let saved = try #require(try home.chatStore(for: project).loadChat(id: UUID(uuidString: id)!))
    #expect(saved.subagents.count == 2)
    #expect(saved.subagents.first?.messages.last?.text == "Hello from MaiCore: A small offline task")
    #expect(saved.subagents.last?.state == .cancelled)
    #expect(try home.chatStore(for: project).loadSummaries().contains { $0.id == saved.id })
  } catch {
    await client.close()
    await serving.value
    throw error
  }
}

@Test("ACP rejects overlapping prompts and records cancellation for safe recovery")
func acpCancellationRecovery() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let runtime = AgentRuntime(approvalHandler: AllowAllApprovals())
  let provider = ACPWaitingProvider()
  try await runtime.register(provider)
  let agent = AgentDefinition(id: "main", instructions: "", provider: "waiting", model: "fixture")
  let (clientTransport, serverTransport) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge(), sessionDirectory: directory)
  let serving = Task { await server.serve(on: serverTransport) }
  let client = JSONRPCPeer(transport: clientTransport)
  await client.start()
  _ = try await client.request("initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 5)
  let created = try await client.request("session/new", params: .object(["cwd": .string("/tmp")]), timeout: 5)
  let id = try #require(created.objectValue?["sessionId"]?.stringValue)
  let params: JSONValue = .object(["sessionId": .string(id), "prompt": .array([ACP.ContentBlock.text("wait").json])])
  let prompt = Task { try await client.request("session/prompt", params: params, timeout: promptReplyTimeout) }
  while !(await provider.started) { await Task.yield() }
  await #expect(throws: JSONRPCError.self) {
    _ = try await client.request("session/prompt", params: params, timeout: promptReplyTimeout)
  }
  // A second device should see the partial reply without taking over the turn.
  let (viewerTransport, worker) = PipeTransport.pair()
  let reader = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge(), sessionDirectory: directory)
  let watching = Task { await reader.serve(on: worker) }
  let viewer = JSONRPCPeer(transport: viewerTransport)
  await viewer.start()
  _ = try await viewer.request("initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 5)
  let read: [String: JSONValue] = ["sessionId": .string(id), "cwd": .string("/tmp")]
  await #expect(throws: JSONRPCError.self) {
    _ = try await viewer.request("_pmai/session/read",
      params: .object(["sessionId": .string(id), "cwd": .string(directory.path)]), timeout: 5)
  }
  let initial = try await viewer.request("_pmai/session/read", params: .object(read), timeout: 5)
  #expect(initial.objectValue?["running"] == .bool(true))
  let stamp = try #require(initial.objectValue?["checkpoint"])
  var next = read
  next["checkpoint"] = stamp
  next["cursor"] = initial.objectValue?["cursor"]
  var streamed = initial
  if initial.objectValue?["tail"]?.arrayValue?.isEmpty != false {
    streamed = try await viewer.request("_pmai/session/read", params: .object(next), timeout: 20)
  }
  var messages: [ACPConversationMessage] = []
  var feed = ACPConversationReader()
  feed.apply(initial, to: &messages)
  feed.apply(streamed, to: &messages)
  #expect(feed.running)
  #expect(messages.map(\.text) == ["wait", "partial"])
  await #expect(throws: JSONRPCError.self) {
    _ = try await viewer.request("session/prompt", params: params, timeout: 5)
  }
  try client.notify("session/cancel", params: .object(["sessionId": .string(id)]))
  #expect(try await prompt.value.objectValue?["stopReason"]?.stringValue == "cancelled")
  let ended = try await viewer.request("_pmai/session/read", params: .object(next), timeout: 5)
  feed.apply(ended, to: &messages)
  #expect(!feed.running)
  #expect(ended.objectValue?["snapshot"] != nil)
  await viewer.close()
  await watching.value
  let state = try String(contentsOf: directory.appendingPathComponent(id + ".json"), encoding: .utf8)
  #expect(state.contains("Verify the current state"))
  let saved = try JSONDecoder().decode(JSONValue.self, from: Data(state.utf8))
  #expect(saved.objectValue?["promptInFlight"]?.boolValue == false)
  await client.close()
  await serving.value
}

@Test("Agent profiles retain groups, save edits, preserve other chats, and reject stale saves")
func acpAgentProfiles() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent("acp-profiles-\(UUID())")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = directory.appendingPathComponent("pmai.json")
  let main = AgentDefinition(id: "main", instructions: "Main instructions", provider: .hello, model: "hello")
  let voice = AgentDefinition(id: "speaker", instructions: "Voice instructions", provider: .hello, model: "hello")
  let configuration = MaiConfiguration(taskAgents: .init(voice: voice.id),
    providers: [.init(id: "hello", kind: .hello)], agents: [main, voice])
  try configuration.save(to: url)
  let runtime = AgentRuntime()
  try await runtime.register(HelloProvider())
  for agent in configuration.agents { try await runtime.register(agent: agent) }
  await runtime.configureTaskAgents(configuration.taskAgents)
  let (transport, worker) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: main, bridge: ACPPermissionBridge(),
    sessionDirectory: directory.appendingPathComponent("sessions"), workspaceRoot: directory,
    profileDocument: try ConfigurationDocument(url: url))
  let serving = Task { await server.serve(on: worker) }
  let peer = JSONRPCPeer(transport: transport)
  await peer.start()
  do {
    _ = try await peer.request("initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 30)
    func create() async throws -> String {
      let result = try await peer.request("session/new", params: .object(["cwd": .string(directory.path)]), timeout: 30)
      let choices = RemoteSessionOption.parse(result.objectValue?["configOptions"]).first { $0.id == "agent" }?.choices
      #expect(choices?.first { $0.id == "main" }?.group == "Conversation agents")
      #expect(choices?.first { $0.id == "speaker" }?.group == "Voice agents")
      return try #require(result.objectValue?["sessionId"]?.stringValue)
    }
    let id = try await create()
    let other = try await create()
    func profiles(_ session: String, _ fields: [String: JSONValue] = [:]) async throws -> ACPAgentProfiles {
      let result = try await peer.request("_pmai/session/profiles",
        params: .object(fields.merging(["sessionId": .string(session)]) { _, new in new }), timeout: 30)
      return try JSONDecoder().decode(ACPAgentProfiles.self, from: JSONEncoder().encode(result.objectValue?["profiles"]))
    }
    func save(_ agent: AgentDefinition, creating: Bool) async throws -> ACPAgentProfiles {
      try await profiles(id, ["action": .string("save"), "creating": .bool(creating),
        "agent": try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(agent))])
    }
    let edit: [String: JSONValue] = [
      "action": .string("instructions"), "agentId": .string(main.id),
      "previous": .string(main.instructions), "instructions": .string("Only in this chat"),
    ]
    #expect(try await profiles(id, edit).current.instructions == "Only in this chat")
    #expect(try await profiles(id).current.instructions == "Only in this chat")
    #expect(try await profiles(other).current == main)
    #expect(try MaiConfiguration.load(from: url).agents.first { $0.id == main.id } == main)
    await #expect(throws: JSONRPCError.self) { _ = try await profiles(id, edit) }
    var custom = main
    custom.id = "custom"
    custom.displayName = "Research"
    custom.instructions = "Custom instructions"
    custom.systemPrompt = "custom"
    custom.options.reasoningEffort = "high"
    let created = try await save(custom, creating: true)
    #expect(created.current == custom)
    #expect(try MaiConfiguration.load(from: url).agents.contains(custom))
    #expect(try await profiles(other).current == main)
    #expect(await runtime.availableAgents().contains(custom))
    await #expect(throws: JSONRPCError.self) { _ = try await save(custom, creating: true) }
    custom.displayName = "Research & Review"
    #expect(try await save(custom, creating: false).current.displayName == custom.displayName)
    #expect(try MaiConfiguration.load(from: url).agents.first { $0.id == custom.id }?.displayName == custom.displayName)
    // An editor opened before an external change must never overwrite it.
    var external = try MaiConfiguration.load(from: url)
    external.agents[0].description = "Edited elsewhere"
    try external.save(to: url)
    await #expect(throws: JSONRPCError.self) { _ = try await save(custom, creating: false) }
    #expect(try MaiConfiguration.load(from: url).agents[0].description == "Edited elsewhere")
    _ = try await profiles(id)
    _ = try await profiles(id, ["action": .string("delete"), "agentId": .string(voice.id)])
    #expect(try MaiConfiguration.load(from: url).taskAgents.voice == nil)
    let deleted = try await profiles(id, ["action": .string("delete"), "agentId": .string(custom.id)])
    #expect(deleted.current == custom)
    #expect(!deleted.agents.contains { $0.id == custom.id })
    #expect(!(await runtime.availableAgents()).contains { $0.id == custom.id })
    await #expect(throws: JSONRPCError.self) {
      _ = try await profiles(id, ["action": .string("delete"), "agentId": .string(main.id)])
    }
  } catch {
    await peer.close()
    await serving.value
    throw error
  }
  await peer.close()
  await serving.value
}

@Test("ACP session settings change the next request, persist, and stay scoped to one chat")
func acpSessionConfiguration() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
    "acp-settings-\(UUID())")
  defer { try? FileManager.default.removeItem(at: directory) }
  let workspaceRoot = directory.appendingPathComponent("workspace")
  try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
  let home = AgentHome(rootURL: directory.appendingPathComponent("home"))
  let runtime = AgentRuntime()
  let first = ACPSettingsProvider(id: "first")
  let second = ACPSettingsProvider(id: "second")
  try await runtime.register(first)
  try await runtime.register(second)
  try await runtime.register(tool: ClosureTool(definition: ToolDefinition(
    name: "fixture_tool", description: "Fixture tool", parameters: []
  )) { _, _ in ToolOutput(text: "fixture") })
  try await runtime.register(tool: ACPSettingsHostTool())
  let agent = AgentDefinition(
    id: "main", instructions: "", provider: "first", model: "a", toolNames: ["fixture_tool", "fixture_host"])
  let (transport, worker) = PipeTransport.pair()
  let server = ACPServer(
    runtime: runtime, agent: agent, bridge: ACPPermissionBridge(), sessionDirectory: directory,
    workspaceRoot: workspaceRoot, workspace: AgentHomeACPWorkspace(home: home))
  let serving = Task { await server.serve(on: worker) }
  let client = JSONRPCPeer(transport: transport)
  await client.start()
  _ = try await client.request(
    ACP.Method.initialize, params: .object(["protocolVersion": .integer(1)]), timeout: 5)
  let created = try await client.request(
    ACP.Method.sessionNew, params: .object(["cwd": .string(workspaceRoot.path)]), timeout: 5)
  let id = try #require(created.objectValue?["sessionId"]?.stringValue)
  let initialOptions = RemoteSessionOption.parse(created.objectValue?["configOptions"])
  #expect(initialOptions.prefix(3).map(\.id) == ["provider", "model", "reasoning"])
  #expect(initialOptions.first(where: { $0.id == "tools.enabled" })?.currentValue == .bool(true))
  #expect(initialOptions.first(where: { $0.id == "tools.tool.fixture_tool" })?.currentValue == .bool(true))
  let providerChoices = try #require(
    RemoteSessionOption.parse(created.objectValue?["configOptions"])
      .first(where: { $0.id == "provider" })?.choices)
  #expect(providerChoices.map(\.id) == ["first", "second"])
  #expect(providerChoices.map(\.name) == [
    "first · OpenAI-compatible", "second · OpenAI-compatible",
  ])
  func set(_ key: String, _ value: JSONValue) async throws -> [RemoteSessionOption] {
    let result = try await client.request(
      ACP.Method.sessionSetConfigOption,
      params: .object([
        "sessionId": .string(id), "configId": .string(key), "value": value,
      ]), timeout: 5)
    return RemoteSessionOption.parse(result.objectValue?["configOptions"])
  }
  let switched = try await set("provider", .string("second"))
  #expect(switched.first(where: { $0.id == "model" })?.currentValue == .string("a"))
  #expect(switched.first(where: { $0.id == "model" })?.choices.map(\.id) == ["a", "b"])
  _ = try await set("model", .string("b"))
  _ = try await set("reasoning", .string("high"))
  let changed = try await set("thinking_budget", .string("3210"))
  #expect(changed.first(where: { $0.isThinkingBudget })?.currentValue == .string("3210"))
  await #expect(throws: JSONRPCError.self) { _ = try await set("thinking_budget", .string("-2")) }
  let toolDisabled = try await set("tools.tool.fixture_tool", .bool(false))
  #expect(
    toolDisabled.first(where: { $0.id == "tools.tool.fixture_tool" })?.currentValue == .bool(false))
  let toolsDisabled = try await set("tools.enabled", .bool(false))
  #expect(toolsDisabled.first(where: { $0.id == "tools.enabled" })?.currentValue == .bool(false))
  let document = ContentPart.file(.init(name: "request.txt", mimeType: "text/plain", text: "File-only fixture."))
  let blocks = try ACP.promptBlocks(text: "", attachments: [document])
  _ = try await client.request(
    ACP.Method.sessionPrompt,
    params: .object([
      "sessionId": .string(id), "prompt": .array(blocks),
    ]), timeout: 5)
  #expect(await second.requests.last?.tools.isEmpty == true)
  #expect(await second.requests.last?.messages.last?.text == "Attached file: request.txt\nFile-only fixture.")
  let toolsRestored = try await set("tools.enabled", .bool(true))
  #expect(
    toolsRestored.first(where: { $0.id == "tools.tool.fixture_tool" })?.currentValue == .bool(false))
  await #expect(throws: JSONRPCError.self) { _ = try await set("model", .string("invented")) }
  await #expect(throws: JSONRPCError.self) { _ = try await set("tools", .string("all")) }
  _ = try await client.request(
    ACP.Method.sessionPrompt,
    params: .object([
      "sessionId": .string(id), "prompt": .array([ACP.ContentBlock.text("hello").json]),
    ]), timeout: 5)
  #expect(await second.requests.last?.model == "b")
  #expect(await second.requests.last?.options.reasoningEffort == "high")
  #expect(await second.requests.last?.options.thinkingBudget == 3210)
  #expect(await first.requests.isEmpty)
  let another = try await client.request(
    ACP.Method.sessionNew, params: .object(["cwd": .string(workspaceRoot.path)]), timeout: 5)
  #expect(
    RemoteSessionOption.parse(another.objectValue?["configOptions"]).first?.currentValue
      == .string("first"))
  await client.close()
  await serving.value

  let (transport2, worker2) = PipeTransport.pair()
  let restored = ACPServer(
    runtime: runtime, agent: agent, bridge: ACPPermissionBridge(), sessionDirectory: directory,
    workspaceRoot: workspaceRoot, workspace: AgentHomeACPWorkspace(home: home))
  let serving2 = Task { await restored.serve(on: worker2) }
  let client2 = JSONRPCPeer(transport: transport2)
  await client2.start()
  _ = try await client2.request(
    ACP.Method.initialize, params: .object(["protocolVersion": .integer(1)]), timeout: 5)
  let loaded = try await client2.request(
    ACP.Method.sessionLoad,
    params: .object([
      "sessionId": .string(id), "cwd": .string(workspaceRoot.path),
    ]), timeout: 5)
  let options = RemoteSessionOption.parse(loaded.objectValue?["configOptions"])
  #expect(options.prefix(3).map(\.currentValue) == [.string("second"), .string("b"), .string("high")])
  #expect(options.first(where: { $0.id == "tools.enabled" })?.currentValue == .bool(true))
  #expect(options.first(where: { $0.id == "tools.tool.fixture_tool" })?.currentValue == .bool(false))
  _ = try await client2.request(
    ACP.Method.sessionPrompt,
    params: .object([
      "sessionId": .string(id), "prompt": .array([ACP.ContentBlock.text("again").json]),
    ]), timeout: 5)
  #expect(await second.requests.last?.model == "b")
  #expect(await first.requests.isEmpty)
  await client2.close()
  await serving2.value
}

private struct ACPSettingsHostTool: AgentTool {
  let definition = ToolDefinition(name: "fixture_host", description: "Fixture host tool", parameters: [])
  var isHostTool: Bool { true }

  func call(arguments: JSONValue, context: ToolExecutionContext) async throws -> ToolOutput {
    ToolOutput(text: "fixture")
  }
}

private actor ACPSettingsProvider: ChatProvider {
  nonisolated let descriptor: ProviderDescriptor
  private(set) var requests: [ProviderRequest] = []
  init(id: String) {
    descriptor = .init(id: ProviderID(id), displayName: "OpenAI-compatible",
      capabilities: [.streaming, .nativeToolCalling, .thinkingBudget], defaultModel: "a")
  }
  func availableModels() -> [ModelDescriptor] { [.init(id: "a"), .init(id: "b")] }
  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws
    -> ProviderResponse
  {
    requests.append(request)
    return ProviderResponse(message: .assistant("configured"))
  }
}

private actor ACPVoiceKeyboardProvider: ChatProvider {
  nonisolated let descriptor = ProviderDescriptor(id: "voice-keyboard", displayName: "Voice fixture", capabilities: [.streaming, .nativeToolCalling])
  nonisolated let changes = AgentChangeSignal()
  var requests: [ProviderRequest] = []
  var released: Set<String> = []
  func release(_ text: String) { released.insert(text); changes.notify() }
  func started(_ text: String) -> Bool { requests.contains { $0.messages.last?.text == text } }
  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws -> ProviderResponse {
    requests.append(request)
    changes.notify()
    let text = request.messages.last?.text ?? ""
    if text == "keyboard task" || text == "cancel this voice turn" {
      while !released.contains(text) {
        let revision = changes.revision
        try await changes.wait(after: revision)
      }
    }
    let answer = "Reply to \(text)."
    await emit(.textDelta(answer))
    return .init(message: .assistant(answer), stopReason: .stop)
  }
  func waitFor(_ text: String) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !started(text) {
      let revision = changes.revision
      try #require(ContinuousClock.now < deadline, "Provider did not receive \(text)")
      try await changes.wait(after: revision, until: deadline)
    }
  }
}

@Test("Voice converses alongside keyboard work, keeps its history, and cancels independently", .timeLimit(.minutes(1)))
func acpVoiceAndKeyboard() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent("acp-voice-\(UUID())")
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = ACPVoiceKeyboardProvider()
  let runtime = AgentRuntime()
  try await runtime.register(provider)
  let agent = AgentDefinition(id: "main", instructions: "", provider: "voice-keyboard", model: "fixture")
  let (transport, worker) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge(), sessionDirectory: directory)
  let serving = Task { await server.serve(on: worker) }
  let chunks = ChunkRecorder()
  let peer = JSONRPCPeer(transport: transport, onNotification: { _, params in
    let update = params?.objectValue?["update"]?.objectValue
    if update?["sessionUpdate"]?.stringValue == "_pmai/voice", let text = update?["text"]?.stringValue {
      await chunks.append(text)
    }
  })
  await peer.start()
  do {
    let initialized = try await peer.request("initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 30)
    #expect(initialized.objectValue?["agentCapabilities"]?.objectValue?["_meta"]?.objectValue?["pmai"]?.objectValue?["voice"] == .integer(1))
    let created = try await peer.request("session/new", params: .object(["cwd": .string("/tmp")]), timeout: 30)
    let id = try #require(created.objectValue?["sessionId"]?.stringValue)
    let keyboard = Task {
      try await peer.request("session/prompt", params: .object([
        "sessionId": .string(id), "prompt": .array([ACP.ContentBlock.text("keyboard task").json]),
      ]), timeout: 30)
    }
    defer { keyboard.cancel() }
    try await provider.waitFor("keyboard task")
    func voice(_ text: String, token: UUID = UUID()) async throws -> JSONValue {
      try await peer.request("_pmai/session/voice", params: .object([
        "sessionId": .string(id), "turnId": .string(token.uuidString),
        "text": .string(text), "language": .string("en-US"),
      ]), timeout: 30)
    }
    let first = try await voice("first spoken question")
    let second = try await voice("second spoken question")
    #expect(first.objectValue?["pid"] == second.objectValue?["pid"])
    #expect(second.objectValue?["text"]?.stringValue == "Reply to second spoken question.")
    #expect(await chunks.joined.contains("Reply to first spoken question."))
    let requests = await provider.requests
    let secondRequest = try #require(requests.last)
    #expect(secondRequest.messages.contains { $0.text == "first spoken question" })
    #expect(secondRequest.messages.contains { $0.text == VoicePrompt.instructions })
    #expect(secondRequest.tools.contains { $0.name == "voice_agents" })
    let token = UUID()
    let cancelled = Task { try await voice("cancel this voice turn", token: token) }
    try await provider.waitFor("cancel this voice turn")
    try peer.notify("_pmai/session/voice/cancel", params: .object([
      "sessionId": .string(id), "turnId": .string(token.uuidString),
    ]))
    await #expect(throws: (any Error).self) { _ = try await cancelled.value }
    let resumed = try await voice("question after cancellation")
    #expect(resumed.objectValue?["pid"] == first.objectValue?["pid"])
    #expect(resumed.objectValue?["text"]?.stringValue == "Reply to question after cancellation.")
    // A successful keyboard result proves voice cancellation did not cancel its sibling.
    await provider.release("keyboard task")
    #expect(try await keyboard.value.objectValue?["stopReason"]?.stringValue == "end_turn")
    let result = try await peer.request("_pmai/session/agents", params: .object(["sessionId": .string(id)]), timeout: 30)
    let records = try JSONDecoder().decode([AgentProcessRecord].self, from: JSONEncoder().encode(result))
    #expect(records.count == 1)
    #expect(records.first?.messages.contains { $0.text == "first spoken question" } == true)
    await peer.close()
    await serving.value
  } catch {
    await peer.close()
    await serving.value
    throw error
  }
}

@Test("Voice tool approvals work when the keyboard agent is idle", .timeLimit(.minutes(1)))
func acpVoiceToolApproval() async throws {
  let bridge = ACPPermissionBridge()
  let runtime = AgentRuntime(approvalHandler: bridge.approvalHandler)
  let call = ToolCall(id: "voice-check", name: "check", arguments: .object([:]))
  try await runtime.register(ACPScriptedProvider(responses: [
    .init(message: .init(role: .assistant, content: [.toolCall(call)]), stopReason: .toolCall),
    .init(message: .assistant("Approved voice action."), stopReason: .stop),
  ]))
  try await runtime.register(tool: ClosureTool(definition: .init(
    name: "check", description: "Check approval", parameters: [],
    annotations: .init(approval: .confirm))) { _, _ in ToolOutput(text: "allowed") })
  let agent = AgentDefinition(id: "main", instructions: "", provider: "scripted", model: "fixture", toolNames: ["check"])
  let (transport, worker) = PipeTransport.pair()
  let server = ACPServer(runtime: runtime, agent: agent, bridge: bridge)
  let serving = Task { await server.serve(on: worker) }
  let permissions = ChunkRecorder()
  let turn = UUID()
  let peer = JSONRPCPeer(transport: transport, onRequest: { method, params in
    #expect(method == ACP.Method.requestPermission)
    #expect(params?.objectValue?["_meta"]?.objectValue?["pmai"]?.objectValue?["voiceTurnId"]?.stringValue == turn.uuidString)
    await permissions.append("requested")
    return .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string("allow_once")])])
  })
  await peer.start()
  do {
    _ = try await peer.request("initialize", params: .object(["protocolVersion": .integer(1)]), timeout: 30)
    let created = try await peer.request("session/new", params: .object(["cwd": .string("/tmp")]), timeout: 30)
    let id = try #require(created.objectValue?["sessionId"]?.stringValue)
    let reply = try await peer.request("_pmai/session/voice", params: .object([
      "sessionId": .string(id), "turnId": .string(turn.uuidString), "text": .string("Run the check"),
    ]), timeout: 30)
    #expect(reply.objectValue?["text"]?.stringValue == "Approved voice action.")
    #expect(await permissions.joined == "requested")
    await peer.close()
    await serving.value
  } catch {
    await peer.close()
    await serving.value
    throw error
  }
}
