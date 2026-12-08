import MaiCore

public enum RemoteWorkspaceAgent: Identifiable, Sendable {
  case pmai(AgentProcessRecord)
  case openCode(OpenCodeChildSession)

  public var id: String {
    switch self {
    case .pmai(let record): record.id.uuidString
    case .openCode(let info): info.id
    }
  }

  public var name: String {
    switch self {
    case .pmai(let record): record.displayName
    case .openCode(let info): info.title
    }
  }

  public var detail: String? {
    switch self {
    case .pmai(let record): record.task.isEmpty ? record.pid.description : record.task
    case .openCode(let info): info.agent
    }
  }

  public var state: AgentProcessState? {
    switch self {
    case .pmai(let record): record.state
    case .openCode(let info): info.state
    }
  }

  public var nesting: Int {
    if case .pmai(let record) = self { return max(0, min(record.depth - 1, 4)) }
    return 0
  }
}

extension RemoteSessionClient {
  public func workspaceAgentsSupported() async -> Bool {
    if let acp = self as? ACPClient { return await acp.agentManagementSupported() }
    return self is OpenCodeClient
  }

  public func workspaceAgents() async throws -> [RemoteWorkspaceAgent] {
    if let acp = self as? ACPClient { return try await acp.sessionAgents().map(RemoteWorkspaceAgent.pmai) }
    if let openCode = self as? OpenCodeClient {
      return try await openCode.childSessions().map(RemoteWorkspaceAgent.openCode)
    }
    return []
  }

  public func workspaceAgentTranscript(_ agent: RemoteWorkspaceAgent) async throws -> [ACPConversationMessage] {
    switch agent {
    case .pmai(let record):
      return await Task.detached(priority: .userInitiated) { ACPConversationTranscript.saved(record.messages) }.value
    case .openCode(let info):
      guard let openCode = self as? OpenCodeClient else { throw JSONRPCTransportError.closed }
      return try await openCode.childTranscript(info.id)
    }
  }
}
