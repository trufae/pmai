import Foundation
@testable import MaiACP
import MaiACPGateway
import MaiCore
import MaiCoding
import Testing

@Test("A failed chat send survives reopening and retry keeps its message ID", .timeLimit(.minutes(1)))
@MainActor func codingRunOfflineRetry() async throws {
  let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  let task = CodingTask(project: UUID(), title: "Test", cwd: "/tmp", prompt: "Hello")
  let run = CodingRun(task) { changes.continuation.yield(()) }
  run.run(prompt: task.prompt) { throw URLError(.notConnectedToInternet) }
  let id = try #require(run.sendingID)
  #expect(run.outbox.map(\.text) == ["Hello"])
  for await _ in changes.stream where run.record.state == .failed { break }
  #expect(run.sendingID == nil)
  let saved = try JSONDecoder().decode(CodingTask.self, from: JSONEncoder().encode(run.record))
  let restored = CodingRun(saved) { changes.continuation.yield(()) }
  restored.run(prompt: task.prompt, retryID: id) { throw URLError(.notConnectedToInternet) }
  #expect(restored.sendingID == id)
  for await _ in changes.stream where restored.record.state == .failed { break }
  #expect(restored.outbox.map(\.id) == [id])
  #expect(restored.outbox.first?.text == "Hello")
}

#if os(macOS) || os(Linux)
@Test("A lost remote socket preserves the worker, its turn and its pending approval", .timeLimit(.minutes(1)))
func acpResumableGateway() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("acp-resume-\(UUID())")
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let token = String(repeating: "a", count: 64)
  let file = root.appendingPathComponent("token")
  try Data(token.utf8).write(to: file)
  let script = #"""
    import json, os, sys
    pending = None
    prompt_id = None
    prompts = 0
    injected = None
    def send(value):
        print(json.dumps(dict(jsonrpc='2.0', **value)), flush=True)
    def state(running):
        send({'method': 'session/update', 'params': {'sessionId': 'fixture', 'update': {
            'sessionUpdate': '_pmai/session_state', 'running': running,
            'lastTurn': {'promptId': prompt_id, 'outcome': 'running' if running else 'succeeded'}}}})
    for line in sys.stdin:
        message = json.loads(line)
        method = message.get('method')
        result = {}
        if method == 'initialize':
            result = {'protocolVersion': 1, 'worker': os.getpid(), 'agentCapabilities': {
                'loadSession': True, '_meta': {'pmai': {'clientMessageId': 1}}}}
        elif method == 'session/new':
            result = {'sessionId': 'fixture'}
        elif method == 'session/load':
            state(pending is not None)
        elif method == 'session/prompt':
            prompts += 1
            prompt_id = (message.get('params') or {}).get('_meta', {}).get('pmai', {}).get('clientMessageId')
            pending = message['id']
            state(True)
            send({'id': -1, 'method': 'session/request_permission', 'params': {
                'sessionId': 'fixture', 'toolCall': {'title': 'run_shell', 'rawInput': {'script': 'pwd'}},
                'options': [{'optionId': 'allow_once', 'name': 'Allow once', 'kind': 'allow_once'}]}})
            continue
        elif method == '_pmai/session/inject':
            injected = message
            send({'method': 'session/update', 'params': {'sessionId': 'fixture', 'update': {
                'sessionUpdate': '_pmai/session_state', 'injected': True}}})
            continue
        elif method == 'inspect':
            result = {'prompts': prompts, 'running': pending is not None}
        elif method == 'session/cancel':
            if pending is not None:
                send({'id': pending, 'result': {'stopReason': 'cancelled'}})
                pending = None
                state(False)
            continue
        elif method is None and message.get('id') == -1:
            if prompt_id:
                send({'method': 'session/update', 'params': {'sessionId': 'fixture', 'update': {
                    'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': f'prompts: {prompts}'}}}})
            send({'id': pending, 'result': {'stopReason': 'end_turn'}})
            if injected is not None:
                send({'id': injected['id'], 'result': {'text': injected['params']['text']}})
                injected = None
            pending = None
            state(False)
            continue
        send({'id': message['id'], 'result': result})
    """#
  let connections = ACPWebSocketGateway.Connections()
  let listening = AsyncStream<String>.makeStream()
  let serving = Task {
    try await ACPWebSocketGateway.serve(.init(
      port: 0, tokenFile: file, command: "/usr/bin/python3", arguments: ["-u", "-c", script],
      workingDirectory: root, resumable: true, connections: connections)) { listening.continuation.yield($0) }
  }
  defer { serving.cancel() }
  var addresses = listening.stream.makeAsyncIterator()
  let address = try #require(await addresses.next())
  let port = try #require(Int(address.split(separator: ":").last ?? ""))
  let url = try #require(URL(string: "ws://127.0.0.1:\(port)/acp"))
  let resumeID = UUID().uuidString
  let initialize: JSONValue = .object([
    "protocolVersion": .integer(1),
    "_meta": .object(["pmai": .object(["resumeId": .string(resumeID)])]),
  ])
  let firstPermission = AsyncStream<JSONValue>.makeStream()
  let firstTransport = try NIOWebSocketTransport(url: url, bearerToken: token)
  let first = JSONRPCPeer(transport: firstTransport, onRequest: { _, params in
    firstPermission.continuation.yield(params ?? .null)
    // Closing the peer cancels this handler, without sending a denial to the worker.
    try await Task.sleep(for: .seconds(60))
    throw CancellationError()
  })
  await first.start()
  let before = try await first.request(ACP.Method.initialize, params: initialize, timeout: 15)
  _ = try await first.request(ACP.Method.sessionNew, timeout: 15)
  let turn = Task { try await first.request(ACP.Method.sessionPrompt, timeout: 20) }
  var firstRequests = firstPermission.stream.makeAsyncIterator()
  _ = try #require(await firstRequests.next())
  await first.close()
  _ = try? await turn.value

  let replayed = AsyncStream<JSONValue>.makeStream()
  let decisions = AsyncStream<JSONValue>.makeStream()
  let states = AsyncStream<Bool>.makeStream()
  let arrivals = AsyncStream<Bool>.makeStream()
  let second = JSONRPCPeer(transport: try NIOWebSocketTransport(url: url, bearerToken: token), onRequest: { _, params in
    replayed.continuation.yield(params ?? .null)
    for await decision in decisions.stream { return decision }
    throw CancellationError()
  }, onNotification: { _, params in
    if params?.objectValue?["update"]?.objectValue?["injected"]?.boolValue == true {
      arrivals.continuation.yield(true)
    }
    if let running = params?.objectValue?["update"]?.objectValue?["running"]?.boolValue {
      states.continuation.yield(running)
    }
  })
  await second.start()
  let after = try await second.request(ACP.Method.initialize, params: initialize, timeout: 15)
  #expect(before.objectValue?["worker"] == after.objectValue?["worker"])
  _ = try await second.request(ACP.Method.sessionLoad, timeout: 15)
  var restored = replayed.stream.makeAsyncIterator()
  let permission = try #require(await restored.next())
  #expect(permission.objectValue?["toolCall"]?.objectValue?["title"]?.stringValue == "run_shell")
  // Its local request ID is the same as the old connection's prompt ID.
  let injection = Task {
    try await second.request("_pmai/session/inject", params: .object(["text": .string("steer")]), timeout: 15)
  }
  // Use an explicit acknowledgement to ensure injection arrived before approval.
  var arrived = arrivals.stream.makeAsyncIterator()
  #expect(await arrived.next() == true)
  decisions.continuation.yield(.object(["outcome": .object([
    "outcome": .string("selected"), "optionId": .string("allow_once"),
  ])]))
  let injected = try await injection.value
  #expect(injected.objectValue?["text"]?.stringValue == "steer")
  var updates = states.stream.makeAsyncIterator()
  while let running = await updates.next() { if !running { break } }
  let inspected = try await second.request("inspect", timeout: 15)
  #expect(inspected.objectValue?["prompts"]?.intValue == 1)
  #expect(inspected.objectValue?["running"]?.boolValue == false)
  let stopped = Task { try await second.request(ACP.Method.sessionPrompt, timeout: 20) }
  _ = try #require(await restored.next())
  try second.notify(ACP.Method.sessionCancel, params: .object(["sessionId": .string("fixture")]))
  #expect(try await stopped.value.objectValue?["stopReason"]?.stringValue == "cancelled")
  let connected = try await second.request("inspect", timeout: 15)
  #expect(connected.objectValue?["running"]?.boolValue == false)
  await second.close()
  #if os(macOS)
    // Exercise ForgeMai's URLSession client against the same resumable gateway.
    let host = RemoteHostConnection(try ACPRemoteConnection(name: "worker", url: url, token: token, cwd: root.path))
    await recoverCodingRun(host, connections)
  #endif
  serving.cancel()
  _ = try? await serving.value
}

#if os(macOS)
@MainActor private func recoverCodingRun(_ host: RemoteHostConnection, _ connections: ACPWebSocketGateway.Connections) async {
  let task = CodingTask(project: UUID(), title: "Test", cwd: host.cwd, prompt: "Run once")
  let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  let run = CodingRun(task) { changes.continuation.yield(()) }
  run.run(on: host, prompt: task.prompt)
  defer { run.stop() }
  var dropped = false
  for await _ in changes.stream {
    if run.record.state == .running { continue }
    guard run.permission != nil else { break }
    if dropped {
      run.respond("allow_once")
    } else {
      connections.disconnect(token: host.token)
      dropped = true
    }
  }
  #expect(dropped)
  #expect(run.record.failure == nil)
  #expect(run.record.state == .done)
  #expect(run.record.result == "prompts: 1")
  #expect(run.outbox.isEmpty)
  #expect(run.transcript.filter { $0.role == "user" }.map(\.text) == ["Run once"])
}
#endif
#endif
