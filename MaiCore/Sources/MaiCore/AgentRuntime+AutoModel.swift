import Foundation

extension AgentRuntime {
  func autoModelSelection(
    for request: AgentRequest, invocation: AutoModelInvocation?,
    context: AgentEventContext, pid: AgentPID, budget: RunBudget,
    emit: @escaping AgentEventHandler
  ) async throws -> (AutoModelSelection?, TokenUsage?) {
    let settings = request.autoModelSettings ?? .init()
    let mode = request.autoModelMode ?? (context.depth == 0 ? settings.mode : .off)
    guard invocation != nil || mode != .off,
      let current = providers[request.provider],
      !current.descriptor.capabilities.contains(.managedToolLoop)
    else { return (nil, nil) }

    // Route text prompts only. Earlier media may still be in the provider context.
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
    else { return (nil, nil) }
    if invocation == nil, mode == .first,
      let previous = request.messages.last(where: {
        $0.autoModelSelection?.matches(request) == true
      })?.autoModelSelection,
      previous.target == nil
        || previous.target.flatMap({ autoModelTarget($0, for: request) }) != nil
    {
      return (previous, nil)
    }
    guard let message = messages.last, message.role == .user, !message.text.isEmpty else {
      return (nil, nil)
    }
    if case .profile(let profile) = invocation {
      let target = settings[profile].flatMap { autoModelTarget($0, for: request) }
      if target == nil {
        await emit(
          .warning(context, "/AM: no available model for the \(profile.rawValue) profile."))
      }
      return (AutoModelSelection(request: request, target: target.map(Self.autoModelSelector)), nil)
    }

    let currentSelector =
      "\(request.provider.rawValue)::\(resolvedModel(request.model, for: current))"
    var offered: Set<String> = [currentSelector]
    var candidates: [AutoModelDecision.Candidate] = []
    func offer(_ selector: String, label: String) {
      guard let target = autoModelTarget(selector, for: request) else { return }
      let qualified = Self.autoModelSelector(target)
      if offered.insert(qualified).inserted {
        candidates.append(.init(selection: qualified, label: "\(label) · \(qualified)"))
      }
    }
    for profile in AutoModelProfile.allCases {
      if let target = settings[profile] { offer(target, label: profile.rawValue) }
    }
    if settings.profiles.isEmpty {
      let taskIDs = Set(AgentTask.allCases.compactMap { taskAgents[$0] })
      for agent in availableAgents(includingDisabled: false) where !taskIDs.contains(agent.id) {
        offer(
          "\(agent.provider.rawValue)::\(agent.model)", label: String(agent.description.prefix(160))
        )
        if candidates.count == 12 { break }
      }
    }
    let fallback = AutoModelSelection(request: request, target: nil)
    guard !candidates.isEmpty else { return (nil, nil) }
    let decision = (settings.decisionModel ?? settings[.fast]).flatMap {
      try? ModelSelection($0, currentProvider: request.provider)
    }
    guard let provider = providers[decision?.provider ?? request.provider],
      !provider.descriptor.capabilities.contains(.managedToolLoop),
      !provider.descriptor.capabilities.contains(.toolDecision)
    else { return (fallback, nil) }

    await supervisor.note(pid, activity: "selecting model")
    let providerIDs = Set(
      candidates.compactMap { autoModelTarget($0.selection, for: request)?.provider })
    let catalogs = await withTaskGroup(of: (ProviderID, [ModelDescriptor]).self) { group in
      for id in providerIDs {
        group.addTask { (id, await self.autoModelCatalog(for: id)) }
      }
      var catalogs: [ProviderID: [ModelDescriptor]] = [:]
      for await (id, models) in group { catalogs[id] = models }
      return catalogs
    }
    try Task.checkCancellation()
    let inputTokens = AgentContextSize(messages: messages).estimatedTokens
    candidates = candidates.compactMap { candidate in
      guard let target = autoModelTarget(candidate.selection, for: request) else { return nil }
      guard let model = catalogs[target.provider]?.first(where: { $0.id == target.model })
      else { return candidate }
      if let window = model.contextWindow, window > 0, inputTokens >= window { return nil }
      var candidate = candidate
      let info = model.featureLabels + [model.pricing?.label].compactMap { $0 }
      if !info.isEmpty { candidate.label += " (" + info.joined(separator: ", ") + ")" }
      return candidate
    }
    guard !candidates.isEmpty, await budget.exhausted() == nil else { return (fallback, nil) }

    let input = ProviderRequest(
      model: resolvedModel(decision?.model ?? request.model, for: provider),
      messages: [
        .system(AutoModelDecision.instructions),
        .user(AutoModelDecision.prompt(message.text, candidates: candidates)),
      ],
      toolChoice: .none, options: .init(maxOutputTokens: 32), stream: false)
    do {
      let call = try await complete(
        input, with: provider, retry: .none, budget: budget,
        context: context, pid: pid, retriesEmptyReply: false, purpose: "automodel",
        emit: emit, onEvent: { _ in })
      let usage = call.usage(for: input)
      await budget.record(tokens: usage.totalTokens)
      await recordModelCall(call, provider: provider.descriptor.id, request: input)
      let target = AutoModelDecision.selection(call.response.message.text, candidates: candidates)
      return (AutoModelSelection(request: request, target: target), usage)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      try Task.checkCancellation()
      return (fallback, nil)
    }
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
