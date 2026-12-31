import Foundation

extension AgentRuntime {
  struct BackgroundContextSnapshot: Sendable {
    let evidence: [AgentMessage]
    let source: [AgentMessage]

    func matches(_ context: AgentPromptContext) -> Bool {
      source == AgentSmartContext.sourceMessages(for: evidence, in: context)
    }
  }

  struct BackgroundContextJob {
    let id: UUID
    let snapshot: BackgroundContextSnapshot
    let task: Task<Void, Never>
    var outcome: Result<String, any Error>?
  }

  /// Collect a ready brief and start another one only when there is enough
  /// eligible evidence. The acting request never waits for a pending brief.
  func prepareBackgroundContext(
    _ request: ProviderRequest, context: AgentPromptContext, startAt: Int,
    foregroundThreshold: Int, estimate: (ProviderRequest) -> Int, state: inout RunState
  ) -> Bool {
    let pid = state.pid
    if let applied = state.backgroundContextSource, !applied.matches(context) {
      state.backgroundContext = AgentSmartContext()
      state.backgroundContextSource = nil
    }
    if let job = backgroundContextJobs[pid] {
      let valid = job.snapshot.matches(context)
      guard let outcome = job.outcome else {
        if !valid { job.task.cancel() }
        return valid
      }
      backgroundContextJobs[pid] = nil
      var status = valid ? "unused" : "stale"
      if valid, case .success(let brief) = outcome {
        var candidate = state.backgroundContext
        if candidate.store(brief, for: job.snapshot.evidence, context: context) {
          var reduced = request
          reduced.messages = candidate.messages(from: context)
          if estimate(reduced) < estimate(request) {
            state.backgroundContext = candidate
            state.backgroundContextSource = job.snapshot
            status = "applied"
          }
        }
      }
      noteDiagnostic("context.backgroundResult", context: state.context, sessionID: state.request.sessionID,
        purpose: "background-context", operationID: job.id, value: .object(["outcome": .string(status)]))
    }

    var projected = request
    projected.messages = state.backgroundContext.messages(from: context)
    let tokens = estimate(projected)
    guard tokens >= startAt, tokens < foregroundThreshold,
      state.request.limits.allowsModelTurn(used: state.modelTurns + 1),
      let target = try? taskRequest(.compact, from: state.request),
      let provider = providers[target.provider],
      provider.descriptor.capabilities.contains(.backgroundCompaction),
      let evidence = state.backgroundContext.pending(
        in: context, activeTaskID: state.activeTaskID, thresholdTokens: startAt,
        recentTokens: min(8_000, startAt / 4), request: request, preserveUserMessages: false,
        minimumNewEvidenceTokens: min(4_000, startAt / 8),
        keepLatestToolExchange: true, estimate: estimate)
    else { return false }

    let snapshot = BackgroundContextSnapshot(evidence: evidence.messages,
      source: AgentSmartContext.sourceMessages(for: evidence.messages, in: context))
    let id = UUID()
    let template = smartContextTemplate
    var backgroundRequest = state.request
    backgroundRequest.messages = []
    let eventContext = state.context
    let activeTaskID = state.activeTaskID
    let budget = state.budget
    let scope = AgentDiagnosticScope(operationID: id, purpose: "background-context",
      backgroundSessionID: ChatSession.newID())
    noteDiagnostic("compaction.started", context: state.context, sessionID: state.request.sessionID,
      purpose: scope.purpose, operationID: id, value: .object([
        "threshold": .integer(startAt), "estimatedInputTokens": .integer(evidence.inputTokens),
        "selectedMessageIDs": .array(evidence.messages.map { .string($0.id) }),
      ]))
    let task = Task { [backgroundRequest] in
      var worker = RunState(backgroundRequest, context: eventContext, pid: pid,
        budget: budget, activeTaskID: activeTaskID, emit: { _ in })
      let outcome: Result<String, any Error>
      do {
        let text = try await AgentDiagnosticScope.$current.withValue(scope) {
          try await compactText(source: AgentSmartContextPrompt.transcript(of: snapshot.source),
            render: { AgentSmartContextPrompt.render(transcript: $0, template: template) },
            state: &worker, outputLimit: min(8_000, max(2_048, startAt / 8)),
            purpose: scope.purpose, stopAfterRepeatedCutoffs: true)
        }
        outcome = .success(text)
      } catch {
        outcome = .failure(error)
      }
      if backgroundContextJobs[pid]?.id == id {
        backgroundContextJobs[pid]?.outcome = outcome
        let ready = if case .success = outcome { true } else { false }
        noteDiagnostic("context.backgroundReady", context: worker.context, sessionID: worker.request.sessionID,
          purpose: scope.purpose, operationID: id, value: .object(["ready": .bool(ready)]))
      }
    }
    backgroundContextJobs[pid] = BackgroundContextJob(id: id, snapshot: snapshot, task: task)
    return true
  }
}
