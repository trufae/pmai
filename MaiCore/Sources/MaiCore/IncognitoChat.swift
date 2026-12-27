/// Shared inference policy for chats whose host keeps the conversation in memory.
public enum IncognitoChat {
  @TaskLocal public static var active = false
  public static let instructions = "You are Mai, a concise conversational assistant."

  public static func supports(_ kind: ConfiguredProviderKind) -> Bool {
    // Agent backends can open and save their own conversations.
    [.hello, .openAI, .chatGPT, .apple, .mlx].contains(kind)
  }

  public static func agent(
    provider: ProviderID, model: String, instructions: String = IncognitoChat.instructions,
    stream: Bool = true, reasoningEffort: String? = nil, thinkingBudget: Int? = nil
  ) -> AgentDefinition {
    AgentDefinition(
      id: "incognito", displayName: "Incognito Chat", instructions: instructions,
      systemContext: false, provider: provider, model: model, stream: stream,
      toolChoice: .none, options: .init(reasoningEffort: reasoningEffort, thinkingBudget: thinkingBudget),
      toolCallingStrategy: .off, useToolProxy: false, context: .cache)
  }
}
