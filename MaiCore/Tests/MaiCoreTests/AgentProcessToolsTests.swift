import Foundation
import Testing

@testable import MaiCore

// The subagent_* family as a host without AgentRuntime uses it: definitions,
// argument parsing, and a child run on a bare supervisor with a body the host
// supplies. Everything here is what PocketMai relies on.

private actor AdmissionRecorder {
  var announcements: [Bool] = []

  func record(_ admitted: Bool) {
    announcements.append(admitted)
  }
}

private actor DynamicLimit {
  var value: Int

  init(_ value: Int) {
    self.value = value
  }

  func set(_ value: Int) {
    self.value = value
  }
}

private func childResult(_ text: String, agentID: String = "worker") -> AgentResult {
  AgentResult(
    runID: UUID(),
    agentID: agentID,
    provider: "fixture",
    response: .assistant(text),
    transcript: [.user("brief"), .assistant(text)],
    usage: nil,
    stopReason: .stop,
    modelTurns: 1,
    toolCalls: 0)
}

@Test("The agent tools are the same names AgentRuntime offers, and only those")
func processToolNames() {
  #expect(AgentProcessTools.toolNames == [
    "subagent_start", "subagent_status", "subagent_message", "subagent_result",
    "subagent_pause", "subagent_resume", "subagent_stop",
  ])
  #expect(AgentProcessTools.toolNames == AgentRuntime.agentToolNames)
  #expect(AgentRuntime.agentStartToolName == AgentProcessTools.startToolName)
  #expect(AgentProcessTools.isAgentTool("spawn_agent"))
  #expect(AgentProcessTools.canonicalName("agent_launch") == AgentProcessTools.startToolName)
  #expect(AgentProcessTools.canonicalName("agent_status") == AgentProcessTools.statusToolName)
  #expect(!AgentProcessTools.isAgentTool("web_search"))
}

@Test("Definitions name the offered agents and say when a worker may be used instead")
func processToolDefinitions() throws {
  let named = AgentProcessTools.definitions(
    offering: [
      AgentProcessTools.OfferedAgent(id: "researcher", purpose: "finds things"),
      AgentProcessTools.OfferedAgent(id: "coder"),
    ],
    delegating: false)
  #expect(Set(named.map(\.name)) == AgentProcessTools.toolNames)
  let start = try #require(named.first)
  let agent = try #require(start.inputSchema.objectValue?["properties"]?.objectValue?["agent"])
  #expect(agent.objectValue?["enum"] == .array([.string("coder"), .string("researcher")]))
  let description = agent.objectValue?["description"]?.stringValue ?? ""
  #expect(description.contains("researcher — finds things"))
  #expect(!description.contains("general worker"))
  #expect(start.parameters.filter(\.required).map(\.name) == ["output", "task"])
  let title = try #require(start.parameters.first { $0.name == "title" })
  #expect(!title.required)

  let delegating = AgentProcessTools.definitions(offering: [], delegating: true)
  let worker = try #require(delegating.first)
  #expect(worker.inputSchema.objectValue?["properties"]?.objectValue?["agent"] == nil)
  #expect(worker.description.contains("with your tools"))
}

@Test("subagent_start arguments parse the brief, the agent, and the wait flag")
func startArguments() throws {
  #expect(AgentProcessTools.StartArguments(arguments: [:]) == nil)
  #expect(AgentProcessTools.StartArguments(arguments: ["task": .string("  ")]) == nil)

  let full = try #require(
    AgentProcessTools.StartArguments(arguments: [
      "context": .string("Paths found."),
      "task": .string("Read it"),
      "output": .string("One line"),
      "agent": .string(" researcher "),
      "title": .string("  Inspect\n the file  "),
      "tools": .array([.string("read"), .string("missing")]),
      "wait": .bool(false),
    ]))
  #expect(full.brief == AgentTaskBrief(context: "Paths found.", task: "Read it", output: "One line"))
  #expect(full.agent == "researcher")
  #expect(full.title == "Inspect the file")
  #expect(full.headline == "Inspect the file")
  #expect(full.wait == false)
  #expect(full.narrowed(["read", "write"]) == ["read"])
  // A request naming none of the tools keeps them all rather than none.
  #expect(full.narrowed(["write"]) == ["write"])

  let legacy = try #require(
    AgentProcessTools.StartArguments(
      arguments: ["prompt": .string("Find it")],
      toolName: AgentProcessTools.legacyLaunchToolName))
  #expect(legacy.brief.task == "Find it")
  #expect(legacy.agent == nil)
  #expect(legacy.title == nil)
  #expect(legacy.headline == "Find it")
  #expect(legacy.wait == false)
  let spawn = try #require(
    AgentProcessTools.StartArguments(
      arguments: ["task": .string("Find it")],
      toolName: AgentProcessTools.legacySpawnToolName))
  #expect(spawn.wait == true)
}

@Test("Job titles default to the task and stay within one short line")
func startArgumentTitleFallbacks() throws {
  for title: JSONValue in [.null, .string(" \n\t "), .integer(42)] {
    let start = try #require(
      AgentProcessTools.StartArguments(arguments: [
        "task": .string("Read\n the file"), "title": title,
      ]))
    #expect(start.title == nil)
    #expect(start.headline == "Read the file")
  }
  let start = AgentProcessTools.StartArguments(
    brief: AgentTaskBrief(task: "Full instructions"),
    title: String(repeating: "x", count: 100), wait: true)
  #expect(start.headline == String(repeating: "x", count: 59) + "…")
  #expect(start.brief.task == "Full instructions")
}

@Test("A host runs a child on a bare supervisor and reads it back through status and result")
func hostRunsChild() async throws {
  let supervisor = AgentSupervisor()
  let parent = await supervisor.register(
    runID: UUID(), parent: nil, agentID: "main", task: "chat", depth: 0)

  let launched = await AgentProcessTools.launch(
    supervisor: supervisor,
    parent: parent,
    agentID: "worker",
    displayName: "main worker",
    task: "Read it",
    depth: 1,
    limit: 2,
    background: true
  ) { pid in
    await supervisor.note(pid, state: .running, modelTurns: 1, activity: "thinking")
    try await Task.sleep(for: .milliseconds(50))
    return childResult("Done reading")
  }
  #expect(!launched.queued)
  let started = AgentProcessTools.startedResult(
    callID: "c1", pid: launched.pid, agentID: "worker", queued: false, slots: 2)
  #expect(started.text.hasPrefix("Started worker as \(launched.pid)."))
  #expect(started.structuredContent?.objectValue?["status"] == .string("running"))

  // The child is listed under its parent, and only under its parent.
  let listed = await AgentProcessTools.status(
    arguments: [:], callID: "c2", caller: parent, supervisor: supervisor)
  #expect(listed.structuredContent?.objectValue?["count"] == .integer(1))
  #expect(listed.text.contains("worker"))
  #expect(listed.text.contains("Read it"))
  #expect(
    listed.structuredContent?.objectValue?["agents"]?.arrayValue?.first?.objectValue?["title"]
      == .string("Read it"))
  let stranger = await supervisor.register(
    runID: UUID(), parent: nil, agentID: "other", task: "", depth: 0)
  let notYours = await AgentProcessTools.result(
    arguments: ["pid": .string(String(launched.pid.rawValue))],
    callID: "c3", caller: stranger, supervisor: supervisor)
  #expect(notYours.isError)
  #expect(notYours.text.contains("not one of yours"))

  let collected = await AgentProcessTools.result(
    arguments: ["pid": .string(String(launched.pid.rawValue))],
    callID: "c4", caller: parent, supervisor: supervisor)
  #expect(!collected.isError)
  #expect(collected.text == "Done reading")
  #expect(collected.structuredContent?.objectValue?["status"] == .string("completed"))
  let info = try #require(await supervisor.info(launched.pid))
  #expect(info.state == .completed)
  #expect(info.isCollected)

  for count: JSONValue in [.bool(true), .integer(Int.max), .number(1e100)] {
    let log = await AgentProcessTools.status(
      arguments: ["pid": .string("#\(launched.pid.rawValue)"), "log": count],
      callID: "c5", caller: parent, supervisor: supervisor)
    #expect(log.text.contains("[2] assistant: Done reading"))
  }
}

@Test("A parent can steer a nested job and recall its evidence without crossing chat boundaries")
func subagentHandoff() async throws {
  let supervisor = AgentSupervisor()
  let root = await supervisor.register(runID: UUID(), parent: nil, agentID: "main", depth: 0)
  let child = await supervisor.register(runID: UUID(), parent: root, agentID: "coder", depth: 1)
  let job = await supervisor.register(runID: UUID(), parent: child, agentID: "worker", depth: 2)
  let other = await supervisor.register(runID: UUID(), parent: nil, agentID: "other", depth: 0)
  let evidence = AgentMessage.assistant("parser failed on line 42")
  await supervisor.note(job, state: .running, transcript: [
    .system("private parser instructions"), evidence, .assistant("unrelated"),
  ])
  func hold(_ paused: Bool, from caller: AgentPID, target: AgentPID) async -> ToolResult {
    await AgentProcessTools.setPaused(
      paused, arguments: ["pid": .string(target.description)], callID: "control",
      caller: caller, supervisor: supervisor)
  }
  #expect(await hold(true, from: child, target: root).isError)
  #expect(await hold(true, from: root, target: root).isError)
  let paused = await hold(true, from: root, target: child)
  #expect(paused.structuredContent?.objectValue?["paused"] == .array([
    .string(String(child.rawValue)), .string(String(job.rawValue)),
  ]))
  #expect(await hold(false, from: other, target: child).isError)
  let tree = await AgentProcessTools.status(
    arguments: ["tree": .bool(true)], callID: "tree", caller: root, supervisor: supervisor)
  let rows = try #require(tree.structuredContent?.objectValue?["agents"]?.arrayValue)
  #expect(rows.count == 2)
  #expect(rows.allSatisfy { $0.objectValue?["status"] == .string("paused") })
  #expect(rows.last?.objectValue?["parent_pid"] == .string(String(child.rawValue)))
  #expect(tree.text.contains("    └── \(job) worker"))

  func send(_ sender: AgentPID, to target: AgentPID, text: String = "Check line 42") async -> ToolResult {
    await AgentProcessTools.message(
      arguments: ["pid": .string(target.description), "message": .string(text)],
      callID: "send", caller: sender, supervisor: supervisor)
  }
  #expect(await send(other, to: job).isError)
  #expect(await send(child, to: root).isError)
  #expect(await send(root, to: job, text: "  ").isError)
  #expect(await send(root, to: job).isError == false)
  #expect(await supervisor.isPaused(job))
  let blocked = await AgentProcessTools.result(
    arguments: ["pid": .string(job.description)], callID: "collect", caller: root, supervisor: supervisor)
  #expect(blocked.isError && blocked.text.contains("subagent_resume"))
  #expect(await hold(false, from: root, target: child).isError == false)
  #expect(await supervisor.info(job)?.state == .running)
  let updates = await supervisor.drainInbox(job)
  #expect(updates.map(\.text) == ["Follow-up from agent \(root):\nCheck line 42"])

  func recall(_ caller: AgentPID, _ fields: [String: JSONValue]) async -> ToolResult {
    await AgentProcessTools.status(
      arguments: ["pid": .string(job.description), "recall": .object(fields)],
      callID: "search", caller: caller, supervisor: supervisor)
  }
  let query: [String: JSONValue] = ["query": .string("parser")]
  #expect(await recall(other, query).isError)
  let match = await recall(root, query)
  #expect(match.text.contains(evidence.id))
  #expect(!match.text.contains("private") && !match.text.contains("unrelated"))
  let page = await recall(root, ["id": .string(evidence.id), "offset": .integer(17), "limit": .integer(7)])
  #expect(page.text.contains("line 42"))

  await supervisor.finish(job, result: childResult("done"), announce: false)
  #expect(await send(root, to: job).isError)
  #expect(await hold(true, from: root, target: job).isError)
  #expect(await supervisor.queuedMessages(for: job).isEmpty)
}

@Test("A child past the limit waits for a slot, and subagent_stop ends a waiting child")
func queuedChildAndStop() async throws {
  let supervisor = AgentSupervisor()
  let parent = await supervisor.register(
    runID: UUID(), parent: nil, agentID: "main", task: "chat", depth: 0)
  let recorder = AdmissionRecorder()

  let first = await AgentProcessTools.launch(
    supervisor: supervisor, parent: parent, agentID: "worker", task: "one",
    depth: 1, limit: 1, background: true
  ) { _ in
    // Holds its slot until it is stopped; the sleep throws on cancellation.
    try await Task.sleep(for: .seconds(30))
    return childResult("first")
  }
  let second = await AgentProcessTools.launch(
    supervisor: supervisor, parent: parent, agentID: "worker", task: "two",
    depth: 1, limit: 1, background: true,
    announce: { _, admitted in await recorder.record(admitted) }
  ) { _ in
    childResult("second")
  }
  #expect(!first.queued)
  #expect(second.queued)
  #expect(await recorder.announcements == [false])
  #expect(await supervisor.info(second.pid)?.state == .queued)
  #expect(await supervisor.info(second.pid)?.summaryLine.contains("two") == true)
  let queuedText = AgentProcessTools.startedResult(
    callID: "c1", pid: second.pid, agentID: "worker", queued: true, slots: 1)
  #expect(queuedText.text.hasPrefix("Queued worker as \(second.pid): all 1 subagent slot is busy"))

  // Stopping the running child frees its slot; the queued one starts by itself.
  let stopped = await AgentProcessTools.stop(
    arguments: ["pid": .string(String(first.pid.rawValue)), "reason": .string("done")],
    callID: "c2", caller: parent, supervisor: supervisor, stoppedBy: "main")
  #expect(stopped.text == "Stopped \(first.pid).")
  #expect(await supervisor.info(first.pid)?.state == .cancelled)
  #expect(await supervisor.info(first.pid)?.failure == "done")
  let result = try await second.task.value
  #expect(result.response.text == "second")
  #expect(await supervisor.info(second.pid)?.state == .completed)
  #expect(await recorder.announcements == [false, true])

  // A stopped child answers subagent_result with its error, not a hang.
  let refused = await AgentProcessTools.result(
    arguments: ["pid": .string(String(first.pid.rawValue))],
    callID: "c3", caller: parent, supervisor: supervisor)
  #expect(refused.isError)
  #expect(refused.text.contains("is not available: done"))
}

@Test("Recursive instances have separate child slots and keep sibling queue order across turns")
func recursiveAgentSlots() async throws {
  let supervisor = AgentSupervisor()
  let root = await supervisor.register(
    runID: UUID(), parent: nil, agentID: "worker", depth: 0)
  let child = await AgentProcessTools.register(
    supervisor: supervisor, parent: root, agentID: "worker", task: "child",
    depth: 1, limit: 1)
  let sibling = await AgentProcessTools.register(
    supervisor: supervisor, parent: root, agentID: "worker", task: "sibling",
    depth: 1, limit: 1)
  let grandchild = await AgentProcessTools.register(
    supervisor: supervisor, parent: child.pid, agentID: "worker", task: "grandchild",
    depth: 2, limit: 1)
  #expect(child.admitted && !sibling.admitted)
  #expect(grandchild.admitted)

  // An older queued uncle must not block a child's own queue either.
  let next = await AgentProcessTools.register(
    supervisor: supervisor, parent: child.pid, agentID: "worker", task: "next",
    depth: 2, limit: 1)
  let last = await AgentProcessTools.register(
    supervisor: supervisor, parent: child.pid, agentID: "worker", task: "last",
    depth: 2, limit: 1)
  #expect(!next.admitted && !last.admitted)
  await supervisor.stop(grandchild.pid)
  #expect(await supervisor.admit(last.pid, limit: 1) == false)
  #expect(await supervisor.admit(next.pid, limit: 1))

  #expect(await supervisor.reopen(root, runID: UUID(), task: "next turn"))
  #expect(await supervisor.admit(sibling.pid, limit: 1) == false)
  await supervisor.stop(child.pid)
  #expect(await supervisor.admit(sibling.pid, limit: 1))
}

@Test("A queued child starts as soon as its dynamic limit is raised")
func queuedChildStartsWhenDynamicLimitIsRaised() async throws {
  let supervisor = AgentSupervisor()
  let parent = await supervisor.register(
    runID: UUID(), parent: nil, agentID: "main", task: "chat", depth: 0)
  let first = await AgentProcessTools.register(
    supervisor: supervisor, parent: parent, agentID: "worker", task: "one",
    depth: 1, limit: 1)
  let second = await AgentProcessTools.register(
    supervisor: supervisor, parent: parent, agentID: "worker", task: "two",
    depth: 1, limit: 1)
  #expect(first.admitted)
  #expect(!second.admitted)

  let limit = DynamicLimit(1)
  let task = Task {
    try await AgentProcessTools.run(
      second.pid,
      supervisor: supervisor,
      dynamicLimit: { await limit.value },
      admitted: second.admitted,
      background: false
    ) {
      childResult("second")
    }
  }
  await supervisor.attach(task, to: second.pid)
  let watchdog = Task {
    try await Task.sleep(for: .seconds(60))
    task.cancel()
  }
  defer { watchdog.cancel(); task.cancel() }

  #expect(await supervisor.info(second.pid)?.state == .queued)
  await limit.set(2)
  supervisor.changes.notify()
  let result = try await task.value

  #expect(result.response.text == "second")
  #expect(await supervisor.info(second.pid)?.state == .completed)
  await supervisor.stop(first.pid)
}

@Test("A host-driven process is completed between turns and reopened for the next")
func completeAndReopen() async throws {
  let supervisor = AgentSupervisor()
  let pid = await supervisor.register(
    runID: UUID(), parent: nil, agentID: "main", task: "first turn", depth: 0)
  await supervisor.note(pid, state: .running, modelTurns: 2, activity: "thinking")
  await supervisor.complete(pid)
  let idle = try #require(await supervisor.info(pid))
  #expect(idle.state == .completed)
  #expect(idle.finishedAt != nil)
  #expect(idle.activity.isEmpty)

  #expect(await supervisor.reopen(pid, runID: UUID(), task: "second turn"))
  let reopened = try #require(await supervisor.info(pid))
  #expect(reopened.state == .running)
  #expect(reopened.task == "second turn")
  #expect(reopened.finishedAt == nil)
  #expect(reopened.modelTurns == 0)
  // Completing twice is harmless, and a terminal process stays as it is.
  await supervisor.stop(pid)
  await supervisor.complete(pid)
  #expect(await supervisor.info(pid)?.state == .cancelled)
}
