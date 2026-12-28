import MaiCore

/// Installs ordinary, editable presets without inheriting the main agent's
/// write tools, MCP permissions, skills, or delegation settings.
public enum MaiAgentPresets {
  private static let originalPlanningTools = Set(
    MaiFileWorkspaceTool.Operation.allCases.filter { !$0.changesFiles }.map(\.rawValue)
      + [MaiTodoTools.listName, MaiTodoTools.addName])
  private static let researchTools = Set(MaiGitHubTool.definitions.filter(\.annotations.readOnly).map(\.name))
    .union([MaiWebFetchTool.name, MaiWebSearchTool.name, MaiGitDiffTool.name])
  private static let planningExposedTools = ToolProxy.defaultExposedNames.union([
    MaiWebFetchTool.name, MaiGitHubTool.prName, MaiGitHubTool.prDiffName, MaiGitDiffTool.name,
  ])

  @discardableResult
  public static func install(
    in configuration: inout MaiConfiguration, using fallback: AgentDefinition? = nil
  ) -> [String] {
    guard let source = configuration.agents.first(where: { $0.id == "main" })
      ?? fallback
      ?? configuration.agents.first(where: { $0.id == configuration.defaultAgent })
      ?? configuration.agents.first,
      !source.provider.rawValue.isEmpty
    else { return [] }
    let planner = AgentDefinition(
      id: "plan",
      description: "Explores options, resolves questions, and prepares a plan for an implementation agent.",
      instructions: SystemPrompt.planningInstructions,
      systemPrompt: "plan",
      provider: source.provider,
      model: source.model,
      toolNames: originalPlanningTools.union(researchTools).union([AskUserTool.name]),
      stream: source.stream,
      options: GenerationOptions(reasoningEffort: ReasoningEffort.medium.rawValue),
      proxyExposedTools: planningExposedTools,
      toolPolicy: .init(groups: ["mcp": .disabled], localOnly: true))
    let bare = AgentDefinition(
      id: "bare",
      description: "Chats without tools or added system context, starting with an empty system prompt.",
      instructions: "",
      systemPrompt: "bare",
      systemContext: false,
      provider: source.provider,
      model: source.model,
      stream: source.stream,
      toolCallingStrategy: .off,
      useToolProxy: false,
      toolPolicy: .init(automatic: false, groups: ["mcp": .disabled], localOnly: true),
      autocompact: .init(tokens: 0))
    let previousDefault = configuration.defaultAgent
    var changed = Set<String>()
    if let index = configuration.agents.firstIndex(where: { $0.id == planner.id }) {
      if configuration.agents[index].toolNames == originalPlanningTools,
        configuration.agents[index].toolGroupNames.isEmpty
      {
        configuration.agents[index].toolNames.formUnion(researchTools)
        if configuration.agents[index].proxyExposedTools == nil {
          configuration.agents[index].proxyExposedTools = planningExposedTools
        }
        changed.insert(planner.id)
      }
      if configuration.agents[index].systemPrompt == planner.id,
        configuration.prompts?.system[planner.id] == SystemPrompt.previousPlanningInstructions
      {
        changed.formUnion(configuration.setSystemPrompt(planner.id, text: planner.instructions))
      }
    }
    for agent in [planner, bare] {
      // Retained prompts prevent deleted presets from being recreated.
      guard !configuration.agents.contains(where: { $0.id == agent.id }),
        configuration.prompts?.system[agent.id] == nil
      else { continue }
      configuration.upsertAgent(agent)
      changed.insert(agent.id)
    }
    configuration.defaultAgent = previousDefault
    return changed.sorted()
  }
}
