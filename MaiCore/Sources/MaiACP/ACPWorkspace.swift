import Foundation
import MaiCore

/// Host navigation data, independent of the agent runtime and of any UI.
public struct ACPWorkspaceFolder: Codable, Identifiable, Equatable, Sendable {
  public var id: String { cwd }
  public var cwd: String
  public var name: String
  public var icon: String?
  public var tint: String?
  public var updatedAt: Date?

  public init(
    cwd: String, name: String, icon: String? = nil, tint: String? = nil, updatedAt: Date? = nil
  ) {
    self.cwd = cwd
    self.name = name
    self.icon = icon
    self.tint = tint
    self.updatedAt = updatedAt
  }

  public static func displayName(for cwd: String, name: String? = nil) -> String {
    if let name = AgentTooling.firstNonEmpty(name) { return name }
    let path = RemoteWorkspacePath.resolve(cwd, relativeTo: cwd) ?? cwd
    return AgentTooling.firstNonEmpty(path.split(separator: "/").last.map(String.init), path)
      ?? "Folder"
  }

  var json: JSONValue {
    var fields: [String: JSONValue] = ["cwd": .string(cwd), "name": .string(name)]
    if let icon { fields["icon"] = .string(icon) }
    if let tint { fields["tint"] = .string(tint) }
    if let updatedAt { fields["updatedAt"] = .string(updatedAt.ISO8601Format()) }
    return .object(fields)
  }
}

public struct ACPSessionInfo: Codable, Identifiable, Equatable, Sendable {
  public var id: String { sessionID }
  public var sessionID: String
  public var cwd: String
  public var title: String
  public var updatedAt: Date?
  public var isPinned: Bool?
  public var isArchived: Bool?
  public var fork: AgentChatFork?

  public init(sessionID: String, cwd: String, title: String, updatedAt: Date? = nil,
    isPinned: Bool? = nil, isArchived: Bool? = nil, fork: AgentChatFork? = nil) {
    self.sessionID = sessionID
    self.cwd = cwd
    self.title = title
    self.updatedAt = updatedAt
    self.isPinned = isPinned
    self.isArchived = isArchived
    self.fork = fork
  }

  var json: JSONValue {
    var fields: [String: JSONValue] = [
      "sessionId": .string(sessionID), "cwd": .string(cwd), "title": .string(title),
    ]
    if let updatedAt {
      fields["updatedAt"] = .string(updatedAt.ISO8601Format())
    }
    if let isPinned { fields["isPinned"] = .bool(isPinned) }
    if let isArchived { fields["isArchived"] = .bool(isArchived) }
    if let fork {
      fields["fork"] = .object(["parentID": .string(fork.parentID.uuidString), "rootID": .string(fork.rootID.uuidString)])
    }
    return .object(fields)
  }
}

public struct ACPWorkspaceSnapshot: Codable, Equatable, Sendable {
  public var folders: [ACPWorkspaceFolder]
  public var sessions: [ACPSessionInfo]
  public var canManageSessions: Bool?
  public var canOrganizeSessions: Bool?
  public var canMoveSessions: Bool?

  public init(folders: [ACPWorkspaceFolder] = [], sessions: [ACPSessionInfo] = []) {
    self.folders = folders
    self.sessions = sessions
  }
}

public enum ACPSessionAction: String, Sendable {
  case rename, delete, fork, pin, unpin, archive, restore, move
}

/// A durable conversation supplied by the host, rather than owned by ACP.
public struct ACPWorkspaceConversation: Sendable {
  public var info: ACPSessionInfo
  public var agent: AgentDefinition
  public var transcript: [AgentMessage]
  public var createdAt: Date
  public var providerSessionID: String?
  public var subagents: [AgentProcessRecord]?

  public init(
    info: ACPSessionInfo, agent: AgentDefinition, transcript: [AgentMessage], createdAt: Date,
    providerSessionID: String? = nil, subagents: [AgentProcessRecord]? = nil
  ) {
    self.info = info
    self.agent = agent
    self.transcript = transcript
    self.createdAt = createdAt
    self.providerSessionID = providerSessionID
    self.subagents = subagents
  }
}

/// Each host adapts its local persistence here. ACP handles transport and
/// sessions; the repository handles folders and chats; AgentRuntime runs agents.
public protocol ACPWorkspaceRepository: Sendable {
  func snapshot() async throws -> ACPWorkspaceSnapshot
  func load(sessionID: String, cwd: String) async throws -> ACPWorkspaceConversation?
  func save(_ conversation: ACPWorkspaceConversation) async throws
  func delete(sessionID: String, cwd: String) async throws
  func organize(sessionID: String, cwd: String, action: ACPSessionAction) async throws -> ACPSessionInfo
  func move(sessionID: String, cwd: String, destinationCwd: String) async throws -> ACPSessionInfo
  func fork(sessionID: String, cwd: String, destinationCwd: String) async throws -> ACPSessionInfo
}

extension ACPWorkspaceRepository {
  public func fork(sessionID: String, cwd: String, destinationCwd: String) async throws -> ACPSessionInfo {
    guard cwd == destinationCwd else { throw JSONRPCError.methodNotFound(ACP.Method.sessionForkWorkspace) }
    return try await organize(sessionID: sessionID, cwd: cwd, action: .fork)
  }

  public func move(sessionID: String, cwd: String, destinationCwd: String) async throws -> ACPSessionInfo {
    throw JSONRPCError.methodNotFound(ACP.Method.sessionManage)
  }

  public func organize(sessionID: String, cwd: String, action: ACPSessionAction) async throws -> ACPSessionInfo {
    if action == .fork { return try await fork(sessionID: sessionID, cwd: cwd, destinationCwd: cwd) }
    throw JSONRPCError.methodNotFound(ACP.Method.sessionManage)
  }

  public func delete(sessionID: String, cwd: String) async throws {
    throw JSONRPCError.methodNotFound(ACP.Method.sessionManage)
  }
}

/// Exposes the same projects and chats used by the CLI, including chats created
/// before a remote client connected. Workspace authorization remains in ACPServer.
public struct AgentHomeACPWorkspace: ACPWorkspaceRepository {
  public let home: AgentHome
  private let stateOverride: (workingDirectory: String, store: AgentChatStore)?

  public init(home: AgentHome, stateOverride: (workingDirectory: String, store: AgentChatStore)? = nil) {
    self.home = home
    self.stateOverride = stateOverride
  }

  private func chatStore(for project: AgentProject) -> AgentChatStore {
    if let stateOverride, project.workingDirectory == stateOverride.workingDirectory {
      return stateOverride.store
    }
    return home.chatStore(for: project)
  }

  public func organize(sessionID: String, cwd: String, action: ACPSessionAction) async throws -> ACPSessionInfo {
    guard let id = UUID(uuidString: sessionID),
      let project = try home.loadProject(atWorkingDirectory: URL(fileURLWithPath: cwd)),
      var chat = try chatStore(for: project).loadChat(id: id)
    else { throw JSONRPCError.invalidParams("Unknown conversation") }
    switch action {
    case .pin: chat.isPinned = true
    case .unpin: chat.isPinned = false
    case .archive:
      guard !chat.isDisposable else { throw JSONRPCError.invalidParams("This conversation is empty; there is nothing to archive") }
      chat.isArchived = true
    case .restore: chat.isArchived = false
    case .fork, .rename, .delete, .move: throw JSONRPCError.invalidParams("Use conversation management for this action")
    }
    chat.touch()
    try chatStore(for: project).save(chat)
    return .init(sessionID: chat.id.uuidString.lowercased(), cwd: cwd, title: chat.displayTitle,
      updatedAt: chat.updatedAt, isPinned: chat.isPinned, isArchived: chat.isArchived, fork: chat.fork)
  }

  public func fork(sessionID: String, cwd: String, destinationCwd: String) async throws -> ACPSessionInfo {
    guard let id = UUID(uuidString: sessionID),
      let source = try home.loadProject(atWorkingDirectory: URL(fileURLWithPath: cwd)),
      let chat = try chatStore(for: source).loadChat(id: id)
    else { throw JSONRPCError.invalidParams("Unknown conversation") }
    let destination = cwd == destinationCwd ? source
      : try home.openProject(atWorkingDirectory: URL(fileURLWithPath: destinationCwd))
    var copy = chat.forked()
    if source.id != destination.id { copy.accessedFiles = [] }
    copy.messages = AgentTranscriptEditor.answeringUnansweredToolCalls(
      in: copy.messages, reason: "forked before the tool finished")
    try chatStore(for: destination).save(copy)
    return .init(sessionID: copy.id.uuidString.lowercased(), cwd: destinationCwd, title: copy.displayTitle,
      updatedAt: copy.updatedAt, fork: copy.fork)
  }

  public func delete(sessionID: String, cwd: String) async throws {
    guard let id = UUID(uuidString: sessionID),
      let project = try home.loadProject(atWorkingDirectory: URL(fileURLWithPath: cwd))
    else { throw JSONRPCError.invalidParams("Unknown conversation") }
    _ = try chatStore(for: project).delete(id: id)
  }

  public func move(sessionID: String, cwd: String, destinationCwd: String) async throws -> ACPSessionInfo {
    guard let id = UUID(uuidString: sessionID),
      let source = try home.loadProject(atWorkingDirectory: URL(fileURLWithPath: cwd)),
      let destination = try home.loadProject(atWorkingDirectory: URL(fileURLWithPath: destinationCwd)),
      source.id != destination.id,
      let chat = try chatStore(for: source).loadChat(id: id)
    else { throw JSONRPCError.invalidParams("Choose another existing folder for this conversation") }
    let target = chatStore(for: destination)
    guard !target.fileExists(for: id) else {
      throw JSONRPCError.invalidParams("This conversation already exists in the destination folder")
    }
    // Load and save through the store so chunked histories and all chat settings
    // travel together. Never remove the source before the destination is durable.
    try target.save(chat, evenIfDisposable: true)
    try chatStore(for: source).delete(id: id)
    return .init(sessionID: sessionID, cwd: destinationCwd, title: chat.displayTitle,
      updatedAt: chat.updatedAt, isPinned: chat.isPinned, isArchived: chat.isArchived, fork: chat.fork)
  }

  public func snapshot() async throws -> ACPWorkspaceSnapshot {
    let projects = try home.loadProjectIndex().orderedProjects.filter {
      !$0.workingDirectory.isEmpty && $0.workingDirectoryExists
    }
    var folders: [ACPWorkspaceFolder] = []
    var sessions: [ACPSessionInfo] = []
    for project in projects {
      let summaries = try chatStore(for: project).loadSummaries()
      folders.append(
        .init(
          cwd: project.workingDirectory, name: project.displayName,
          icon: project.icon, tint: project.tint?.storageIdentifier,
          updatedAt: max(project.createdAt, summaries.map(\.updatedAt).max() ?? project.createdAt)))
      sessions += summaries.map {
        ACPSessionInfo(
          sessionID: $0.id.uuidString.lowercased(), cwd: project.workingDirectory,
          title: $0.displayTitle, updatedAt: $0.updatedAt, isPinned: $0.isPinned, isArchived: $0.isArchived, fork: $0.fork)
      }
    }
    var snapshot = ACPWorkspaceSnapshot(folders: folders, sessions: sessions)
    snapshot.canManageSessions = true
    snapshot.canOrganizeSessions = true
    snapshot.canMoveSessions = true
    return snapshot
  }

  public func load(sessionID: String, cwd: String) async throws -> ACPWorkspaceConversation? {
    guard let id = UUID(uuidString: sessionID),
      let project = try home.loadProject(atWorkingDirectory: URL(fileURLWithPath: cwd)),
      let chat = try chatStore(for: project).loadChat(id: id)
    else { return nil }
    return .init(
      info: .init(
        sessionID: sessionID, cwd: cwd, title: chat.displayTitle,
        updatedAt: chat.updatedAt, fork: chat.fork), agent: chat.primaryAgent, transcript: chat.messages,
      createdAt: chat.createdAt, providerSessionID: chat.sessionID, subagents: chat.subagents)
  }

  public func save(_ conversation: ACPWorkspaceConversation) async throws {
    guard let id = UUID(uuidString: conversation.info.sessionID) else {
      throw JSONRPCError.invalidParams("Invalid conversation id")
    }
    let project = try home.openProject(
      atWorkingDirectory: URL(fileURLWithPath: conversation.info.cwd))
    let store = chatStore(for: project)
    var chat =
      try store.loadChat(id: id)
      ?? AgentChat(
        id: id, primaryAgent: conversation.agent, createdAt: conversation.createdAt,
        sessionID: conversation.providerSessionID ?? conversation.info.sessionID)
    // ACP session settings belong to the chat. Without this assignment an
    // existing pmai chat retains the provider and model it had before the
    // remote client changed them, then restores those stale values on reconnect.
    chat.primaryAgent = conversation.agent
    if let subagents = conversation.subagents { chat.subagents = subagents }
    chat.messages = conversation.transcript
    chat.title = conversation.info.title
    if let fork = conversation.info.fork { chat.fork = fork }
    chat.updatedAt = conversation.info.updatedAt ?? Date()
    try store.save(chat)
  }
}
