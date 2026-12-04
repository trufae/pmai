import Foundation

/// A chat's objective and its latest coordinator review. Execution remains in
/// the normal runtime, so goals share approvals, cancellation and run limits.
public struct AgentGoal: Codable, Equatable, Sendable {
  public enum Status: String, Codable, Sendable {
    case active, complete, blocked, paused
  }

  public struct Check: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
      case pending, verified, removed
    }

    public var criterion: String
    public var status: Status
    public var evidence: String
  }

  public var objective: String
  public var status: Status = .active
  /// Reviews allowed per invocation, independent of reasoning effort.
  public var maxIterations: Int
  public var iterations: Int = 0
  public var summary: String = ""
  public var evidence: String = ""
  public var nextStep: String = ""
  public var checks: [Check]?
  public var pauseReason: String?

  public init(objective: String, maxIterations: Int = 8) {
    self.objective = objective.trimmingCharacters(in: .whitespacesAndNewlines)
    self.maxIterations = max(1, min(100, maxIterations))
  }

  public var isActive: Bool { status == .active }

  public var report: String {
    var lines = ["Goal: \(status.rawValue) · \(iterations) reviews", objective]
    if !summary.isEmpty { lines.append(summary) }
    if !evidence.isEmpty { lines.append("Evidence: \(evidence)") }
    for check in checks ?? [] {
      lines.append("- \(check.status.rawValue.capitalized) · \(check.criterion) — \(check.evidence)")
    }
    if !nextStep.isEmpty { lines.append("Next: \(nextStep)") }
    if let pauseReason { lines.append(pauseReason) }
    return lines.joined(separator: "\n")
  }
}

public enum AgentGoalPrompt {
  public static func coordinator(_ goal: AgentGoal, effort: String?, workerSlots: Int = 0) -> String {
    let delegation = workerSlots > 0
      ? """
        You can run up to \(workerSlots) subagents at once with subagent_start. Handle small or tightly coupled work directly. For substantial work, split by dependency and delegate focused pieces that can proceed independently. Choose an offered specialist when its purpose fits. Use separate files for concurrent writers, and give each worker only the context, tools, constraints, and output it needs. Start independent workers together, or use wait=false when the protocol allows one call per reply or you can make progress in parallel. Collect a worker's result before relying on it. If a worker stalls or fails, inspect the available evidence and take over, narrow the brief, or reassign it. Keep integration and verification with the coordinator. Use a separate read-only review when it can catch a consequential gap.
        """
      : "Work directly with the available tools. Subagent start is unavailable this turn."
    let checks = (goal.checks ?? []).map {
      "- \($0.criterion) [\($0.status.rawValue)] \($0.evidence)"
    }.joined(separator: "\n")
    return """
    You own this goal: \(goal.objective)
    Define observable acceptance checks for the user's deliverables and constraints. Use the user's latest instructions. Inspect what is relevant and execute a short plan.
    \(delegation)
    Check the actual integrated result and deliverables against the user's request. Run relevant checks and inspect their output. Resolve discrepancies and fix gaps. A worker's report can guide verification. Cite what was observed.
    Call goal_review by itself at meaningful checkpoints. Record each criterion with a stable label, status and evidence. Use pending for work or verification remaining, verified for an observed result, and removed only when a later user instruction drops a requirement. Continue with the next concrete action while work remains, including while workers run. Use complete only after collecting and inspecting worker results and verifying every required criterion against the final result. Include the deliverables in the summary and leave next empty. Use blocked only when a missing input, permission or external dependency prevents further useful work. State what would unblock it and exhaust useful recovery paths first. A prose reply does not complete the goal.
    \(depthGuidance(effort, reviewing: true))
    Keep progress and handoffs concise. Report results, evidence, gaps and next actions; do not expose private deliberation. Honor new user steering and all existing permissions and limits.
    Reviews so far: \(goal.iterations). Latest review: \(goal.summary)
    Evidence: \(goal.evidence)
    Next step: \(goal.nextStep)
    Acceptance checks:
    \(checks)
    """
  }

  public static func worker(effort: String?) -> String {
    """
    This brief contributes to a goal owned by your parent. Complete only the assigned task. Respect its scope and file ownership; leave integration and overall completion to the parent. Prefer direct tool use over further delegation.
    \(depthGuidance(effort, reviewing: false))
    Return a concise result, changed files or source locations, verification performed and its outcome, and any unresolved gap or blocker. Never claim a check passed unless you ran it or have its output. Follow the requested output format without preamble or progress narration.
    """
  }

  private static func depthGuidance(_ value: String?, reviewing: Bool) -> String {
    switch value.flatMap(ReasoningEffort.init(name:)) ?? .automatic {
    case .disabled, .minimal, .low:
      return reviewing
        ? "Use a short plan and the smallest useful task split. Check the direct acceptance criteria and decisive evidence; expand investigation only for ambiguity or costly mistakes."
        : "Take the direct path. Inspect only what the task needs and run the smallest meaningful verification."
    case .automatic, .medium:
      return reviewing
        ? "Keep planning proportionate. Check assumptions, integration and the main failure cases before accepting results."
        : "Check the main assumptions and relevant failure cases. Verify the observable result."
    case .high, .xhigh, .max:
      return reviewing
        ? "Examine risky assumptions, dependencies and failure cases. Seek independent verification for consequential or uncertain results, then resolve discrepancies. Stop reviewing once the criteria are supported by evidence."
        : "Investigate relevant edge cases and competing explanations. Verify consequential assumptions with tools and report remaining uncertainty. Keep the final output concise."
    }
  }
}
