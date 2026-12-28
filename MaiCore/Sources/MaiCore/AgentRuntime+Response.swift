import Foundation

extension AgentRuntime {
  func interpretResponse(
    _ call: ProviderCall, turn: ModelTurn, state: inout RunState
  ) async throws -> (response: ProviderResponse, inlineSummary: String?)? {
    var providerResponse = call.response
    if !turn.toolPurposeNames.isEmpty {
      providerResponse.message.content = providerResponse.message.content.map { part in
        guard case .toolCall(var call) = part, turn.toolPurposeNames.contains(call.name),
          var arguments = call.arguments.objectValue
        else { return part }
        call.purpose = ToolCallPurpose.take(from: &arguments) ?? call.purpose
        call.arguments = .object(arguments)
        return .toolCall(call)
      }
    }
    var inlineSummary: String?
    if turn.requestsInlineSummary {
      inlineSummary = AgentInlineSummary.extract(from: &providerResponse.message)
    }
    let managesToolLoop = turn.provider.descriptor.capabilities.contains(.managedToolLoop)
    if state.request.toolCallingStrategy == .off {
      providerResponse.message.content.removeAll {
        if case .toolCall = $0 { return true }
        return false
      }
      if providerResponse.stopReason == .toolCall { providerResponse.stopReason = .stop }
    }
    try Task.checkCancellation()
    if state.request.context == .tools, !turn.selectingTools { state.toolContext.didRead(state.workingMessages) }
    let stats = await recordModelCall(
      call, provider: turn.provider.descriptor.id, request: turn.request,
      userMessages: state.modelTurns == 1 ? state.request.messages : nil,
      prefixComparison: state.prefixComparison)
    if state.modelStats == nil {
      state.modelStats = stats
    } else {
      state.modelStats?.merge(stats)
    }
    let usage = call.usage(for: turn.request)
    state.modelInputTokens = providerResponse.usage?.inputTokens
    if let reported = providerResponse.usage, !reported.isEstimated, reported.inputTokens > 0,
      !managesToolLoop, !turn.deciding
    {
      state.contextCalibration = ContextCalibration(provider: turn.provider.descriptor.id,
        request: turn.request, estimated: turn.requestSize.tokens, observed: reported.inputTokens)
    }
    if var usage = providerResponse.contextUsage {
      if !managesToolLoop {
        usage.windowTokens = ContextUsage.effectiveWindow(
          usage.windowTokens, turn.request.options.contextWindowTokens, state.contextWindowTokens)
      }
      state.contextUsage = usage
      state.contextUsageTranscriptCount = state.transcript.count + 1
    }
    state.totalUsage = state.totalUsage.merging(usage)
    // Reduced context usage does not describe the full saved transcript.
    state.lastUsage =
      state.request.context.usesWorkingContext || state.request.context == .tools || turn.selectingTools
      ? nil : providerResponse.usage
    state.lastUsageMessageCount = state.workingMessages.count + 1
    await supervisor.note(state.pid, usage: state.totalUsage.merging(await state.budget.auxiliaryUsage))
    await state.budget.record(tokens: usage.totalTokens)

    if turn.deciding {
      guard let decision = providerResponse.toolDecision else {
        throw AgentRuntimeError.systemOneConfiguration("System One returned no tool decision.")
      }
      switch decision {
      case .none: break
      case .tool(let name) where turn.definitions.contains(where: { $0.name == name }): break
      default:
        throw AgentRuntimeError.systemOneConfiguration("System One returned an unavailable tool.")
      }
      state.pendingDecision = decision
      state.pendingEffort = turn.request.selectsEffort == true ? providerResponse.selectedEffort : nil
      return nil
    }

    if !managesToolLoop, !turn.definitions.isEmpty, !turn.toolBudgetExhausted,
      providerResponse.message.toolCalls.isEmpty
    {
      let feedback: String?
      if providerResponse.stopReason == .length,
        providerResponse.message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        feedback = AgentToolLoopPolicy.truncatedToolCallFeedback
      } else if turn.textToolMode == nil {
        feedback = AgentToolLoopPolicy.nativeToolCallRepairFeedback(
          response: providerResponse.message.text)
      } else {
        feedback = nil
      }
      if var feedback {
        if state.request.usesToolProxy { feedback += "\n" + ToolProxy.repairHint }
        state.recordRepair(feedback)
        await supervisor.note(state.pid, transcript: state.transcript)
        return nil
      }
    }

    // A server such as Ollama parses the model's own function-call syntax
    // into native tool calls even when the request offered no tools. Those
    // calls are as good as a text block and run below; reading only the text
    // would mistake the turn for one without a call and repeat the repair
    // feedback until the turn limit.
    // The text protocols offer a `respond` pseudo-tool; a server may hand it
    // back as a native call. It is the final answer, not a host tool.
    if turn.textToolMode != nil, providerResponse.message.toolCalls.count == 1,
      let respond = providerResponse.message.toolCalls.first,
      respond.name == AgentToolLoopPolicy.responseToolName
    {
      let content = respond.arguments.objectValue?["content"]?.coercedStringValue ?? ""
      let completion = providerResponse.message.storedCompletion
      providerResponse.message = .assistant(content)
      providerResponse.message.storedCompletion = completion
      providerResponse.stopReason = .stop
      if turn.requestsInlineSummary {
        inlineSummary = AgentInlineSummary.extract(from: &providerResponse.message)
      }
      if !content.isEmpty && !turn.selectingTools && !turn.requestsInlineSummary {
        await state.emit(.provider(state.context, .textDelta(content)))
      }
    }
    // Some native endpoints leave valid LFM calls in content. Route these
    // through the same validation, approval and execution as native calls.
    let hasLFMEnvelope = LFMToolCallParser.hasEnvelope(
      in: MessageContentFilter.removingReasoningSections(from: providerResponse.message.text))
    if !managesToolLoop, turn.textToolMode != nil || hasLFMEnvelope, !turn.toolBudgetExhausted,
      !turn.definitions.isEmpty,
      providerResponse.message.toolCalls.isEmpty
    {
      let decision = AgentToolLoopPolicy.evaluate(
        response: providerResponse.message.text,
        tools: turn.definitions,
        mode: turn.textToolMode ?? .native,
        hasToolResults: state.toolCalls > 0,
        remainingToolCalls: state.request.limits.remainingToolCalls(used: state.toolCalls),
        toolPurposeNames: turn.toolPurposeNames)
      switch decision {
      case .final(let text):
        if text != providerResponse.message.text {
          providerResponse.message = replacingText(in: providerResponse.message, with: text)
          if turn.requestsInlineSummary {
            inlineSummary = AgentInlineSummary.extract(from: &providerResponse.message) ?? inlineSummary
          }
        }
        if !text.isEmpty && !turn.selectingTools && !turn.requestsInlineSummary {
          await state.emit(.provider(state.context, .textDelta(text)))
        }
      case .repair(let feedback):
        state.recordRepair(feedback)
        await supervisor.note(state.pid, transcript: state.transcript)
        return nil
      case .execute(let parsedCalls):
        let calls = parsedCalls.map(toolCall)
        providerResponse.message.content =
          providerResponse.message.content.filter {
            if case .reasoning = $0 { return true }
            return false
          } + calls.map(ContentPart.toolCall)
        providerResponse.stopReason = .toolCall
        for (index, call) in calls.enumerated() {
          await state.emit(
            .provider(
              state.context,
              .toolCallDelta(
                ToolCallDelta(
                  index: index,
                  id: call.id,
                  name: call.name,
                  argumentsFragment: call.arguments.compactJSONString))))
        }
      }
    }
    state.consecutiveRepairs = 0
    if turn.selectingTools && providerResponse.message.toolCalls.isEmpty {
      // The specialist's stop decision hands the tool results to the primary
      // model. Its draft is not promoted to a user-visible final answer.
      state.usingPrimary = true
      return nil
    }
    if turn.requestsInlineSummary {
      let text = AgentInlineSummary.textParts(in: providerResponse.message).joined(separator: "\n")
      if !text.isEmpty { await state.emit(.provider(state.context, .textDelta(text))) }
      if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !providerResponse.message.toolCalls.isEmpty
        || (providerResponse.stopReason != .stop && providerResponse.stopReason != .unknown)
        || call.response.stopReason == .length || call.response.stopReason == .contentFilter
        || call.response.stopReason == .cancelled
      {
        inlineSummary = nil
      }
    }
    state.transcript.append(providerResponse.message)
    await supervisor.note(
      state.pid, transcript: state.transcript,
      contextSize: state.contextSize)
    return (providerResponse, inlineSummary)
  }

  private func toolCall(_ call: ParsedToolCall) -> ToolCall {
    return ToolCall(
      id: call.toolCallID ?? "text_\(UUID().uuidString)",
      name: call.name,
      arguments: .object(call.argumentValues), purpose: call.purpose)
  }

  private func replacingText(in message: AgentMessage, with text: String) -> AgentMessage {
    var message = message
    message.content.removeAll {
      if case .text = $0 { return true }
      if case .toolCall = $0 { return true }
      return false
    }
    if !text.isEmpty { message.content.append(.text(text)) }
    return message
  }
}
