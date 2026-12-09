import Foundation

extension AgentRuntime {
  static let goalReviewName = "goal_review"
  static let goalReviewDefinition = ToolDefinition(
    name: goalReviewName,
    description: "Review the goal after inspecting results. Call by itself. Complete only when every required acceptance check has evidence of verification.",
    parameters: [],
    inputSchemaJSON: """
      {
        "type": "object",
        "additionalProperties": false,
        "required": ["status", "summary", "evidence", "next", "checks"],
        "properties": {
          "status": {"type": "string", "enum": ["continue", "complete", "blocked"],
                     "description": "continue, complete, or blocked"},
          "summary": {"type": "string", "description": "Review outcome. When complete, the final answer with any requested deliverables."},
          "evidence": {"type": "string", "description": "Observed results supporting the decision."},
          "next": {"type": "string", "description": "Concrete next action or missing external input. Empty when complete."},
          "checks": {
            "type": "array",
            "description": "Acceptance checks as [{criterion, status, evidence}]. Use the same criterion labels to update checks. Include every required check on completion.",
            "items": {
              "type": "object",
              "additionalProperties": false,
              "required": ["criterion", "status", "evidence"],
              "properties": {
                "criterion": {"type": "string", "description": "Stable, observable acceptance criterion."},
                "status": {"type": "string", "enum": ["pending", "verified", "removed"],
                           "description": "Use removed only when a later user instruction drops a requirement."},
                "evidence": {"type": "string", "description": "Observed result, gap, or user instruction dropping this requirement."}
              }
            }
          }
        }
      }
      """,
    annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: false,
      openWorld: false, approval: .automatic))

  public func validateGoal(_ request: AgentRequest) throws {
    guard let goal = request.goal, goal.isActive else { return }
    let reason: String?
    if goal.objective.isEmpty {
      reason = "A goal needs a non-empty objective."
    } else if !toolsEnabled || request.toolCallingStrategy == .off || request.toolChoice != .automatic {
      reason = "Goals require tools enabled and automatic tool choice."
    } else if providers[request.provider]?.descriptor.capabilities.contains(.managedToolLoop) == true {
      reason = "Goals require a chat provider whose tools pmai runs. This provider manages its own tool loop."
    } else {
      reason = nil
    }
    if let reason { throw AgentToolError.invalidArguments(tool: "/goal", reason: reason) }
  }

  /// Reviews are runtime control messages, kept separate from concurrent work.
  /// A mixed batch is rejected in full so a decision cannot race a file write.
  func reviewGoal(_ calls: [ToolCall], state: inout RunState) async throws -> Bool {
    guard state.goal?.isActive == true else { return false }
    let reviews = calls.map { call -> ToolCall in
      if state.request.usesToolProxy, call.name == ToolProxy.callName,
        let target = ToolProxy.resolveCall(arguments: call.arguments.objectValue ?? [:],
          definitions: [Self.goalReviewDefinition]).call {
        return ToolCall(id: call.id, name: target.name, arguments: .object(target.argumentValues),
          purpose: call.purpose)
      }
      return call
    }
    guard reviews.contains(where: { $0.name == Self.goalReviewName }) else { return false }
    let responseIndex = state.transcript.indices.last
    var awaitingWorkers = false
    for var call in reviews {
      try Task.checkCancellation()
      if let redactor = ContentRedactor.current { call.arguments = redactor.unredact(call.arguments) }
      let hasBudget = await budgetAllowsGoalReview(state)
      if hasBudget {
        state.toolCalls += 1
        let progress = ToolCallProgress(toolCall: state.toolCalls, modelTurn: state.modelTurns)
        call.progress = progress
        if let responseIndex {
          state.transcript[responseIndex].recordToolProgress(progress, for: call.id)
        }
      }
      await state.emit(.toolStarted(state.context, call))
      let result: ToolResult
      if reviews.count != 1 {
        result = Self.goalReviewError(call, "Call goal_review alone. This batch was not executed.")
      } else if !toolsEnabled || currentRequest(state.request, for: state.pid).toolCallingStrategy == .off {
        result = Self.goalReviewError(call, "Tools are disabled.")
      } else if !hasBudget {
        result = Self.goalReviewError(call, "The run's tool or time budget is exhausted.")
      } else if let previous = state.goal {
        call.arguments = ToolSchemaValidator.repairArgumentKeys(call.arguments, definition: Self.goalReviewDefinition)
        do {
          var goal = try GoalReview(arguments: call.arguments).applying(to: previous)
          let workerPIDs = goal.isActive ? [] : await supervisor.tree().subtree(of: state.pid)
            .filter { $0.pid != state.pid && !$0.state.isTerminal }.map(\.pid)
          let queued = await supervisor.queuedMessages(for: state.pid)
          try Task.checkCancellation()
          if hurriedRuns.contains(state.pid) {
            result = Self.goalReviewError(call, "The goal review was interrupted by /hurry.")
          } else if queued.contains(where: { !state.request.ignoredQueuedMessageIDs.contains($0.id) }) {
            result = Self.goalReviewError(call, "New input or worker results are waiting. Incorporate them and review again.")
          } else if !workerPIDs.isEmpty {
            awaitingWorkers = true
            result = Self.goalReviewError(call, "Workers \(workerPIDs.map(\.description).joined(separator: ", ")) are still running. Review again after receiving their results.")
          } else {
            state.goalReviews += 1
            if goal.isActive, state.goalReviews >= max(1, min(100, goal.maxIterations)) {
              goal.status = .paused
              goal.pauseReason = "Goal review limit reached. /goal resume grants another review allowance."
            }
            state.goal = goal
            state.goalNeedsReview = false
            liveRequests[state.pid]?.goal = goal
            result = ToolResult(callID: call.id, text: goal.report)
          }
        } catch let error as GoalReview.Invalid {
          result = Self.goalReviewError(call, error.message)
        }
      } else {
        return false
      }
      state.transcript.append(AgentMessage(role: .tool, content: [.toolResult(result)]))
      await state.emit(.toolFinished(state.context, result))
    }
    await supervisor.note(state.pid, toolCalls: state.toolCalls, transcript: state.transcript)
    if awaitingWorkers, state.request.limits.remainingToolCalls(used: state.toolCalls) > 0,
      await state.budget.exhausted() == nil
    {
      await supervisor.note(state.pid, activity: "waiting for goal workers")
      _ = try await awaitGoalWorkers(state)
    }
    return true
  }

  func awaitGoalWorkers(_ state: RunState) async throws -> Bool {
    let pid = state.pid
    let held = state.request.ignoredQueuedMessageIDs
    let supervisor = self.supervisor
    return try await withDeadline(state.budget) {
      try await AgentProcessTools.awaitChildren(
        of: pid, supervisor: supervisor, excluding: held, includingDescendants: true)
    }
  }

  private static func goalReviewError(_ call: ToolCall, _ message: String) -> ToolResult {
    ToolResult(callID: call.id, text: "Error: \(message)", isError: true)
  }

  private func budgetAllowsGoalReview(_ state: RunState) async -> Bool {
    guard !(await state.budget.deadlinePassed) else { return false }
    return await state.budget.allowsToolCall(used: state.toolCalls)
  }
}

private struct GoalReview: Decodable {
  enum Decision: String, Decodable {
    case `continue`, complete, blocked
  }

  struct Invalid: Error {
    let message: String
    init(_ message: String) { self.message = message }
  }

  var status: Decision
  var summary: String
  var evidence: String
  var next: String
  var checks: [AgentGoal.Check]

  init(arguments: JSONValue) throws {
    if let invalid = ToolSchemaValidator.validate(arguments: arguments, definition: AgentRuntime.goalReviewDefinition) {
      throw Invalid(invalid)
    }
    self = try JSONDecoder().decode(Self.self, from: Data(arguments.compactJSONString.utf8))
    summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
    evidence = evidence.trimmingCharacters(in: .whitespacesAndNewlines)
    next = next.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !summary.isEmpty, !evidence.isEmpty, next.isEmpty == (status == .complete) else {
      throw Invalid("Provide a non-empty summary and evidence, and a next action unless complete.")
    }
    var keys = Set<String>()
    for index in checks.indices {
      checks[index].criterion = checks[index].criterion.trimmingCharacters(in: .whitespacesAndNewlines)
      checks[index].evidence = checks[index].evidence.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !checks[index].criterion.isEmpty, !checks[index].evidence.isEmpty,
        keys.insert(checks[index].criterion.lowercased()).inserted else {
        throw Invalid("Each acceptance check needs a unique criterion and non-empty evidence.")
      }
    }
    guard !checks.isEmpty else { throw Invalid("Record at least one acceptance check.") }
  }

  func applying(to previous: AgentGoal) throws -> AgentGoal {
    var saved = previous.checks ?? []
    let reviewed = Set(checks.map { $0.criterion.lowercased() })
    for check in checks {
      if let index = saved.firstIndex(where: { $0.criterion.lowercased() == check.criterion.lowercased() }) {
        saved[index] = check
      } else {
        saved.append(check)
      }
    }
    if status == .complete {
      let incomplete = saved.filter { $0.status != .removed
        && ($0.status == .pending || !reviewed.contains($0.criterion.lowercased())) }
      if !incomplete.isEmpty {
        throw Invalid("Verify these acceptance checks against the final result before completing: \(incomplete.map(\.criterion).joined(separator: ", ")).")
      }
      guard saved.contains(where: { $0.status == .verified }) else {
        throw Invalid("Completion requires at least one verified acceptance check.")
      }
    }
    var goal = previous
    goal.iterations += 1
    goal.status = status == .complete ? .complete : status == .blocked ? .blocked : .active
    goal.summary = summary
    goal.evidence = evidence
    goal.nextStep = next
    goal.checks = saved
    goal.pauseReason = nil
    return goal
  }
}
