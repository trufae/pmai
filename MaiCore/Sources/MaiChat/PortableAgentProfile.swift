import Foundation
import MaiCore

/// A local preset that resolves named settings into a chat's own agent definition.
public struct PortableAgentProfile: Codable, Equatable, Identifiable, Sendable {
  public var id: UUID
  public var name: String
  public var providerID: String
  public var model: String
  public var promptID: UUID?
  public var toolNames: Set<String>
  public var mcpServerIDs: Set<String>

  public init(id: UUID = UUID(), name: String, providerID: String, model: String, promptID: UUID?,
    toolNames: Set<String>, mcpServerIDs: Set<String>
  ) {
    self.id = id
    self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    self.providerID = providerID
    self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
    self.promptID = promptID
    self.toolNames = toolNames
    self.mcpServerIDs = mcpServerIDs
  }

  func definition(prompt: SystemPrompt?) -> AgentDefinition {
    AgentDefinition(id: Self.prefix + id.uuidString, displayName: name, instructions: prompt?.text ?? "",
      systemPrompt: prompt?.name, provider: ProviderID(providerID), model: model, toolNames: toolNames,
      toolGroupNames: Set(mcpServerIDs.map { "mcp/" + $0 }),
      useToolProxy: false)
  }

  public static func owns(_ agent: AgentDefinition) -> Bool {
    id(of: agent) != nil
  }

  public static func id(of agent: AgentDefinition) -> UUID? {
    guard agent.id.hasPrefix(prefix) else { return nil }
    return UUID(uuidString: String(agent.id.dropFirst(prefix.count)))
  }

  private static let prefix = "pocketmai-agent-"
}
