import Foundation

extension AgentRuntime {
  func autoModelRoute(
    for request: AgentRequest,
    context: AgentEventContext, pid: AgentPID, budget: RunBudget,
    emit: @escaping AgentEventHandler
  ) async throws -> AutoModelRoute? {
    let settings = request.autoModelSettings ?? .init()
    let mode = request.autoModelMode ?? .off
    guard mode != .off,
      let current = providers[request.provider],
      !current.descriptor.capabilities.contains(.managedToolLoop)
    else { return nil }

    // Earlier media may still be in the provider context.
    let messages = AgentConversationContext.messages(from: request.messages)
    guard
      !messages.contains(where: { message in
        message.content.contains {
          switch $0 {
          case .image, .audio, .file, .resource: true
          default: false
          }
        }
      })
    else { return nil }

    let targets = settings.profiles
      .filter { AutoModelSettings.isProfileName($0.key) }
      .compactMapValues { autoModelTarget($0, for: request) }
    let firstForChat = mode == .first || (mode == .automatic && settings.mode == .first)
    if firstForChat,
      let selection = request.messages.last(where: { message in
        guard let selection = message.autoModelSelection else { return false }
        return selection.firstForChat != false && selection.matches(request)
      })?.autoModelSelection,
      selection.target == nil
        || targets.values.contains(where: { Self.autoModelSelector($0) == selection.target })
    {
      return AutoModelRoute(selection: selection, reason: "first-prompt choice")
    }
    guard let message = messages.last, message.role == .user, !message.text.isEmpty else {
      return nil
    }

    let currentSelector =
      "\(request.provider.rawValue)::\(resolvedModel(request.model, for: current))"
    func route(_ target: String?, reason: String, pin: Bool = false, usage: TokenUsage? = nil)
      -> AutoModelRoute
    {
      AutoModelRoute(
        selection: .init(
          request: request, target: target == currentSelector ? nil : target, firstForChat: pin),
        reason: reason, usage: usage)
    }
    guard targets.values.contains(where: { Self.autoModelSelector($0) != currentSelector }) else {
      return route(nil, reason: "no alternate profile configured")
    }
    let decision = (settings.decisionModel ?? settings[.fast]).flatMap {
      try? ModelSelection($0, currentProvider: request.provider)
    }
    guard let provider = providers[decision?.provider ?? request.provider],
      !provider.descriptor.capabilities.contains(.managedToolLoop),
      !provider.descriptor.capabilities.contains(.toolDecision)
    else { return route(nil, reason: "decision model unavailable") }

    await supervisor.note(pid, activity: "selecting model")
    let choices = targets.sorted { $0.key < $1.key }.map { name, target in
      "profile:\(name) = \(Self.autoModelSelector(target))"
    }.joined(separator: "\n")
    var instructions =
      AutoModelTask.instructions
      + "\nYou can also respond with exactly one profile label from this list when it fits the work better:\n"
      + choices
    if let prompt = settings.prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      instructions += "\nFollow these configured routing rules when choosing a label:\n" + prompt
    }
    let input = ProviderRequest(
      model: resolvedModel(decision?.model ?? request.model, for: provider),
      messages: [
        .system(instructions),
        .user(String(message.text.prefix(4_000))),
      ],
      toolChoice: .none, options: .init(maxOutputTokens: 32), stream: false)
    let call: ProviderCall
    do {
      call = try await complete(
        input, with: provider, retry: .none, budget: budget,
        context: context, pid: pid, retriesEmptyReply: false, purpose: "automodel",
        emit: emit, onEvent: { _ in })
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      try Task.checkCancellation()
      return route(nil, reason: "decision model failed")
    }
    let usage = call.usage(for: input)
    await budget.record(tokens: usage.totalTokens)
    await recordModelCall(call, provider: provider.descriptor.id, request: input)
    let label = call.response.message.text.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    if label.hasPrefix("profile:"),
      let named = targets[String(label.dropFirst("profile:".count))]
    {
      let target = try await autoModelCandidate(
        [named], for: request, messages: messages, preferLowerPrice: false)
      let name = label.dropFirst("profile:".count)
      return route(target, reason: "\(name) profile", pin: firstForChat, usage: usage)
    }
    guard let task = AutoModelTask(rawValue: label) else {
      return route(nil, reason: "invalid task classification", usage: usage)
    }

    let candidates: [ModelSelection]
    if task == .continuation {
      // The immediately preceding reply can reuse a model still in the configured pool.
      // Only reuse a route that is still in the configured pool.
      let reply = request.messages.last {
        $0.role == .assistant && !$0.isPartialReply && $0.toolCalls.isEmpty
          && $0.context?.excluded != true
      }
      candidates = targets.values.filter {
        reply?.autoModelSelection?.matches(request) == true
          && reply?.autoModelSelection?.target == Self.autoModelSelector($0)
      }
    } else {
      candidates = task.profiles.compactMap { targets[$0.rawValue] }
    }
    let target = try await autoModelCandidate(
      candidates, for: request, messages: messages, preferLowerPrice: task == .mechanical)
    var result = route(target, reason: task.reason, pin: firstForChat, usage: usage)
    result.classification = (message.id, task)
    return result
  }

  private func autoModelCandidate(
    _ candidates: [ModelSelection], for request: AgentRequest, messages: [AgentMessage],
    preferLowerPrice: Bool
  ) async throws -> String? {
    guard !candidates.isEmpty else { return nil }
    let inputTokens = AgentContextSize(messages: messages).estimatedTokens
    var best: (selector: String, price: ModelPricing?)?
    for target in candidates {
      let selector = Self.autoModelSelector(target)
      if selector == best?.selector { continue }
      let models = await autoModelCatalog(for: target.provider)
      try Task.checkCancellation()
      guard autoModelTarget(selector, for: request) != nil else { continue }
      let model = models.first { $0.id == target.model }
      if let window = model?.contextWindow, window > 0, inputTokens >= window { continue }
      if let previous = best {
        if let price = model?.pricing, let previousPrice = previous.price,
          price.isCheaperForAutoModel(than: previousPrice)
        {
          best = (selector, price)
        }
      } else {
        best = (selector, model?.pricing)
        if !preferLowerPrice || model?.pricing == nil { break }
      }
    }
    return best?.selector
  }

  func autoModelTarget(_ selector: String, for request: AgentRequest) -> ModelSelection? {
    guard let target = try? ModelSelection(selector, currentProvider: request.provider),
      let provider = providers[target.provider],
      !provider.descriptor.capabilities.contains(.managedToolLoop),
      !provider.descriptor.capabilities.contains(.toolDecision)
    else { return nil }
    if request.toolCallingStrategy == .native,
      !provider.descriptor.capabilities.contains(.nativeToolCalling)
    {
      return nil
    }
    if request.responseFormat != .text,
      !provider.descriptor.capabilities.contains(.structuredOutput)
    {
      return nil
    }
    return target
  }

  private static func autoModelSelector(_ target: ModelSelection) -> String {
    "\(target.provider.rawValue)::\(target.model)"
  }

  private func autoModelCatalog(for id: ProviderID) async -> [ModelDescriptor] {
    if let entry = autoModelCatalogs[id], entry.expiresAt > .now { return entry.models }
    let revision = providerRevisions[id]
    let discovery = RunBudget(limits: .init(maxSeconds: 2))
    let models = try? await withDeadline(discovery) { try await self.availableModels(provider: id) }
    guard !Task.isCancelled, providerRevisions[id] == revision else { return [] }
    let result = models ?? []
    autoModelCatalogs[id] = (.now + .seconds(result.isEmpty ? 60 : 900), result)
    return result
  }
}

extension ModelPricing {
  /// Only override profile order when the advertised rates are unambiguously
  /// lower. Input/output trade-offs depend on the unknown size of the reply.
  fileprivate func isCheaperForAutoModel(than other: ModelPricing) -> Bool {
    guard !hasTiers, !other.hasTiers,
      let inputPerMillion, let outputPerMillion,
      let otherInput = other.inputPerMillion, let otherOutput = other.outputPerMillion
    else { return false }
    let fee = request ?? 0
    let otherFee = other.request ?? 0
    return inputPerMillion <= otherInput && outputPerMillion <= otherOutput && fee <= otherFee
      && (inputPerMillion < otherInput || outputPerMillion < otherOutput || fee < otherFee)
  }
}
