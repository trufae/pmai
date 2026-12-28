import Foundation

/// The limits for one agent run. Every delegated child receives its own
/// instance from that child's definition. Concurrency of children is the
/// supervisor's business, since background children outlive the run.
actor RunBudget {
  private var limits: AgentRunLimits
  private var modelTurns = 0
  private var approvalUsage: TokenUsage?
  private var backgroundUsage: TokenUsage?
  var auxiliaryUsage: TokenUsage? { approvalUsage.merging(backgroundUsage) }
  private(set) var approvalTurns = 0

  func noteApprovalTurn() { approvalTurns += 1 }
  func recordApproval(_ usage: TokenUsage) {
    approvalUsage = approvalUsage.merging(usage)
    tokens += max(0, usage.totalTokens)
  }
  func recordBackground(_ usage: TokenUsage) {
    backgroundUsage = backgroundUsage.merging(usage)
    record(tokens: usage.totalTokens)
  }
  private var tokens = 0
  nonisolated let startedAt = ContinuousClock.now
  nonisolated let changes = AgentChangeSignal()

  init(limits: AgentRunLimits) {
    self.limits = limits
  }

  var deadlinePassed: Bool {
    deadline.map { ContinuousClock.now >= $0 } ?? false
  }

  private var waitingSince: ContinuousClock.Instant?
  private var userTime = Duration.zero

  func waitingForUser(_ waiting: Bool) {
    if waiting {
      waitingSince = .now
    } else if let start = waitingSince {
      userTime += start.duration(to: .now)
      waitingSince = nil
    }
    changes.notify()
  }

  var deadline: ContinuousClock.Instant? {
    waitingSince == nil ? limits.maxSeconds.map { startedAt + .seconds($0) + userTime } : nil
  }

  var timeInterruption: AgentRunInterruption {
    .time(limitSeconds: limits.maxSeconds ?? 0)
  }

  func update(limits: AgentRunLimits) {
    guard self.limits != limits else { return }
    self.limits = limits
    changes.notify()
  }

  /// Nil once a turn is claimed; otherwise the limit that stops the run.
  func claimModelTurn() -> AgentRunInterruption? {
    if let interruption = exhausted() { return interruption }
    modelTurns += 1
    return nil
  }

  /// The limit already reached, if any, without claiming anything.
  func exhausted() -> AgentRunInterruption? {
    if deadlinePassed { return timeInterruption }
    if let maximum = limits.maxTotalTokens, tokens >= maximum {
      return .totalTokens(limit: maximum)
    }
    if !limits.allowsModelTurn(used: modelTurns) { return .modelTurns(limit: limits.maxModelTurns) }
    return nil
  }

  func allowsToolCall(used: Int) -> Bool {
    limits.remainingToolCalls(used: used) > 0
  }

  func record(tokens newTokens: Int) {
    tokens += max(0, newTokens)
  }
}

extension Optional where Wrapped == TokenUsage {
  func merging(_ other: TokenUsage?) -> TokenUsage? {
    guard let other else { return self }
    guard let current = self else { return other }
    return TokenUsage(
      inputTokens: current.inputTokens + other.inputTokens,
      outputTokens: current.outputTokens + other.outputTokens,
      totalTokens: current.totalTokens + other.totalTokens,
      cachedTokens: merge(current.cachedTokens, other.cachedTokens),
      reasoningTokens: merge(current.reasoningTokens, other.reasoningTokens),
      isEstimated: current.isEstimated || other.isEstimated)
  }

  private func merge(_ first: Int?, _ second: Int?) -> Int? {
    guard first != nil || second != nil else { return nil }
    return (first ?? 0) + (second ?? 0)
  }
}
