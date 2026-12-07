import Foundation
import MaiCore

/// File-based exchange keeps large attachments on disk across the Android bridge.
struct MobileConversationArchive: Sendable {
  // Keep the JSON decoder's in-memory copy bounded on mobile devices.
  static let maximumBytes = 64 * 1024 * 1024
  let directory: URL

  func read(_ token: UUID) throws -> [AgentChat] {
    let path = directory.appendingPathComponent("incoming")
      .appendingPathComponent(token.uuidString.lowercased() + ".json")
    let properties = try path.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard properties.isRegularFile == true else { throw CocoaError(.fileReadUnsupportedScheme) }
    guard let size = properties.fileSize, size <= Self.maximumBytes else {
      throw TransferError.tooLarge
    }
    let archive = try MaiArchive.decode(from: Data(contentsOf: path, options: .mappedIfSafe))
    guard let chats = archive.chats?.filter({ !$0.isDisposable }), !chats.isEmpty else {
      throw TransferError.emptyConversations
    }
    return chats.map(Self.portableConversation)
  }

  func write(_ conversations: [AgentChat], token: UUID) throws -> String {
    guard !conversations.isEmpty else { throw TransferError.emptyConversations }
    guard conversations.allSatisfy({ $0.historyWindow == nil }) else {
      throw ChatHistoryError.partialExport
    }
    let archive = MaiArchive(generator: "PocketMai Android",
      chats: conversations.map(Self.portableConversation))
    let data = try archive.encoded()
    guard data.count <= Self.maximumBytes else { throw TransferError.tooLarge }
    let title = conversations.count == 1 ? conversations[0].displayTitle : "PocketMai Conversations"
    let safeTitle = String(title.prefix(60).map { character in
      character.isLetter || character.isNumber || character == "-" || character == "_" || character == " "
        ? character : "_"
    }).trimmingCharacters(in: .whitespaces)
    let filename = "\(safeTitle.isEmpty ? "PocketMai Conversation" : safeTitle).\(MaiArchive.fileExtension)"
    let output = directory.appendingPathComponent("exports").appendingPathComponent(token.uuidString.lowercased())
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    try data.write(to: output.appendingPathComponent(filename), options: .atomic)
    return filename
  }

  private static func portableConversation(_ conversation: AgentChat) -> AgentChat {
    var portable = conversation
    portable.runtimeConfiguration = nil
    portable.diagnostics = []
    portable.commands = []
    portable.accessedFiles = []
    for index in portable.subagents.indices {
      portable.subagents[index].conversationRequest = nil
    }
    return portable
  }

  enum TransferError: LocalizedError {
    case emptyConversations
    case tooLarge

    var errorDescription: String? {
      switch self {
      case .emptyConversations: "The file has no saved conversations."
      case .tooLarge: "This conversation file exceeds 64 MB. Try sharing conversations individually."
      }
    }
  }
}
