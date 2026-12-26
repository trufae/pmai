import Foundation

/// The shared `subagent_*` tools include definitions, argument parsing,
/// process bookkeeping around a child run, and the results a parent gets
/// back. The one thing a host brings is how a child actually runs, as a
/// closure that produces an `AgentResult`. `AgentRuntime` runs its children
/// through this; a host with a tool loop of its own, such as PocketMai, runs
/// its children through the same calls and the same `AgentSupervisor`, so an
/// agent behaves the same wherever it is started.
public enum AgentProcessTools {
  public static let startToolName = "subagent_start"
  public static let statusToolName = "subagent_status"
  public static let messageToolName = "subagent_message"
  public static let resultToolName = "subagent_result"
  public static let pauseToolName = "subagent_pause"
  public static let resumeToolName = "subagent_resume"
  public static let stopToolName = "subagent_stop"
  public static let toolNames: Set<String> = [
    startToolName, statusToolName, messageToolName, resultToolName, pauseToolName, resumeToolName, stopToolName,
  ]

  /// Older start calls used different arguments and defaults.
  public static let legacySpawnToolName = "spawn_agent"
  public static let legacyLaunchToolName = "agent_launch"
  public static let legacyStartToolNames: Set<String> = [
    legacySpawnToolName, legacyLaunchToolName,
  ]
  private static let renamedTools = [
    "agent_start": startToolName,
    "agent_status": statusToolName,
    "agent_result": resultToolName,
    "agent_stop": stopToolName,
  ]
  /// Reserve old names as well so saved calls still resolve to their tools.
  public static let reservedToolNames =
    toolNames.union(renamedTools.keys).union(legacyStartToolNames)

  /// Maps a retired tool name onto the one that replaced it.
  public static func canonicalName(_ name: String) -> String {
    legacyStartToolNames.contains(name) ? startToolName : renamedTools[name] ?? name
  }

  static func previousName(for name: String) -> String? {
    renamedTools.first { $0.value == name }?.key
  }

  public static func updatedNames(_ names: Set<String>) -> Set<String> {
    guard !names.isDisjoint(with: renamedTools.keys) else { return names }
    return Set(names.map { renamedTools[$0] ?? $0 })
  }

  public static func isAgentTool(_ name: String) -> Bool {
    reservedToolNames.contains(name)
  }

  /// How many transcript messages `subagent_status` returns for `log: true`.
  public static let defaultLogMessages = 20
  static let maximumLogMessages = 200
  static let logMessageLength = 2000

  // MARK: - Definitions

  /// An agent a parent may name in `subagent_start`.
  public struct OfferedAgent: Equatable, Sendable {
    public var id: String
    /// What it is for, shown next to its name; empty shows the name alone.
    public var purpose: String

    public init(id: String, purpose: String = "") {
      self.id = id
      self.purpose = purpose.trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }

  /// The definitions, worded for what this parent may do: name one of
  /// `agents`, run a worker with its own tools when `delegating`, or both.
  /// `planFirst` adds the request to open a multi-step task with a plan
  /// (`use.plan`). Every one of them is a concurrent call: the run starts
  /// them without waiting, so several children started in one reply work at
  /// once and a blocking start never holds back the calls after it.
  public static func definitions(
    offering agents: [OfferedAgent],
    delegating: Bool,
    planFirst: Bool = false,
    strategy: SubagentStrategy = .balanced
  ) -> [ToolDefinition] {
    let offered = agents.sorted { $0.id < $1.id }
    var startProperties: [String: JSONValue] = [
      "title": .object([
        "type": .string("string"),
        "description": .string(
          "Short job title shown in /jobs and \(statusToolName). Defaults to a summary of task."
        ),
      ]),
      "context": .object([
        "type": .string("string"),
        "description": .string(
          "Only the facts, constraints, and paths needed for this subtask. The subagent cannot see your conversation."
        ),
      ]),
      "task": .object([
        "type": .string("string"),
        "description": .string(
          "One concrete, self-contained subtask with a clear scope."),
      ]),
      "output": .object([
        "type": .string("string"),
        "description": .string(
          "The concise result you need to use the work, such as findings with file paths or changed files with verification."
        ),
      ]),
      "wait": .object([
        "type": .string("boolean"),
        "description": .string(
          strategy == .parallel
            ? "Default false. Return a pid and continue. Set true only for an immediate dependency."
            : "Default true. Set false to get a pid and keep working. Answers arrive automatically."
        ),
      ]),
      "tools": .object([
        "type": .string("array"),
        "items": .object(["type": .string("string")]),
        "description": .string("Subset of the agent's tools to allow."),
      ]),
    ]
    if !offered.isEmpty {
      let described = offered.map { agent in
        agent.purpose.isEmpty ? agent.id : "\(agent.id) — \(agent.purpose)"
      }
      startProperties["agent"] = .object([
        "type": .string("string"),
        "enum": .array(offered.map { .string($0.id) }),
        "description": .string(
          "Which agent to run. \(described.joined(separator: "; "))."
            + (delegating ? " Omit to use a general worker with your own tools." : "")),
      ])
    }

    var startDescription = """
      Start a subagent for one focused piece of work. Split substantial work into independent subtasks and start one subagent per subtask. A subagent can use this same tool to delegate pieces of its own assignment when its permissions and depth limit allow.
      Start independent subagents in the same reply to run them in parallel. With one tool call per reply, set wait=false and start the next subagent on the following turn. Combine their results and verify the whole task.
      Each subagent starts with a fresh conversation. Pass the necessary context, a scoped task, and the result you need. Point to paths, URLs, or cached source_ids and keep raw tool output in the subagent's context. Assign separate files to concurrent writers. Handle simple steps directly.
      """
    if delegating {
      startDescription += " A general worker runs with your tools."
    } else {
      startDescription += " Choose a configured agent from the agent argument."
    }
    if strategy == .parallel {
      startDescription += " Split work into the smallest independently verifiable results."
        + " Keep useful work for yourself. Start dependent steps as soon as their inputs arrive."
        + " Background answers arrive automatically. Avoid polling or waiting on unrelated jobs."
    }
    if planFirst {
      startDescription +=
        " For multistep work, if your tool protocol allows prose before calls, write a short numbered plan showing which steps you will delegate and which can run in parallel."
    }

    let pid: JSONValue = .object([
      "type": .string("string"), "description": .string("Subagent pid from \(startToolName) or \(statusToolName), e.g. 2 for #2."),
    ])
    func control(_ name: String, _ description: String) -> ToolDefinition {
      var properties = ["pid": pid]
      if name == stopToolName {
        properties["reason"] = .object([
          "type": .string("string"), "description": .string("Why, for the log."),
        ])
      }
      return ToolDefinition(
        name: name, description: description,
        inputSchema: .object([
          "type": .string("object"),
          "properties": .object(properties),
          "required": .array([.string("pid")]),
          "additionalProperties": .bool(false),
        ]),
        annotations: ToolAnnotations(
          readOnly: false, destructive: false, idempotent: true, openWorld: false,
          concurrent: true, approval: .automatic))
    }
    return [
      ToolDefinition(
        name: startToolName,
        description: startDescription,
        inputSchema: .object([
          "type": .string("object"),
          "properties": .object(startProperties),
          "required": .array([.string("task"), .string("output")]),
          "additionalProperties": .bool(false),
        ]),
        annotations: ToolAnnotations(
          readOnly: false,
          destructive: false,
          idempotent: false,
          openWorld: true,
          concurrent: true,
          approval: .confirm)),
      ToolDefinition(
        name: statusToolName,
        description:
          "Check a blocker without polling for completion. Use tree for nested jobs. With pid, use log for recent messages or recall with {query} or {id, offset, limit} for specific evidence.",
        inputSchema: .object([
          "type": .string("object"),
          "properties": .object([
            "pid": pid,
            "tree": .object([
              "type": .string("boolean"),
              "description": .string("Include all descendants."),
            ]),
            "recall": MaiContextTools.recallDefinition.inputSchema,
            "log": .object([
              "type": .string("integer"),
              "description": .string(
                "With pid: also return the last N messages of its transcript (1-200)."),
            ]),
          ]),
          "additionalProperties": .bool(false),
        ]),
        annotations: ToolAnnotations(
          readOnly: true,
          destructive: false,
          idempotent: true,
          openWorld: false,
          concurrent: true,
          approval: .automatic)),
      ToolDefinition(
        name: messageToolName,
        description: "Send a dependency result, scope change or correction to a live subagent for its next turn. Does not restart finished jobs.",
        inputSchema: .object([
          "type": .string("object"),
          "properties": .object([
            "pid": pid,
            "message": .object(["type": .string("string"), "description": .string("Short follow-up for this task.")]),
          ]),
          "required": .array([.string("pid"), .string("message")]),
          "additionalProperties": .bool(false),
        ]),
        annotations: ToolAnnotations(concurrent: true, approval: .confirm)),
      ToolDefinition(
        name: resultToolName,
        description:
          "Collect a background subagent's answer by pid when your next step depends on it. Waits by default. Skip this call when you have independent work. A failed subagent returns its error and recent transcript.",
        inputSchema: .object([
          "type": .string("object"),
          "properties": .object([
            "pid": pid,
            "wait": .object([
              "type": .string("boolean"),
              "description": .string("Block until it finishes (default true)."),
            ]),
          ]),
          "required": .array([.string("pid")]),
          "additionalProperties": .bool(false),
        ]),
        annotations: ToolAnnotations(
          readOnly: true,
          destructive: false,
          idempotent: false,
          openWorld: false,
          concurrent: true,
          approval: .automatic)),
      control(pauseToolName,
        "Pause a live subagent and its local descendants after their current step. Use \(resumeToolName) before waiting for results or finishing."),
      control(resumeToolName,
        "Resume a paused subagent and its local descendants with their existing context and queued messages."),
      control(stopToolName, "Cancel a subagent and all of its descendants."),
    ]
  }

  // MARK: - subagent_start

  /// What a model passed to `subagent_start`, parsed once. `spawn_agent` took
  /// `task` and `agent_launch` took `prompt`; both become the task half of a
  /// brief with no context and no output contract.
  public struct StartArguments: Equatable, Sendable {
    public var brief: AgentTaskBrief
    /// The agent named, trimmed; nil or empty asks for a derived worker.
    public var agent: String?
    /// An optional short title for process listings, independent of the brief.
    public var title: String?
    /// The subset of tools asked for, when any.
    public var tools: Set<String>?
    /// Whether the parent waits for the answer. `agent_launch` was always
    /// asynchronous; the others wait unless told not to.
    public var wait: Bool

    public init(
      brief: AgentTaskBrief, agent: String? = nil, title: String? = nil,
      tools: Set<String>? = nil, wait: Bool
    ) {
      self.brief = brief
      self.agent = agent
      let title = title.map { AgentProcessInfo.oneLine($0, limit: 60) }
      self.title = title?.isEmpty == false ? title : nil
      self.tools = tools
      self.wait = wait
    }

    /// What the job shows, with the task summary as the default title.
    public var headline: String { title ?? brief.headline }

    /// Nil when there is no task to hand out.
    public init?(arguments: [String: JSONValue], toolName: String = startToolName,
      strategy: SubagentStrategy = .balanced
    ) {
      let brief =
        AgentTaskBrief(arguments: arguments)
        ?? (arguments["prompt"]?.stringValue).map { AgentTaskBrief(task: $0) }
      guard let brief else { return nil }
      let agent = arguments["agent"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
      self.init(
        brief: brief,
        agent: agent?.isEmpty == false ? agent : nil,
        title: arguments["title"]?.stringValue,
        tools: arguments["tools"]?.arrayValue.map {
          AgentProcessTools.updatedNames(Set($0.compactMap(\.stringValue)))
        },
        wait: arguments["wait"]?.coercedBoolValue
          ?? (toolName != legacyLaunchToolName && (toolName != startToolName || strategy == .balanced)))
    }

    /// `toolNames` narrowed to what was asked for, when the two overlap; a
    /// request that names none of them keeps the full set.
    public func narrowed(_ toolNames: Set<String>) -> Set<String> {
      guard let tools else { return toolNames }
      let allowed = toolNames.intersection(tools)
      return allowed.isEmpty ? toolNames : allowed
    }
  }

  /// A child registered and started: its pid, the task running it, and
  /// whether it is waiting for a subagent slot rather than running.
  public struct Launch: Sendable {
    public var pid: AgentPID
    public var task: Task<AgentResult, Error>
    public var queued: Bool

    public init(pid: AgentPID, task: Task<AgentResult, Error>, queued: Bool) {
      self.pid = pid
      self.task = task
      self.queued = queued
    }
  }

  /// When a queued child stops waiting for a slot: the instant its run's
  /// time limit passes, and the limit to report when it does.
  public struct QueueDeadline: Sendable {
    public var instant: ContinuousClock.Instant
    public var interruption: AgentRunInterruption

    public init(instant: ContinuousClock.Instant, interruption: AgentRunInterruption) {
      self.instant = instant
      self.interruption = interruption
    }
  }

  private struct QueueDeadlineExceeded: Error {
    let message: String
  }

  /// Registers a child under `parent` and settles whether it runs now: a
  /// child past the concurrency limit is not refused, it is registered as
  /// queued and `run` starts it on its own when a sibling ends, so a model
  /// can hand out all the work it has and collect the answers as they come.
  public static func register(
    supervisor: AgentSupervisor,
    runID: UUID = UUID(),
    parent: AgentPID?,
    agentID: String,
    displayName: String? = nil,
    task: String,
    depth: Int,
    limit: Int
  ) async -> (pid: AgentPID, admitted: Bool) {
    let pid = await supervisor.register(
      runID: runID,
      parent: parent,
      agentID: agentID,
      displayName: displayName,
      task: task,
      depth: depth)
    // Whether the child runs now or waits is settled here, so the tool result
    // the parent gets says which.
    let admitted = await supervisor.admit(pid, limit: limit)
    return (pid, admitted)
  }

  /// The body of a child's task: waits for a slot when the child was not
  /// admitted, runs `body`, and tells the supervisor how the run ended,
  /// asking for attention when `background`. A host wraps this in a task of
  /// its own — so the child runs where the host wants it to — and attaches
  /// that task with `AgentSupervisor.attach`, so stopping the child through
  /// the supervisor ends it whether or not the parent is waiting.
  /// `onAdmitted` runs when a queued child gets its slot.
  public static func run(
    _ pid: AgentPID,
    supervisor: AgentSupervisor,
    limit: Int,
    admitted: Bool,
    background: Bool,
    queueDeadline: QueueDeadline? = nil,
    onAdmitted: @escaping @Sendable () async -> Void = {},
    body: @escaping @Sendable () async throws -> AgentResult
  ) async throws -> AgentResult {
    try await run(
      pid,
      supervisor: supervisor,
      dynamicLimit: { limit },
      admitted: admitted,
      background: background,
      queueDeadline: queueDeadline,
      onAdmitted: onAdmitted,
      body: body)
  }

  /// Runtime variant whose limit may change while a child is queued. Keeping
  /// this beside the fixed public API avoids polling stale `/set` state.
  static func run(
    _ pid: AgentPID,
    supervisor: AgentSupervisor,
    dynamicLimit: @escaping @Sendable () async -> Int,
    admitted: Bool,
    background: Bool,
    queueDeadline: QueueDeadline? = nil,
    queueInterruption: (@Sendable () async -> AgentRunInterruption?)? = nil,
    queueDeadlineInstant: (@Sendable () async -> ContinuousClock.Instant?)? = nil,
    onAdmitted: @escaping @Sendable () async -> Void = {},
    body: @escaping @Sendable () async throws -> AgentResult
  ) async throws -> AgentResult {
    do {
      if !admitted {
        try await awaitSlot(
          pid, supervisor: supervisor, limit: dynamicLimit, deadline: queueDeadline,
          interruption: queueInterruption, dynamicDeadline: queueDeadlineInstant)
        await onAdmitted()
      }
      let child = try await body()
      // A body that answered after it was stopped is recorded as stopped:
      // the supervisor already told everyone why it ended. A background
      // child's answer goes to its parent's inbox in the same step.
      try Task.checkCancellation()
      await supervisor.finish(pid, result: child, announce: background, deliver: background)
      return child
    } catch is CancellationError {
      await supervisor.fail(
        pid, state: .cancelled, message: "Cancelled", announce: background, deliver: background)
      throw CancellationError()
    } catch let deadline as QueueDeadlineExceeded {
      await supervisor.fail(
        pid, state: .interrupted, message: deadline.message, announce: background,
        deliver: background)
      throw AgentRuntimeError.limitExceeded("time")
    } catch {
      await supervisor.fail(
        pid, state: .failed, message: error.localizedDescription, announce: background,
        deliver: background)
      throw error
    }
  }

  /// `register`, a task running `run`, and `attach` in one call, for a host
  /// that does not mind where the child's task runs. `announce` is called
  /// once the slot question is settled, with whether the child is running,
  /// and again with `true` when a queued child gets its slot.
  public static func launch(
    supervisor: AgentSupervisor,
    runID: UUID = UUID(),
    parent: AgentPID?,
    agentID: String,
    displayName: String? = nil,
    task: String,
    depth: Int,
    limit: Int,
    background: Bool,
    queueDeadline: QueueDeadline? = nil,
    announce: @escaping @Sendable (_ pid: AgentPID, _ admitted: Bool) async -> Void = { _, _ in },
    body: @escaping @Sendable (_ pid: AgentPID) async throws -> AgentResult
  ) async -> Launch {
    let (pid, admitted) = await register(
      supervisor: supervisor,
      runID: runID,
      parent: parent,
      agentID: agentID,
      displayName: displayName,
      task: task,
      depth: depth,
      limit: limit)
    await announce(pid, admitted)
    let handle = Task {
      try await run(
        pid,
        supervisor: supervisor,
        limit: limit,
        admitted: admitted,
        background: background,
        queueDeadline: queueDeadline,
        onAdmitted: { await announce(pid, true) }
      ) {
        try await body(pid)
      }
    }
    await supervisor.attach(handle, to: pid)
    return Launch(pid: pid, task: handle, queued: !admitted)
  }

  /// A queued child suspends until admission state or its live settings change.
  /// Cancellation and the exact run deadline also end the wait.
  private static func awaitSlot(
    _ pid: AgentPID,
    supervisor: AgentSupervisor,
    limit: @escaping @Sendable () async -> Int,
    deadline: QueueDeadline?,
    interruption: (@Sendable () async -> AgentRunInterruption?)?,
    dynamicDeadline: (@Sendable () async -> ContinuousClock.Instant?)?
  ) async throws {
    while true {
      let revision = supervisor.changes.revision
      if await supervisor.admit(pid, limit: await limit()) { return }
      try Task.checkCancellation()
      guard let info = await supervisor.info(pid), !info.state.isTerminal else {
        throw CancellationError()
      }
      if let interruption, let reason = await interruption() {
        throw QueueDeadlineExceeded(message: "\(reason.summary) while queued")
      }
      if let deadline, ContinuousClock.now >= deadline.instant {
        throw QueueDeadlineExceeded(message: "\(deadline.interruption.summary) while queued")
      }
      let instant = dynamicDeadline != nil ? await dynamicDeadline!() : deadline?.instant
      try await supervisor.changes.wait(after: revision, until: instant)
    }
  }

  // MARK: - Asynchronous children

  /// A child started with `wait` false is an asynchronous tool call: the
  /// start answers at once with a pid, and the answer — or the reason the
  /// child ended without one — reaches the parent later as a message in its
  /// inbox, read at its next model turn like anything a person queued. So a
  /// parent never polls, and a parent whose model answered while children
  /// were still working holds for them (`awaitAnyChild`) instead of ending
  /// with the work unfinished. The message id names the child, so the run
  /// can mark the answer collected and tell a delivery from a person.
  static let deliveryIDPrefix = "agent-delivery:"

  /// The message a finished background child leaves for its parent.
  public static func deliveryMessage(
    pid: AgentPID,
    agentID: String,
    result: AgentResult
  ) -> AgentMessage {
    let body = childResult(callID: "", pid: pid, agentID: agentID, result: result).text
    let text =
      result.interruption == nil
      ? "Agent \(pid) (\(agentID)) finished. Its answer:\n\(body)" : body
    return AgentMessage(id: deliveryID(for: pid), role: .user, content: text)
  }

  /// The message a background child that produced no result leaves.
  public static func deliveryMessage(
    pid: AgentPID,
    agentID: String,
    ended reason: String
  ) -> AgentMessage {
    AgentMessage(
      id: deliveryID(for: pid),
      role: .user,
      content: "Agent \(pid) (\(agentID)) ended without answering: \(reason).")
  }

  private static func deliveryID(for pid: AgentPID) -> String {
    "\(deliveryIDPrefix)\(pid.rawValue):\(UUID().uuidString)"
  }

  /// The child whose end `message` delivers, or nil for a message a person
  /// queued.
  public static func deliveredChildPID(of message: AgentMessage) -> AgentPID? {
    guard message.id.hasPrefix(deliveryIDPrefix) else { return nil }
    let rest = message.id.dropFirst(deliveryIDPrefix.count)
    guard let colon = rest.firstIndex(of: ":") else { return nil }
    return AgentPID(text: String(rest[..<colon]))
  }

  /// Drops the delivery waiting for `parent` about `child`, once the parent
  /// took the answer through `subagent_result` instead.
  public static func discardDelivery(
    of child: AgentPID,
    for parent: AgentPID,
    supervisor: AgentSupervisor
  ) async {
    for queued in await supervisor.queuedMessages(for: parent)
    where deliveredChildPID(of: queued.message) == child {
      await supervisor.discardQueuedMessage(id: queued.id)
    }
  }

  /// Holds while `pid` has a child still working, unless a person's message
  /// is waiting in its inbox, and answers whether anything is waiting to be
  /// read. A run calls it when its model has answered: true means go round
  /// once more — with every child's delivery in the inbox by then, so one
  /// turn takes all of them in rather than one turn per child — and false
  /// means nothing is on its way and the run may end. With resumeOnDelivery,
  /// the parent can use a completed result while siblings are still working.
  public static func awaitChildren(
    of pid: AgentPID,
    supervisor: AgentSupervisor,
    excluding held: Set<UUID> = [],
    includingDescendants: Bool = false,
    resumeOnDelivery: Bool = false
  ) async throws -> Bool {
    while true {
      let revision = supervisor.changes.revision
      try Task.checkCancellation()
      // Check the inbox last. A child can finish and deliver between the
      // two reads. If it was still working, the revision wakes us again.
      let tree = await supervisor.tree()
      let children = includingDescendants ? tree.subtree(of: pid).dropFirst() : tree.children(of: pid)[...]
      let working = children.contains { !$0.state.isTerminal }
      let queued = await supervisor.queuedMessages(for: pid).filter { !held.contains($0.id) }
      if resumeOnDelivery && !queued.isEmpty { return true }
      if queued.contains(where: { deliveredChildPID(of: $0.message) == nil }) { return true }
      guard working else { return !queued.isEmpty }
      try await supervisor.changes.wait(after: revision)
    }
  }

  /// Waits for a child and marks its answer as taken, the way `subagent_start`
  /// with `wait` does. Cancelling the caller cancels the child.
  public static func awaitChild(
    _ task: Task<AgentResult, Error>,
    pid: AgentPID,
    supervisor: AgentSupervisor
  ) async throws -> AgentResult {
    let child = try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
    await supervisor.collect(pid)
    return child
  }

  /// A parent can stop waiting to read a forced prompt without stopping the child.
  static func waitForChild(
    _ task: Task<AgentResult, Error>, pid: AgentPID, caller: AgentPID?,
    supervisor: AgentSupervisor
  ) async throws -> AgentResult? {
    do {
      if let caller, try await !supervisor.waitForChild(pid, caller: caller) { return nil }
    } catch is CancellationError {
      // Fall through so parent cancellation still cancels and joins the child.
    }
    return try await awaitChild(task, pid: pid, supervisor: supervisor)
  }

  /// What `subagent_start` answers when the parent does not wait: the pid to
  /// poll and collect, and whether the child is running or queued behind
  /// `slots` busy siblings.
  public static func startedResult(
    callID: String,
    pid: AgentPID,
    agentID: String,
    queued: Bool,
    slots: Int
  ) -> ToolResult {
    let follow =
      "Its answer arrives here as a message when it finishes; \(resultToolName) with pid \"\(pid.rawValue)\" collects it sooner, \(statusToolName) shows progress."
    let text =
      queued
      ? "Queued \(agentID) as \(pid): all \(slots) subagent slot\(slots == 1 ? " is" : "s are") busy, so it starts when one frees up. \(follow)"
      : "Started \(agentID) as \(pid). \(follow)"
    return ToolResult(
      callID: callID,
      content: [.text(text)],
      structuredContent: .object([
        "pid": .string(String(pid.rawValue)),
        "agent": .string(agentID),
        "status": .string(queued ? "queued" : "running"),
      ]))
  }

  /// The tool result a parent gets for a child that ended. A child a limit
  /// paused before it answered comes back as an error carrying whatever it
  /// said last, so the parent can decide whether to start it again with a
  /// narrower brief.
  public static func childResult(
    callID: String,
    pid: AgentPID,
    agentID: String,
    result child: AgentResult
  ) -> ToolResult {
    let summary = childSummary(pid, agentID: agentID, result: child)
    guard let interruption = child.interruption else {
      return ToolResult(callID: callID, content: childAnswer(child), structuredContent: summary)
    }
    var text = "Error: agent '\(agentID)' \(pid) stopped before answering: \(interruption.summary)."
    let last = child.response.text.trimmingCharacters(in: .whitespacesAndNewlines)
    if !last.isEmpty { text += "\nIts last message:\n\(last)" }
    return ToolResult(
      callID: callID, content: [.text(text)], structuredContent: summary, isError: true)
  }

  /// The error a waiting `subagent_start` answers with when its child did not
  /// end with a result.
  public static func childFailure(
    callID: String,
    pid: AgentPID,
    agentID: String,
    error: Error
  ) -> ToolResult {
    if error is CancellationError {
      return failure(callID: callID, "agent '\(agentID)' \(pid) was cancelled.")
    }
    return failure(
      callID: callID, "agent '\(agentID)' \(pid) failed: \(error.localizedDescription)")
  }

  /// `Error: <message>`, the shape every refused agent call takes.
  public static func failure(callID: String, _ message: String) -> ToolResult {
    ToolResult(callID: callID, text: "Error: \(message)", isError: true)
  }

  /// Only the child's answer travels back: its tool traffic and reasoning stay
  /// in the transcript that is about to be discarded.
  private static func childAnswer(_ child: AgentResult) -> [ContentPart] {
    let content = child.response.content.filter { part in
      switch part {
      case .toolCall, .toolResult, .reasoning: false
      default: true
      }
    }
    return content.isEmpty ? [.text(child.response.text)] : content
  }

  private static func childSummary(
    _ pid: AgentPID,
    agentID: String,
    result: AgentResult
  ) -> JSONValue {
    var value: [String: JSONValue] = [
      "pid": .string(String(pid.rawValue)),
      "agent": .string(agentID),
      "status": .string(result.interruption == nil ? "completed" : "interrupted"),
      "turns": .integer(result.modelTurns),
      "tools": .integer(result.toolCalls),
    ]
    if let tokens = result.usage?.totalTokens { value["tokens"] = .integer(tokens) }
    if let interruption = result.interruption { value["error"] = .string(interruption.summary) }
    return .object(value)
  }

  // MARK: - subagent_status

  /// Lists the caller's children — its whole subtree with `tree` — or, with
  /// a pid, one of them, optionally with the end of its transcript.
  public static func status(
    arguments: [String: JSONValue],
    callID: String,
    caller: AgentPID?,
    supervisor: AgentSupervisor
  ) async -> ToolResult {
    let tree = await supervisor.tree()
    guard let caller else {
      return failure(callID: callID, "this run has no process table.")
    }
    let rawPID = arguments["pid"]?.coercedStringValue ?? arguments["id"]?.coercedStringValue ?? ""
    let listed: [AgentProcessInfo]
    var structured: [String: JSONValue] = [:]
    var text: String
    let recall = arguments["recall"]?.objectValue
    if arguments["recall"] != nil, recall == nil || rawPID.isEmpty || arguments["log"] != nil {
      return failure(callID: callID, "use recall with a pid and a query or message id, without log.")
    }
    if rawPID.isEmpty {
      let wholeTree = arguments["tree"]?.coercedBoolValue ?? false
      listed = wholeTree ? Array(tree.subtree(of: caller).dropFirst()) : tree.children(of: caller)
      if listed.isEmpty {
        text = "No child agents."
      } else {
        text = wholeTree
          ? tree.lines(from: caller).dropFirst().joined(separator: "\n")
          : listed.map(\.summaryLine).joined(separator: "\n")
        text += "\nThe number after # is the pid the subagent_* tools take."
      }
    } else {
      let pid: AgentPID
      switch childPID(rawPID, of: caller, in: tree) {
      case .success(let found): pid = found
      case .failure(let error): return failure(callID: callID, error.message)
      }
      guard let info = tree.info(pid) else {
        return failure(callID: callID, "agent \(pid) is not one of yours.")
      }
      listed = [info]
      text = info.summaryLine
      if let recall {
        let evidence = await MaiContextTools.execute(
          name: MaiContextTools.recallName, arguments: recall, pid: pid, supervisor: supervisor)
        text += "\n" + evidence.text
        if evidence.isError { return ToolResult(callID: callID, text: text, isError: true) }
        structured["recall"] = .string(evidence.text)
      } else if let count = logCount(arguments["log"]) {
        let excerpt = await transcriptExcerpt(pid, last: count, supervisor: supervisor)
        text += "\n" + excerpt.text
        structured["transcript"] = excerpt.json
      }
    }
    structured["agents"] = .array(listed.map { processJSON($0) })
    structured["count"] = .integer(listed.count)
    return ToolResult(
      callID: callID,
      content: [.text(text)],
      structuredContent: .object(structured))
  }

  /// How many transcript messages a `log` argument asks for; nil for none.
  private static func logCount(_ value: JSONValue?) -> Int? {
    guard let value else { return nil }
    if let number = value.coercedNumberValue, number >= 1 {
      return Int(min(number, Double(maximumLogMessages)))
    }
    return value.coercedBoolValue == true ? defaultLogMessages : nil
  }

  /// The end of an agent's transcript, numbered as the whole of it is, in the
  /// pasteable form hosts print; long messages are clipped.
  public static func transcriptExcerpt(
    _ pid: AgentPID,
    last count: Int,
    supervisor: AgentSupervisor
  ) async -> (text: String, json: JSONValue) {
    let messages = await supervisor.transcript(pid)
    guard !messages.isEmpty else {
      return ("Transcript of \(pid): nothing yet.", .array([]))
    }
    let start = max(0, messages.count - count)
    var lines = [
      messages.count > count
        ? "Transcript of \(pid), last \(count) of \(messages.count) messages:"
        : "Transcript of \(pid), \(messages.count) message\(messages.count == 1 ? "" : "s"):"
    ]
    var rows: [JSONValue] = []
    for (offset, message) in messages[start...].enumerated() {
      let index = start + offset + 1
      var rendered = TranscriptCopy.render(message)
      if rendered.count > logMessageLength {
        rendered = String(rendered.prefix(logMessageLength)) + "…"
      }
      lines.append("[\(index)] \(message.role.rawValue): \(rendered)")
      rows.append(
        .object([
          "index": .integer(index), "role": .string(message.role.rawValue),
          "text": .string(rendered),
        ]))
    }
    return (lines.joined(separator: "\n"), .array(rows))
  }

  /// One process as `subagent_status` reports it.
  public static func processJSON(_ info: AgentProcessInfo) -> JSONValue {
    var value: [String: JSONValue] = [
      "pid": .string(String(info.pid.rawValue)),
      "agent": .string(info.agentID),
      "status": .string(info.state.rawValue),
      "turns": .integer(info.modelTurns),
      "tools": .integer(info.toolCalls),
    ]
    if info.pauseRequested { value["pause_requested"] = .bool(true) }
    if let parent = info.parent { value["parent_pid"] = .string(String(parent.rawValue)) }
    if !info.task.isEmpty { value["title"] = .string(info.task) }
    if let tokens = info.usage?.totalTokens { value["tokens"] = .integer(tokens) }
    if let failure = info.failure { value["error"] = .string(failure) }
    if let attention = info.attention { value["attention"] = .string(attention.summary) }
    return .object(value)
  }

  private struct ChildLookupError: Error {
    let message: String
  }

  /// The child a tool call names. A name such as `main.worker` is explained
  /// rather than rejected, since that is what a model tends to pass.
  private static func childPID(
    _ rawPID: String,
    of caller: AgentPID?,
    in tree: AgentProcessTree
  ) -> Result<AgentPID, ChildLookupError> {
    guard let pid = AgentPID(text: rawPID) else {
      return .failure(
        ChildLookupError(
          message:
            "'\(rawPID)' is not a pid. Pass the number \(statusToolName) shows after # (2 for '#2 main.worker'); agent names are not identifiers."
        ))
    }
    guard let caller, tree.isDescendant(pid, of: caller) else {
      return .failure(ChildLookupError(message: "agent \(pid) is not one of yours."))
    }
    return .success(pid)
  }

  // MARK: - subagent_message

  public static func message(
    arguments: [String: JSONValue],
    callID: String,
    caller: AgentPID?,
    supervisor: AgentSupervisor
  ) async -> ToolResult {
    guard let caller else { return failure(callID: callID, "this run has no process table.") }
    let text = arguments["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !text.isEmpty else { return failure(callID: callID, "a non-empty message is required.") }
    let rawPID = arguments["pid"]?.coercedStringValue ?? ""
    switch childPID(rawPID, of: caller, in: await supervisor.tree()) {
    case .failure(let error): return failure(callID: callID, error.message)
    case .success(let pid):
      let update = AgentMessage.user("Follow-up from agent \(caller):\n\(text)")
      guard await supervisor.postIfRunning(update, to: pid) != nil else {
        return failure(callID: callID, "agent \(pid) has ended or does not accept messages.")
      }
      return ToolResult(callID: callID, text: "Queued for agent \(pid)'s next turn.")
    }
  }

  // MARK: - subagent_result

  /// Takes a child's answer by pid, waiting for it unless `wait` is false.
  /// A child that ended without a result answers with its error and the end
  /// of its transcript.
  public static func result(
    arguments: [String: JSONValue],
    callID: String,
    caller: AgentPID?,
    supervisor: AgentSupervisor
  ) async -> ToolResult {
    let rawPID = arguments["pid"]?.coercedStringValue ?? arguments["id"]?.coercedStringValue ?? ""
    let pid: AgentPID
    switch childPID(rawPID, of: caller, in: await supervisor.tree()) {
    case .success(let found): pid = found
    case .failure(let error): return failure(callID: callID, error.message)
    }
    let wait = arguments["wait"]?.coercedBoolValue ?? true
    // Keep the parent free to resume its own child.
    if wait, await supervisor.isPaused(pid) {
      return failure(callID: callID, "agent \(pid) is paused. Call \(resumeToolName) before waiting.")
    }

    if let finished = await supervisor.result(pid) {
      await supervisor.collect(pid)
      if let caller { await discardDelivery(of: pid, for: caller, supervisor: supervisor) }
      return childResult(callID: callID, pid: pid, agentID: finished.agentID, result: finished)
    }
    guard let handle = await supervisor.handle(pid) else {
      let info = await supervisor.info(pid)
      // A completed process with no result and no run was restored from a
      // saved chat: its answer is in its transcript, and it will not run again.
      let reason =
        info?.failure
        ?? (info?.state == .completed
          ? "it finished in an earlier session, and its transcript is all that is left"
          : "it produced no result")
      var message = "agent \(pid) is not available: \(reason)."
      if !(await supervisor.transcript(pid)).isEmpty {
        let excerpt = await transcriptExcerpt(pid, last: 6, supervisor: supervisor)
        message += "\n" + excerpt.text
        message += "\n\(statusToolName) with pid \(pid.rawValue) and log reads more."
      }
      return failure(callID: callID, message)
    }
    guard wait else {
      let info = await supervisor.info(pid)
      return ToolResult(
        callID: callID,
        content: [.text(info?.summaryLine ?? "\(pid) is still running.")],
        structuredContent: info.map { processJSON($0) })
    }
    do {
      guard let child = try await waitForChild(handle, pid: pid, caller: caller, supervisor: supervisor)
      else { return failure(callID: callID, "Stopped waiting for agent \(pid) to read new user input.") }
      if let caller { await discardDelivery(of: pid, for: caller, supervisor: supervisor) }
      return childResult(callID: callID, pid: pid, agentID: child.agentID, result: child)
    } catch is CancellationError {
      return failure(callID: callID, "agent \(pid) was cancelled.")
    } catch {
      return failure(callID: callID, "agent \(pid) failed: \(error.localizedDescription)")
    }
  }

  // MARK: - subagent_pause / subagent_resume

  /// Check ownership and change the subtree in one supervisor operation.
  public static func setPaused(
    _ paused: Bool,
    arguments: [String: JSONValue],
    callID: String,
    caller: AgentPID?,
    supervisor: isolated AgentSupervisor
  ) -> ToolResult {
    let rawPID = arguments["pid"]?.coercedStringValue ?? ""
    let pid: AgentPID
    switch childPID(rawPID, of: caller, in: supervisor.tree()) {
    case .success(let found): pid = found
    case .failure(let error): return failure(callID: callID, error.message)
    }
    guard let info = supervisor.info(pid), !info.state.isTerminal else {
      return failure(callID: callID, "agent \(pid) has finished.")
    }
    guard info.externalSessionID == nil else {
      return failure(callID: callID, "native ACP agent \(pid) does not support pause or resume.")
    }
    let changed = paused ? supervisor.pause(pid) : supervisor.resume(pid)
    let action = paused ? "paused" : "resumed"
    let text = changed.isEmpty
      ? "Agent \(pid) is \(paused ? "already paused" : "not paused")."
      : "\(action.capitalized) \(changed.map(\.description).joined(separator: ", "))."
    return ToolResult(
      callID: callID, content: [.text(text)],
      structuredContent: .object([action: .array(changed.map { .string(String($0.rawValue)) })]))
  }

  // MARK: - subagent_stop

  /// Stops one of the caller's children and everything under it.
  public static func stop(
    arguments: [String: JSONValue],
    callID: String,
    caller: AgentPID?,
    supervisor: AgentSupervisor,
    stoppedBy: String
  ) async -> ToolResult {
    let rawPID = arguments["pid"]?.coercedStringValue ?? arguments["id"]?.coercedStringValue ?? ""
    let reason = arguments["reason"]?.stringValue ?? "Stopped by \(stoppedBy)"
    let pid: AgentPID
    switch childPID(rawPID, of: caller, in: await supervisor.tree()) {
    case .success(let found): pid = found
    case .failure(let error): return failure(callID: callID, error.message)
    }
    let stopped = await supervisor.stop(pid, reason: reason)
    return ToolResult(
      callID: callID,
      content: [
        .text("Stopped \(stopped.map(\.description).joined(separator: ", ")).")
      ],
      structuredContent: .object([
        "stopped": .array(stopped.map { .string(String($0.rawValue)) })
      ]))
  }
}

extension AgentSupervisor {
  /// `finish`, and for a child started without waiting the delivery of its
  /// answer to its parent's inbox, in one step — so a parent looking for
  /// either sees both at once.
  func finish(_ pid: AgentPID, result: AgentResult, announce: Bool, deliver: Bool) {
    let background = deliversInBackground(pid)
    finish(pid, result: result, announce: announce || background)
    guard deliver || background, let info = info(pid), let parent = info.parent else { return }
    post(
      AgentProcessTools.deliveryMessage(pid: pid, agentID: info.agentID, result: result),
      to: parent)
  }

  /// `fail`, and the delivery of the reason to the parent of a child started
  /// without waiting; a stop's own reason wins over the run's report.
  func fail(
    _ pid: AgentPID,
    state: AgentProcessState,
    message: String,
    announce: Bool,
    deliver: Bool
  ) {
    let background = deliversInBackground(pid)
    // The first billing failure already explains every sibling stopped with it.
    guard !cancelledAsBatch(pid) else { return }
    fail(pid, state: state, message: message, announce: announce || background)
    guard deliver || background, let info = info(pid), let parent = info.parent else { return }
    post(
      AgentProcessTools.deliveryMessage(
        pid: pid, agentID: info.agentID, ended: info.failure ?? message),
      to: parent)
  }
}
