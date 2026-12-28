import Foundation

extension AgentRuntime {
  /// Owned by one invocation, never stored on the runtime actor or shared
  /// with child runs. Actor reentrancy must not mix transcripts or counters.
  struct RunState {
    var request: AgentRequest
    let context: AgentEventContext
    let pid: AgentPID
    let budget: RunBudget
    let activeTaskID: String?
    let emit: AgentEventHandler
    var transcript: [AgentMessage]
    var toolContext: AgentToolResultContext
    var rollingSnapshot: AgentRollingContext.Snapshot?
    var smartContext = AgentSmartContext()
    var backgroundContext = AgentSmartContext()
    var backgroundContextSource: BackgroundContextSnapshot?
    var totalUsage: TokenUsage?
    var autoModelRoute: AutoModelRoute?
    var autoEffort: AutoEffortDecision?
    var effortChanges: [String] = []
    var modelStats: ModelCallStats?
    /// Provider usage describes the previous context until an edit changes it.
    var lastUsage: TokenUsage?
    var lastUsageMessageCount = 0
    var modelRequest: ProviderRequest? { didSet { modelRequestSize = nil } }
    var prefixComparison: PromptPrefixComparison?
    var modelRequestSize: RequestSize?
    var modelRequestTranscriptCount = 0
    var modelInputTokens: Int?
    var contextCalibration: ContextCalibration?
    var contextUsage: ContextUsage?
    var contextUsageTranscriptCount = 0
    var contextWindowTokens: Int?
    var skipAutocompaction = false
    var contextRecoveryAttempts = 0
    var adaptiveThreshold: Int?
    var rejectedContextTokens: Int?
    var contextTimeout: ContextTransportTimeout?
    var modelTurns = 0
    var warnedToolPolicyProviders: Set<ProviderID> = []
    var toolCalls = 0
    let resumesToolLoop: Bool
    var hasActiveToolLoop: Bool { toolCalls > 0 || resumesToolLoop }
    /// A specialist hands results to the primary for the remainder of a reply.
    var pendingDecision: ToolChoice?
    var pendingEffort: ReasoningEffort?
    var usingPrimary = false
    var repeatedCalls: [ToolCallKey: Int] = [:]
    var recentReads: [ToolCallKey: ReadEvidence] = [:]
    var repeatedReads: [String: RepeatedRead] = [:]
    var editReceipt = AgentEditReceipt()
    var repeatGuardTripped = false
    var consecutiveRepairs = 0
    var goal: AgentGoal?
    var goalReviews = 0
    var goalNeedsReview = false
    var hurryApplied = false

    init(
      _ request: AgentRequest, context: AgentEventContext, pid: AgentPID,
      budget: RunBudget, activeTaskID: String?, emit: @escaping AgentEventHandler
    ) {
      self.request = request
      self.context = context
      self.pid = pid
      self.budget = budget
      self.activeTaskID = activeTaskID
      self.emit = emit
      goal = request.goal
      transcript = request.messages
      let working = AgentConversationContext.messages(from: request.messages)
      resumesToolLoop = working.firstIndex(where: { $0.id == activeTaskID }).map {
        working.dropFirst($0 + 1).contains { !$0.toolResults.isEmpty }
      } ?? false
      toolContext = AgentToolResultContext(messages: request.context == .tools ? working : [])
    }

    var workingMessages: [AgentMessage] { AgentConversationContext.messages(from: transcript) }

    var toolProgress: ToolCallProgress {
      var progress = ToolCallProgress(toolCall: toolCalls, modelTurn: modelTurns)
      progress.modelSpeed = modelStats?.formattedSpeed
      return progress
    }

    var contextMessages: [AgentMessage] {
      request.context == .tools ? toolContext.messages(from: workingMessages) : workingMessages
    }

    var estimatedTokens: Int {
      AgentAutocompaction.estimatedTokens(
        of: workingMessages, lastUsage: lastUsage, lastUsageMessageCount: lastUsageMessageCount)
    }

    var contextSize: AgentContextSize {
      guard let modelRequest else { return AgentContextSize(messages: contextMessages) }
      if var contextUsage {
        let added = AgentConversationContext.messages(from: Array(transcript.dropFirst(contextUsageTranscriptCount)))
        contextUsage.usedTokens += AgentContextSize(messages: added).estimatedTokens
        contextUsage.isEstimated = contextUsage.isEstimated || !added.isEmpty
        return AgentContextSize(usage: contextUsage, messageCount: modelRequest.messages.count + added.count)
      }
      let added = AgentConversationContext.messages(from: Array(transcript.dropFirst(modelRequestTranscriptCount)))
      if let modelInputTokens {
        let usage = ContextUsage(usedTokens: modelInputTokens + AgentContextSize(messages: added).estimatedTokens,
          windowTokens: contextWindowTokens)
        return AgentContextSize(usage: usage, messageCount: modelRequest.messages.count + added.count)
      }
      let size = modelRequestSize ?? RequestSize(modelRequest)
      let usage = ContextUsage(usedTokens: size.tokens(adding: added),
        windowTokens: contextWindowTokens)
      return AgentContextSize(usage: usage, messageCount: modelRequest.messages.count + added.count)
    }

    mutating func recordRepair(_ feedback: String) {
      consecutiveRepairs += 1
      if consecutiveRepairs >= AgentRuntime.maximumRepairAttempts { repeatGuardTripped = true }
      transcript.append(.assistant(feedback))
    }
  }
}
