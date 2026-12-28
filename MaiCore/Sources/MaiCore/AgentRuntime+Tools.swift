import Foundation

extension AgentRuntime {
  /// Host UI operations must honor the same enabled-tool selection as a chat.
  public func isToolEnabled(_ name: String, for agent: AgentDefinition) throws -> Bool {
    let name = AgentProcessTools.canonicalName(name)
    return try visibleDefinitions(for: request(for: agent, messages: [])).contains {
      $0.name == name && internetAccess.allows($0, in: availableToolGroups())
    }
  }

  /// Runs one enabled host tool at a person's explicit request, without a
  /// model turn or an approval round trip. Hosts should expose this only from
  /// deliberate UI actions such as a terminal, never from generated content.
  public func runTool(_ call: ToolCall, for agent: AgentDefinition) async throws -> ToolResult {
    guard toolsEnabled else {
      return ToolResult(callID: call.id, text: "Error: all tools are disabled globally (/tools off).", isError: true)
    }
    let request = request(for: agent, messages: [])
    let definitions = try visibleDefinitions(for: request)
    let name = AgentProcessTools.canonicalName(call.name)
    guard let definition = definitions.first(where: { $0.name == name }),
      let tool = tools[definition.name]
    else {
      return ToolResult(
        callID: call.id,
        text: AgentTooling.unavailableToolError(
          name: call.name, tools: definitions, arguments: call.arguments),
        isError: true)
    }
    guard internetAccess.allows(definition, in: availableToolGroups()) else {
      return ToolResult(
        callID: call.id, text: "Error: internet tools are disabled while offline.", isError: true)
    }

    var arguments = ToolSchemaValidator.repairArgumentKeys(call.arguments, definition: definition)
    arguments = ToolSchemaValidator.coerceBooleans(arguments, schema: definition.inputSchema)
    if let error = ToolSchemaValidator.validate(arguments: arguments, definition: definition) {
      return ToolResult(callID: call.id, text: "Error: \(error).", isError: true)
    }

    await recordToolUse(definition.name)
    guard toolsEnabled else {
      return ToolResult(callID: call.id, text: "Error: all tools are disabled globally (/tools off).", isError: true)
    }
    let context = ToolExecutionContext(
      run: .init(runID: UUID(), parentRunID: nil, agentID: agent.id, depth: 0), modelTurn: 0,
      runTimeoutSeconds: request.limits.runTimeoutSeconds)
    do {
      let scope = AgentCommandScope(
        history: commandHistory,
        sessionID: AgentExecutionScope.current?.sessionID ?? context.run.runID.uuidString,
        run: context.run, callID: call.id, tool: definition.name)
      let output = try await AgentCommandScope.$current.withValue(scope) {
        try await tool.call(arguments: arguments, context: context)
      }
      return ToolResult(
        callID: call.id, content: output.content, structuredContent: output.structuredContent,
        isError: output.isError, importance: definition.annotations.resultImportance)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      return ToolResult(callID: call.id, text: "Error: \(error.localizedDescription)", isError: true)
    }
  }

  private func reviewToolApproval(
    _ approval: ApprovalRequest, request: AgentRequest,
    budget: RunBudget, emit: @escaping AgentEventHandler
  ) async throws -> ApprovalDecision {
    do {
      guard let pid = approval.run.pid else {
        return .deny(reason: "Approval review has no run context.")
      }
      let transcript = await supervisor.transcript(pid)
      let environment =
        try tools[approval.tool.name]?.approvalEnvironment(arguments: approval.call.arguments)
        ?? ToolApprovalEnvironment.current
      let review = ToolApprovalReview(
        tool: approval.tool, arguments: approval.call.arguments,
        task: transcript.last(where: { $0.role == .user })?.text
          ?? request.messages.last(where: { $0.role == .user })?.text ?? "",
        environment: environment)
      let inference = try taskRequest(.approval, from: request)
      func evaluate(_ selected: AgentRequest) async throws -> ApprovalDecision {
        var inference = selected
        guard let provider = providers[inference.provider] else {
          throw AgentRuntimeError.providerNotRegistered(inference.provider)
        }
        inference.model = resolvedModel(inference.model, for: provider)
        if let interruption = await budget.claimModelTurn() {
          return .deny(reason: "Approval review cannot run: \(interruption).")
        }
        await budget.noteApprovalTurn()
        let providerRequest = SmartToolApproval.request(
          review: review, model: inference.model,
          options: inference.options, sessionID: request.sessionID,
          additionalInstructions: taskAgents.approval.flatMap { agents[$0]?.instructions } ?? "")
        let call = try await complete(
          providerRequest, with: provider, retry: inference.retry,
          budget: budget, context: approval.run, pid: pid, purpose: "approval", emit: emit
        ) { _ in }
        let usage = call.usage(for: providerRequest)
        await budget.recordApproval(usage)
        let previous = await supervisor.info(pid)?.usage
        await supervisor.note(pid, usage: previous.merging(usage))
        await recordModelCall(call, provider: provider.descriptor.id, request: providerRequest)
        return SmartToolApproval.decision(call.response, arguments: approval.call.arguments)
      }
      do { return try await evaluate(inference) } catch is ToolApprovalUnavailable {
        guard let primary = providers[request.provider],
          !primary.descriptor.capabilities.contains(.toolDecision)
        else {
          return .deny(
            reason: "System One approval is unavailable and no chat model can review the call.")
        }
        return try await evaluate(request)
      }
    } catch is CancellationError { throw CancellationError() } catch {
      return .deny(reason: "Approval review failed: \(error.localizedDescription)")
    }
  }

  func execute(
    _ call: ToolCall,
    definitions: [ToolDefinition],
    request: AgentRequest,
    execution: ToolExecutionContext,
    budget: RunBudget,
    launched: @escaping @Sendable () -> Void = {},
    emit: @escaping AgentEventHandler
  ) async throws -> ToolResult {
    var execution = execution
    execution.runTimeoutSeconds = request.limits.runTimeoutSeconds
    let context = execution.run
    guard toolsEnabled else {
      return await fail(call, "all tools are disabled globally (/tools off).", parent: context, emit: emit)
    }
    // A proxied model that names a hidden tool directly still gets it run:
    // the proxy saves tokens, it is not a permission boundary.
    var resolvedCall: ToolCall
    if request.usesToolProxy, call.name == ToolProxy.callName {
      let resolved = ToolProxy.resolveCall(
        arguments: call.arguments.objectValue ?? [:], definitions: definitions)
      guard let target = resolved.call else {
        let result = ToolResult(
          callID: call.id,
          text: resolved.error ?? "Error: invalid proxied tool call.",
          isError: true)
        await emit(.toolFinished(context, result))
        return result
      }
      resolvedCall = call
      resolvedCall.name = target.name
      resolvedCall.arguments = .object(target.argumentValues)
    } else {
      resolvedCall = call
    }

    // Legacy names resolve to the definition of the tool that replaced them,
    // and a name the provider could not map (text protocols offer no tools, so
    // its resolver is empty) gets the same alias and glued-suffix treatment.
    let definitionName = AgentProcessTools.canonicalName(resolvedCall.name)
    let isLegacyStart = AgentProcessTools.legacyStartToolNames.contains(resolvedCall.name)
    let definition =
      (request.usesToolProxy && definitionName == ToolProxy.listName
        ? ToolProxy.listDefinition(
          for: ToolProxy.hiddenDefinitions(
            in: listedDefinitions(in: definitions, request: request),
            exposing: exposedTools(in: definitions, request: request, pid: context.pid)),
          mcpNames: Set(mcpToolOwners.keys))
        : nil)
      ?? definitions.first(where: { $0.name == definitionName })
      ?? AgentToolNameResolver(tools: definitions).canonicalName(for: definitionName)
      .flatMap { canonical in definitions.first(where: { $0.name == canonical }) }
    guard let definition else {
      if definitionName == Self.agentStartToolName,
        definitions.contains(where: { $0.name == Self.agentStatusToolName })
      {
        await emit(.toolStarted(context, resolvedCall))
        return await fail(
          resolvedCall,
          request.limits.maxSubagents == 0
            ? "this agent may not start children (limits.maxSubagents is 0)."
            : "the subagent depth limit for this run is reached.",
          parent: context, emit: emit)
      }
      // A call that never runs is still shown, so the person sees what the
      // model tried rather than an error out of nowhere.
      await emit(.toolStarted(context, resolvedCall))
      let result = ToolResult(
        callID: resolvedCall.id,
        text: AgentTooling.unavailableToolError(
          name: resolvedCall.name, tools: listedDefinitions(in: definitions, request: request),
          arguments: resolvedCall.arguments),
        isError: true)
      await emit(.toolFinished(context, result))
      return result
    }
    // Use the resolved name for approval and dispatch as well as validation.
    // Retired agent-start names still select their legacy argument format.
    if !isLegacyStart { resolvedCall.name = definition.name }
    guard internetAccess.allows(definition, in: availableToolGroups()) else {
      return await fail(
        resolvedCall, "internet tools are disabled while offline.", parent: context, emit: emit)
    }
    // Restore only this conversation's issued placeholders inside execution.
    // Validation, path policy and human approvals must see the real arguments;
    // the assistant's call in the transcript remains untouched. Model-based
    // approval reviews and tool results are redacted at the provider boundary.
    if let redactor = ContentRedactor.current {
      resolvedCall.arguments = redactor.unredact(resolvedCall.arguments)
    }
    resolvedCall.arguments = ToolSchemaValidator.repairArgumentKeys(
      resolvedCall.arguments, definition: definition)
    resolvedCall.arguments = ToolSchemaValidator.coerceBooleans(
      resolvedCall.arguments, schema: definition.inputSchema)
    if !isLegacyStart,
      let validationError = ToolSchemaValidator.validate(
        arguments: resolvedCall.arguments,
        definition: definition)
    {
      await emit(.toolStarted(context, resolvedCall))
      return await fail(resolvedCall, "\(validationError).", parent: context, emit: emit)
    }

    let approvedCall: ToolCall
    let approvalMode = await approvalHandler.toolApprovalMode(for: definition)
    if tools[resolvedCall.name] is AskUserTool || approvalMode == .yolo
      || (approvalMode == nil && definition.annotations.approval == .automatic)
    {
      approvedCall = resolvedCall
    } else {
      let approval = ApprovalRequest(run: context, tool: definition, call: resolvedCall)
      await emit(.approvalRequested(context, approval))
      if let pid = context.pid { await supervisor.raise(.approval(approval), for: pid) }
      let decision: ApprovalDecision
      do {
        if approvalMode == .smart {
          decision = try await reviewToolApproval(
            approval, request: request, budget: budget, emit: emit)
        } else {
          decision = try await approvalHandler.decide(approval)
        }
      } catch {
        if let pid = context.pid { await supervisor.clearAttention(for: pid) }
        throw error
      }
      if let pid = context.pid { await supervisor.clearAttention(for: pid) }
      await emit(.approvalDecided(context, decision))
      switch decision {
      case .approve(let arguments):
        approvedCall = ToolCall(id: resolvedCall.id, name: resolvedCall.name, arguments: arguments,
          purpose: arguments == resolvedCall.arguments ? resolvedCall.purpose : nil,
          progress: resolvedCall.progress)
      case .deny(let reason):
        return await fail(call, "tool call denied. \(reason)", parent: context, emit: emit)
      case .cancelRun:
        throw CancellationError()
      }
    }

    if !isLegacyStart,
      let validationError = ToolSchemaValidator.validate(
        arguments: approvedCall.arguments,
        definition: definition)
    {
      return await fail(
        approvedCall, "approved arguments are invalid: \(validationError).",
        parent: context, emit: emit)
    }
    if observeProjectInstructions(
      approvedCall, request: request, context: context), !definition.annotations.readOnly
    {
      await emit(.toolStarted(context, approvedCall))
      let result = ToolResult(
        callID: approvedCall.id,
        text:
          "Additional AGENTS.md instructions apply to this path. Review the new project instructions and repeat the call.",
        isError: true)
      await emit(.toolFinished(context, result))
      return result
    }
    guard toolsEnabled else {
      return await fail(approvedCall, "all tools are disabled globally (/tools off).", parent: context, emit: emit)
    }
    if let pid = context.pid, let reason = toolInterruption(pid) {
      return await fail(approvedCall, "interrupted by \(reason)", parent: context, emit: emit)
    }
    await emit(.toolStarted(context, approvedCall))
    guard toolsEnabled else {
      return await fail(approvedCall, "all tools are disabled globally (/tools off).", parent: context, emit: emit)
    }
    if let pid = context.pid, let reason = toolInterruption(pid) {
      return await fail(approvedCall, "interrupted by \(reason)", parent: context, emit: emit)
    }
    // Approval and event handlers can yield while the user switches modes.
    guard internetAccess.allows(definition, in: availableToolGroups()) else {
      return await fail(
        approvedCall, "internet tools are disabled while offline.", parent: context, emit: emit)
    }
    if definition.name != ToolProxy.listName,
      tools[definition.name] != nil || Self.agentToolNames.contains(definition.name)
    {
      await recordToolUse(definition.name)
    }
    try Task.checkCancellation()
    if let pid = context.pid, let reason = toolInterruption(pid) {
      return await fail(approvedCall, "skipped by \(reason)", parent: context, emit: emit)
    }
    let result: ToolResult
    switch definition.name {
    case ToolProxy.listName where request.usesToolProxy:
      result = ToolResult(
        callID: approvedCall.id,
        text: ToolProxy.listTools(
          arguments: approvedCall.arguments.objectValue ?? [:],
          definitions: ToolProxy.hiddenDefinitions(
            in: listedDefinitions(in: definitions, request: request),
            exposing: exposedTools(in: definitions, request: request, pid: context.pid))))
    case Self.agentStartToolName:
      return await startAgent(
        approvedCall,
        legacyName: resolvedCall.name,
        request: request,
        parent: context,
        depth: context.depth,
        launched: launched,
        emit: emit)
    case Self.agentStatusToolName:
      result = await AgentProcessTools.status(
        arguments: approvedCall.arguments.objectValue ?? [:], callID: approvedCall.id,
        caller: context.pid, supervisor: supervisor)
    case Self.agentMessageToolName:
      result = await AgentProcessTools.message(
        arguments: approvedCall.arguments.objectValue ?? [:], callID: approvedCall.id,
        caller: context.pid, supervisor: supervisor)
    case Self.agentResultToolName:
      result = await AgentProcessTools.result(
        arguments: approvedCall.arguments.objectValue ?? [:], callID: approvedCall.id,
        caller: context.pid, supervisor: supervisor)
    case Self.agentPauseToolName, Self.agentResumeToolName:
      result = await AgentProcessTools.setPaused(
        definition.name == Self.agentPauseToolName,
        arguments: approvedCall.arguments.objectValue ?? [:], callID: approvedCall.id,
        caller: context.pid, supervisor: supervisor)
    case Self.agentStopToolName:
      result = await AgentProcessTools.stop(
        arguments: approvedCall.arguments.objectValue ?? [:], callID: approvedCall.id,
        caller: context.pid, supervisor: supervisor, stoppedBy: context.agentID)
    default:
      guard let tool = tools[approvedCall.name] else {
        return await fail(
          approvedCall, "tool '\(approvedCall.name)' is not registered.",
          parent: context, emit: emit)
      }
      launched()
      guard internetAccess.allows(tool.definition, in: availableToolGroups()) else {
        return await fail(
          approvedCall, "internet tools are disabled while offline.", parent: context, emit: emit)
      }
      do {
        let scope = AgentCommandScope(
          history: commandHistory,
          sessionID: request.sessionID ?? context.runID.uuidString,
          run: context, callID: approvedCall.id, tool: approvedCall.name)
        let sources = request.options.indexedSources == true
          && definitions.contains(MaiContextTools.indexedRecallDefinition)
          ? IndexedSourceScope(store: indexedSources, owner: request.sessionID ?? "",
            byteBudget: execution.suggestedOutputBytes ?? 3072) : nil
        let output = try await AgentCommandScope.$current.withValue(scope) {
          try await IndexedSourceScope.$current.withValue(sources) {
            guard tool is AskUserTool else {
              return try await tool.call(arguments: approvedCall.arguments, context: execution)
            }
            if let pid = context.pid { await supervisor.note(pid, activity: "waiting for user") }
            await budget.waitingForUser(true)
            do {
              let answer = try await tool.call(arguments: approvedCall.arguments, context: execution)
              await budget.waitingForUser(false)
              return answer
            } catch {
              await budget.waitingForUser(false)
              throw error
            }
          }
        }
        result = ToolResult(
          callID: approvedCall.id,
          content: output.content,
          structuredContent: output.structuredContent,
          isError: output.isError,
          importance: definition.annotations.resultImportance)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        result = ToolResult(
          callID: approvedCall.id, text: "Error: \(error.localizedDescription)", isError: true)
      }
    }
    await emit(.toolFinished(context, result))
    return result
  }

  func fail(
    _ call: ToolCall,
    _ message: String,
    parent: AgentEventContext,
    emit: @escaping AgentEventHandler
  ) async -> ToolResult {
    let result = AgentProcessTools.failure(callID: call.id, message)
    await emit(.toolFinished(parent, result))
    return result
  }
  func executeToolBatch(_ calls: [ToolCall], state: inout RunState) async throws {
    let context = state.context
    let depth = context.depth
    let pid = state.pid
    let budget = state.budget
    let emit = state.emit
    // The reply's calls run in order, except that a call to a concurrent
    // tool — the agent family, or any tool that says so — is started and
    // left running while the calls after it start, so children started in
    // one reply work side by side and a blocking start never holds back
    // the rest. The results join the transcript in call order once the
    // last of them is in.
    let modelTurn = state.modelTurns
    let usedTokens = state.contextSize.estimatedTokens
    var results = [ToolResult?](repeating: nil, count: calls.count)
    var changesState = [Bool](repeating: false, count: calls.count)
    var readKeys = [ToolCallKey?](repeating: nil, count: calls.count)
    var patchCalls = [Bool](repeating: false, count: calls.count)
    try await withThrowingTaskGroup(of: (Int, ToolResult).self) { group in
      for (index, originalCall) in calls.enumerated() {
        var call = originalCall
        try Task.checkCancellation()
        try await holdWhilePaused(pid)
        if let reason = toolInterruption(pid) {
          results[index] = await fail(call, "skipped by \(reason)", parent: context, emit: emit)
          continue
        }
        // A prior sequential tool may have taken minutes. Refresh again for
        // every call so commands typed while it ran affect the next one.
        state.request = currentRequest(state.request, for: pid)
        await budget.update(limits: state.request.limits)
        let callRequest = state.request
        let model =
          providers[callRequest.provider].map {
            resolvedModel(callRequest.model, for: $0)
          } ?? callRequest.model
        let window = contextWindow(
          provider: callRequest.provider, model: model, options: callRequest.options)
        let outputThreshold =
          window.map {
            min(
              callRequest.autocompact.isEnabled ? callRequest.autocompact.tokens : Int.max,
              Self.inputTokenBudget(window: $0, options: callRequest.options))
          } ?? callRequest.autocompact.tokens
        var suggestedOutputBytes = ToolExecutionContext.suggestedOutputBytes(
          contextTokens: outputThreshold, usedTokens: usedTokens,
          toolCalls: calls.count)
        let callDefinitions = try visibleDefinitions(for: callRequest, depth: depth)
        if callRequest.options.indexedSources == true,
          callDefinitions.contains(MaiContextTools.indexedRecallDefinition) {
          let share = max(256, AgentRollingContext.sourceBudget(window: window) / calls.count)
          suggestedOutputBytes = min(suggestedOutputBytes ?? share, share)
        }
        let execution = ToolExecutionContext(
          run: context, modelTurn: modelTurn, suggestedOutputBytes: suggestedOutputBytes)
        let name = AgentProcessTools.canonicalName(call.name)
        let target = callRequest.usesToolProxy && name == ToolProxy.callName
          ? ToolProxy.resolveCall(arguments: call.arguments.objectValue ?? [:], definitions: callDefinitions).call
          : nil
        let targetName = target?.name ?? name
        let definition = callDefinitions.first { $0.name == targetName }
        let pollable = AgentProcessTools.isAgentTool(targetName)
        if let definition {
          patchCalls[index] = targetName == "files_patch"
          changesState[index] = !pollable && !definition.annotations.readOnly
          if definition.annotations.readOnly && Self.repeatableFileReads.contains(targetName) {
            readKeys[index] = target.map(ToolCallKey.init) ?? ToolCallKey(call)
          }
        }
        if await budget.deadlinePassed {
          // Out of time between two calls: the rest are answered rather
          // than run, so the transcript stays sendable and the pause at
          // the top of the loop is clean.
          await emit(.toolStarted(context, call))
          let result = AgentProcessTools.failure(
            callID: call.id,
            "the run's time limit was reached before this call ran; it was not executed.")
          await emit(.toolFinished(context, result))
          results[index] = result
          continue
        }
        guard await budget.allowsToolCall(used: state.toolCalls)
        else {
          let result = AgentProcessTools.failure(
            callID: call.id,
            "the tool call budget for this run (\(callRequest.limits.maxToolCalls)) is exhausted; this call was not executed."
          )
          await emit(.toolFinished(context, result))
          results[index] = result
          continue
        }
        state.toolCalls += 1
        call.progress = state.toolProgress
        await supervisor.note(pid, toolCalls: state.toolCalls, activity: call.name)
        // Repeating a call is often right — the directory changed, a file
        // was written, a child is being polled — so only a call that keeps
        // coming back with the same arguments is stopped, and never one of
        // the agent tools, which exist to be polled.
        let key = ToolCallKey(call)
        let repeats = state.repeatedCalls[key, default: 0]
        guard pollable || repeats < Self.maximumIdenticalCalls else {
          state.repeatGuardTripped = true
          await emit(.toolStarted(context, call))
          let result = AgentProcessTools.failure(
            callID: call.id,
            "this exact call has already run \(repeats) times with the same arguments; change them, or answer with what you have."
          )
          await emit(.toolFinished(context, result))
          results[index] = result
          continue
        }
        state.repeatedCalls[key] = repeats + 1
        if definition?.annotations.concurrent == true {
          let gate = LaunchGate()
          let launchedCall = call
          group.addTask {
            defer { gate.open() }
            return (
              index,
              try await self.executeInterruptibly(
                launchedCall,
                definitions: callDefinitions,
                request: callRequest,
                execution: execution,
                budget: budget,
                launched: { gate.open() },
                emit: emit)
            )
          }
          // The next call starts once this one is under way, so children
          // started together get their pids, and their slots, in call order.
          await gate.wait()
        } else {
          results[index] = try await executeInterruptibly(
            call,
            definitions: callDefinitions,
            request: callRequest,
            execution: execution,
            budget: budget,
            emit: emit)
        }
      }
      for try await (index, result) in group {
        results[index] = result
      }
    }
    // A mixed batch can run tools concurrently, and even a failed write can
    // change the workspace. Establish new read evidence on a later batch.
    let readOnlyBatch = readKeys.allSatisfy { $0 != nil }
    if !readOnlyBatch { state.recentReads.removeAll() }
    for (index, call) in calls.enumerated() {
      guard let result = results[index] else { continue }
      let message = AgentMessage(role: .tool, content: [.toolResult(result)])
      state.transcript.append(message)
      if patchCalls[index] { state.editReceipt.record(result) }
      if readOnlyBatch, let key = readKeys[index] {
        if result.isError {
          state.recentReads.removeValue(forKey: key)
        } else if let prior = state.recentReads[key],
          state.modelRequest?.messages.contains(where: {
            $0.id == prior.messageID && $0.toolResults.contains(prior.result)
          }) == true,
          prior.result.content == result.content, prior.result.structuredContent == result.structuredContent
        {
          state.repeatedReads[message.id] = RepeatedRead(
            original: prior, current: result,
            remaining: state.request.limits.remainingToolCalls(used: state.toolCalls))
        } else {
          state.recentReads[key] = ReadEvidence(messageID: message.id, result: result)
        }
      }
      // A call that changed something makes repeating an earlier call
      // reasonable again — the tests run after each fix are the common
      // case — so every other call's identical-call count starts over.
      if !result.isError, changesState[index] {
        let own = ToolCallKey(call)
        state.repeatedCalls = state.repeatedCalls.filter { $0.key == own }
      }
    }
    await supervisor.note(
      pid, transcript: state.transcript,
      contextSize: state.contextSize)
  }

  private static let repeatableFileReads: Set<String> = [
    "files_read", "files_read_range", "files_get_function", "files_grep", "files_find", "files_list",
  ]

  struct ReadEvidence {
    let messageID: String
    let result: ToolResult
  }

  struct RepeatedRead {
    let original: ReadEvidence
    let current: ToolResult
    let remaining: Int

    static func project(_ reads: [String: Self], onto messages: inout [AgentMessage]) {
      guard !reads.isEmpty else { return }
      let originals = Set(reads.values.map(\.original.messageID))
      var present: [String: [ToolResult]] = [:]
      for index in messages.indices {
        let id = messages[index].id
        if originals.contains(id) { present[id] = messages[index].toolResults }
        guard !messages[index].isPinned, let read = reads[id],
          present[read.original.messageID]?.contains(read.original.result) == true
        else { continue }
        let allowance = read.remaining == Int.max ? "Tool calls remaining: unlimited." : "Tool calls remaining: \(read.remaining)."
        messages[index].content = messages[index].content.map { part in
          guard case .toolResult(let result) = part, result == read.current else { return part }
          return .toolResult(ToolResult(callID: result.callID,
            text: "[This read returned the same evidence as tool call \(read.original.result.callID) above. Use that result. \(allowance)]",
            importance: result.importance))
        }
        if originals.contains(id) { present[id] = messages[index].toolResults }
      }
    }
  }

  /// A one-shot signal a concurrent call gives once it is under way — a
  /// child registered, a tool called — so the reply's next call can start.
  /// `wait` returns at once when the signal was already given, and the call's
  /// end gives it too, so an early error never holds the reply up.
  private final class LaunchGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
      lock.lock()
      opened = true
      let resumed = waiters
      waiters = []
      lock.unlock()
      for waiter in resumed { waiter.resume() }
    }

    func wait() async {
      await withCheckedContinuation { continuation in
        lock.lock()
        if opened {
          lock.unlock()
          continuation.resume()
        } else {
          waiters.append(continuation)
          lock.unlock()
        }
      }
    }
  }

}
