import Foundation
import MaiCore
import MaiOpenAI
import Observation

/// Hosts may use the shared agent runtime while retaining this model's saved
/// chats, provider settings, streaming presentation and cancellation handling.
public typealias PortableChatTurnHandler = @Sendable (
  ProviderRequest, any ChatProvider, @escaping ProviderEventHandler
) async throws -> [AgentMessage]

public typealias PortableAgentTurnHandler = @Sendable (
  AgentDefinition, ProviderRequest, any ChatProvider, @escaping ProviderEventHandler
) async throws -> [AgentMessage]

/// The small mobile client's settings use the same provider, prompt and chat
/// types as the other hosts. No Android or Apple UI frameworks belong here.
public struct PortableChatConfiguration: Codable, Sendable {
  public var provider: ConfiguredProvider
  public var providers: [ConfiguredProvider]?
  public var prompts: [SystemPrompt]
  public var selectedPromptID: String
  public var selectedChatID: UUID?
  public var agentProfiles: [PortableAgentProfile]?

  public init() {
    let prompt = SystemPrompt(name: "Assistant", text: SystemPrompt.defaultInstructions)
    provider = ConfiguredProvider(
      id: "openai", kind: .openAICompatible, displayName: "OpenAI-compatible",
      baseURL: URL(string: "https://api.openai.com/v1"))
    prompts = [prompt]
    selectedPromptID = prompt.id.uuidString
  }
}

public enum PortableChatError: LocalizedError {
  case invalidURL, missingModel, emptyPromptName, busy, lastProvider, providerUnavailable, incognitoProvider
  case chatUnavailable, emptyChatTitle, agentUnavailable, emptyAgentName, agentPromptUnavailable

  public var errorDescription: String? {
    switch self {
    case .invalidURL: "Enter a complete HTTP or HTTPS provider URL, including its API path."
    case .missingModel: "Choose a model or enter its model ID first."
    case .emptyPromptName: "Enter a name for the system prompt."
    case .busy: "Stop the current reply before changing chats or settings."
    case .lastProvider: "Add another provider before removing the last one."
    case .providerUnavailable: "This chat’s provider was removed. Select a provider before sending."
    case .incognitoProvider: "Choose a model provider that supports incognito chats."
    case .chatUnavailable: "This saved chat is no longer available."
    case .emptyChatTitle: "Enter a title for the chat."
    case .agentUnavailable: "This agent profile is no longer available."
    case .emptyAgentName: "Enter a name for the agent."
    case .agentPromptUnavailable: "The agent’s system prompt was removed. Choose another prompt in Settings."
    }
  }
}

private struct PortableReplyCheckpoint: Codable {
  let chatID: UUID
  let promptID: String
  let replyID: UUID
  let text: String

  var message: AgentMessage {
    var reply = AgentMessage(id: replyID.uuidString, role: .assistant, content: text)
    reply.isPartialReply = true
    return reply
  }
}

/// Main-thread presentation state, reusable by any Swift UI. Networking,
/// model discovery, message formats and chat-file persistence are MaiCore's.
@MainActor @Observable
public final class PortableChat {
  public var baseURL: String
  public var apiKey: String
  public var model: String
  public private(set) var providers: [ConfiguredProvider]
  public private(set) var selectedProviderID: String
  public var draft = ""
  public private(set) var prompts: [SystemPrompt]
  public private(set) var selectedPromptID: String
  public private(set) var agentProfiles: [PortableAgentProfile]
  public private(set) var chat: AgentChat
  public private(set) var isIncognito = false
  public private(set) var chats: [AgentChat] = []
  public private(set) var models: [ModelDescriptor] = []
  public private(set) var hasDiscoveredModels = false
  public var hasUnavailableProvider: Bool { unavailableProviderID != nil }
  public private(set) var modelDiscoveryError: String?
  public private(set) var isGenerating = false
  public var activeReplyID: UUID? { isGenerating ? runID : nil }
  public private(set) var completedReply: (id: UUID, chatID: UUID, messageID: String)?
  public private(set) var privateReplyCompletionID: UUID?
  public private(set) var isLoadingModels = false
  public private(set) var streamedText = ""
  public private(set) var streamedReasoning = ""
  public var errorMessage: String? {
    didSet { errorConversationID = nil }
  }
  public private(set) var errorConversationID: UUID?
  public private(set) var replyFailure: (conversationID: UUID, promptID: String, message: String)?
  public private(set) var status = ""

  @ObservationIgnored private let directory: URL
  @ObservationIgnored private let files: ChatFileStore<AgentChat>
  @ObservationIgnored private let replyCheckpointURL: URL
  @ObservationIgnored private var lastReplyCheckpoint: ContinuousClock.Instant?
  @ObservationIgnored private var trailingReplyCheckpoint: Task<Void, Never>?
  @ObservationIgnored private var configuration: PortableChatConfiguration
  @ObservationIgnored private let makeProvider:
    @Sendable (ConfiguredProvider) throws -> any ChatProvider
  @ObservationIgnored private var replyTask: Task<Void, Never>?
  @ObservationIgnored private var modelTask: Task<Void, Never>?
  @ObservationIgnored private var runID: UUID?
  @ObservationIgnored private let runTurn: PortableAgentTurnHandler?
  private var unavailableProviderID: String?
  @ObservationIgnored private var beforeIncognito: (chat: AgentChat, draft: String)?

  public init(
    directory: URL,
    makeProvider: @escaping @Sendable (ConfiguredProvider) throws -> any ChatProvider = {
      try OpenAIConfiguredProviderFactory().makeProvider(from: $0, environment: [:])
    },
    runTurn: PortableChatTurnHandler? = nil,
    runAgentTurn: PortableAgentTurnHandler? = nil
  ) throws {
    self.directory = directory
    self.makeProvider = makeProvider
    if let runAgentTurn { self.runTurn = runAgentTurn }
    else if let runTurn { self.runTurn = { _, request, provider, emit in try await runTurn(request, provider, emit) } }
    else { self.runTurn = nil }
    files = ChatFileStore(directoryURL: directory.appendingPathComponent("chats"))
    replyCheckpointURL = directory.appendingPathComponent("reply-checkpoint.json")
    let settingsURL = directory.appendingPathComponent("settings.json")
    let loaded =
      FileManager.default.fileExists(atPath: settingsURL.path)
      ? try MaiJSONCoding.default.makeDecoder().decode(
        PortableChatConfiguration.self, from: Data(contentsOf: settingsURL))
      : PortableChatConfiguration()
    configuration = loaded
    providers = loaded.providers ?? [loaded.provider]
    selectedProviderID = loaded.provider.id
    baseURL = loaded.provider.baseURL?.absoluteString ?? ""
    apiKey = loaded.provider.apiKey ?? ""
    model = loaded.provider.defaultModel ?? ""
    prompts = loaded.prompts
    selectedPromptID = loaded.selectedPromptID
    agentProfiles = loaded.agentProfiles ?? []
    let prompt = loaded.prompts.first { $0.id.uuidString == loaded.selectedPromptID }
    chat = AgentChat(
      primaryAgent: AgentDefinition(
        id: "chat", instructions: prompt?.text ?? "", provider: ProviderID(loaded.provider.id),
        model: loaded.provider.defaultModel ?? ""))
    var failures: [String] = []
    chats = try files.loadChats { failures.append($0.localizedDescription) }
      .sorted(by: AgentChat.precedes)
    do { try recoverReplyCheckpoint() }
    catch { failures.append("Could not recover the last reply: \(error.localizedDescription)") }
    let selected = chats.first { $0.id == configuration.selectedChatID }
      ?? configuration.selectedChatID.flatMap { try? files.loadChat(id: $0) }
    if let selected {
      chat = selected
      restoreSelection(from: selected)
    }
    if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
  }

  public var selectedPrompt: SystemPrompt? {
    prompts.first { $0.id.uuidString == selectedPromptID }
  }

  public var messages: [AgentMessage] { chat.conversationMessages }

  public func saveProvider(id: String? = nil, name: String? = nil, baseURL: String? = nil,
    apiKey: String? = nil, model: String? = nil) throws {
    guard !isGenerating, !isLoadingModels else { throw PortableChatError.busy }
    let id = (id?.isEmpty == false ? id : nil) ?? configuration.provider.id
    let existing = providers.first { $0.id == id } ?? ConfiguredProvider(id: id, kind: .openAICompatible)
    var provider = try providerConfiguration(baseURL: baseURL, apiKey: apiKey, model: model, existing: existing)
    if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { provider.displayName = name }
    try persistProvider(provider)
    useProvider(provider, model: provider.defaultModel ?? "")
    status = "Provider saved"
  }

  public func selectProvider(_ id: String) throws {
    guard !isGenerating, !isLoadingModels else { throw PortableChatError.busy }
    guard let provider = providers.first(where: { $0.id == id }) else { throw CocoaError(.coderInvalidValue) }
    try persistProvider(provider)
    useProvider(provider, model: provider.defaultModel ?? "")
  }

  private func useProvider(_ provider: ConfiguredProvider, model: String) {
    configuration.provider = provider
    selectedProviderID = provider.id
    unavailableProviderID = nil
    baseURL = provider.baseURL?.absoluteString ?? ""
    apiKey = provider.apiKey ?? ""
    self.model = model
    resetModelDiscovery()
  }

  public func removeProvider(_ id: String) throws {
    guard !isGenerating, !isLoadingModels else { throw PortableChatError.busy }
    guard providers.count > 1 else { throw PortableChatError.lastProvider }
    providers.removeAll { $0.id == id }
    if selectedProviderID == id, let next = providers.first { try selectProvider(next.id) }
    try saveSettings()
  }

  public var thinkingBudgetSupport: ThinkingBudgetSupport {
    let name = providers.first { $0.id == selectedProviderID }?.displayName ?? ""
    return .init(provider: "\(selectedProviderID) \(name)", baseURL: baseURL)
  }

  /// Update only the current chat, including the in-memory incognito chat.
  public func setReasoning(effort: String, budget: String) throws {
    guard !isGenerating else { throw PortableChatError.busy }
    guard let level = ReasoningEffort(name: effort),
      let tokens = ThinkingBudgetSupport.parse(budget.isEmpty ? "default" : budget)
    else { throw CocoaError(.coderInvalidValue) }
    var updated = chat
    updated.primaryAgent.options.reasoningEffort = level.optionValue
    updated.primaryAgent.options.thinkingBudget = tokens < 0 ? nil : tokens
    updated.updatedAt = Date()
    if !isIncognito { try saveChat(updated) }
    chat = updated
  }

  public func chooseModel(_ id: String) throws {
    guard !isGenerating else { throw PortableChatError.busy }
    guard !hasUnavailableProvider else { throw PortableChatError.providerUnavailable }
    var provider = configuration.provider
    provider.defaultModel = id
    try persistProvider(provider)
    model = id
    modelTask?.cancel()
    if let modelDiscoveryError, errorMessage == modelDiscoveryError { errorMessage = nil }
    modelDiscoveryError = nil
  }

  public func selectPrompt(_ id: String) throws {
    guard !isGenerating else { throw PortableChatError.busy }
    guard prompts.contains(where: { $0.id.uuidString == id }) else { return }
    selectedPromptID = id
    configuration.selectedPromptID = id
    try saveSettings()
  }

  @discardableResult
  public func savePrompt(id: UUID? = nil, name: String, text: String) throws -> SystemPrompt {
    guard !isGenerating else { throw PortableChatError.busy }
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { throw PortableChatError.emptyPromptName }
    let prompt = SystemPrompt(id: id ?? UUID(), name: name, text: text)
    if let index = prompts.firstIndex(where: { $0.id == prompt.id }) {
      prompts[index] = prompt
    } else {
      prompts.append(prompt)
    }
    configuration.prompts = prompts
    selectedPromptID = prompt.id.uuidString
    configuration.selectedPromptID = selectedPromptID
    try saveSettings()
    status = "System prompt saved"
    return prompt
  }

  public func newChat(incognito: Bool = false, agentID: UUID? = nil) throws {
    guard !isGenerating else { throw PortableChatError.busy }
    let prepared: AgentChat?
    if !incognito, let agentID {
      guard let saved = agentProfiles.first(where: { $0.id == agentID }) else { throw PortableChatError.agentUnavailable }
      let chat = AgentChat(primaryAgent: try definition(for: saved))
      // Reopening an unsent Android draft must recover the same profile.
      try files.save(chat, evenIfDisposable: true)
      prepared = chat
    } else {
      prepared = nil
    }
    try activateNewChat(prepared, incognito: incognito)
  }

  /// Starts a chat from an explicit setup without adding it to the agent library.
  public func newChat(id: UUID, profile: PortableAgentProfile) throws {
    guard !isGenerating, !isLoadingModels else { throw PortableChatError.busy }
    let prepared = AgentChat(id: id, primaryAgent: try definition(for: profile, requiresModel: false))
    guard try files.save(prepared, evenIfDisposable: true, replacingExisting: false) else {
      throw PortableChatError.chatUnavailable
    }
    try activateNewChat(prepared, incognito: false)
  }

  private func activateNewChat(_ prepared: AgentChat?, incognito: Bool) throws {
    if isIncognito { dismissReplyFailure() }
    if isIncognito || incognito {
      errorMessage = nil
      status = ""
    }
    if incognito, !isIncognito { beforeIncognito = (chat, draft) }
    if !incognito { beforeIncognito = nil }
    isIncognito = incognito
    privateReplyCompletionID = nil
    if prepared == nil, !incognito, hasUnavailableProvider {
      useProvider(configuration.provider, model: configuration.provider.defaultModel ?? "")
    }
    chat = prepared ?? AgentChat(primaryAgent: currentAgent(preserveProfile: false))
    if let prepared { restoreSelection(from: prepared) }
    draft = ""
    guard !incognito else { return }
    configuration.selectedChatID = chat.id
    try saveSettings()
  }

  public func closeIncognitoChat() throws {
    guard let previous = beforeIncognito, isIncognito else { return }
    guard !isGenerating else { throw PortableChatError.busy }
    dismissReplyFailure()
    beforeIncognito = nil
    isIncognito = false
    privateReplyCompletionID = nil
    chat = previous.chat
    draft = previous.draft
    errorMessage = nil
    status = ""
  }

  public func openChat(_ id: UUID, restoreDraft: Bool = false) throws {
    guard !isGenerating else { throw PortableChatError.busy }
    if isIncognito, id == chat.id { return }
    let wasIncognito = isIncognito
    let previousChatID = chat.id
    if let saved = try files.loadChat(id: id) {
      isIncognito = false
      beforeIncognito = nil
      chat = saved
      restoreSelection(from: saved)
    } else if restoreDraft {
      isIncognito = false
      beforeIncognito = nil
      if chat.id != id { chat = AgentChat(id: id, primaryAgent: currentAgent(preserveProfile: false)) }
    } else {
      return
    }
    if wasIncognito {
      if replyFailure?.conversationID == previousChatID { replyFailure = nil }
      errorMessage = nil
      status = ""
    }
    configuration.selectedChatID = id
    draft = ""
    try saveSettings()
  }

  public func renameChat(_ id: UUID, to title: String) throws {
    let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else { throw PortableChatError.emptyChatTitle }
    try updateSavedChat(id) { $0.title = title }
  }

  public func saveAgentProfile(_ profile: PortableAgentProfile, creating: Bool) throws {
    _ = try definition(for: profile)
    var profiles = agentProfiles
    if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
      guard !creating else { throw PortableChatError.agentUnavailable }
      profiles[index] = profile
    } else {
      guard creating else { throw PortableChatError.agentUnavailable }
      profiles.append(profile)
    }
    try persistAgentProfiles(profiles)
  }

  public func removeAgentProfile(_ id: UUID) throws {
    try persistAgentProfiles(agentProfiles.filter { $0.id != id })
  }

  private func definition(for profile: PortableAgentProfile, requiresModel: Bool = true) throws -> AgentDefinition {
    guard !profile.name.isEmpty else { throw PortableChatError.emptyAgentName }
    guard providers.contains(where: { $0.id == profile.providerID }) else { throw PortableChatError.providerUnavailable }
    guard !requiresModel || !profile.model.isEmpty else { throw PortableChatError.missingModel }
    let prompt = prompts.first { $0.id == profile.promptID }
    if profile.promptID != nil, prompt == nil { throw PortableChatError.agentPromptUnavailable }
    return profile.definition(prompt: prompt)
  }

  private func persistAgentProfiles(_ profiles: [PortableAgentProfile]) throws {
    var updated = configuration
    updated.agentProfiles = profiles
    try writeSettings(updated)
    configuration = updated
    agentProfiles = profiles
  }

  public func setChatPinned(_ id: UUID, pinned: Bool) throws {
    try updateSavedChat(id) { $0.isPinned = pinned }
  }

  public func setChatArchived(_ id: UUID, archived: Bool) throws {
    try updateSavedChat(id) { $0.isArchived = archived }
  }

  public func deleteChat(_ id: UUID) throws {
    guard !isGenerating || chat.id != id else { throw PortableChatError.busy }
    guard !isIncognito else { throw PortableChatError.chatUnavailable }
    try files.delete(id: id)
    chats.removeAll { $0.id == id }
    guard chat.id == id else { return }
    dismissReplyFailure()
    status = ""
    do { try newChat() } catch { errorMessage = error.localizedDescription }
  }

  private func updateSavedChat(_ id: UUID, change: (inout AgentChat) -> Void) throws {
    guard !isGenerating || chat.id != id else { throw PortableChatError.busy }
    guard !isIncognito, let saved = chats.first(where: { $0.id == id }) else {
      throw PortableChatError.chatUnavailable
    }
    var updated = chat.id == id ? chat : saved
    change(&updated)
    updated.touch()
    try saveChat(updated, evenIfDisposable: true)
    if chat.id == id { chat = updated }
  }

  /// Copies a conversation into the local library without changing the open
  /// conversation or overwriting another version of the same transcript.
  public func importConversation(_ conversation: AgentChat) async throws -> Bool {
    guard chat.id != conversation.id else { return false }
    let files = files
    let saved = try await Task.detached(priority: .userInitiated) {
      try files.save(conversation, replacingExisting: false)
    }.value
    if saved, !chats.contains(where: { $0.id == conversation.id }) {
      chats.append(conversation)
      chats.sort(by: AgentChat.precedes)
    }
    return saved
  }

  private func restoreSelection(from saved: AgentChat) {
    if let provider = providers.first(where: { $0.id == saved.primaryAgent.provider.rawValue }) {
      useProvider(provider, model: saved.primaryAgent.model)
    } else {
      unavailableProviderID = saved.primaryAgent.provider.rawValue
      model = ""
      resetModelDiscovery()
    }
    // A resumed chat keeps its prompt, even if the named template was edited.
    let matching = prompts.first { $0.text == saved.primaryAgent.instructions }
    let namedAgent = PortableAgentProfile.owns(saved.primaryAgent)
    if let matching {
      selectedPromptID = matching.id.uuidString
    } else if namedAgent && saved.primaryAgent.instructions.isEmpty {
      selectedPromptID = ""
    } else {
      let prompt = SystemPrompt(
        name: "\(saved.displayTitle) prompt", text: saved.primaryAgent.instructions)
      prompts.append(prompt)
      selectedPromptID = prompt.id.uuidString
    }
    configuration.prompts = prompts
    configuration.selectedPromptID = selectedPromptID
    if !namedAgent, !hasUnavailableProvider { configuration.provider.defaultModel = model }
  }

  public func discoverModels() {
    guard !isGenerating, !isLoadingModels else { return }
    modelTask = Task { await refreshModels() }
  }

  public func refreshModels() async {
    guard !Task.isCancelled, !isLoadingModels, !isGenerating else { return }
    isLoadingModels = true
    modelDiscoveryError = nil
    hasDiscoveredModels = false
    errorMessage = nil
    defer { isLoadingModels = false }
    do {
      let provider = try makeProvider(providerConfiguration())
      let discovered = try await provider.availableModels()
      try Task.checkCancellation()
      models = discovered
      hasDiscoveredModels = true
      status = "\(models.count) models available"
    } catch {
      if !Task.isCancelled {
        modelDiscoveryError = error.localizedDescription
        errorMessage = error.localizedDescription
      }
    }
  }

  private func resetModelDiscovery() {
    if let modelDiscoveryError, errorMessage == modelDiscoveryError { errorMessage = nil }
    modelDiscoveryError = nil
    hasDiscoveredModels = false
    models = []
  }

  public func sendDraft(
    attachments: [ContentPart] = [], messageID: String = UUID().uuidString,
    onAcceptance: ((Bool) -> Void)? = nil
  ) {
    guard !isGenerating, !isLoadingModels else { onAcceptance?(false); return }
    let text = draft
    let chatID = chat.id
    replyTask = Task {
      guard chat.id == chatID, !Task.isCancelled else { onAcceptance?(false); return }
      await sendText(text, attachments: attachments, messageID: messageID, onAcceptance: onAcceptance)
    }
  }

  public func sendAndWait(_ text: String) async -> Bool {
    let chatID = chat.id
    let message = AgentMessage(role: .user, content: [.text(text)])
    let task = Task {
      guard chat.id == chatID else { return }
      await send(message, titleText: text)
    }
    replyTask = task
    await task.value
    return chat.id == chatID && chat.messages.contains { $0.id == message.id }
  }

  public func send(_ text: String, attachments: [ContentPart] = []) async {
    await sendText(text, attachments: attachments, messageID: UUID().uuidString, onAcceptance: nil)
  }

  private func sendText(
    _ text: String, attachments: [ContentPart], messageID: String, onAcceptance: ((Bool) -> Void)?
  ) async {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty || !attachments.isEmpty else { onAcceptance?(false); return }
    let message = AgentMessage(id: messageID, role: .user, content: (text.isEmpty ? [] : [.text(text)]) + attachments)
    await send(message, titleText: text, onAcceptance: onAcceptance)
  }

  public func retryMessage(_ id: String, restarting: Bool = false) throws {
    guard !isGenerating, !isLoadingModels else { throw PortableChatError.busy }
    guard let position = chat.messages.firstIndex(where: { $0.id == id }),
      chat.messages[position].role == .user else { return }
    let message = chat.messages[position]
    let prefix = restarting ? [] : Array(chat.messages.prefix(position))
    let text = message.content.compactMap { part -> String? in
      if case .text(let text) = part { return text }
      return nil
    }.joined(separator: "\n")
    let chatID = chat.id
    replyTask = Task {
      guard chat.id == chatID, !Task.isCancelled else { return }
      await send(message, titleText: text, replacingMessages: prefix, resetTitle: restarting)
    }
  }

  public func dismissReplyFailure() {
    guard replyFailure?.conversationID == chat.id else { return }
    replyFailure = nil
    if errorConversationID == chat.id { errorMessage = nil }
  }

  private func send(
    _ message: AgentMessage, titleText: String, replacingMessages: [AgentMessage]? = nil, resetTitle: Bool = false,
    onAcceptance: ((Bool) -> Void)? = nil
  ) async {
    var accepted = false
    defer { if !accepted { onAcceptance?(false) } }
    guard !isGenerating, !isLoadingModels else { return }
    errorMessage = nil
    replyFailure = nil
    let id = (onAcceptance == nil ? nil : UUID(uuidString: message.id)) ?? UUID()
    do {
      let connection = try providerConfiguration()
      let incognito = isIncognito
      guard !incognito || IncognitoChat.supports(connection.kind) else {
        throw PortableChatError.incognitoProvider
      }
      guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw PortableChatError.missingModel
      }
      let provider = try makeProvider(connection)
      let previousChat = chat
      if !incognito {
        if !PortableAgentProfile.owns(chat.primaryAgent) { configuration.provider = connection }
        configuration.selectedChatID = chat.id
      }
      chat.primaryAgent = currentAgent()
      if let replacingMessages {
        chat.messages = replacingMessages
      }
      chat.messages.removeAll { $0.role == .system }
      if !chat.primaryAgent.instructions.isEmpty {
        chat.messages.insert(.system(chat.primaryAgent.instructions), at: 0)
      }
      chat.messages.append(message)
      if resetTitle { chat.title = AgentChat.placeholderTitle }
      chat.refreshTitle(from: titleText)
      do {
        if !incognito { try removeReplyCheckpoint() }
        try persistChat()
      } catch {
        chat = previousChat
        throw error
      }
      draft = ""
      accepted = true
      onAcceptance?(true)
      if !incognito { try saveSettings() }
      runID = id
      lastReplyCheckpoint = nil
      isGenerating = true
      streamedText = ""
      streamedReasoning = ""
      status = "Replying…"
      let request = ProviderRequest(
        model: model, messages: chat.messages, toolChoice: .none, options: chat.primaryAgent.options,
        sessionID: chat.sessionID)
      let receive: ProviderEventHandler = { [weak self] event in
        await self?.receive(event, run: id)
      }
      let transcript: [AgentMessage]
      if incognito {
        let response = try await IncognitoChat.$active.withValue(true) {
          try await provider.complete(request, emit: receive)
        }
        transcript = request.messages + [response.message]
      } else if let runTurn {
        transcript = try await runTurn(chat.primaryAgent, request, provider, receive)
      } else {
        let response = try await provider.complete(request, emit: receive)
        transcript = chat.messages + [response.message]
      }
      try Task.checkCancellation()
      guard runID == id else { return }
      chat.messages = transcript
      try persistChat()
      if !incognito { try? removeReplyCheckpoint() }
      if let prompt = transcript.lastIndex(where: { $0.id == message.id }),
        let reply = transcript.dropFirst(prompt + 1).last(where: { reply in
          reply.role == .assistant && reply.content.contains { part in
            if case .text(let text) = part { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return false
          }
        })
      {
        if incognito { privateReplyCompletionID = id }
        else { completedReply = (id, chat.id, reply.id) }
      }
      status = ""
    } catch {
      if runID == id {
        // Keep a partial reply if the interrupted turn never produced a final transcript.
        if chat.messages.last?.id == message.id, let checkpoint = partialReply(run: id) {
          chat.messages.append(checkpoint.message)
        }
        do {
          try persistChat()
          if !isIncognito { try? removeReplyCheckpoint() }
        } catch { errorMessage = error.localizedDescription }
      }
      if error is CancellationError || Task.isCancelled {
        status = "Stopped"
      } else {
        let detail = error.localizedDescription
        errorMessage = detail
        if runID == id {
          errorConversationID = chat.id
          replyFailure = (chat.id, message.id, detail)
        }
        status = ""
      }
    }
    if runID == id {
      trailingReplyCheckpoint?.cancel()
      trailingReplyCheckpoint = nil
      runID = nil
      streamedText = ""
      streamedReasoning = ""
      isGenerating = false
    }
  }

  public func stop() { replyTask?.cancel() }

  public func setMessagePinned(_ id: String, pinned: Bool) throws {
    guard !isGenerating else { throw PortableChatError.busy }
    guard let message = chat.messages.first(where: { $0.id == id }),
      [.user, .assistant].contains(message.role), message.isPinned != pinned else { return }
    var updated = chat
    updated.messages.setMessagePinned(pinned, id: id)
    if !isIncognito { try saveChat(updated) }
    chat = updated
  }

  public func editMessage(_ id: String, text: String) throws {
    guard !isGenerating else { throw PortableChatError.busy }
    guard let i = chat.messages.firstIndex(where: { $0.id == id }),
      [.user, .assistant].contains(chat.messages[i].role), chat.messages[i].toolCalls.isEmpty else { return }
    var transcript = AgentTranscript(messages: chat.messages)
    try transcript.editMessage(at: i, text: text)
    chat.messages = transcript.messages
    try persistChat()
  }

  public func deleteMessage(_ id: String) throws {
    guard !isGenerating else { throw PortableChatError.busy }
    guard let removed = chat.messages.first(where: { $0.id == id }), removed.role != .tool else { return }
    var transcript = AgentTranscript(messages: chat.messages)
    try transcript.removeMessage(id: removed.id)
    chat.messages = transcript.messages
    try persistChat()
    if replyFailure?.promptID == id { dismissReplyFailure() }
  }

  private func receive(_ event: ProviderEvent, run: UUID) {
    guard runID == run else { return }
    switch event {
    case .textDelta(let text):
      streamedText += text
      checkpointReply(run: run)
    case .reasoningDelta(let text): streamedReasoning += text
    default: break
    }
  }

  private func partialReply(run: UUID) -> PortableReplyCheckpoint? {
    guard !streamedText.isEmpty, let promptID = chat.messages.last?.id else { return nil }
    return PortableReplyCheckpoint(chatID: chat.id, promptID: promptID, replyID: run, text: streamedText)
  }

  private func checkpointReply(run: UUID) {
    guard !isIncognito else { return }
    let now = ContinuousClock.now
    if let deadline = lastReplyCheckpoint?.advanced(by: .seconds(2)), now < deadline {
      // Save delayed text even if the provider stalls before sending another chunk.
      if trailingReplyCheckpoint == nil {
        trailingReplyCheckpoint = Task { [weak self] in
          do { try await ContinuousClock().sleep(until: deadline) }
          catch { return }
          guard let self, self.runID == run else { return }
          self.trailingReplyCheckpoint = nil
          self.checkpointReply(run: run)
        }
      }
      return
    }
    guard let checkpoint = partialReply(run: run) else { return }
    trailingReplyCheckpoint?.cancel()
    trailingReplyCheckpoint = nil
    lastReplyCheckpoint = now
    do {
      try MaiJSONCoding.default.makeEncoder().encode(checkpoint).write(to: replyCheckpointURL, options: .atomic)
      status = "Replying…"
    } catch {
      status = "Replying… Partial recovery is unavailable."
    }
  }

  private func recoverReplyCheckpoint() throws {
    guard FileManager.default.fileExists(atPath: replyCheckpointURL.path) else { return }
    let checkpoint = try MaiJSONCoding.default.makeDecoder().decode(
      PortableReplyCheckpoint.self, from: Data(contentsOf: replyCheckpointURL))
    // A finalized or edited conversation takes precedence over an obsolete checkpoint.
    if let index = chats.firstIndex(where: { $0.id == checkpoint.chatID }),
      chats[index].messages.last?.id == checkpoint.promptID,
      chats[index].messages.last?.role == .user
    {
      var recovered = chats[index]
      recovered.messages.append(checkpoint.message)
      try files.save(recovered)
      chats[index] = recovered
    }
    try removeReplyCheckpoint()
  }

  private func removeReplyCheckpoint() throws {
    do { try FileManager.default.removeItem(at: replyCheckpointURL) }
    catch let error as CocoaError where error.code == .fileNoSuchFile { }
  }

  private func currentAgent(preserveProfile: Bool = true) -> AgentDefinition {
    let saved = preserveProfile ? chat.primaryAgent.options : GenerationOptions()
    if isIncognito {
      return IncognitoChat.agent(provider: ProviderID(selectedProviderID), model: model,
        reasoningEffort: saved.reasoningEffort, thinkingBudget: saved.thinkingBudget)
    }
    if preserveProfile, PortableAgentProfile.owns(chat.primaryAgent) {
      var agent = chat.primaryAgent
      agent.provider = ProviderID(selectedProviderID)
      agent.model = model
      agent.instructions = selectedPrompt?.text ?? ""
      agent.systemPrompt = selectedPrompt?.name
      return agent
    }
    return AgentDefinition(
      id: "chat", instructions: selectedPrompt?.text ?? "", provider: ProviderID(selectedProviderID),
      model: model, toolChoice: .none,
      options: .init(reasoningEffort: saved.reasoningEffort, thinkingBudget: saved.thinkingBudget))
  }

  private func providerConfiguration(baseURL: String? = nil, apiKey: String? = nil, model: String? = nil,
    existing: ConfiguredProvider? = nil) throws -> ConfiguredProvider {
    guard existing != nil || unavailableProviderID == nil else { throw PortableChatError.providerUnavailable }
    let value = (baseURL ?? self.baseURL).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: value), let host = url.host, !host.isEmpty,
      ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
      url.user == nil, url.password == nil, url.fragment == nil, url.query == nil
    else { throw PortableChatError.invalidURL }
    var provider = existing ?? configuration.provider
    if let previous = provider.baseURL,
      previous.scheme?.lowercased() != url.scheme?.lowercased()
        || previous.host?.lowercased() != host.lowercased() || previous.port != url.port
    {
      // Headers and other endpoint-specific credential sources belong to their original server.
      provider = ConfiguredProvider(id: provider.id, kind: provider.kind, displayName: provider.displayName,
        timeout: provider.timeout)
    }
    provider.baseURL = url
    provider.apiKey = (apiKey ?? self.apiKey).trimmingCharacters(in: .whitespacesAndNewlines)
    let selectedModel = (model ?? self.model).trimmingCharacters(in: .whitespacesAndNewlines)
    provider.defaultModel = selectedModel.isEmpty ? nil : selectedModel
    try provider.validate()
    return provider
  }

  private func persistChat() throws {
    chat.updatedAt = Date()
    guard !isIncognito else { return }
    try saveChat(chat)
  }

  private func saveChat(_ chat: AgentChat, evenIfDisposable: Bool = false) throws {
    try files.save(chat, evenIfDisposable: evenIfDisposable)
    chats.removeAll { $0.id == chat.id }
    if !chat.isDisposable { chats.append(chat) }
    chats.sort(by: AgentChat.precedes)
  }

  private func saveSettings() throws {
    if let i = providers.firstIndex(where: { $0.id == configuration.provider.id }) {
      providers[i] = configuration.provider
    }
    configuration.providers = providers
    try writeSettings(configuration)
  }

  private func persistProvider(_ provider: ConfiguredProvider) throws {
    var updatedProviders = providers
    if let i = updatedProviders.firstIndex(where: { $0.id == provider.id }) { updatedProviders[i] = provider }
    else { updatedProviders.append(provider) }
    var updated = configuration
    updated.provider = provider
    updated.providers = updatedProviders
    try writeSettings(updated)
    configuration = updated
    providers = updatedProviders
  }

  private func writeSettings(_ configuration: PortableChatConfiguration) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let url = directory.appendingPathComponent("settings.json")
    try MaiJSONCoding.default.makeEncoder().encode(configuration).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }
}
