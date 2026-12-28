import Foundation

extension AgentRuntime {
  private func invalidateToolCatalog() {
    cachedToolDefinitions = nil
    cachedToolGroups = nil
    cachedToolModes = nil
  }
  public static let agentStartToolName = AgentProcessTools.startToolName
  public static let agentStatusToolName = AgentProcessTools.statusToolName
  public static let agentMessageToolName = AgentProcessTools.messageToolName
  public static let agentResultToolName = AgentProcessTools.resultToolName
  public static let agentPauseToolName = AgentProcessTools.pauseToolName
  public static let agentResumeToolName = AgentProcessTools.resumeToolName
  public static let agentStopToolName = AgentProcessTools.stopToolName
  public static let agentToolNames: Set<String> = AgentProcessTools.toolNames
  public static let agentToolGroup = ToolGroupDefinition(
    id: "agents",
    sourceID: "runtime",
    displayName: "Agents",
    description:
      "Use \(agentStartToolName) to split work into focused subtasks with separate contexts. "
      + "Independent subagents can run in parallel, and each can delegate further when allowed. "
      + "\(agentStatusToolName) shows progress in the subagent tree. "
      + "\(agentMessageToolName) sends follow-ups to live jobs. "
      + "\(agentResultToolName) collects a background result. "
      + "\(agentPauseToolName) and \(agentResumeToolName) hold and release a subtree. "
      + "\(agentStopToolName) cancels a subagent and its descendants.",
    toolNames: agentToolNames)

  /// The groups of the tools MaiCore itself provides, cut to the ones a host
  /// has registered: `agents`, `chats`, `todo`, `context`, and `skills`. A
  /// host's catalog starts with these; whatever else the runtime holds is
  /// grouped by its name prefix.
  public static func builtInToolGroups(for tools: [ToolDefinition]) -> [ToolGroupDefinition] {
    let names = Set(tools.map(\.name))
    var groups = [agentToolGroup]
    for group in [MaiMemoryTools.group, MaiTodoTools.group, MaiContextTools.group] {
      var group = group
      group.toolNames = group.toolNames.intersection(names)
      if !group.toolNames.isEmpty { groups.append(group) }
    }
    let skills = names.filter(MaiSkillTools.isSkillTool)
    if !skills.isEmpty { groups.append(MaiSkillTools.group(toolNames: skills)) }
    return groups
  }
  /// Older start calls accepted for compatibility.
  public static let subagentToolName = AgentProcessTools.legacySpawnToolName
  public static let agentLaunchToolName = AgentProcessTools.legacyLaunchToolName

  struct RegisteredMCP: Sendable {
    var source: any MCPToolSource
    var toolNames: Set<String>
    var networkRequirement: ToolNetworkRequirement
  }

  /// Adds any provider implementation to the runtime by its descriptor ID.
  public func register(
    _ provider: any ChatProvider,
    replacingExisting: Bool = false
  ) throws {
    let descriptor = provider.descriptor
    let rawID = descriptor.id.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !rawID.isEmpty else { throw AgentRuntimeError.invalidProviderID }
    guard replacingExisting || providers[descriptor.id] == nil else {
      throw AgentRuntimeError.providerAlreadyRegistered(descriptor.id)
    }
    providers[descriptor.id] = provider
    providerRevisions[descriptor.id] = UUID()
    contextWindows[descriptor.id] = nil
    catalogContextWindows[descriptor.id] = nil
    autoModelCatalogs[descriptor.id] = nil
    cachedToolModes = nil
  }

  /// Forgets a connection. Calls already in flight keep their existing instance.
  @discardableResult
  public func unregister(providerID: ProviderID) -> Bool {
    cachedToolModes = nil
    contextWindows[providerID] = nil
    catalogContextWindows[providerID] = nil
    autoModelCatalogs[providerID] = nil
    providerRevisions[providerID] = nil
    return providers.removeValue(forKey: providerID) != nil
  }

  /// Calls already in flight finish with their existing connection; subsequent
  /// calls and live agent references use the renamed provider.
  public func renameProvider(_ id: ProviderID, to provider: any ChatProvider) throws {
    guard providers[id] != nil else { throw AgentRuntimeError.providerNotRegistered(id) }
    let newID = provider.descriptor.id
    guard newID != id else { return }
    try register(provider)
    providers.removeValue(forKey: id)
    contextWindows[id] = nil
    catalogContextWindows[id] = nil
    autoModelCatalogs[id] = nil
    providerRevisions[id] = nil
    for key in Array(agents.keys) where agents[key]?.provider == id {
      agents[key]?.provider = newID
    }
    for pid in Array(liveRequests.keys) where liveRequests[pid]?.provider == id {
      liveRequests[pid]?.provider = newID
    }
    for pid in Array(pendingReconfigurations.keys)
    where pendingReconfigurations[pid]?.provider == id {
      pendingReconfigurations[pid]?.provider = newID
    }
  }

  /// Register a catalog in one actor hop while retaining single-tool validation.
  public func register(tools: [any AgentTool], replacingExisting: Bool = false) throws {
    for tool in tools { try register(tool: tool, replacingExisting: replacingExisting) }
  }

  public func register(
    tool: any AgentTool,
    replacingExisting: Bool = false
  ) throws {
    let name = tool.definition.name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { throw AgentToolError.invalidName }
    guard !AgentProcessTools.reservedToolNames.contains(name), name != Self.goalReviewName else {
      throw AgentRuntimeError.reservedToolName(name)
    }
    guard replacingExisting || tools[name] == nil else {
      throw AgentToolError.duplicateName(name)
    }
    if let owner = mcpToolOwners.removeValue(forKey: name) {
      registeredMCPs[owner]?.toolNames.remove(name)
    }
    tools[name] = tool
    invalidateToolCatalog()
  }

  @discardableResult
  public func register(
    mcp source: any MCPToolSource,
    replacingExistingTools: Bool = false
  ) async throws -> MCPServerCatalog {
    guard internetAccess.allows(source) else { throw InternetAccessError.offline }
    let catalog = try await source.connect()
    let agentTools = try await source.agentTools()
    // Discovery may suspend. Validate against the registry after it returns,
    // then commit the entire catalog without another suspension point.
    var names = Set<String>()
    for tool in agentTools {
      let name = tool.definition.name
      guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw AgentToolError.invalidName
      }
      guard name != Self.goalReviewName, !AgentProcessTools.reservedToolNames.contains(name)
      else { throw AgentRuntimeError.reservedToolName(name) }
      guard names.insert(name).inserted,
        replacingExistingTools || tools[name] == nil || mcpToolOwners[name] == catalog.serverID
      else { throw AgentToolError.duplicateName(name) }
    }
    if let previous = registeredMCPs[catalog.serverID] {
      for name in previous.toolNames where mcpToolOwners[name] == catalog.serverID {
        tools[name] = nil
        mcpToolOwners[name] = nil
      }
    }
    for tool in agentTools {
      let name = tool.definition.name
      if let owner = mcpToolOwners[name] { registeredMCPs[owner]?.toolNames.remove(name) }
      tools[name] = tool
      mcpToolOwners[name] = catalog.serverID
    }
    registeredMCPs[catalog.serverID] = RegisteredMCP(
      source: source,
      toolNames: names,
      networkRequirement: source.requiresInternet ? .internet : .offline)
    invalidateToolCatalog()
    return catalog
  }

  /// Forgets a tool registered directly, so it is no longer offered or run.
  /// Tools that came with an MCP server leave with `unregisterMCP` instead.
  @discardableResult
  public func unregister(toolNamed name: String) -> Bool {
    if let owner = mcpToolOwners.removeValue(forKey: name) {
      registeredMCPs[owner]?.toolNames.remove(name)
    }
    invalidateToolCatalog()
    return tools.removeValue(forKey: name) != nil
  }

  /// Disconnects an MCP source and removes the tools discovered from it.
  @discardableResult
  public func unregisterMCP(serverID: String) async -> Set<String> {
    guard let registration = registeredMCPs.removeValue(forKey: serverID) else { return [] }
    invalidateToolCatalog()
    for name in registration.toolNames where mcpToolOwners[name] == serverID {
      tools[name] = nil
      mcpToolOwners[name] = nil
    }
    await registration.source.close()
    return registration.toolNames
  }

  public func availableProviders() -> [ProviderDescriptor] {
    providers.values.map(\.descriptor).sorted {
      $0.id.rawValue.localizedStandardCompare($1.id.rawValue) == .orderedAscending
    }
  }

  public func registeredProvider(_ id: ProviderID) -> (any ChatProvider)? { providers[id] }

  public func availableModels(provider id: ProviderID) async throws -> [ModelDescriptor] {
    guard let provider = providers[id] else {
      throw AgentRuntimeError.providerNotRegistered(id)
    }
    let revision = providerRevisions[id]
    let models = try await provider.availableModels().sorted {
      $0.id.localizedStandardCompare($1.id) == .orderedAscending
    }
    // Discovery can finish after the connection was replaced during this await.
    if providerRevisions[id] == revision {
      if autoModelCatalogs[id] != nil {
        autoModelCatalogs[id] = (ContinuousClock.now + .seconds(900), models)
      }
      catalogContextWindows[id] = Dictionary(
        models.compactMap { model in
          model.contextWindow.flatMap { $0 > 0 ? (model.id, $0) : nil }
        }, uniquingKeysWith: min)
    }
    return models
  }

  public func availableTools() -> [ToolDefinition] {
    if let cachedToolDefinitions { return cachedToolDefinitions }
    let definitions = tools.values.map(\.definition).sorted {
      $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
    cachedToolDefinitions = definitions
    return definitions
  }

  /// Install plugin-defined memberships; inferred and MCP groups are kept
  /// current by the runtime. Replacing this list also drops stale memberships.
  public func configureToolGroups(_ groups: [ToolGroupDefinition]) {
    configuredToolGroups = groups
    cachedToolGroups = nil
    cachedToolModes = nil
  }

  public func availableToolGroups() -> [ToolGroupDefinition] {
    if let cachedToolGroups { return cachedToolGroups }
    let definitions = availableTools()
    let mcpGroups = registeredMCPs.map { id, registration in
      ToolGroupDefinition(
        id: id, sourceID: "mcp", displayName: "MCP " + id,
        description: "Tools supplied by MCP server " + id + ".",
        toolNames: registration.toolNames,
        networkRequirement: registration.networkRequirement)
    }.sorted { $0.catalogID < $1.catalogID }
    let known = Self.builtInToolGroups(for: definitions) + configuredToolGroups + mcpGroups
    let catalog = ToolGroupDefinition.catalog(known: known, tools: definitions)
    cachedToolGroups = catalog
    return catalog
  }

  public func configureToolUsage(_ store: AgentToolUsageStore) async {
    toolUsageStore = store
    toolUsage = await store.usage
  }

  public func toolUsageSnapshot() -> AgentToolUsage { toolUsage }

  public func flushToolUsage() async { await toolUsageStore?.flush() }

  func recordToolUse(_ name: String) async {
    if let toolUsageStore {
      toolUsage = await toolUsageStore.record(name)
    } else {
      toolUsage.record(name)
    }
  }

  private func toolModes(for request: AgentRequest, pid: AgentPID? = nil) -> [String: AgentToolMode] {
    let usage = pid.flatMap { taskExposure[$0] } ?? toolUsage
    var key = request
    key.messages = []
    key.sessionID = nil
    key.ignoredQueuedMessageIDs = []
    if let cached = cachedToolModes, cached.request == key,
      cached.internet == internetAccess, cached.recent == usage.recent { return cached.modes }
    let groups = availableToolGroups()
    let names = Set(tools.keys).union(Self.agentToolNames)
    var enabled = AgentProcessTools.updatedNames(request.toolNames)
    if request.toolGroupNames == nil { enabled.formUnion(Self.agentToolNames) }
    for group in groups
    where group.sourceID == "mcp"
      || request.toolGroupNames?.contains(group.id) == true
      || request.toolGroupNames?.contains(group.catalogID) == true
    { enabled.formUnion(group.toolNames) }
    // Small on-device models cannot afford the hybrid catalog's file/shell schemas.
    // Keep explicit exposure settings and per-tool overrides authoritative.
    let compactCatalog = providers[request.provider]?.descriptor.capabilities.contains(.compactToolCatalog) == true
    let exposed = request.proxyExposedTools ?? (compactCatalog && request.useToolProxy ? [] : nil)
    var result = request.toolPolicy.modes(
      for: names, in: groups, enabledNames: enabled, useToolProxy: request.useToolProxy,
      exposedTools: exposed, usage: usage)
    if let scope = request.restrictedToolNames {
      for name in names where !scope.contains(name) { result[name] = .disabled }
    }
    result = internetAccess.restricting(result, tools: availableTools(), groups: groups)
    // A host tool is for a deliberate ask (`runTool`), never for the model's
    // own catalog: `/status` already answers the person without a turn.
    for (name, tool) in tools where tool.isHostTool { result[name] = .hidden }
    cachedToolModes = (key, internetAccess, usage.recent, result)
    return result
  }

  func exposedTools(
    in definitions: [ToolDefinition], request: AgentRequest, pid: AgentPID? = nil
  ) -> Set<String> {
    let modes = toolModes(for: request, pid: pid)
    return Set(definitions.filter { modes[$0.name] == .direct }.map(\.name))
  }

  func hiddenTools(for request: AgentRequest) -> Set<String> {
    Set(toolModes(for: request).compactMap { $0.value == .hidden ? $0.key : nil })
  }

  func listedDefinitions(
    in definitions: [ToolDefinition], request: AgentRequest
  ) -> [ToolDefinition] {
    let hidden = hiddenTools(for: request)
    return definitions.filter { !hidden.contains($0.name) }
  }

  // Explicit lists saved before subagent_message still enable delegation.
  private static let originalAgentTools: Set<String> = [
    agentStartToolName, agentStatusToolName, agentResultToolName, agentStopToolName,
  ]

  static func configuredAgentTools(for request: AgentRequest) -> Set<String> {
    if request.toolGroupNames?.contains(agentToolGroup.id) == true
      || request.toolGroupNames?.contains(agentToolGroup.catalogID) == true {
      return agentToolNames
    }
    let names = AgentProcessTools.updatedNames(request.toolNames)
    guard originalAgentTools.isSubset(of: names) else { return [] }
    return names.intersection(agentToolNames)
  }

  static func canDeriveWorker(for request: AgentRequest) -> Bool {
    let enabled = request.toolDelegation.delegatesTools || !configuredAgentTools(for: request).isEmpty
    return request.toolPolicy.mode(
      for: agentStartToolName, in: [agentToolGroup], enabled: enabled,
      useToolProxy: request.useToolProxy, exposedTools: request.proxyExposedTools) != .disabled
  }

  /// Hide start at the depth limit, but keep tools for existing children.
  func visibleDefinitions(
    for request: AgentRequest,
    depth: Int = 0
  ) throws -> [ToolDefinition] {
    guard toolsEnabled, request.toolCallingStrategy != .off else { return [] }
    for name in request.subagentNames where agents[name] == nil {
      throw AgentRuntimeError.agentNotRegistered(name)
    }
    // A disabled definition stays registered so a host can list it, but it is
    // never offered as a subagent.
    let offeredAgents = request.subagentNames.filter { agents[$0]?.isEnabled == true }
    // What an agent may call is its definition's allow-list, wherever it sits
    // in the tree. Delegation adds a way to hand work to a child that has the
    // same tools; it never takes the tools away. It only takes effect where
    // children are actually permitted.
    let delegating = Self.canDeriveWorker(for: request)
    var definitions: [ToolDefinition] = []
    let modes = toolModes(for: request)
    for name in tools.keys.sorted() where modes[name] != .disabled {
      if depth > 0 && tools[name] is AskUserTool { continue }
      if let tool = tools[name] {
        if request.options.indexedSources == true && tool.definition == MaiContextTools.recallDefinition {
          definitions.append(MaiContextTools.indexedRecallDefinition)
        } else {
          definitions.append(tool.definition)
        }
      }
    }
    // Raw AgentRequest callers predate tool groups, so nil preserves their
    // behavior. Hosts pass the profile's groups and make this a real per-agent
    // permission; accepting the full name set also honors hand-written files.
    let configured = Self.configuredAgentTools(for: request)
    let implicit = request.toolGroupNames == nil && configured.isEmpty
    func enabled(_ name: String) -> Bool {
      request.toolPolicy.mode(
        for: name, in: [Self.agentToolGroup], enabled: implicit || configured.contains(name),
        useToolProxy: request.useToolProxy, exposedTools: request.proxyExposedTools) != .disabled
    }
    let agentToolsEnabled = Self.agentToolNames.contains(where: enabled)
    if agentToolsEnabled, delegating || !offeredAgents.isEmpty {
      let canStart =
        request.limits.maxSubagents > 0
        && depth < request.limits.maxSubagentDepth
        && (delegating || !offeredAgents.isEmpty)
      definitions.append(
        contentsOf:
          agentToolDefinitions(allowedAgentNames: offeredAgents, delegating: delegating)
          .filter { canStart || $0.name != Self.agentStartToolName })
    }
    return definitions.filter { definition in
      (request.restrictedToolNames?.contains(definition.name) ?? true)
        && (!Self.agentToolNames.contains(definition.name) || enabled(definition.name))
    }
  }

  private func agentToolDefinitions(
    allowedAgentNames: Set<String>,
    delegating: Bool
  ) -> [ToolDefinition] {
    let offered = allowedAgentNames.map { name -> AgentProcessTools.OfferedAgent in
      guard let agent = agents[name] else { return AgentProcessTools.OfferedAgent(id: name) }
      let purpose =
        agent.description.isEmpty
        ? (agent.displayName == name ? "" : agent.displayName) : agent.description
      return AgentProcessTools.OfferedAgent(id: name, purpose: purpose)
    }
    return AgentProcessTools.definitions(
      offering: offered, delegating: delegating, planFirst: plansBeforeDelegating, strategy: subagentStrategy)
  }
}
