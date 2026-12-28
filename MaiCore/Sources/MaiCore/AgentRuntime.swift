import Foundation

/// UI-independent orchestration for providers, tools, approvals, MCP tools,
/// and bounded child-agent runs. Hosts own presentation and persistence and
/// observe work through `AgentEvent` values and the shared `AgentSupervisor`.
public actor AgentRuntime {
  // Support extensions share this actor-isolated state. Internal access
  // avoids forwarding accessors; none of it is part of the public API.
  var providers: [ProviderID: any ChatProvider] = [:]
  var tools: [String: any AgentTool] = [:]
  let indexedSources = IndexedSources()
  var agents: [String: AgentDefinition] = [:]
  /// The operational part of every request currently running. Transcripts
  /// stay local to their run; hosts may replace these settings between model
  /// and tool calls without cancelling the work already in flight.
  var liveRequests: [AgentPID: AgentRequest] = [:]
  // Shared by one turn and its children, even if a background child outlives
  // the turn. A new user turn gets a fresh chance to use the provider.
  final class RunFamily {
    let root: AgentPID
    var failures: [ProviderID: ProviderPolicyError] = [:]
    init(root: AgentPID) { self.root = root }
  }
  var families: [AgentPID: RunFamily] = [:]
  /// Settings for continuing a finished conversation during this session.
  var conversationRequests: [AgentPID: AgentRequest] = [:]
  var conversationIDs: [AgentPID: UUID] = [:]
  var derivedRuns: [AgentPID: DerivedRun] = [:]
  var runBudgets: [AgentPID: RunBudget] = [:]
  /// Covers the tiny interval after a host starts a task but before the run
  /// has installed its request in this actor.
  var pendingReconfigurations: [AgentPID: AgentRequest] = [:]
  var autoModelTargets: [AgentPID: ModelSelection] = [:]
  var autoModelCatalogs: [ProviderID: (expiresAt: ContinuousClock.Instant, models: [ModelDescriptor])] = [:]
  /// Temporary controls for active work; never copied into saved profiles.
  var hurriedRuns: Set<AgentPID> = []
  var forcedQueues: Set<AgentPID> = []
  var turnInterrupts: [AgentPID: [UUID: @Sendable () -> Void]] = [:]
  var backgroundContextJobs: [AgentPID: BackgroundContextJob] = [:]
  /// Limits learned from rejected requests are scoped to the exact backend and model.
  var contextWindows: [ProviderID: [String: Int]] = [:]
  /// Catalog limits are hints; explicit settings and backend rejections take precedence.
  /// An empty entry also remembers an unsuccessful automatic discovery attempt.
  var catalogContextWindows: [ProviderID: [String: Int]] = [:]
  var providerRevisions: [ProviderID: UUID] = [:]
  var registeredMCPs: [String: RegisteredMCP] = [:]
  var mcpToolOwners: [String: String] = [:]
  var cachedToolDefinitions: [ToolDefinition]?
  var cachedToolGroups: [ToolGroupDefinition]?
  var cachedToolModes: (request: AgentRequest, internet: InternetAccessPolicy,
    recent: [String], modes: [String: AgentToolMode])?
  var configuredToolGroups: [ToolGroupDefinition] = []
  var internetAccess = InternetAccessPolicy()
  var toolsEnabled = true
  let approvalHandler: any ApprovalHandler
  /// Interactive hosts can offer a choice before withdrawing tools. Other
  /// hosts retain the automatic final answer when their tool budget is spent.
  let pausesOnToolLimit: Bool
  /// Overrides for the delegation brief and the derived worker's instructions.
  /// Nil keeps the built-in text, so MaiCore works without configuration.
  var delegationTemplate: String?
  var workerInstructions: String?
  var plansBeforeDelegating = false
  var subagentStrategy: SubagentStrategy = .balanced
  /// The compaction prompt autocompact renders; nil keeps the built-in one.
  var compactionTemplate: String?
  var smartContextTemplate: String?
  var effortPrompt: String?
  var taskAgents = TaskAgentAssignments()
  /// Durable notes added to the system prompt of top-level runs. A child agent
  /// grepping a file does not need the user's standing preferences, so this
  /// never reaches one.
  var memorySection: String?
  var includesWorkingDirectoryContext = false
  var instructionsSection: String?
  var instructionsDirectory: URL?
  var instructionContexts: [String: AgentInstructionsContext] = [:]
  var toolUsageStore: AgentToolUsageStore?
  var toolUsage = AgentToolUsage()
  // Only learned exposure is fixed. Live policy and permissions still apply.
  var taskExposure: [AgentPID: AgentToolUsage] = [:]
  /// Where completed provider calls' tokens and timing are folded in.
  /// Nil disables usage recording.
  var usageStats: ModelUsageStore?
  /// The limits `/status` and the `provider_status` tool read, with the
  /// settings in force when they were installed.
  var providerStatusStore: ProviderStatusStore?
  var providerStatusConfiguration: (@Sendable () -> MaiConfiguration?)?
  var debugLog: AgentDebugLog?
  var redactionMode: RedactionMode = .off
  var redactionFile: URL?
  var redactionRules: [ContentRedactor.Rule] = []
  var redactionSessions: [String: ContentRedactor] = [:]
  var redactionWarning: (@Sendable (Int) async -> Void)?

  /// The process table every run reports into. Hosts read it for `/job`,
  /// follow its events for notifications, and stop subtrees through it.
  public nonisolated let supervisor: AgentSupervisor
  public nonisolated let commandHistory = AgentCommandHistory()
  public nonisolated let diagnosticHistory = AgentDiagnosticHistory()

  public init(
    approvalHandler: any ApprovalHandler = DenyInteractiveApprovals(),
    supervisor: AgentSupervisor = AgentSupervisor(),
    pausesOnToolLimit: Bool = false
  ) {
    self.approvalHandler = approvalHandler
    self.supervisor = supervisor
    self.pausesOnToolLimit = pausesOnToolLimit
  }

  public func run(
    agentID: String,
    messages: [AgentMessage],
    emit: @escaping AgentEventHandler = { _ in }
  ) async throws -> AgentResult {
    guard let definition = agents[agentID] else {
      throw AgentRuntimeError.agentNotRegistered(agentID)
    }
    let request = request(for: definition, messages: messages)
    return try await run(request, emit: emit)
  }

  /// Registers an idle top-level process for a conversation before any turn
  /// runs, so a host can queue messages for it and pass its pid to `run`.
  public func allocateProcess(agentID: String, task: String = "") async -> AgentPID {
    await supervisor.register(
      runID: UUID(),
      parent: nil,
      agentID: agentID,
      displayName: agentID,
      task: task,
      depth: 0)
  }

  /// Runs one turn. Pass the pid an earlier turn returned as `process` to keep
  /// a conversation's identity — and the background children it started —
  /// across turns; a stale or omitted pid starts a fresh process.
  /// A host restarting a child can deliver its replacement result to its parent.
  /// Use `pauseOnToolLimit` when the host can ask how to continue this turn.
  @discardableResult
  public func run(
    _ request: AgentRequest,
    process: AgentPID? = nil,
    deliverToParent: Bool = false,
    pauseOnToolLimit: Bool = false,
    emit: @escaping AgentEventHandler = { _ in }
  ) async throws -> AgentResult {
    try validateGoal(request)
    let budget = RunBudget(limits: request.limits)
    let runID = UUID()
    let task = AgentProcessInfo.oneLine(
      request.messages.last { $0.role == .user }?.text ?? "", limit: 60)
    let pid: AgentPID
    if let process, await supervisor.reopen(process, runID: runID, task: task) {
      pid = process
    } else {
      pid = await supervisor.register(
        runID: runID,
        parent: nil,
        agentID: request.agentID,
        displayName: request.agentID,
        task: task,
        depth: 0)
    }
    let info = await supervisor.info(pid)
    let parentRunID: UUID?
    if let parent = info?.parent {
      parentRunID = await supervisor.info(parent)?.runID
    } else {
      parentRunID = nil
    }
    let diagnosticContext = AgentEventContext(runID: runID, parentRunID: parentRunID,
      agentID: request.agentID, depth: info?.depth ?? 0, pid: pid)
    do {
      let redactor = contentRedactor(sessionID: request.sessionID ?? "process:\(pid.rawValue)")
      let result = try await ContentRedactor.$current.withValue(redactor) {
        try await runInternal(
          request,
          runID: runID,
          pid: pid,
          parentRunID: parentRunID,
          depth: info?.depth ?? 0,
          budget: budget,
          pauseOnToolLimit: pausesOnToolLimit || pauseOnToolLimit,
          emit: emit)
      }
      await supervisor.finish(pid, result: result, announce: deliverToParent, deliver: deliverToParent)
      return result
    } catch is CancellationError {
      noteDiagnostic("run.cancelled", context: diagnosticContext, sessionID: request.sessionID)
      await supervisor.fail(
        pid, state: .cancelled, message: "Cancelled", announce: deliverToParent, deliver: deliverToParent)
      await debugLog?.record("run.cancelled", value: runID)
      throw CancellationError()
    } catch {
      noteDiagnostic("run.error", context: diagnosticContext, sessionID: request.sessionID,
        value: .object(["error": .string(error.localizedDescription)]))
      await supervisor.fail(
        pid, state: .failed, message: error.localizedDescription,
        announce: deliverToParent, deliver: deliverToParent)
      await debugLog?.record("run.error", value: "\(runID): \(error.localizedDescription)")
      throw error
    }
  }

  /// Where a paused run waits. A person pauses through the supervisor while
  /// the run is inside a model call or a tool; it gets here at the next
  /// boundary and stays until it is resumed or stopped.
  func holdWhilePaused(_ pid: AgentPID) async throws {
    guard await supervisor.isPaused(pid) else { return }
    // "thinking" or a tool name would describe work that is not happening.
    await supervisor.note(pid, activity: "")
    while true {
      let revision = supervisor.changes.revision
      guard await supervisor.isPaused(pid) else { return }
      try await supervisor.changes.wait(after: revision)
    }
  }

  func runInternal(
    _ initialRequest: AgentRequest,
    runID: UUID,
    pid: AgentPID,
    parentRunID: UUID?,
    depth: Int,
    budget: RunBudget,
    derivedFrom: DerivedRun? = nil,
    registeredAgent: Bool = false,
    pauseOnToolLimit: Bool = false,
    emit downstream: @escaping AgentEventHandler
  ) async throws -> AgentResult {
    let emit: AgentEventHandler = { [weak self] event in
      if depth == 0 { await self?.recordDebugEvent(event) }
      await downstream(event)
    }
    try Task.checkCancellation()
    if liveRequests[pid] == nil {
      var installed = initialRequest
      if registeredAgent, let definition = agents[initialRequest.agentID] {
        installed.applyRuntimeSettings(from: definition)
      }
      if let pending = pendingReconfigurations.removeValue(forKey: pid) {
        installed.applyRuntimeSettings(from: pending)
      }
      liveRequests[pid] = installed
    }
    if families[pid] == nil { families[pid] = RunFamily(root: pid) }
    if let derivedFrom { derivedRuns[pid] = derivedFrom }
    runBudgets[pid] = budget
    defer {
      clearLiveRequest(for: pid)
    }
    let context = AgentEventContext(
      runID: runID,
      parentRunID: parentRunID,
      agentID: initialRequest.agentID,
      depth: depth,
      pid: pid)
    let original = currentRequest(initialRequest, for: pid)
    let route = try await autoModelRoute(
      for: original, context: context, pid: pid, budget: budget, emit: emit)
    let latest = currentRequest(initialRequest, for: pid)
    let applied = route.flatMap {
      latest.autoModelMode == original.autoModelMode && $0.selection.matches(latest) ? $0 : nil
    }
    if let selector = applied?.selection.target {
      autoModelTargets[pid] = autoModelTarget(selector, for: latest)
    }
    let request = currentRequest(initialRequest, for: pid)
    guard let initialProvider = providers[request.provider] else {
      throw AgentRuntimeError.providerNotRegistered(request.provider)
    }
    let task = await supervisor.beginActiveTask(
      in: AgentConversationContext.messages(from: request.messages), for: pid, usage: toolUsage)
    taskExposure[pid] = task.exposure
    defer { taskExposure[pid] = nil }
    var state = RunState(
      request, context: context, pid: pid, budget: budget,
      activeTaskID: task.startID, emit: emit)
    state.totalUsage = route?.usage
    state.autoModelRoute = applied
    await emit(.started(context, initialProvider.descriptor))
    await supervisor.note(pid, state: .running, transcript: state.transcript)
    while true {
      try Task.checkCancellation()
      try await holdWhilePaused(pid)
      state.request = currentRequest(state.request, for: pid)
      if let failure = families[pid]?.failures[state.request.provider] { throw failure }
      await budget.update(limits: state.request.limits)
      do {
        // A forced queue interrupts just the previous iteration. Let the
        // normal inbox drain deliver messages and reset tool routing.
        forcedQueues.remove(pid)
        try await applyPendingInput(to: &state)
        if !hurriedRuns.contains(pid), try await autocompact(&state) { continue }
        state.request = currentRequest(state.request, for: pid)
        await budget.update(limits: state.request.limits)
        var concreteDefinitions = try visibleDefinitions(for: state.request, depth: depth)
        var definitions = state.request.usesToolProxy
          ? ToolProxy.definitions(
            for: concreteDefinitions,
            exposing: exposedTools(in: concreteDefinitions, request: state.request, pid: pid),
            hiding: hiddenTools(for: state.request), mcpNames: Set(mcpToolOwners.keys))
          : listedDefinitions(in: concreteDefinitions, request: state.request)
        if !hurriedRuns.contains(pid), state.goal?.isActive == true, toolsEnabled, state.request.toolCallingStrategy != .off {
          concreteDefinitions.append(Self.goalReviewDefinition)
          definitions.append(Self.goalReviewDefinition)
        }
        if !state.request.limits.allowsModelTurn(used: state.modelTurns) {
          return await finishRun(
            state, interruption: .modelTurns(limit: state.request.limits.maxModelTurns))
        }
        // A goal remains bounded even when the profile disables turn limits
        // and the model never emits a valid review.
        if state.goal?.isActive == true, state.modelTurns >= Self.unlimitedGoalTurnCheckpoint,
          state.request.limits.maxModelTurns == 0 {
          return await finishRun(
            state, interruption: .modelTurns(limit: Self.unlimitedGoalTurnCheckpoint))
        }
        if let interruption = await budget.exhausted() {
          return await finishRun(state, interruption: interruption)
        }
        if !hurriedRuns.contains(pid), pauseOnToolLimit, depth == 0, state.request.limits.remainingToolCalls(used: state.toolCalls) == 0,
          !definitions.isEmpty,
          !state.repeatGuardTripped
        {
          return await finishRun(
            state, interruption: .toolCalls(limit: state.request.limits.maxToolCalls))
        }
        let turn = try await prepareTurn(
          concreteDefinitions: listedDefinitions(in: concreteDefinitions, request: state.request),
          definitions: definitions, state: &state)
        if shouldInterruptTurn(pid, hurryApplied: state.hurryApplied) { continue }
        if let rejected = state.rejectedContextTokens,
          turn.requestSize.tokens >= rejected
        {
          if let timeout = state.contextTimeout { throw timeout.underlying }
          throw ProviderContextLimitError(
            message: "Context reduction could not shrink the rejected request. Use smaller tool results or compact the chat.")
        }
        if let inputBudget = turn.inputTokenBudget,
          turn.estimatedInputTokens >= inputBudget,
          try await autocompact(
            &state,
            requiredThreshold: inputBudget * 3 / 4,
            preparedTokens: turn.estimatedInputTokens)
        {
          continue
        }
        // Context preparation spends tokens too; claim only conversation turns.
        if let interruption = await budget.claimModelTurn() {
          return await finishRun(state, interruption: interruption)
        }
        guard let call = try await callProvider(turn, state: &state) else { continue }
        // A discarded preflight request or a context rejection never used
        // the routed tool decision. Consume it only after a provider reply.
        state.pendingDecision = nil
        guard let (response, inlineSummary) = try await interpretResponse(call, turn: turn, state: &state)
        else { continue }
        let calls = response.message.toolCalls.filter { !$0.name.isEmpty }
        if !calls.isEmpty {
          if !hurriedRuns.contains(pid), try await reviewGoal(calls, state: &state) {
            if state.goal?.isActive == false {
              return await finishRun(state)
            }
            continue
          }
          try await executeToolBatch(calls, state: &state)
          continue
        }
        // Queued input and background children give an answer one more turn,
        // unless its allowance is spent; then their messages stay for the host.
        if state.request.limits.allowsModelTurn(used: state.modelTurns),
          await budget.exhausted() == nil
        {
          let moreInput = state.goal?.isActive == true
            ? try await awaitGoalWorkers(state)
            : try await AgentProcessTools.awaitChildren(
              of: pid, supervisor: supervisor, excluding: state.request.ignoredQueuedMessageIDs,
              resumeOnDelivery: subagentStrategy == .parallel)
          if moreInput { continue }
        }
        // Even if cancellation raced a reply, include the new input.
        if shouldInterruptTurn(pid, hurryApplied: state.hurryApplied) { continue }
        if !hurriedRuns.contains(pid), state.goal?.isActive == true, toolsEnabled, !turn.toolBudgetExhausted,
          state.request.toolCallingStrategy != .off {
          state.goalNeedsReview = true
          continue
        }
        let contextMode = currentRequest(state.request, for: pid).context
        if let inlineSummary, contextMode == .inline, turn.contextMode == .inline {
          state.transcript = AgentInlineSummary.checkpoint(
            inlineSummary, at: response.message.id, in: state.transcript)
        } else if contextMode == turn.contextMode,
          (contextMode == .toolLoop || (contextMode == .toolLoopSummary && inlineSummary != nil)),
          !hurriedRuns.contains(pid), !turn.provider.descriptor.capabilities.contains(.managedToolLoop),
          response.stopReason == .stop || response.stopReason == .unknown,
          !response.message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
          return await finishRun(state, response: response,
            toolLoopHandoff: (contextMode == .toolLoopSummary ? inlineSummary : nil, response.message.id))
        }
        return await finishRun(state, response: response)
      } catch is TurnInterrupted {
        continue
      } catch is RunDeadlineExceeded {
        return await finishRun(state, interruption: await budget.timeInterruption)
      }
    }
  }

  func finishRun(
    _ state: RunState, response: ProviderResponse? = nil,
    interruption: AgentRunInterruption? = nil,
    toolLoopHandoff: (summary: String?, answerID: String)? = nil
  ) async -> AgentResult {
    if let job = backgroundContextJobs.removeValue(forKey: state.pid) {
      job.task.cancel()
      await job.task.value
    }
    // A pause reports only this run's own assistant output, not an old answer.
    var result = AgentResult(
      runID: state.context.runID, agentID: state.request.agentID, provider: state.request.provider,
      response: response?.message
        ?? state.transcript.dropFirst(state.request.messages.count).last { $0.role == .assistant }
        ?? .assistant(""),
      transcript: state.transcript,
      usage: state.totalUsage.merging(await state.budget.auxiliaryUsage),
      stopReason: response?.stopReason ?? .unknown,
      modelTurns: state.modelTurns + (await state.budget.approvalTurns),
      toolCalls: state.toolCalls, interruption: interruption, modelStats: state.modelStats)
    result.goal = state.goal
    if !state.effortChanges.isEmpty {
      result.autoEffortNotice = state.effortChanges.joined(separator: " → ")
    }
    if var goal = state.goal, goal.isActive || state.goalReviews > 0 {
      if goal.isActive {
        goal.status = .paused
        let reason = interruption?.summary ?? "Verification is still pending"
        goal.pauseReason = "\(reason). Use /goal resume to continue."
      } else {
        result.stopReason = .stop
      }
      result.goal = goal
      liveRequests[state.pid]?.goal = goal
      let report = goal.report
      if let response, result.transcript.last?.id == response.message.id, !response.message.text.isEmpty {
        result.response = response.message
        result.response.content.append(.text(report))
        result.transcript[result.transcript.count - 1] = result.response
        await state.emit(.provider(state.context, .textDelta("\n\n" + report)))
      } else {
        result.response = .assistant(report)
        result.transcript.append(result.response)
        await state.emit(.provider(state.context, .textDelta(report)))
      }
    }
    if let decision = state.autoEffort, response != nil, interruption == nil,
      let index = result.transcript.lastIndex(where: { $0.id == result.response.id })
    {
      result.response.autoEffortSelection = decision.selection
      result.transcript[index] = result.response
    }
    if let route = state.autoModelRoute,
      let current = liveRequests[state.pid], (current.autoModelMode ?? .off) != .off,
      route.selection.matches(current),
      let provider = providers[state.request.provider]
    {
      let model = resolvedModel(state.request.model, for: provider)
      result.autoModelNotice = "\(provider.descriptor.id)::\(model) · \(route.reason)"
      if response != nil, interruption == nil,
        let index = result.transcript.lastIndex(where: { $0.id == result.response.id })
      {
        result.response.autoModelSelection = route.selection
        result.transcript[index] = result.response
      }
    }
    if interruption == nil,
      let index = result.transcript.lastIndex(where: { $0.id == result.response.id })
    {
      let elapsed = state.budget.startedAt.duration(to: .now)
      let subtree = await supervisor.tree().subtree(of: state.pid)
      let usage = subtree.compactMap { $0.pid == state.pid ? result.usage : $0.usage }
      let metrics = ReplyMetrics(elapsed: elapsed, usage: usage, stats: state.modelStats)
      result.response.replyMetrics = metrics
      result.transcript[index].replyMetrics = metrics
    }
    if let toolLoopHandoff {
      result.transcript = AgentToolLoopContext.checkpoint(
        result.transcript, activeTaskID: state.activeTaskID, answerID: toolLoopHandoff.answerID,
        summary: toolLoopHandoff.summary)
    }
    await state.emit(.finished(state.context, result))
    return result
  }

  static let toolBudgetExhaustedPrompt =
    "The tool call budget for this run is exhausted and no tools are available anymore. Do not call tools; give the final answer using the information already gathered."
  static let repeatedCallPrompt =
    "The last turns made no progress: tool calls repeated or could not be parsed, or no reply was produced. No tools are available anymore. Do not call tools; give the final answer using the information already gathered, and say what could not be done."
  /// Consecutive empty or malformed replies before tools are withdrawn.
  static let maximumRepairAttempts = 3
  package static let unlimitedGoalTurnCheckpoint = 64

  /// How often one call may run with exactly the same arguments in one run
  /// before it is refused as a loop.
  static let maximumIdenticalCalls = 3

  /// The user messages a turn was started with: everything after the last
  /// assistant reply.
  static func trailingUserMessages(in messages: [AgentMessage]) -> [AgentMessage] {
    var trailing: [AgentMessage] = []
    for message in messages.reversed() {
      if message.role == .assistant { break }
      if message.role == .user { trailing.append(message) }
    }
    return trailing
  }

}
