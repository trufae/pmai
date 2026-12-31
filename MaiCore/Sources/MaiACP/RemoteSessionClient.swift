import Foundation
import MaiCore

public struct RemotePromptRequest: Sendable {
  public var text: String
  public var command: String?
  public var skillID: String?
  public var attachments: [ContentPart]
  public var clientMessageID: UUID?

  public init(text: String, command: String? = nil, skillID: String? = nil, attachments: [ContentPart] = [],
    clientMessageID: UUID? = nil
  ) {
    self.text = text
    self.command = command
    self.skillID = skillID
    self.attachments = attachments
    self.clientMessageID = clientMessageID
  }

  public var draft: String {
    command.map { "/" + $0 + (text.isEmpty ? "" : " " + text) } ?? text
  }

  /// Text-only hosts must reject unsupported parts instead of silently losing them.
  public func textIncludingAttachments() throws -> String {
    var parts = [text]
    for attachment in attachments {
      switch attachment {
      case .text(let text): parts.append(text)
      case .file(let file) where file.text != nil:
        parts.append("Attached file: \(file.name)\n\(file.text!)")
      default: throw JSONRPCError.invalidParams("This host does not support this attachment type.")
      }
    }
    return parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
  }
}

/// Operations shared by the app's ACP and OpenCode remote hosts.
public protocol RemoteSessionClient: AnyObject, Sendable {
  var isConnected: Bool { get async }
  var supportsHistoryRewind: Bool { get }
  /// Some clients learn this capability during their connection handshake.
  func historyRewindSupported() async -> Bool
  func promptImagesSupported() async -> Bool
  func promptReplaySupported() async -> Bool
  func replayPrompt(_ messageID: String, restarting: Bool,
    emit: @escaping @Sendable (ProviderEvent) async -> Void) async throws -> ProviderStopReason
  func messageEditingSupported() async -> Bool
  func messageRatingSupported() async -> Bool
  func rateMessage(_ messageID: String, rating: MessageRating?) async throws
  func messagePinningSupported() async -> Bool
  func setMessagePinned(_ messageID: String, pinned: Bool) async throws
  /// Replaces a message's text. Nil removes the message.
  func editMessage(_ messageID: String, text: String?) async throws
  func connect() async throws -> String
  /// Resume observing work already running on the host without resubmitting it.
  func resumeUpdates() async throws
  func workspace() async throws -> ACPWorkspaceSnapshot?
  func newChatAgents() async throws -> [RemoteChatAgent]
  /// Returns the host defaults without creating or loading a conversation.
  func newChatOptions() async throws -> [RemoteSessionOption]
  func manageSession(_ id: String, cwd: String, title: String?) async throws
  func manageSession(_ id: String, cwd: String, action: ACPSessionAction, title: String?) async throws -> ACPSessionInfo?
  func moveSession(_ id: String, cwd: String, destinationCwd: String) async throws -> ACPSessionInfo?
  func forkSession(_ id: String, cwd: String, destinationCwd: String) async throws -> ACPSessionInfo?
  func configurationOptions() async throws -> [RemoteSessionOption]
  func promptCatalog() async throws -> PromptCatalog
  func setConfigurationOption(id: String, value: JSONValue) async throws -> [RemoteSessionOption]
  func prompt(_ text: String, emit: @escaping @Sendable (ProviderEvent) async -> Void)
    async throws -> ProviderStopReason
  func prompt(_ request: RemotePromptRequest, emit: @escaping @Sendable (ProviderEvent) async -> Void)
    async throws -> ProviderStopReason
  /// Removes the selected message and everything after it. Nil clears the history.
  /// This changes conversation history only, without reverting workspace files.
  func rewind(to messageID: String?) async throws
  func inject(_ text: String) async throws
  func injectionSupported() async -> Bool
  func cancel() async
  func disconnect() async
}

extension RemoteSessionClient {
  public func newChatAgents() async throws -> [RemoteChatAgent] { [] }
  public func newChatOptions() async throws -> [RemoteSessionOption] { [] }

  public func messageRatingSupported() async -> Bool { false }
  public func rateMessage(_ messageID: String, rating: MessageRating?) async throws {
    throw JSONRPCError.invalidParams("This host does not support message ratings.")
  }

  public func messagePinningSupported() async -> Bool { false }

  public func setMessagePinned(_ messageID: String, pinned: Bool) async throws {
    throw JSONRPCError.invalidParams("This host does not support message pins.")
  }

  public func promptImagesSupported() async -> Bool { false }

  public func promptReplaySupported() async -> Bool { false }

  public func replayPrompt(_ messageID: String, restarting: Bool,
    emit: @escaping @Sendable (ProviderEvent) async -> Void) async throws -> ProviderStopReason {
    throw JSONRPCError.invalidParams("This host does not support replaying a saved prompt.")
  }

  public func forkSession(_ id: String, cwd: String, destinationCwd: String) async throws -> ACPSessionInfo? {
    guard cwd == destinationCwd else {
      throw JSONRPCError.invalidParams("This host does not support forking into another checkout")
    }
    return try await manageSession(id, cwd: cwd, action: .fork, title: nil)
  }

  public func moveSession(_ id: String, cwd: String, destinationCwd: String) async throws -> ACPSessionInfo? {
    throw JSONRPCError.invalidParams("This host does not support moving conversations")
  }

  public func manageSession(_ id: String, cwd: String, action: ACPSessionAction,
    title: String? = nil) async throws -> ACPSessionInfo? {
    guard action == .rename || action == .delete else {
      throw JSONRPCError.invalidParams("This host does not support this conversation action")
    }
    if action == .rename, title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
      throw JSONRPCError.invalidParams("Provide a nonempty title")
    }
    try await manageSession(id, cwd: cwd, title: action == .delete ? nil : title)
    return nil
  }

  public func resumeUpdates() async throws {}
  public func promptCatalog() async throws -> PromptCatalog { PromptCatalog(builtins: []) }
  public func prompt(_ request: RemotePromptRequest,
    emit: @escaping @Sendable (ProviderEvent) async -> Void) async throws -> ProviderStopReason {
    var request = request
    request.text = try request.textIncludingAttachments()
    return try await prompt(request.draft, emit: emit)
  }
  public var supportsHistoryRewind: Bool { false }
  public func injectionSupported() async -> Bool { false }
  public func inject(_ text: String) async throws {
    throw JSONRPCError.invalidParams("Update the remote pmai to send messages during a response.")
  }
  public func cancel() async { await disconnect() }

  public func historyRewindSupported() async -> Bool { supportsHistoryRewind }
  public func messageEditingSupported() async -> Bool { false }
  public func editMessage(_ messageID: String, text: String?) async throws {
    throw JSONRPCError.invalidParams("This host does not support editing individual messages.")
  }

  public func rewind(to messageID: String?) async throws {
    throw JSONRPCError.invalidParams("This host does not support rewinding conversation history.")
  }
}

public struct RemoteChatAgent: Codable, Equatable, Identifiable, Sendable {
  public let id: String
  public let name: String
  public let detail: String

  public init(id: String, name: String, detail: String) {
    self.id = id
    self.name = name
    self.detail = detail
  }
}

extension ACPClient: RemoteSessionClient {}
