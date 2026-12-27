import Foundation
import MaiCore

enum OneShotPromptResponseFormat: Sendable {
  case text
  case summary
  case followUpSuggestions(count: Int)

  func checkedContent(_ content: String, response: ProviderResponse) throws -> String {
    if case .summary = self {
      try response.checkSummaryCompletion()
      guard !MessageContentFilter.promptSafeText(from: response.message.text)
        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { throw ChatProviderError.emptyResponse }
    }
    return content
  }
}

struct OneShotPromptRequest: Sendable {
  let title: String
  let prompt: String
  let provider: ProviderKind
  let modelID: String
  let endpointID: UUID?
  var responseFormat: OneShotPromptResponseFormat = .text
  var reasoningLevel: ReasoningLevel = .automatic
  var thinkingBudget: Int?
  var systemPromptID: UUID?
  var systemInstructions: String?
}

struct CompactConversationRequest: Sendable {
  let conversationID: UUID
  let oneShot: OneShotPromptRequest
}

enum ConversationPromptBuilder {
  static let transcriptPlaceholder = "{{transcript}}"

  static func compactPrompt(conversation: Conversation, settings: AppSettings) async -> String? {
    await Task.detached(priority: .userInitiated) {
      compactPromptText(conversation: conversation, template: settings.compactPrompt)
    }.value
  }

  static func compactRequest(
    conversation: Conversation,
    settings: AppSettings,
    prompt: String? = nil
  ) async -> CompactConversationRequest? {
    await Task.detached(priority: .userInitiated) {
      let promptText: String
      if let prompt {
        promptText = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !promptText.isEmpty else { return nil }
      } else {
        guard
          let generated = compactPromptText(
            conversation: conversation,
            template: settings.compactPrompt)
        else { return nil }
        promptText = generated
      }
      let inference = settings.taskConversation(.compact, from: conversation)
      return CompactConversationRequest(
        conversationID: conversation.id,
        oneShot: OneShotPromptRequest(
          title: "Compact",
          prompt: promptText,
          provider: inference.provider,
          modelID: effectiveModelID(for: inference, settings: settings),
          endpointID: inference.endpointID,
          responseFormat: .summary,
          reasoningLevel: inference.reasoningLevel,
          thinkingBudget: inference.thinkingBudget,
          systemPromptID: inference.systemPromptID
        )
      )
    }.value
  }

  static func effectiveModelID(for conversation: Conversation, settings: AppSettings) -> String {
    let model = conversation.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
    if !model.isEmpty { return model }
    switch conversation.provider {
    case .apple: return settings.appleModelID
    case .mlx: return LocalMLXProvider.effectiveModelID(conversation: conversation, settings: settings)
    case .openAICompatible:
      return OpenAICompatibleProvider.selectedEndpoint(for: conversation, settings: settings)?.defaultModel ?? ""
    }
  }

  private static func compactPromptText(conversation: Conversation, template: String) -> String? {
    var transcript = ""
    var count = 0
    for message in conversation.messages {
      guard let msg = message.contextVersion, msg.role != .error else { continue }
      let text = MessageContentFilter.promptSafeText(from: msg.text)
      guard !text.isEmpty else { continue }
      if count > 0 { transcript += "\n\n---\n\n" }
      transcript += "\(msg.role.displayName):\n\(text)"
      count += 1
    }
    guard count >= 2 else { return nil }

    let promptTemplate =
      template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? AppSettings.defaultCompactPrompt
      : template
    if promptTemplate.contains(transcriptPlaceholder) {
      return promptTemplate.replacingOccurrences(of: transcriptPlaceholder, with: transcript)
    }
    return "\(promptTemplate)\n\nTranscript:\n\n\(transcript)"
  }

  static func memoryUpdateRequest(
    conversations: [Conversation],
    settings: AppSettings
  ) async -> OneShotPromptRequest? {
    await Task.detached(priority: .userInitiated) {
      let transcript = AgentMemoryPrompt.transcript(of: conversations.map { MemoryChat($0) })
      guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return nil
      }

      // The notes already recorded travel with the request, so an update
      // merges rather than starting over.
      let prompt = AgentMemoryPrompt.render(
        existing: AgentMemory(text: settings.memory),
        transcript: transcript)
      let defaultProvider = settings.defaultProviderConfiguration
      return OneShotPromptRequest(
        title: "Memory update",
        prompt: prompt,
        provider: defaultProvider.provider,
        modelID: defaultProvider.modelID,
        endpointID: defaultProvider.endpointID,
        responseFormat: .summary
      )
    }.value
  }
}

enum OneShotPromptRunner {
  static func run(_ prompt: OneShotPromptRequest, settings: AppSettings) async throws -> String {
    var settings = settings
    var oneShot = Conversation()
    oneShot.title = prompt.title
    oneShot.provider = prompt.provider
    oneShot.modelID = prompt.modelID
    oneShot.endpointID = prompt.endpointID
    oneShot.reasoningLevel = prompt.reasoningLevel
    oneShot.thinkingBudget = prompt.thinkingBudget
    oneShot.systemPromptID = prompt.systemPromptID
    if let instructions = prompt.systemInstructions {
      let systemPrompt = SystemPrompt(name: prompt.title, text: instructions)
      settings.systemPrompts.append(systemPrompt)
      oneShot.systemPromptID = systemPrompt.id
    }
    oneShot.toolsEnabled = false
    oneShot.enabledTools = []
    oneShot.usesStreaming = false
    oneShot.messages = [ChatMessage(role: .user, text: prompt.prompt)]
    var request = ChatCompletionRequest(
      conversation: oneShot,
      settings: settings,
      context: "",
      assistantMessageID: UUID()
    )
    request.oneShotResponseFormat = prompt.responseFormat
    return try await ChatProviderRouter.complete(request: request) { _ in }
  }
}
