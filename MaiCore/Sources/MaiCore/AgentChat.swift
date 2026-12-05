import Foundation

/// The session a chat presents to backends that meter or route by session,
/// such as OpenCode Zen through its `x-opencode-session` header. A chat is
/// given one when it is created, keeps it in its file, and can be given a
/// fresh one at any time without losing anything else; every provider call
/// the chat makes, including those of the child agents it starts, carries it
/// wherever a configured header says `{{session}}`.
public enum ChatSession {
  /// A fresh session id for a new chat.
  public static func newID() -> String {
    UUID().uuidString.lowercased()
  }

  /// The session of a chat saved before sessions existed: derived from the
  /// chat id, so every load agrees on it without rewriting the file.
  public static func legacyID(for chatID: UUID) -> String {
    chatID.uuidString.lowercased()
  }
}

/// A conversation's links to its parent and the original chat.
public struct AgentChatFork: Codable, Equatable, Sendable {
  public let parentID: UUID
  public let rootID: UUID

  public init(parentID: UUID, rootID: UUID) {
    self.parentID = parentID
    self.rootID = rootID
  }
}

/// A durable chat transcript associated with one primary agent definition.
/// Hosts can snapshot the inference setup so changes to installation defaults
/// do not change the models or endpoints of a resumed chat.
public struct AgentChat: PagedStoredChat, Equatable {
  /// Title given to a chat that has not received its first message yet. A chat
  /// keeping this title with no conversation is disposable, like the placeholder
  /// PocketMai creates on launch.
  public static let placeholderTitle = "New chat"
  /// Maximum length of a title derived from the first user message.
  public static let derivedTitleLength = 48

  public var id: UUID
  public var title: String
  public var primaryAgent: AgentDefinition
  public var messages: [AgentMessage] {
    didSet {
      if !isKnownUniquelyReferenced(&historyChanges) { historyChanges = historyChanges.copy() }
      let common = zip(oldValue, messages).prefix { $0 == $1 }.count
      historyChanges.changed(from: common)
    }
  }
  public var historyChanges = ChatHistoryChanges()
  public var historyWindow: ChatHistoryWindow? = nil
  public var pendingContent: [ContentPart]
  public var accessedFiles: [String]
  public var createdAt: Date
  public var updatedAt: Date
  /// Archived chats are kept for reference but listed apart from active ones.
  public var isArchived: Bool
  /// Pinned chats are kept and shown in their own listing group.
  public var isPinned: Bool
  /// The session this chat presents to providers; see `ChatSession`.
  public var sessionID: String
  /// The agents this chat's runs started, parents before children, each
  /// with its own transcript: what `/jobs tree` and `/jobs log` show
  /// once the chat is resumed, and what the debug export carries. Hosts
  /// bring these up to date from the supervisor as runs end.
  public var subagents: [AgentProcessRecord]
  public var commands: [AgentCommandRecord]
  public var diagnostics: [AgentDiagnosticRecord]
  public var runtimeConfiguration: AgentChatConfiguration?
  public var goal: AgentGoal? = nil
  public var fork: AgentChatFork? = nil

  public init(
    id: UUID = UUID(),
    title: String = AgentChat.placeholderTitle,
    primaryAgent: AgentDefinition,
    messages: [AgentMessage]? = nil,
    pendingContent: [ContentPart] = [],
    accessedFiles: [String] = [],
    createdAt: Date = Date(),
    updatedAt: Date = Date(),
    isArchived: Bool = false,
    isPinned: Bool = false,
    sessionID: String? = nil,
    subagents: [AgentProcessRecord] = [],
    commands: [AgentCommandRecord] = [],
    diagnostics: [AgentDiagnosticRecord] = [],
    runtimeConfiguration: AgentChatConfiguration? = nil,
    historyWindow: ChatHistoryWindow? = nil,
    fork: AgentChatFork? = nil
  ) {
    self.id = id
    self.title = title
    self.primaryAgent = primaryAgent
    self.messages = messages ?? Self.initialHistory(for: primaryAgent)
    self.historyWindow = historyWindow
    self.pendingContent = pendingContent
    self.accessedFiles = accessedFiles
    self.createdAt = createdAt
    self.updatedAt = updatedAt
    self.isArchived = isArchived
    self.isPinned = isPinned
    self.sessionID = sessionID ?? ChatSession.newID()
    self.subagents = subagents
    self.commands = commands
    self.diagnostics = diagnostics
    self.runtimeConfiguration = runtimeConfiguration
    self.fork = fork
  }

  private enum CodingKeys: String, CodingKey {
    case id, title, primaryAgent, messages, pendingContent, createdAt, updatedAt, isArchived
    case sessionID, subagents, commands, runtimeConfiguration, accessedFiles, isPinned
    case goal, diagnostics, fork
  }

  /// Workspace rows use the saved identity and the tool names used by completion.
  struct Listing: Decodable {
    private struct Tools: Decodable {
      var toolNames: Set<String>?
      var toolGroupNames: Set<String>?
    }

    let chat: AgentChat
    let inlineMessageCount: Int
    let conversationCount: Int

    init(from decoder: Decoder) throws {
      let summary = try AgentChatSummary(from: decoder)
      let container = try decoder.container(keyedBy: CodingKeys.self)
      let tools = try container.decode(Tools.self, forKey: .primaryAgent)
      let agent = AgentDefinition(
        id: summary.agentID, instructions: "", provider: summary.provider, model: summary.model,
        toolNames: tools.toolNames ?? [], toolGroupNames: tools.toolGroupNames ?? [])
      chat = AgentChat(
        id: summary.id, title: summary.title, primaryAgent: agent, messages: [],
        createdAt: summary.createdAt, updatedAt: summary.updatedAt,
        isArchived: summary.isArchived, isPinned: summary.isPinned,
        sessionID: try container.decodeIfPresent(String.self, forKey: .sessionID)
          ?? ChatSession.legacyID(for: summary.id), fork: summary.fork)
      inlineMessageCount = try container.nestedUnkeyedContainer(forKey: .messages).count
        ?? summary.messageCount
      conversationCount = summary.messageCount
    }
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    sessionID =
      try container.decodeIfPresent(String.self, forKey: .sessionID)
      ?? ChatSession.legacyID(for: id)
    title = try container.decode(String.self, forKey: .title)
    primaryAgent = try container.decode(AgentDefinition.self, forKey: .primaryAgent)
    messages = try container.decode([AgentMessage].self, forKey: .messages)
    pendingContent =
      try container.decodeIfPresent([ContentPart].self, forKey: .pendingContent) ?? []
    accessedFiles = try container.decodeIfPresent([String].self, forKey: .accessedFiles) ?? []
    createdAt = try container.decode(Date.self, forKey: .createdAt)
    updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    isArchived = try container.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
    isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
    subagents =
      try container.decodeIfPresent([AgentProcessRecord].self, forKey: .subagents) ?? []
    if let saved = try container.decodeIfPresent([AgentCommandRecord].self, forKey: .commands) {
      commands = saved
    } else {
      commands = AgentCommandRecord.recovering(
        messages: messages, sessionID: sessionID,
        run: .init(runID: id, parentRunID: nil, agentID: primaryAgent.id, depth: 0))
      for child in subagents {
        commands += AgentCommandRecord.recovering(
          messages: child.messages, sessionID: sessionID,
          run: .init(runID: child.runID, parentRunID: child.parentRunID,
            agentID: child.agentID, depth: child.depth, pid: child.pid))
      }
    }
    runtimeConfiguration = try container.decodeIfPresent(
      AgentChatConfiguration.self, forKey: .runtimeConfiguration)
    goal = try container.decodeIfPresent(AgentGoal.self, forKey: .goal)
    fork = try container.decodeIfPresent(AgentChatFork.self, forKey: .fork)
    diagnostics = try container.decodeIfPresent([AgentDiagnosticRecord].self, forKey: .diagnostics) ?? []
  }

  public func encode(to encoder: Encoder) throws {
    guard historyWindow == nil else { throw ChatHistoryError.partialExport }
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(title, forKey: .title)
    try container.encode(primaryAgent, forKey: .primaryAgent)
    try container.encode(messages, forKey: .messages)
    try container.encode(pendingContent, forKey: .pendingContent)
    try container.encode(createdAt, forKey: .createdAt)
    try container.encode(updatedAt, forKey: .updatedAt)
    try container.encode(isArchived, forKey: .isArchived)
    try container.encode(isPinned, forKey: .isPinned)
    try container.encode(sessionID, forKey: .sessionID)
    try container.encode(subagents, forKey: .subagents)
    try container.encode(commands, forKey: .commands)
    try container.encode(accessedFiles, forKey: .accessedFiles)
    try container.encodeIfPresent(runtimeConfiguration, forKey: .runtimeConfiguration)
    try container.encodeIfPresent(goal, forKey: .goal)
    try container.encodeIfPresent(fork, forKey: .fork)
    if !diagnostics.isEmpty { try container.encode(diagnostics, forKey: .diagnostics) }
  }

  public var historyMessageCount: Int { messages.count }

  public func historyMetadata(coding: MaiJSONCoding) throws -> Data {
    var header = self
    header.messages = []
    header.subagents = []
    header.historyWindow = nil
    var object =
      try JSONSerialization.jsonObject(with: coding.makeEncoder().encode(header)) as! [String: Any]
    object["_pmaiMessageCount"] = messages.filter { $0.role != .system }.count
    return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  }

  public func visitHistory(coding: MaiJSONCoding, startingAt: Int, _ visit: (Data) throws -> Void)
    throws
  {
    for message in messages.dropFirst(startingAt) {
      try visit(coding.makeEncoder().encode(message))
    }
  }

  /// The title shown to people; empty titles fall back to the placeholder.
  public var displayTitle: String {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? Self.placeholderTitle : trimmed
  }

  /// True while the chat still carries the placeholder title.
  public var hasPlaceholderTitle: Bool {
    Self.isPlaceholderTitle(title)
  }

  /// Messages exchanged with the model, excluding configured instructions.
  public var conversationMessages: [AgentMessage] {
    messages.filter { $0.role != .system }
  }

  public var hasConversation: Bool {
    historyWindow.map { ($0.conversationCount ?? $0.totalCount) > 0 }
      ?? messages.contains { $0.role != .system }
  }

  /// An untouched placeholder: nothing was said, and nobody renamed or
  /// archived or pinned it. Queued attachments do not count; a chat that never
  /// received a message is dropped instead of piling up as an empty entry.
  public var isDisposable: Bool {
    Self.isDisposable(
      title: title,
      hasConversation: hasConversation,
      isBusy: false,
      isKept: isArchived || isPinned)
  }

  /// The rule every host applies before listing or persisting a chat: an
  /// empty chat is never worth keeping unless someone deliberately marked it.
  /// `isKept` covers chats set aside on purpose, such as archived or pinned
  /// ones; `isBusy` covers a reply still being produced. Hosts layer their own
  /// transient input on top, as PocketMai does with unsent drafts. PocketMai
  /// and pmai share this so an empty chat left behind on either platform
  /// disappears the same way.
  public static func isDisposable(
    title: String,
    hasConversation: Bool,
    isBusy: Bool,
    isKept: Bool
  ) -> Bool {
    !hasConversation && !isBusy && !isKept && isPlaceholderTitle(title)
  }

  /// Blank titles and the placeholder itself count as "never named".
  public static func isPlaceholderTitle(_ title: String) -> Bool {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty || trimmed == placeholderTitle
  }

  public mutating func assignPrimaryAgent(
    _ agent: AgentDefinition,
    resettingTranscript: Bool = true
  ) {
    primaryAgent = agent
    if resettingTranscript {
      goal = nil
      messages = Self.initialHistory(for: agent)
      accessedFiles.removeAll()
      subagents.removeAll()
    }
    pendingContent.removeAll()
    touch()
  }

  /// A cleared conversation keeps nothing of its runs: the agents they
  /// started go with the messages.
  public mutating func resetTranscript() {
    goal = nil
    messages = Self.initialHistory(for: primaryAgent)
    accessedFiles.removeAll()
    subagents.removeAll()
    pendingContent.removeAll()
    touch()
  }

  /// Copies the complete conversation and setup into a new, active chat.
  /// Saved agent runs remain history; the copy gets its own provider session.
  public func forked(title: String? = nil, at date: Date = Date()) -> AgentChat {
    var chat = self
    chat.fork = .init(parentID: id, rootID: fork?.rootID ?? id)
    chat.id = UUID()
    chat.sessionID = ChatSession.newID()
    chat.historyChanges = ChatHistoryChanges()
    // Both chats can be open in the same supervisor. Each copy needs its own
    // run identities while keeping the tree and its historical records linked.
    let runIDs = Dictionary(subagents.map { ($0.runID, UUID()) }, uniquingKeysWith: { first, _ in first })
    chat.subagents = subagents.map { $0.forked(runIDs: runIDs, sessionID: chat.sessionID) }
    func remap(_ context: AgentEventContext) -> AgentEventContext {
      var copy = context
      copy.runID = runIDs[context.runID] ?? context.runID
      copy.parentRunID = context.parentRunID.map { runIDs[$0] ?? $0 }
      return copy
    }
    chat.commands = commands.map {
      var record = $0.copied(to: chat.sessionID)
      record.run = remap(record.run)
      return record
    }
    chat.diagnostics = diagnostics.map {
      var record = $0.copied(to: chat.sessionID)
      record.context = remap(record.context)
      return record
    }
    let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    chat.title = title.isEmpty ? "\(displayTitle) (fork)" : title
    chat.createdAt = date
    chat.updatedAt = date
    chat.isArchived = false
    chat.isPinned = false
    if chat.goal?.isActive == true { chat.goal?.status = .paused }
    return chat
  }

  public mutating func touch(at date: Date = Date()) {
    updatedAt = date
  }

  /// Names a placeholder chat after its first message, as PocketMai does.
  /// Titles chosen by people are never replaced.
  public mutating func refreshTitle(from text: String) {
    guard hasPlaceholderTitle, let derived = Self.derivedTitle(from: text) else { return }
    title = derived
  }

  public mutating func setArchived(_ archived: Bool, at date: Date = Date()) {
    guard isArchived != archived else { return }
    isArchived = archived
    touch(at: date)
  }

  public static func derivedTitle(from text: String) -> String? {
    let compact = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard !compact.isEmpty else { return nil }
    return String(compact.prefix(derivedTitleLength)).trimmingCharacters(in: .whitespaces)
  }

  public static func initialHistory(for agent: AgentDefinition) -> [AgentMessage] {
    let instructions = agent.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
    return instructions.isEmpty ? [] : [.system(instructions)]
  }
}

/// A persistable collection of independent chats and the chat selected by a host.
///
/// The workspace remembers which chats changed or disappeared since it was
/// last committed, so an `AgentChatStore` writes and deletes only those files.
public struct AgentChatWorkspace: Codable, Equatable, Sendable {
  public var version: Int
  public private(set) var selectedChatID: UUID?
  public private(set) var chats: [AgentChat]
  /// Chats added or changed since the last commit.
  public private(set) var modifiedChatIDs: Set<UUID>
  /// Chats removed since the last commit whose files should go away.
  public private(set) var removedChatIDs: Set<UUID>

  /// A freshly built workspace treats every chat as new, so committing it to
  /// a store writes them all; stores mark what they load as committed.
  public init(
    version: Int = 1,
    chats: [AgentChat] = [],
    selectedChatID: UUID? = nil
  ) {
    self.version = version
    self.chats = chats
    self.selectedChatID =
      selectedChatID.flatMap { id in
        chats.contains(where: { $0.id == id }) ? id : nil
      } ?? chats.first?.id
    modifiedChatIDs = Set(chats.map(\.id))
    removedChatIDs = []
  }

  private enum CodingKeys: String, CodingKey {
    case version, selectedChatID, chats
  }

  /// Decoding goes through the memberwise initializer so a missing or dangling
  /// selection falls back to the first chat, as it does for hosts.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      version: try container.decodeIfPresent(Int.self, forKey: .version) ?? 1,
      chats: try container.decodeIfPresent([AgentChat].self, forKey: .chats) ?? [],
      selectedChatID: try container.decodeIfPresent(UUID.self, forKey: .selectedChatID))
  }

  /// Change tracking is bookkeeping, not content: two workspaces holding the
  /// same chats and selection are equal however they got there.
  public static func == (lhs: AgentChatWorkspace, rhs: AgentChatWorkspace) -> Bool {
    lhs.version == rhs.version && lhs.selectedChatID == rhs.selectedChatID
      && lhs.chats == rhs.chats
  }

  public var selectedChat: AgentChat? {
    guard let selectedChatID else { return nil }
    return chats.first { $0.id == selectedChatID }
  }

  /// Chats in the order a sidebar shows them: active chats newest first,
  /// then archived chats newest first. The CLI uses creation order for indexes.
  public var orderedChats: [AgentChat] {
    activeChats + archivedChats
  }

  public var activeChats: [AgentChat] {
    chats.filter { !$0.isArchived }.sorted(by: Self.precedes)
  }

  public var archivedChats: [AgentChat] {
    chats.filter(\.isArchived).sorted(by: Self.precedes)
  }

  /// The chat to continue when a host prefers resuming over starting fresh.
  public var mostRecentActiveChat: AgentChat? {
    activeChats.first { $0.hasConversation }
  }

  /// The newest saved conversation, including archived chats.
  public var mostRecentChat: AgentChat? {
    chats.filter(\.hasConversation).sorted(by: Self.precedes).first
  }

  public var hasUncommittedChanges: Bool {
    !modifiedChatIDs.isEmpty || !removedChatIDs.isEmpty
  }

  /// Forgets the recorded changes once a store has written them.
  public mutating func markCommitted() {
    modifiedChatIDs.removeAll()
    removedChatIDs.removeAll()
  }

  @discardableResult
  public mutating func selectChat(id: UUID) -> Bool {
    guard chats.contains(where: { $0.id == id }) else { return false }
    selectedChatID = id
    return true
  }

  public mutating func upsert(_ chat: AgentChat, selecting: Bool = false) {
    if let index = chats.firstIndex(where: { $0.id == chat.id }) {
      if chats[index] != chat {
        chats[index] = chat
        modifiedChatIDs.insert(chat.id)
      }
    } else {
      chats.append(chat)
      modifiedChatIDs.insert(chat.id)
    }
    removedChatIDs.remove(chat.id)
    if selecting || selectedChatID == nil { selectedChatID = chat.id }
  }

  @discardableResult
  public mutating func removeChat(id: UUID) -> AgentChat? {
    guard let index = chats.firstIndex(where: { $0.id == id }) else { return nil }
    let removed = chats.remove(at: index)
    modifiedChatIDs.remove(id)
    removedChatIDs.insert(id)
    if selectedChatID == id {
      selectedChatID = chats.isEmpty ? nil : chats[min(index, chats.count - 1)].id
    }
    return removed
  }

  /// Creates and selects a fresh chat, dropping untouched placeholders
  /// except those the host is keeping open.
  @discardableResult
  public mutating func startNewChat(
    primaryAgent: AgentDefinition,
    title: String? = nil,
    at date: Date = Date(),
    keeping keptIDs: Set<UUID> = []
  ) -> AgentChat {
    let chat = AgentChat(
      title: title ?? AgentChat.placeholderTitle,
      primaryAgent: primaryAgent,
      createdAt: date,
      updatedAt: date)
    removeDisposableChats(keeping: keptIDs)
    upsert(chat, selecting: true)
    return chat
  }

  /// Removes untouched placeholder chats, optionally sparing one of them.
  @discardableResult
  public mutating func removeDisposableChats(keeping keptID: UUID? = nil) -> [AgentChat] {
    removeDisposableChats(keeping: Set([keptID].compactMap { $0 }))
  }

  @discardableResult
  public mutating func removeDisposableChats(keeping keptIDs: Set<UUID>) -> [AgentChat] {
    let disposable = chats.filter { $0.isDisposable && !keptIDs.contains($0.id) }
    for chat in disposable { removeChat(id: chat.id) }
    return disposable
  }

  @discardableResult
  public mutating func setArchived(_ archived: Bool, id: UUID, at date: Date = Date()) -> Bool {
    guard let index = chats.firstIndex(where: { $0.id == id }) else { return false }
    guard chats[index].isArchived != archived else { return true }
    chats[index].setArchived(archived, at: date)
    modifiedChatIDs.insert(id)
    return true
  }

  public static func precedes(_ lhs: AgentChat, _ rhs: AgentChat) -> Bool {
    AgentChat.precedes(lhs, rhs)
  }

  /// Reads a single-file workspace, the layout pmai used before per-project
  /// chat directories. Every chat counts as modified so a store can adopt it.
  public static func load(from url: URL) throws -> AgentChatWorkspace {
    try MaiJSONCoding.default.makeDecoder().decode(
      AgentChatWorkspace.self, from: Data(contentsOf: url))
  }

  public func save(to url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(),
      withIntermediateDirectories: true)
    try MaiJSONCoding.default.makeEncoder().encode(self).write(to: url, options: .atomic)
  }
}
