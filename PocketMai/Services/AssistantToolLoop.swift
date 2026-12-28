import Foundation
import MaiCore
import MaiStandardTools

@MainActor
enum AssistantToolLoop {
  struct ToolRunDetail: Sendable {
    let name: String
    let argumentsJSON: String
    let result: String
    let isError: Bool
  }

  struct IsolatedResult: Sendable {
    let text: String
    let toolRuns: [ToolRunDetail]
    /// How many times the model was asked, for a child agent's process row.
    let modelTurns: Int
    /// The conversation as it ended, so a child agent's transcript can be kept.
    let conversation: Conversation
  }

  private struct RequestState {
    let conversation: Conversation
    let settings: AppSettings
    let isToolAgent: Bool
    let definitions: [ToolDefinition]
    let toolPurposeNames: Set<String>
    let nativeTools: [ToolDefinition]?
    let activeMode: ToolCallingMode
    let context: String
    let toolPrompt: String

    var usesTextProtocol: Bool { nativeTools == nil }
  }

  private struct RunOutput {
    let text: String
    let nativeMessages: [AgentMessage]
    let parsedCalls: [ParsedToolCall]
    let results: [CallResult]
  }

  private struct CallResult: Sendable {
    let call: ParsedToolCall
    let result: String
    var timing: ToolRunTiming? = nil
  }

  @MainActor
  private final class ToolBatchProgress {
    var results: [CallResult?]
    var blocks: [String?]
    var dropped = Set<Int>()
    var launched = 0
    var publication: Task<Void, Never>?
    var onChange: (@MainActor @Sendable () -> Void)?
    init(count: Int) {
      results = Array(repeating: nil, count: count)
      blocks = Array(repeating: nil, count: count)
    }
    func complete(_ result: CallResult, at index: Int) {
      results[index] = result
      blocks[index] = AgentTooling.makeRunBlock(call: result.call, result: result.result, timing: result.timing)
      onChange?()
    }
  }

  private enum RunHost {
    case live(assistantID: UUID, baselineText: String, conversationID: UUID)
    case isolated(
      conversation: Conversation,
      settings: AppSettings,
      mcpTools: [UUID: [MCPToolDescriptor]],
      mcpResources: [UUID: [MCPResourceDescriptor]],
      mcpStatuses: [UUID: EndpointConnectionState],
      process: AgentPID?)
  }

  private struct SkippedModelResponse: Error {
    let partialText: String
  }

  private struct State {
    var assistantText = ""
    var answering = false
    var nativeContinuationMessages: [AgentMessage] = []
    var hasSuccessfulToolRun = false
    var provisionalText = ""
    var debugRoundIndex = 0
    var modelTurns = 0
    var toolCallCount = 0
    var repairTurnCount = 0
    var skillInstructions: [String: String] = [:]

    var activeSkillInstructions: String {
      skillInstructions.keys.sorted().compactMap { skillInstructions[$0] }.joined(separator: "\n\n")
    }

    @MainActor
    mutating func retainSkills(from results: [CallResult]) {
      for result in results where isSuccessfulToolResult(result.result) {
        let name = result.call.name == ToolProxy.callName
          ? ToolProxy.requestedToolName(in: result.call.argumentValues) : result.call.name
        if MaiSkillTools.isSkillTool(name) { skillInstructions[name] = result.result }
      }
    }

    mutating func append(_ turnText: String) -> String {
      assistantText = assistantText.isEmpty ? turnText : "\(assistantText)\n\n\(turnText)"
      return assistantText
    }

    var displayText: String {
      [assistantText, provisionalText]
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }

    func displayText(appending turnText: String) -> String {
      [displayText, turnText.trimmingCharacters(in: .whitespacesAndNewlines)]
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }

    mutating func setProvisionalText(_ text: String?) {
      provisionalText = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    mutating func clearProvisionalText() {
      provisionalText = ""
    }

    mutating func applyNativeContinuation(
      _ messages: [AgentMessage],
      conversation: Conversation,
      requestState: RequestState
    ) {
      if Self.shouldUseNativeContinuation(conversation: conversation, requestState: requestState),
        !messages.isEmpty
      {
        nativeContinuationMessages.append(contentsOf: messages)
      } else {
        nativeContinuationMessages.removeAll()
      }
    }

    func nativeContinuation(
      conversation: Conversation,
      requestState: RequestState
    ) -> [AgentMessage] {
      Self.shouldUseNativeContinuation(conversation: conversation, requestState: requestState)
        ? nativeContinuationMessages : []
    }

    private static func shouldUseNativeContinuation(
      conversation: Conversation,
      requestState: RequestState
    ) -> Bool {
      requestState.activeMode == .native
        && requestState.conversation.provider == .openAICompatible
        && requestState.nativeTools != nil
    }
  }

  private enum Outcome {
    case final(String)
    case retry(String, provisionalText: String?)
    case toolRun(RunOutput)
  }

  @MainActor
  private final class RunBudget {
    var toolCalls: Int
    var repairTurns: Int
    var stopped = false

    init(settings: AppSettings) {
      let calls = maxToolCallsPerTurn(settings: settings)
      toolCalls = calls == 0 ? Int.max : calls
      repairTurns = maxRepairTurnsPerTurn(settings: settings)
    }

    func allow(
      _ kind: ToolLoopLimit, used: Int, conversation: Conversation, store: AppStore
    ) async throws -> Bool {
      guard !stopped else { return false }
      let limit = kind == .toolCalls ? toolCalls : repairTurns
      guard used >= limit else { return true }
      let decision = await store.requestRunLimitDecision(
        conversation: conversation, kind: kind, limit: limit)
      try Task.checkCancellation()
      guard case .continueWithoutLimit = decision else {
        stopped = true
        return false
      }
      switch kind {
      case .toolCalls: toolCalls = .max
      case .repairTurns: repairTurns = .max
      }
      return true
    }
  }

  static func run(
    conversationID: UUID,
    assistantID: UUID,
    baseContext: String,
    store: AppStore
  ) async throws {
    let redactor = try AppRedaction.context(settings: store.settings) ?? ContentRedactor(rules: [])
    try await ContentRedactor.$current.withValue(redactor) {
      try await runTurns(
        conversationID: conversationID, assistantID: assistantID, baseContext: baseContext,
        store: store)
    }
  }

  private static func runTurns(
    conversationID: UUID, assistantID: UUID, baseContext: String, store: AppStore
  ) async throws {
    var activeAssistantID = assistantID
    var state = State()
    let budget = RunBudget(settings: store.settings)

    store.clearToolCallingDebugIterations(
      conversationID: conversationID,
      assistantMessageID: activeAssistantID)

    if let conversation = store.conversation(withID: conversationID) {
      await store.refreshEnabledMCPServers(for: conversation)
    }

    while true {
      try Task.checkCancellation()
      guard let conversation = store.conversation(withID: conversationID) else { return }
      guard !budget.stopped else { break }
      if !state.answering {
        guard try await budget.allow(
          .toolCalls, used: state.toolCallCount, conversation: conversation, store: store),
          try await budget.allow(
            .repairTurns, used: state.repairTurnCount, conversation: conversation, store: store)
        else { break }
      }
      let host = RunHost.live(
        assistantID: activeAssistantID,
        baselineText: state.displayText,
        conversationID: conversationID)
      let requestState = try await makeRequestState(
        conversation: conversation,
        baseContext: baseContext,
        host: host,
        store: store,
        answering: state.answering,
        skillInstructions: state.activeSkillInstructions)
      let promptMessages = debugPromptMessages(
        conversation: conversation,
        requestState: requestState,
        state: state,
        assistantID: activeAssistantID,
        store: store)
      store.activityPhaseChanged(conversationID: conversationID, phase: .thinking)
      state.modelTurns += 1
      let response: String
      do {
        response = try await requestModelResponse(
          requestState: requestState,
          state: state,
          assistantID: activeAssistantID,
          host: host,
          store: store)
      } catch let skipped as SkippedModelResponse {
        state.clearProvisionalText()
        let partial = skipped.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        let skippedTurn =
          partial.isEmpty
          ? "[model response skipped by user after timeout]"
          : "\(partial)\n\n[model response skipped by user after timeout]"
        store.setAssistantMessage(
          id: activeAssistantID,
          text: state.append(skippedTurn),
          role: .assistant)
        store.saveConversations()
        if let nextAssistantID = store.injectQueuedUserMessagesAndAppendAssistant(
          in: conversationID)
        {
          activeAssistantID = nextAssistantID
          state = State()
          store.clearToolCallingDebugIterations(
            conversationID: conversationID,
            assistantMessageID: activeAssistantID)
          continue
        }
        if !requestState.definitions.isEmpty {
          state.nativeContinuationMessages.removeAll()
          continue
        }
        store.assistantResponseCompleted()
        return
      }

      let outcome = try await outcome(
        response: response,
        requestState: requestState,
        host: host,
        store: store,
        hasToolResults: state.toolCallCount > 0,
        usedToolCalls: state.toolCallCount, modelTurn: state.modelTurns, budget: budget)
      try Task.checkCancellation()

      switch outcome {
      case .final(let turnText):
        if requestState.isToolAgent {
          state.answering = true
          continue
        }
        if shouldRetryHiddenOnlyFinal(turnText, state: state, maxRepairTurns: budget.repairTurns) {
          state.debugRoundIndex += 1
          state.repairTurnCount += 1
          appendDebugIteration(
            outcome: "retry",
            response: response,
            promptMessages: promptMessages,
            requestState: requestState,
            conversation: conversation,
            assistantID: activeAssistantID,
            roundIndex: state.debugRoundIndex,
            store: store)
          state.setProvisionalText(provisionalDisplayText(from: turnText))
          let canonicalText = state.append(
            AgentToolLoopPolicy.repairFeedbackAfterToolResult(mode: requestState.activeMode))
          store.setAssistantMessage(id: activeAssistantID, text: canonicalText, role: .assistant)
          if !state.provisionalText.isEmpty {
            store.setAssistantMessage(
              id: activeAssistantID,
              text: state.displayText,
              role: .assistant,
              touch: false,
              streaming: true)
          }
          store.saveConversations()
          state.nativeContinuationMessages.removeAll()
          if let nextAssistantID = store.injectQueuedUserMessagesAndAppendAssistant(
            in: conversationID)
          {
            activeAssistantID = nextAssistantID
            state = State()
            store.clearToolCallingDebugIterations(
              conversationID: conversationID,
              assistantMessageID: activeAssistantID)
          }
          continue
        }
        state.clearProvisionalText()
        store.setAssistantMessage(
          id: activeAssistantID,
          text: state.append(turnText),
          role: .assistant)
        if let nextAssistantID = store.injectQueuedUserMessagesAndAppendAssistant(
          in: conversationID)
        {
          activeAssistantID = nextAssistantID
          state = State()
          store.clearToolCallingDebugIterations(
            conversationID: conversationID,
            assistantMessageID: activeAssistantID)
          continue
        }
        // A child started without waiting reports into the chat's inbox; the
        // turn holds for it instead of ending with the work unfinished, and
        // its answer joins the chat as a message the model answers next.
        if let nextAssistantID = try await store.awaitAgentDeliveriesAndAppendAssistant(
          in: conversationID)
        {
          activeAssistantID = nextAssistantID
          state = State()
          store.clearToolCallingDebugIterations(
            conversationID: conversationID,
            assistantMessageID: activeAssistantID)
          continue
        }
        store.assistantResponseCompleted()
        return
      case .retry(let feedback, let provisionalText):
        state.debugRoundIndex += 1
        state.repairTurnCount += 1
        appendDebugIteration(
          outcome: "retry",
          response: response,
          promptMessages: promptMessages,
          requestState: requestState,
          conversation: conversation,
          assistantID: activeAssistantID,
          roundIndex: state.debugRoundIndex,
          store: store)
        state.setProvisionalText(provisionalText)
        let canonicalText = state.append(feedback)
        store.setAssistantMessage(id: activeAssistantID, text: canonicalText, role: .assistant)
        if !state.provisionalText.isEmpty {
          store.setAssistantMessage(
            id: activeAssistantID,
            text: state.displayText,
            role: .assistant,
            touch: false,
            streaming: true)
        }
        store.saveConversations()
        state.nativeContinuationMessages.removeAll()
        if let nextAssistantID = store.injectQueuedUserMessagesAndAppendAssistant(
          in: conversationID)
        {
          activeAssistantID = nextAssistantID
          state = State()
          store.clearToolCallingDebugIterations(
            conversationID: conversationID,
            assistantMessageID: activeAssistantID)
        }
      case .toolRun(let output):
        state.debugRoundIndex += 1
        appendDebugIteration(
          outcome: "toolRun",
          response: response,
          promptMessages: promptMessages,
          requestState: requestState,
          conversation: conversation,
          assistantID: activeAssistantID,
          roundIndex: state.debugRoundIndex,
          store: store,
          parsedCalls: output.parsedCalls,
          results: output.results)
        store.setAssistantMessage(
          id: activeAssistantID, text: state.append(output.text), role: .assistant)
        if !state.provisionalText.isEmpty {
          store.setAssistantMessage(
            id: activeAssistantID,
            text: state.displayText,
            role: .assistant,
            touch: false,
            streaming: true)
        }
        store.saveConversations()
        state.hasSuccessfulToolRun = state.hasSuccessfulToolRun
          || output.results.contains { isSuccessfulToolResult($0.result) }
        state.retainSkills(from: output.results)
        state.toolCallCount += output.results.count
        state.applyNativeContinuation(
          output.nativeMessages,
          conversation: conversation,
          requestState: requestState)
        if let nextAssistantID = store.injectQueuedUserMessagesAndAppendAssistant(
          in: conversationID)
        {
          activeAssistantID = nextAssistantID
          state = State()
          store.clearToolCallingDebugIterations(
            conversationID: conversationID,
            assistantMessageID: activeAssistantID)
        }
      }
    }

    store.setAssistantMessage(id: activeAssistantID, text: state.displayText, role: .assistant)
    store.markLatestAssistantStopped(in: conversationID, fallbackID: activeAssistantID)
  }

  /// Runs a conversation the store does not own to its final answer. With a
  /// `process`, the run is a child agent: it reports each turn and tool to
  /// the supervisor, waits while paused, and reads the messages a person
  /// queued for it before its next model turn.
  static func runIsolated(
    conversation initialConversation: Conversation,
    settings: AppSettings,
    baseContext: String,
    store: AppStore,
    process: AgentPID? = nil
  ) async throws -> IsolatedResult {
    let redactor = try AppRedaction.context(settings: settings) ?? ContentRedactor(rules: [])
    return try await ContentRedactor.$current.withValue(redactor) {
      let result = try await runIsolatedTurns(
        conversation: initialConversation, settings: settings, baseContext: baseContext,
        store: store, process: process)
      return IsolatedResult(
        text: AppRedaction.display(result.text),
        toolRuns: result.toolRuns.map {
          ToolRunDetail(
            name: $0.name, argumentsJSON: AppRedaction.display($0.argumentsJSON),
            result: AppRedaction.display($0.result), isError: $0.isError)
        }, modelTurns: result.modelTurns, conversation: result.conversation)
    }
  }

  private static func runIsolatedTurns(
    conversation initialConversation: Conversation, settings: AppSettings, baseContext: String,
    store: AppStore, process: AgentPID?
  ) async throws -> IsolatedResult {
    var conversation = initialConversation
    var assistantID = UUID()
    conversation.messages.append(ChatMessage(id: assistantID, role: .assistant, text: ""))

    var state = State()
    var toolRuns: [ToolRunDetail] = []
    var modelTurns = 0
    let budget = RunBudget(settings: settings)

    await store.refreshEnabledMCPServers(for: conversation, settings: settings)

    while true {
      try Task.checkCancellation()
      guard !budget.stopped else { break }
      if !state.answering {
        guard try await budget.allow(
          .toolCalls, used: state.toolCallCount, conversation: conversation, store: store),
          try await budget.allow(
            .repairTurns, used: state.repairTurnCount, conversation: conversation, store: store)
        else { break }
      }
      // A run started without a process gets one the first time it uses an
      // agent tool, registered under its conversation; from then on its
      // children report into that process's inbox.
      let process = process ?? store.agentProcessIDs[conversation.id]
      if let process {
        try await holdWhilePaused(process, store: store)
        // Messages queued for this child join its conversation before the
        // next model turn, the way pmai's inbox works: the answer so far is
        // kept and a fresh assistant turn follows them.
        let injected = await store.agentSupervisor.drainInbox(process).filter { $0.role == .user }
        if !injected.isEmpty {
          // A child started without waiting reports here too; its answer
          // counts as taken once it is read.
          for message in injected {
            if let child = AgentProcessTools.deliveredChildPID(of: message) {
              await store.agentSupervisor.collect(child)
            }
          }
          conversation.messages.append(
            contentsOf: injected.map { ChatMessage(role: .user, text: $0.text) })
          assistantID = UUID()
          conversation.messages.append(ChatMessage(id: assistantID, role: .assistant, text: ""))
          state = State()
        }
      }
      modelTurns += 1
      state.modelTurns += 1
      if let process {
        await store.agentSupervisor.note(
          process,
          state: .running,
          modelTurns: modelTurns,
          toolCalls: toolRuns.count,
          activity: "thinking",
          transcript: SubagentRunner.transcript(of: conversation))
      }
      let host = RunHost.isolated(
        conversation: conversation,
        settings: settings,
        mcpTools: store.mcpTools,
        mcpResources: store.mcpResources,
        mcpStatuses: store.mcpStatuses,
        process: process)
      let requestState = try await makeRequestState(
        conversation: conversation,
        baseContext: baseContext,
        host: host,
        store: store,
        answering: state.answering,
        skillInstructions: state.activeSkillInstructions)
      let response = try await requestModelResponse(
        requestState: requestState,
        state: state,
        assistantID: assistantID,
        host: host,
        store: store)

      let outcome = try await outcome(
        response: response,
        requestState: requestState,
        host: host,
        store: store,
        hasToolResults: state.toolCallCount > 0,
        usedToolCalls: state.toolCallCount, modelTurn: state.modelTurns, budget: budget)

      switch outcome {
      case .final(let turnText):
        if requestState.isToolAgent {
          state.answering = true
          continue
        }
        if shouldRetryHiddenOnlyFinal(turnText, state: state, maxRepairTurns: budget.repairTurns) {
          state.debugRoundIndex += 1
          state.repairTurnCount += 1
          let text = state.append(
            AgentToolLoopPolicy.repairFeedbackAfterToolResult(mode: requestState.activeMode))
          updateLocalAssistantMessage(id: assistantID, text: text, conversation: &conversation)
          state.nativeContinuationMessages.removeAll()
          continue
        }
        state.clearProvisionalText()
        let text = state.append(turnText)
        updateLocalAssistantMessage(id: assistantID, text: text, conversation: &conversation)
        // A child started without waiting reports into this process's inbox;
        // the run holds for it and goes round once more, where the drain at
        // the top of the loop reads its answer under a fresh assistant turn.
        if let process,
          try await AgentProcessTools.awaitChildren(of: process, supervisor: store.agentSupervisor)
        {
          state = State()
          continue
        }
        return IsolatedResult(
          text: userVisibleResponseText(from: text),
          toolRuns: toolRuns,
          modelTurns: modelTurns,
          conversation: conversation)
      case .retry(let feedback, _):
        state.debugRoundIndex += 1
        state.repairTurnCount += 1
        let text = state.append(feedback)
        updateLocalAssistantMessage(id: assistantID, text: text, conversation: &conversation)
        state.nativeContinuationMessages.removeAll()
      case .toolRun(let output):
        state.debugRoundIndex += 1
        let text = state.append(output.text)
        updateLocalAssistantMessage(id: assistantID, text: text, conversation: &conversation)
        toolRuns.append(
          contentsOf: output.results.map {
            ToolRunDetail(
              name: $0.call.name,
              argumentsJSON: $0.call.argsJSON,
              result: $0.result,
              isError: isToolResultError($0.result))
          })
        state.hasSuccessfulToolRun = state.hasSuccessfulToolRun
          || output.results.contains { isSuccessfulToolResult($0.result) }
        state.retainSkills(from: output.results)
        state.toolCallCount += output.results.count
        state.applyNativeContinuation(
          output.nativeMessages,
          conversation: conversation,
          requestState: requestState)
      }
    }

    let suffix = toolLoopStopped(state)
    let text = state.assistantText + suffix
    updateLocalAssistantMessage(id: assistantID, text: text, conversation: &conversation)
    return IsolatedResult(
      text: userVisibleResponseText(from: text),
      toolRuns: toolRuns,
      modelTurns: modelTurns,
      conversation: conversation)
  }

  /// Where a paused child waits: a person pauses it through the supervisor
  /// while it is inside a model call or a tool, and it holds here at the
  /// next turn boundary until it is resumed or stopped.
  private static func holdWhilePaused(_ process: AgentPID, store: AppStore) async throws {
    guard await store.agentSupervisor.isPaused(process) else { return }
    await store.agentSupervisor.note(process, activity: "")
    while true {
      let revision = store.agentSupervisor.changes.revision
      guard await store.agentSupervisor.isPaused(process) else { return }
      try await store.agentSupervisor.changes.wait(after: revision)
    }
  }

  private static func requestModelResponse(
    requestState: RequestState,
    state: State,
    assistantID: UUID,
    host: RunHost,
    store: AppStore
  ) async throws -> String {
    let conversation = requestState.conversation
    // In the synthesis round (after a tool has run), suppress the tail reminder that says
    // "emit exactly one valid tool call and stop" — small models echo the tool result instead
    // of answering when they see that instruction a second time.
    let tailToolPrompt: String = {
      guard requestState.usesTextProtocol else { return "" }
      return state.hasSuccessfulToolRun ? "" : requestState.toolPrompt
    }()
    let userInputTokens: Int?
    if case .live = host, !state.answering, state.toolCallCount == 0, state.repairTurnCount == 0 {
      userInputTokens = userInputTokenEstimate(in: conversation, before: assistantID)
    } else {
      userInputTokens = nil
    }
    let request = ChatCompletionRequest(
      conversation: conversation,
      settings: requestState.settings,
      context: requestState.context,
      assistantMessageID: assistantID,
      userInputTokens: userInputTokens,
      nativeTools: requestState.nativeTools,
      nativeContinuationMessages: state.nativeContinuation(
        conversation: conversation,
        requestState: requestState),
      hasToolCalling: !requestState.definitions.isEmpty,
      toolPrompt: conversation.provider == .apple ? requestState.toolPrompt : tailToolPrompt,
      toolPromptInContext: conversation.provider != .apple
        && requestState.usesTextProtocol && !requestState.toolPrompt.isEmpty,
      preservesRedactionTokens: true
    )
    var latestStreamedResponse = ""
    let response: String
    do {
      response = try await ChatProviderRouter.complete(
        request: request,
        timeoutHandler: timeoutHandler(store: store)
      ) { [weak store] streamed in
        guard !Task.isCancelled, store?.responseOutcomes[conversation.id] != .stopped else { return }
        latestStreamedResponse = streamed
        guard case .live = host, !requestState.isToolAgent else { return }
        let turnText =
          requestState.definitions.isEmpty
          ? AppStore.strippedSpuriousToolCallText(streamed) : streamed
        store?.receiveStreamingAssistantText(
          state.displayText(appending: turnText),
          for: assistantID,
          vibrate: request.conversation.usesStreaming)
      }
    } catch is LongRunningOperationSkipped {
      let partial =
        requestState.definitions.isEmpty
        ? AppStore.strippedSpuriousToolCallText(latestStreamedResponse)
        : latestStreamedResponse
      switch host {
      case .live:
        throw SkippedModelResponse(partialText: partial)
      case .isolated:
        return partial.isEmpty
          ? "[model response skipped by user after timeout]"
          : "\(partial)\n\n[model response skipped by user after timeout]"
      }
    }
    try Task.checkCancellation()
    if case .live = host,
      let stats = UsageStatsStore.shared.pendingStats(for: assistantID)
    {
      store.attachGenerationStats(stats, toMessage: assistantID)
    }
    return requestState.definitions.isEmpty
      ? AppStore.strippedSpuriousToolCallText(response)
      : response
  }

  private static func timeoutHandler(store: AppStore) -> LongRunningOperationTimeoutHandler {
    { [weak store] context in
      guard let store else { return .interrupt }
      return await store.requestLongRunningOperationDecision(context)
    }
  }

  /// Counts only the user messages that started this assistant turn, excluding
  /// prior context, tool output, and the generated system prompt.
  private static func userInputTokenEstimate(
    in conversation: Conversation, before assistantID: UUID
  )
    -> Int?
  {
    guard let assistantIndex = conversation.messages.firstIndex(where: { $0.id == assistantID })
    else {
      return nil
    }
    let turnMessages = conversation.messages[..<assistantIndex]
      .reversed()
      .prefix { $0.role != .assistant }
      .filter { $0.role == .user }
    let characters = turnMessages.reduce(0) { total, message in
      total + MessageContentFilter.promptSafeText(from: message.text).count
    }
    guard characters > 0 else { return nil }
    return GenerationStats.estimatedTokenCount(forCharacterCount: characters)
  }

  private static func outcome(
    response: String,
    requestState: RequestState,
    host: RunHost,
    store: AppStore,
    hasToolResults: Bool,
    usedToolCalls: Int,
    modelTurn: Int,
    budget: RunBudget
  ) async throws -> Outcome {
    guard !requestState.definitions.isEmpty else { return .final(response) }

    let currentDefinitions = currentCatalog(for: host, store: store)?.callableDefinitions ?? []
    let hostDefinitions =
      currentDefinitions.isEmpty ? requestState.definitions : currentDefinitions
    let parseDefinitions = AgentToolLoopPolicy.definitions(includingResponseTool: hostDefinitions)
    let decision = AgentToolLoopPolicy.evaluate(
      response: response,
      tools: hostDefinitions,
      mode: requestState.activeMode,
      hasToolResults: hasToolResults,
      remainingToolCalls: budget.toolCalls - usedToolCalls,
      toolPurposeNames: requestState.toolPurposeNames)
    let calls: [ParsedToolCall]
    switch decision {
    case .final(let text): return .final(text)
    case .repair(let feedback): return .retry(feedback, provisionalText: nil)
    case .execute(let parsedCalls):
      calls = parsedCalls.enumerated().map { index, call in
        var call = call
        call.progress = .init(toolCall: usedToolCalls + index + 1, modelTurn: modelTurn)
        return call
      }
    }

    let output = try await runToolCalls(
      response: response,
      calls: calls,
      usedToolCalls: usedToolCalls, budget: budget,
      parseDefinitions: parseDefinitions,
      mode: requestState.activeMode,
      host: host,
      store: store)
    return .toolRun(output)
  }

  private static func runToolCalls(
    response: String,
    calls: [ParsedToolCall],
    usedToolCalls: Int,
    budget: RunBudget,
    parseDefinitions: [ToolDefinition],
    mode: ToolCallingMode,
    host: RunHost,
    store: AppStore
  ) async throws -> RunOutput {
    if case .live(let assistantID, let baselineText, _) = host {
      publishPendingToolRuns(
        response: response,
        calls: calls,
        remainingToolCalls: budget.toolCalls - usedToolCalls,
        parseDefinitions: parseDefinitions,
        assistantID: assistantID,
        baselineText: baselineText,
        store: store)
    }

    // The reply's calls are prepared — normalized, approved, validated — in
    // order. A call to a concurrent tool, the agent family above all, is then
    // started and left running while the calls after it go on, so children
    // started in one reply work side by side; the others run one at a time
    // in between. The progress.results join the transcript in call order once the
    // last of them is in.
    var assistantContent = response
    let progress = ToolBatchProgress(count: calls.count)
    let batchStartedAt = Date()

    let renderProgress: @MainActor @Sendable () -> Void = {
      guard case .live(let assistantID, let baselineText, _) = host else { return }
      let assembled = assembleRunBlocks(
        response: response, calls: calls, results: progress.results, dropped: progress.dropped, renderedBlocks: progress.blocks)
      let pending = calls.indices
        .filter { progress.results[$0] == nil && !progress.dropped.contains($0) }
        .map { calls[$0] }
      publishToolRunProgress(
        transcriptText: assembled.text,
        appendedRunBlocks: assembled.appended,
        pendingCalls: pending,
        remainingToolCalls: max(0, budget.toolCalls - usedToolCalls - progress.launched),
        parseDefinitions: parseDefinitions,
        assistantID: assistantID,
        baselineText: baselineText,
        store: store,
        startedAt: batchStartedAt)
    }

    let publishProgress: @MainActor @Sendable () -> Void = {
      guard case .live = host else { return }
      guard progress.publication == nil else { return }
      progress.publication = Task { @MainActor in
        do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        progress.publication = nil
        renderProgress()
      }
    }
    progress.onChange = publishProgress
    defer {
      progress.onChange = nil
      progress.publication?.cancel()
      progress.publication = nil
      renderProgress()
    }

    try await withThrowingTaskGroup(of: (Int, CallResult).self) { group in
      for (index, call) in calls.enumerated() {
        try Task.checkCancellation()
        // Feedback queued after this provider response takes precedence over
        // tool calls that have not started yet. Already-running tools finish,
        // then the loop injects the feedback before asking the model again.
        if case .live(_, _, let conversationID) = host,
          store.hasQueuedUserMessages(in: conversationID)
        {
          break
        }
        replaceFirstOccurrence(of: call.rawBlock, in: &assistantContent, with: "")
        if budget.stopped || usedToolCalls + progress.launched >= budget.toolCalls {
          let conversation: Conversation
          switch host {
          case .live(_, _, let id):
            guard let current = store.conversation(withID: id) else { throw CancellationError() }
            conversation = current
          case .isolated(let current, _, _, _, _, _): conversation = current
          }
          guard try await budget.allow(
            .toolCalls, used: usedToolCalls + progress.launched, conversation: conversation, store: store)
          else {
            progress.dropped.insert(index)
            continue
          }
        }
        progress.launched += 1
        let callStartedAt = Date()
        switch try await prepareToolCall(
          call,
          parseDefinitions: parseDefinitions,
          mode: mode,
          host: host,
          store: store)
        {
        case .answered(var result):
          result.timing = ToolRunTiming(startedAt: callStartedAt, finishedAt: Date())
          progress.complete(result, at: index)
        case .ready(let ready) where ready.concurrent:
          group.addTask {
            let result = try await executeToolCall(ready, store: store)
            await progress.complete(result, at: index)
            return (index, result)
          }
        case .ready(let ready):
          progress.complete(try await executeToolCall(ready, store: store), at: index)
        }
        publishProgress()
      }
      for try await _ in group {}
    }

    let assembled = assembleRunBlocks(
      response: response, calls: calls, results: progress.results, dropped: progress.dropped, renderedBlocks: progress.blocks)
    let ordered = progress.results.compactMap { $0 }
    let text =
      ([assembled.text.trimmingCharacters(in: .whitespacesAndNewlines)] + assembled.appended)
      .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      .joined(separator: "\n\n")
    let echoReasoningContent: Bool
    switch host {
    case .live(_, _, let conversationID):
      echoReasoningContent = shouldEchoReasoningContent(
        conversationID: conversationID,
        store: store)
    case .isolated(let conversation, let settings, _, _, _, _):
      echoReasoningContent = shouldEchoReasoningContent(
        conversation: conversation,
        settings: settings)
    }
    return RunOutput(
      text: text,
      nativeMessages: nativeMessages(
        assistantContent: assistantContent,
        results: ordered,
        definitions: parseDefinitions,
        mode: mode,
        echoReasoningContent: echoReasoningContent),
      parsedCalls: calls,
      results: ordered)
  }

  /// The reply with each finished call's block replaced by its run block, in
  /// call order; blocks the text does not carry (native calls) are returned
  /// separately to be appended. A dropped call leaves no trace; a call still
  /// running, or one that never started, keeps its block as it was.
  private static func assembleRunBlocks(
    response: String,
    calls: [ParsedToolCall],
    results: [CallResult?],
    dropped: Set<Int>, renderedBlocks: [String?]? = nil
  ) -> (text: String, appended: [String]) {
    var text = response
    var appended: [String] = []
    for (index, call) in calls.enumerated() {
      if dropped.contains(index) {
        replaceFirstOccurrence(of: call.rawBlock, in: &text, with: "")
        continue
      }
      guard let result = results[index] else { continue }
      let runBlock = renderedBlocks?[index] ?? AgentTooling.makeRunBlock(
        call: result.call, result: result.result, timing: result.timing)
      if !replaceFirstOccurrence(of: call.rawBlock, in: &text, with: runBlock) {
        appended.append(runBlock)
      }
    }
    return (text, appended)
  }

  private static func publishPendingToolRuns(
    response: String,
    calls: [ParsedToolCall],
    remainingToolCalls: Int,
    parseDefinitions: [ToolDefinition],
    assistantID: UUID,
    baselineText: String,
    store: AppStore
  ) {
    let text = pendingToolRunText(
      response: response,
      calls: calls,
      remainingToolCalls: remainingToolCalls,
      parseDefinitions: parseDefinitions)
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    store.setAssistantMessage(
      id: assistantID,
      text: combinedAssistantText(baseline: baselineText, turnText: text),
      role: .assistant,
      touch: false)
    store.saveConversations()
  }

  private static func publishToolRunProgress(
    transcriptText: String,
    appendedRunBlocks: [String],
    pendingCalls: [ParsedToolCall],
    remainingToolCalls: Int,
    parseDefinitions: [ToolDefinition],
    assistantID: UUID,
    baselineText: String,
    store: AppStore,
    startedAt: Date
  ) {
    let pendingText = pendingToolRunText(
      response: transcriptText,
      calls: pendingCalls,
      remainingToolCalls: remainingToolCalls,
      parseDefinitions: parseDefinitions,
      startedAt: startedAt)
    let turnText = ([pendingText] + appendedRunBlocks)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: "\n\n")
    store.setAssistantMessage(
      id: assistantID,
      text: combinedAssistantText(baseline: baselineText, turnText: turnText),
      role: .assistant,
      touch: false)
    store.saveConversations()
  }

  private static func pendingToolRunText(
    response: String,
    calls: [ParsedToolCall],
    remainingToolCalls: Int,
    parseDefinitions: [ToolDefinition],
    startedAt: Date = Date()
  ) -> String {
    var transcriptText = response
    var appendedRunBlocks: [String] = []
    var pendingCount = 0
    for call in calls {
      guard pendingCount < remainingToolCalls else {
        replaceFirstOccurrence(of: call.rawBlock, in: &transcriptText, with: "")
        continue
      }
      let normalizedCall = AgentTooling.normalized(call: call, tools: parseDefinitions)
      let runBlock = AgentTooling.makeRunBlock(
        call: normalizedCall,
        result: "Waiting for host tool result.",
        timing: ToolRunTiming(startedAt: startedAt))
      if !replaceFirstOccurrence(of: call.rawBlock, in: &transcriptText, with: runBlock) {
        appendedRunBlocks.append(runBlock)
      }
      pendingCount += 1
    }
    return
      ([transcriptText.trimmingCharacters(in: .whitespacesAndNewlines)]
      + appendedRunBlocks)
      .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      .joined(separator: "\n\n")
  }

  /// A call the host has approved and is about to run: what to run, whether
  /// it may run alongside the other calls of its reply, and the timeout to
  /// hold it to.
  private struct ReadyToolCall: Sendable {
    let call: ParsedToolCall
    let concurrent: Bool
    let context: LongRunningOperationContext
    let execute: @Sendable () async -> String
  }

  private enum PreparedToolCall {
    /// The call is answered without running: unavailable, refused, or invalid.
    case answered(CallResult)
    case ready(ReadyToolCall)
  }

  /// Everything that happens to a call before it runs, in call order for the
  /// whole reply: the name is resolved against the tools the model may use,
  /// the person approves it, the arguments are checked.
  private static func prepareToolCall(
    _ call: ParsedToolCall,
    parseDefinitions: [ToolDefinition],
    mode: ToolCallingMode,
    host: RunHost,
    store: AppStore
  ) async throws -> PreparedToolCall {
    let call = ToolAgentRegistry.restoredCall(call)
    let currentDefinitions = currentCatalog(for: host, store: store)?.callableDefinitions ?? []
    let fallbackCall = AgentTooling.normalized(call: call, tools: parseDefinitions)
    guard let normalizedCall = AgentTooling.availableCall(call, tools: currentDefinitions) else {
      return .answered(
        CallResult(
          call: fallbackCall,
          result: AgentTooling.unavailableToolError(name: fallbackCall.name)))
    }

    let approvedCall: ParsedToolCall
    let shouldExecute: Bool
    let approval: ToolCallApprovalDecision
    let approvalSettings = settings(for: host, store: store)
    let conversation: Conversation?
    let definitions: [ToolDefinition]
    switch host {
    case .live(_, _, let id):
      conversation = store.conversation(withID: id)
      definitions = conversation.map {
        ToolAgentRegistry.definitions(
          for: $0, settings: approvalSettings, mcpTools: store.mcpTools,
          mcpResources: store.mcpResources, mcpStatuses: store.mcpStatuses)
      } ?? []
    case .isolated(let value, _, let tools, let resources, let statuses, _):
      conversation = value
      definitions = ToolAgentRegistry.definitions(
        for: value, settings: approvalSettings,
        mcpTools: tools, mcpResources: resources, mcpStatuses: statuses)
    }
    var decisionCall = normalizedCall
    if normalizedCall.name == ToolProxy.callName {
      let resolved = ToolProxy.resolveCall(arguments: normalizedCall.argumentValues, definitions: definitions)
      if let error = resolved.error {
        return .answered(CallResult(call: normalizedCall, result: error))
      }
      if let target = resolved.call { decisionCall = target }
    }
    if decisionCall.name == AskUserTool.name, definitions.contains(AskUserTool.schema) {
      guard case .live(_, _, let id) = host else {
        return .answered(.init(call: normalizedCall, result: "Error: questions require a live chat."))
      }
      let tool = AskUserTool { [questions = store.questions] question, _ in
        try await questions.ask(question)
      }
      do {
        let answer = try await tool.call(arguments: .object(decisionCall.argumentValues),
          context: .init(run: .init(runID: id, parentRunID: nil, agentID: "chat", depth: 0), modelTurn: 0))
        return .answered(.init(call: normalizedCall, result: answer.text))
      } catch is CancellationError { throw CancellationError() }
      catch { return .answered(.init(call: normalizedCall, result: "Error: \(error.localizedDescription)")) }
    }
    let skillSelection = SkillToolSelection(call: normalizedCall, definitions: definitions)
    let approvalMode = skillSelection == nil ? approvalSettings.toolApprovalMode
      : approvalSettings.skillApprovalMode ?? approvalSettings.toolApprovalMode
    switch approvalMode {
    case .yolo: approval = .approved(normalizedCall)
    case .smart:
      if let conversation {
        approval = try await smartApproval(
          call: normalizedCall, conversation: conversation,
          settings: approvalSettings, definitions: definitions, store: store)
      } else {
        approval = .denied("The conversation is no longer available.")
      }
    case .ask:
      switch host {
      case .live(_, _, let conversationID):
        approval = await store.requestToolCallApproval(
          call: normalizedCall,
          definitions: currentDefinitions,
          mode: mode,
          conversationID: conversationID,
          skillSelection: skillSelection)
      case .isolated(let conversation, _, _, _, _, _):
        approval = await store.requestToolCallApproval(
          call: normalizedCall,
          definitions: currentDefinitions,
          mode: mode,
          conversationTitle: conversation.displayTitle,
          skillSelection: skillSelection)
      }
    }
    switch approval {
    case .denied(let reason):
      return .answered(
        CallResult(call: normalizedCall, result: "Error: tool call denied. \(reason)"))
    case .approved(var call):
      call.progress = normalizedCall.progress
      approvedCall = call
      shouldExecute = true
    case .cancelled:
      approvedCall = normalizedCall
      shouldExecute = false
    case .interrupted:
      throw CancellationError()
    }

    try Task.checkCancellation()
    guard shouldExecute else {
      return .answered(
        CallResult(call: approvedCall, result: "Error: tool call cancelled by user."))
    }
    if case .live(_, _, let conversationID) = host,
      store.hasQueuedUserMessages(in: conversationID)
    {
      return .answered(
        CallResult(
          call: approvedCall,
          result: "Error: tool call skipped because the user queued new instructions."))
    }

    let executionDefinitions = currentCatalog(for: host, store: store)?.callableDefinitions ?? []
    guard let executableCall = AgentTooling.availableCall(approvedCall, tools: executionDefinitions)
    else {
      let unavailableCall = AgentTooling.normalized(
        call: approvedCall,
        tools: currentDefinitions)
      return .answered(
        CallResult(
          call: unavailableCall,
          result: AgentTooling.unavailableToolError(name: unavailableCall.name)))
    }
    var target = executableCall
    if executableCall.name == ToolProxy.callName {
      let resolved = ToolProxy.resolveCall(
        arguments: executableCall.argumentValues,
        definitions: executionDefinitions)
      guard let call = resolved.call else {
        return .answered(CallResult(call: executableCall, result: resolved.error ?? "Error: invalid proxied tool call."))
      }
      target = call
    }
    if let validationError = AgentTooling.requiredArgumentsError(call: target, tools: executionDefinitions) {
      return .answered(CallResult(call: executableCall, result: validationError))
    }

    let context: LongRunningOperationContext
    switch host {
    case .live(let assistantID, _, let conversationID):
      store.activityPhaseChanged(
        conversationID: conversationID,
        phase: .runningTool,
        detail: target.name)
      context = LongRunningOperationContext(
        kind: .toolCall,
        conversationID: conversationID,
        assistantMessageID: assistantID,
        operationName: target.name,
        conversationTitle: store.conversation(withID: conversationID)?.displayTitle,
        timeoutInterval: store.settings.mcpRequestTimeoutInterval)
    case .isolated(let conversation, let settings, _, _, _, let process):
      if let process {
        await store.agentSupervisor.note(process, activity: target.name)
      }
      context = LongRunningOperationContext(
        kind: .toolCall,
        conversationID: conversation.id,
        assistantMessageID: nil,
        operationName: target.name,
        conversationTitle: conversation.displayTitle,
        timeoutInterval: settings.mcpRequestTimeoutInterval)
    }
    let execute: @Sendable () async -> String = {
      switch host {
      case .live(_, _, let conversationID):
        await ToolAgentRegistry.execute(
          call: executableCall,
          conversationID: conversationID,
          store: store)
      case .isolated(let conversation, let settings, _, _, _, _):
        await ToolAgentRegistry.execute(
          call: executableCall,
          conversation: conversation,
          settings: SkillTools.applyingLiveSettings(to: settings, from: store.settings),
          store: store)
      }
    }
    // An asynchronous tool call — one whose definition says it runs
    // alongside the rest of the reply — is what lets several children start
    // at once; a legacy spelling of subagent_start counts as the tool it names.
    let canonicalName = AgentProcessTools.canonicalName(target.name)
    let concurrent = executionDefinitions.contains {
      $0.name == canonicalName && $0.annotations.concurrent
    }
    return .ready(
      ReadyToolCall(
        call: executableCall, concurrent: concurrent, context: context, execute: execute))
  }

  private static func smartApproval(
    call: ParsedToolCall, conversation: Conversation,
    settings: AppSettings, definitions: [ToolDefinition], store: AppStore
  ) async throws -> ToolCallApprovalDecision {
    do {
      // Evaluate the concrete target behind the proxy, preserving the original
      // envelope for execution only when these exact arguments are approved.
      let reviewedCall: ParsedToolCall
      if call.name == ToolProxy.callName {
        guard
          let resolved = ToolProxy.resolveCall(
            arguments: call.argumentValues, definitions: definitions
          ).call
        else {
          return .denied("Cannot resolve the proxied tool for approval.")
        }
        reviewedCall = resolved
      } else {
        reviewedCall = call
      }
      let definition =
        definitions.first { $0.name == reviewedCall.name }
        ?? ToolProxy.definitions.first { $0.name == reviewedCall.name }
      guard let definition else { return .denied("Cannot identify the tool for approval.") }
      let root: URL
      if reviewedCall.name.hasPrefix("files_") || reviewedCall.name == MaiVectorDatabaseTool.name {
        root = try FileWorkspaceTool.context(for: conversation, settings: settings).context.rootURL
      } else {
        root =
          (try? FileWorkspaceTool.context(for: conversation, settings: settings).context.rootURL)
          ?? PocketMaiDirectories.filesWorkspaceURL
      }
      let environment = ToolApprovalEnvironment(
        workingDirectory: root.path, allowedPaths: [root.path],
        sandbox:
          "The iOS app sandbox and the selected Files workspace restrict local access. Files tools cannot escape their workspace. Remote MCP services have their own permissions; do not assume local sandbox restrictions apply remotely."
      )
      let review = ToolApprovalReview(
        tool: definition, arguments: .object(reviewedCall.argumentValues),
        task: conversation.messages.last(where: { $0.role == .user })?.text ?? "",
        environment: environment)
      let specialist = settings.taskConversation(.approval, from: conversation)
      func evaluate(_ selected: Conversation) async throws -> ApprovalDecision {
        if selected.provider == .openAICompatible {
          guard !settings.isOffline else {
            throw ChatProviderError.providerUnavailableInAirplaneMode("Approval provider")
          }
          guard
            let endpoint = OpenAICompatibleProvider.selectedEndpoint(
              for: selected, settings: settings)
          else {
            throw ChatProviderError.missingEndpoint
          }
          let provider = try await PocketMaiPluginHost.shared.makeProvider(
            endpoint: endpoint,
            requestTimeout: InteractiveOperationTimeout.extendedTransportTimeoutInterval)
          let request = SmartToolApproval.request(
            review: review,
            model: selected.modelID.isEmpty ? endpoint.defaultModel : selected.modelID,
            options: .init(reasoningEffort: selected.reasoningLevel.optionValue, thinkingBudget: selected.thinkingBudget),
            sessionID: conversation.sessionID)
          let timing = StreamTimingObservation()
          let response = try await InteractiveOperationTimeout.run(
            seconds: TimeInterval(settings.llmRequestTimeoutSeconds),
            context: LongRunningOperationContext(
              kind: .modelResponse, conversationID: conversation.id,
              assistantMessageID: nil, operationName: "Tool approval",
              conversationTitle: conversation.displayTitle,
              timeoutInterval: TimeInterval(settings.llmRequestTimeoutSeconds)),
            onTimeout: timeoutHandler(store: store)
          ) { try await provider.complete(AppRedaction.request(request, settings: settings)) }
          UsageStatsStore.record(
            GenerationStats.measured(
              providerLabel: endpoint.name,
              modelID: request.model, messages: request.messages, response: response, timing: timing
            ),
            assistantMessageID: nil)
          return SmartToolApproval.decision(response, arguments: .object(call.argumentValues))
        }
        var reviewConversation = selected
        reviewConversation.messages = [
          ChatMessage(role: .user, text: review.state.compactJSONString)
        ]
        reviewConversation.toolsEnabled = false
        reviewConversation.usesStreaming = false
        let response = try await ChatProviderRouter.complete(
          request: ChatCompletionRequest(
            conversation: reviewConversation, settings: settings,
            context: SmartToolApproval.instructions
              + "\nReturn only JSON: {\"decision\":\"allow\" or \"block\",\"reason\":\"short explanation\"}.",
            assistantMessageID: UUID(), hasToolCalling: false),
          timeoutHandler: timeoutHandler(store: store)
        ) { _ in }
        return SmartToolApproval.decision(
          .init(message: .assistant(response)), arguments: .object(call.argumentValues))
      }
      let decision: ApprovalDecision
      do { decision = try await evaluate(specialist) } catch is ToolApprovalUnavailable {
        decision = try await evaluate(conversation)
      }
      try Task.checkCancellation()
      switch decision {
      case .approve: return .approved(call)
      case .deny(let reason): return .denied(reason)
      case .cancelRun: throw CancellationError()
      }
    } catch is CancellationError { throw CancellationError() } catch {
      return .denied("Approval review failed: \(error.localizedDescription)")
    }
  }

  private static func executeToolCall(
    _ ready: ReadyToolCall,
    store: AppStore
  ) async throws -> CallResult {
    let startedAt = Date()
    func completed(_ result: String) -> CallResult {
      CallResult(
        call: ready.call, result: result,
        timing: ToolRunTiming(startedAt: startedAt, finishedAt: Date()))
    }
    // A child agent runs for as long as its own model calls take, each under
    // the same timeout prompt as this one; asking again about the parent's
    // wait for it would only double the questions.
    if SubagentTool.isAgentTool(ready.call.name) {
      return completed(await ready.execute())
    }
    do {
      let result = try await InteractiveOperationTimeout.run(
        seconds: ready.context.timeoutInterval,
        context: ready.context,
        onTimeout: timeoutHandler(store: store),
        operation: ready.execute)
      return completed(result)
    } catch is LongRunningOperationSkipped {
      return completed("Error: tool call skipped by user after timeout.")
    }
  }

  private static func currentCatalog(
    for host: RunHost,
    store: AppStore
  ) -> AgentToolCatalog? {
    switch host {
    case .live(_, _, let conversationID):
      guard let conversation = store.conversation(withID: conversationID) else { return nil }
      return ToolAgentRegistry.catalog(
        for: conversation, settings: store.settings, mcpTools: store.mcpTools,
        mcpResources: store.mcpResources, mcpStatuses: store.mcpStatuses)
    case .isolated(
      let conversation, let settings, let mcpTools, let mcpResources, let mcpStatuses, _):
      return ToolAgentRegistry.catalog(
        for: conversation,
        settings: SkillTools.applyingLiveSettings(to: settings, from: store.settings),
        mcpTools: mcpTools,
        mcpResources: mcpResources,
        mcpStatuses: mcpStatuses)
    }
  }

  private static func settings(for host: RunHost, store: AppStore) -> AppSettings {
    switch host {
    case .live:
      return store.settings
    case .isolated(_, let settings, _, _, _, _):
      return SkillTools.applyingLiveSettings(to: settings, from: store.settings)
    }
  }

  private static func makeRequestState(
    conversation: Conversation,
    baseContext: String,
    host: RunHost,
    store: AppStore,
    answering: Bool = false,
    skillInstructions: String = ""
  ) async throws -> RequestState {
    var settings = settings(for: host, store: store)
    settings.toolCallingMode = conversation.toolCallingMode ?? settings.toolCallingMode
    var visibleDefinitions =
      answering ? [] : currentCatalog(for: host, store: store)?.visibleDefinitions ?? []
    let routing = settings.useSystemOne && !visibleDefinitions.isEmpty
    if routing {
      guard !settings.isOffline, settings.taskAgent(.tool) != nil else {
        throw ChatProviderError.providerRequestFailed(
          "System One needs an online Tool decisions agent. Select one in Manage Agents.")
      }
      let specialist = settings.taskConversation(.tool, from: conversation)
      guard specialist.provider == .openAICompatible,
        let endpoint = OpenAICompatibleProvider.selectedEndpoint(
          for: specialist, settings: settings),
        endpoint.kind == .systemOne
      else {
        throw ChatProviderError.providerRequestFailed(
          "Select a System One connection for the Tool decisions agent.")
      }
      let provider = try await PocketMaiPluginHost.shared.makeProvider(
        endpoint: endpoint,
        requestTimeout: TimeInterval(settings.llmRequestTimeoutSeconds))
      let decision = try await provider.complete(
        AppRedaction.request(
          ProviderRequest(
            model: specialist.modelID,
            messages: [.system(baseContext)]
              + conversation.messages.compactMap(\.contextVersion).map { AgentMessage(pocketMai: $0) },
            tools: visibleDefinitions, stream: false, sessionID: conversation.sessionID),
          settings: settings))
      try Task.checkCancellation()
      switch decision.toolDecision {
      case .tool(let name): visibleDefinitions = visibleDefinitions.filter { $0.name == name }
      case .some(.none): visibleDefinitions = []
      default:
        throw ChatProviderError.providerRequestFailed("System One returned no valid tool decision.")
      }
    }
    let taskAgent = routing || visibleDefinitions.isEmpty ? nil : settings.taskAgent(.tool)
    let conversation =
      taskAgent == nil ? conversation : settings.taskConversation(.tool, from: conversation)
    if let taskAgent {
      settings.toolCallingMode = taskAgent.settings.toolCallingMode
      settings.llmRequestTimeoutSeconds = taskAgent.settings.llmRequestTimeoutSeconds
      settings.mlxMaxKVSize = taskAgent.settings.mlxMaxKVSize
    }
    let loopDefinitions = AgentToolLoopPolicy.definitions(includingResponseTool: visibleDefinitions)
    var toolPurposeNames = Set<String>()
    let offeredDefinitions = loopDefinitions.map { definition in
      guard definition.name != AgentToolLoopPolicy.responseToolName,
        let offered = ToolCallPurpose.offering(for: definition)
      else { return definition }
      toolPurposeNames.insert(definition.name)
      return offered
    }
    let nativeTools = nativeToolsIfNeeded(
      conversation: conversation,
      settings: settings,
      definitions: offeredDefinitions)
    let activeMode =
      nativeTools == nil
      ? settings.toolCallingMode.textProtocolFallback(for: conversation.provider)
      : .native
    let toolInstructions =
      visibleDefinitions.isEmpty
      ? ""
      : nativeTools == nil
        ? AgentTooling.promptDescription(for: offeredDefinitions, mode: activeMode)
        : nativeToolLoopPrompt()
    let toolPrompt = toolPurposeNames.isEmpty ? toolInstructions
      : toolInstructions + "\n\n" + ToolCallPurpose.instruction
    let skillPrompt = SkillTools.definitions(for: conversation, settings: settings).isEmpty
      ? "" : MaiSkillTools.promptSection
    let taskPrompt = taskAgent == nil ? "" : AgentTask.tool.instructions
    let answerPrompt =
      answering
      ? "Use the tool results in the conversation to answer the user's request. No further tools are available for this turn."
      : ""
    let requestContext = [
      baseContext, taskPrompt, answerPrompt, skillPrompt, skillInstructions, conversation.provider == .apple ? "" : toolPrompt,
    ]
    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    .filter { !$0.isEmpty }
    .joined(separator: "\n\n")
    return RequestState(
      conversation: conversation,
      settings: settings,
      isToolAgent: taskAgent != nil,
      definitions: visibleDefinitions,
      toolPurposeNames: toolPurposeNames,
      nativeTools: nativeTools,
      activeMode: activeMode,
      context: requestContext,
      toolPrompt: toolPrompt)
  }

  private static func nativeToolLoopPrompt() -> String {
    """
    When a tool is needed, use the provided native tools. Answer directly when the conversation already contains enough information. After a host tool result, call another tool only for an action or missing information needed for the user's request. If the result is enough, give the final answer directly. Do not describe a future tool call in prose.

    \(AgentToolLoopPolicy.nativeToolInstructions)
    """
  }

  private static func nativeToolsIfNeeded(
    conversation: Conversation,
    settings: AppSettings,
    definitions: [ToolDefinition]
  ) -> [ToolDefinition]? {
    guard
      settings.toolCallingMode == .native,
      conversation.provider.supportsNativeToolCalling,
      !definitions.isEmpty
    else {
      return nil
    }

    let resolver = AgentToolNameResolver(tools: definitions)
    return definitions.map { definition in
      var native = definition
      let apiName = resolver.apiName(for: definition.name)
      native.providerName = apiName
      if apiName != definition.name, definition.name != ToolProxy.listName,
        definition.name != ToolProxy.callName
      {
        native.description += " Original tool name: \(definition.name)."
      }
      return native
    }
  }

  private static func nativeMessages(
    assistantContent: String,
    results: [CallResult],
    definitions: [ToolDefinition],
    mode: ToolCallingMode,
    echoReasoningContent: Bool
  ) -> [AgentMessage] {
    guard mode == .native, !results.isEmpty else { return [] }
    let resolver = AgentToolNameResolver(tools: definitions)
    let toolCalls = results.compactMap { item -> ToolCall? in
      guard let id = item.call.toolCallID else { return nil }
      let canonical = resolver.canonicalName(for: item.call.name) ?? item.call.name
      return ToolCall(id: id, name: canonical, arguments: .object(item.call.argumentValues))
    }
    guard toolCalls.count == results.count else { return [] }

    let content = MessageContentFilter.conversationContextText(from: assistantContent)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    var assistantParts: [ContentPart] = [.text(content)]
    if let reasoning = PromptComposer.reasoningContent(
      from: assistantContent,
      echoReasoningContent: echoReasoningContent)
    {
      assistantParts.append(.reasoning(reasoning))
    }
    assistantParts.append(contentsOf: toolCalls.map(ContentPart.toolCall))
    let assistant = AgentMessage(role: .assistant, content: assistantParts)
    let toolMessages = results.compactMap { item -> AgentMessage? in
      guard let id = item.call.toolCallID else { return nil }
      return AgentMessage(
        role: .tool,
        content: [.toolResult(ToolResult(
          callID: id, text: item.result, isError: isToolResultError(item.result)))])
    }
    return [assistant] + toolMessages
  }

  private static func appendDebugIteration(
    outcome: String,
    response: String,
    promptMessages: [ConversationDebugPromptMessage],
    requestState: RequestState,
    conversation: Conversation,
    assistantID: UUID,
    roundIndex: Int,
    store: AppStore,
    parsedCalls: [ParsedToolCall] = [],
    results: [CallResult] = []
  ) {
    let firstCall = results.first?.call ?? parsedCalls.first
    let firstResult = results.first?.result ?? "Error: invalid tool call response."
    let resultText =
      results.isEmpty
      ? firstResult
      : results.map { "\($0.call.name) tool (\($0.call.argsJSON)):\n\($0.result)" }
        .joined(separator: "\n\n")
    let parsedDebugCalls = parsedCalls.map {
      ConversationDebugParsedToolCall(
        name: $0.name,
        argumentsJSON: $0.argsJSON,
        rawBlock: $0.rawBlock)
    }
    let iteration = ConversationDebugToolIteration(
      assistantMessageID: assistantID,
      assistantMessageIndex: conversation.messages.firstIndex(where: { $0.id == assistantID })
        ?? -1,
      roundIndex: roundIndex,
      source: "runtime",
      createdAt: Date(),
      provider: requestState.conversation.provider.rawValue,
      model: debugModelName(for: requestState.conversation, store: store),
      selectedMode: requestState.settings.toolCallingMode.rawValue,
      effectiveMode: requestState.activeMode.rawValue,
      maxToolCallsPerTurn: maxToolCallsPerTurn(store: store),
      maxRepairTurnsPerTurn: maxRepairTurnsPerTurn(store: store),
      toolApprovalMode: store.settings.toolApprovalMode,
      useToolProxy: store.settings.useToolProxy,
      nativeToolCallingUnavailableReason: nativeToolCallingUnavailableReason(
        conversation: conversation,
        settings: store.settings,
        hasTools: !requestState.definitions.isEmpty),
      requestContext: requestState.context,
      toolPrompt: requestState.toolPrompt,
      nativeToolNames: requestState.nativeTools?.map { $0.providerName ?? $0.name } ?? [],
      visibleToolDefinitions: requestState.definitions.map(debugDefinition),
      promptMessages: promptMessages,
      rawModelResponse: response,
      parsedToolCalls: parsedDebugCalls,
      outcome: outcome,
      toolName: firstCall?.name ?? "invalid_tool_call",
      argumentsJSON: firstCall?.argsJSON ?? "{}",
      result: resultText,
      isError: results.isEmpty ? isToolResultError(firstResult)
        : results.contains { isToolResultError($0.result) },
      rawBlock: response)
    store.appendToolCallingDebugIteration(iteration, conversationID: conversation.id)
  }

  private static func debugPromptMessages(
    conversation: Conversation,
    requestState: RequestState,
    state: State,
    assistantID: UUID,
    store: AppStore
  ) -> [ConversationDebugPromptMessage] {
    let conversation = requestState.conversation
    let tailToolPrompt: String = {
      guard requestState.usesTextProtocol else { return "" }
      return state.hasSuccessfulToolRun ? "" : requestState.toolPrompt
    }()
    if conversation.provider == .apple {
      let request = ChatCompletionRequest(
        conversation: conversation, settings: requestState.settings, context: requestState.context,
        assistantMessageID: assistantID, hasToolCalling: !requestState.definitions.isEmpty,
        toolPrompt: requestState.toolPrompt)
      return PromptComposer.appleInput(request: request).messages.map(debugPromptMessage)
    }
    if conversation.provider == .openAICompatible,
      let endpoint = OpenAICompatibleProvider.selectedEndpoint(
        for: conversation,
        settings: requestState.settings)
    {
      let model = conversation.modelID.isEmpty ? endpoint.defaultModel : conversation.modelID
      return PromptComposer.openAIMessages(
        conversation: conversation,
        settings: requestState.settings,
        context: requestState.context,
        model: model,
        endpoint: endpoint,
        excludingMessageID: state.nativeContinuationMessages.isEmpty ? nil : assistantID,
        nativeContinuationMessages: state.nativeContinuation(
          conversation: conversation,
          requestState: requestState),
        hasTools: requestState.nativeTools?.isEmpty == false,
        toolPrompt: tailToolPrompt,
        toolPromptInContext: requestState.usesTextProtocol && !requestState.toolPrompt.isEmpty
      ).map(debugPromptMessage)
    }

    let baseSystem = PromptComposer.systemPrompt(
      settings: requestState.settings,
      conversation: conversation)
    let systemContent =
      requestState.context.isEmpty
      ? baseSystem
      : "\(baseSystem)\n\n## Context\n\(requestState.context)"
    var messages = [ConversationDebugPromptMessage(role: "system", content: systemContent)]
    let limited = PromptComposer.contextMessages(
      from: conversation,
      settings: requestState.settings,
      limit: requestState.settings.contextWindowMode.messageLimit)
    messages.append(
      contentsOf: limited.flatMap { message in
        PromptComposer.contextTranscriptEntries(from: message, settings: requestState.settings).map
        {
          ConversationDebugPromptMessage(
            role: debugRole(displayName: $0.displayName),
            content: $0.content)
        }
      })
    if let reminder = PromptComposer.toolCallingReminder(
      toolPrompt: tailToolPrompt,
      includeToolPrompt: !(requestState.usesTextProtocol && !requestState.toolPrompt.isEmpty))
    {
      messages.append(ConversationDebugPromptMessage(role: "user", content: reminder))
    }
    return messages
  }

  private static func debugPromptMessage(
    from message: AgentMessage
  ) -> ConversationDebugPromptMessage {
    let toolCallsJSON: String?
    if !message.toolCalls.isEmpty,
      let data = try? JSONEncoder().encode(message.toolCalls),
      let json = String(data: data, encoding: .utf8)
    {
      toolCallsJSON = json
    } else {
      toolCallsJSON = nil
    }
    return ConversationDebugPromptMessage(
      role: message.role.rawValue,
      content: message.toolResults.isEmpty
        ? message.text : message.toolResults.map(\.text).joined(separator: "\n\n"),
      reasoningContent: message.reasoning.isEmpty ? nil : message.reasoning,
      toolCallsJSON: toolCallsJSON,
      toolCallID: message.toolResults.first?.callID)
  }

  private static func debugRole(displayName: String) -> String {
    switch displayName {
    case ChatRole.system.displayName:
      return "system"
    case ChatRole.assistant.displayName:
      return "assistant"
    default:
      return "user"
    }
  }

  private static func shouldRetryHiddenOnlyFinal(
    _ response: String,
    state: State,
    maxRepairTurns: Int
  ) -> Bool {
    state.toolCallCount > 0
      && state.repairTurnCount < maxRepairTurns
      && !hasVisibleText(response)
  }

  private static func provisionalDisplayText(from response: String) -> String? {
    let rendered = MessageContentFilter.render(response)
    let visible = rendered.visibleText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !visible.isEmpty else { return nil }
    return response.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func hasVisibleText(_ response: String) -> Bool {
    !MessageContentFilter.render(response).visibleText
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .isEmpty
  }

  private static func debugModelName(for conversation: Conversation, store: AppStore) -> String {
    if conversation.provider == .openAICompatible,
      conversation.modelID.isEmpty,
      let endpoint = OpenAICompatibleProvider.selectedEndpoint(
        for: conversation,
        settings: store.settings)
    {
      return endpoint.defaultModel
    }
    return conversation.modelID
  }

  private static func toolLoopStopped(_ state: State) -> String {
    "\n\nStopped by user after \(state.toolCallCount) tool calls and \(state.repairTurnCount) repair attempts."
  }

  private static func maxToolCallsPerTurn(store: AppStore) -> Int {
    maxToolCallsPerTurn(settings: store.settings)
  }

  private static func maxToolCallsPerTurn(settings: AppSettings) -> Int {
    AppSettings.clampedMaxToolCallsPerTurn(settings.maxToolCallsPerTurn)
  }

  private static func maxRepairTurnsPerTurn(store: AppStore) -> Int {
    maxRepairTurnsPerTurn(settings: store.settings)
  }

  private static func maxRepairTurnsPerTurn(settings: AppSettings) -> Int {
    let limit = maxToolCallsPerTurn(settings: settings)
    return limit == 0 ? 4 : min(4, limit + 1)
  }

  private static func nativeToolCallingUnavailableReason(
    conversation: Conversation,
    settings: AppSettings,
    hasTools: Bool
  ) -> String? {
    guard settings.toolCallingMode == .native, hasTools else { return nil }
    guard !conversation.provider.supportsNativeToolCalling else { return nil }
    return
      "\(conversation.provider.displayName) uses pmai’s tool executor; using \(settings.toolCallingMode.textProtocolFallback(for: conversation.provider).displayName) text fallback."
  }

  private static func debugDefinition(
    _ definition: ToolDefinition
  ) -> ConversationDebugToolDefinition {
    ConversationDebugToolDefinition(
      name: definition.name,
      description: definition.description,
      parameters: definition.parameters.map {
        ConversationDebugToolParameter(
          name: $0.name,
          type: $0.type,
          description: $0.description,
          required: $0.required)
      },
      inputSchemaJSON: definition.inputSchemaJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        .isEmpty ? nil : definition.inputSchemaJSON)
  }

  private static func isSuccessfulToolResult(_ result: String) -> Bool {
    !isToolResultError(result)
  }

  private static func isToolResultError(_ result: String) -> Bool {
    let normalized = result.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    return normalized.hasPrefix("error:") || normalized.hasPrefix("error calling ")
  }

  private static func shouldEchoReasoningContent(
    conversationID: UUID,
    store: AppStore
  ) -> Bool {
    guard let conversation = store.conversation(withID: conversationID) else {
      return false
    }
    return OpenAICompatibleProvider.shouldEchoReasoningContent(
      conversation: conversation,
      settings: store.settings)
  }

  private static func shouldEchoReasoningContent(
    conversation: Conversation,
    settings: AppSettings
  ) -> Bool {
    OpenAICompatibleProvider.shouldEchoReasoningContent(
      conversation: conversation,
      settings: settings)
  }

  private static func updateLocalAssistantMessage(
    id: UUID,
    text: String,
    conversation: inout Conversation
  ) {
    guard let index = conversation.messages.firstIndex(where: { $0.id == id }) else {
      return
    }
    conversation.messages[index].text = AppRedaction.display(text)
  }

  private static func userVisibleResponseText(from text: String) -> String {
    let visible = MessageContentFilter.render(text).visibleText
    return visible.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : visible
  }

  private static func combinedAssistantText(baseline: String, turnText: String) -> String {
    baseline.isEmpty ? turnText : "\(baseline)\n\n\(turnText)"
  }

  @discardableResult
  private static func replaceFirstOccurrence(
    of target: String,
    in text: inout String,
    with replacement: String
  ) -> Bool {
    guard !target.isEmpty, let range = text.range(of: target) else {
      return false
    }
    text.replaceSubrange(range, with: replacement)
    return true
  }
}
