import MaiCore
import SwiftUI

struct IncognitoChatView: View {
  let settings: AppSettings
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @State private var conversation: Conversation
  @State private var draft = ""
  @State private var streamed = ""
  @State private var error: String?
  @State private var reply: Task<Void, Never>?

  init(settings: AppSettings) {
    self.settings = settings
    let provider = settings.defaultProviderConfiguration
    var conversation = Conversation()
    conversation.title = "Incognito Chat"
    conversation.provider = provider.provider
    conversation.endpointID = provider.endpointID
    conversation.modelID = provider.modelID
    conversation.reasoningLevel = settings.defaultReasoningLevel
    conversation.thinkingBudget = settings.thinkingBudget(for: conversation.endpointID)
    conversation.usesStreaming = settings.streamByDefault
    conversation.folderID = ""
    conversation.toolsEnabled = false
    conversation.enabledTools = []
    conversation.enabledMCPServers = []
    conversation.enabledMCPTools = []
    _conversation = State(initialValue: conversation)
  }

  var body: some View {
    NavigationStack {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 18) {
            if conversation.messages.isEmpty {
              ContentUnavailableView(
                "Incognito Chat", systemImage: "lock",
                description: Text("This chat stays in memory. Tools, memory, and folder context are off."))
            }
            ForEach(conversation.messages) { message in
              messageRow(message.role, text: message.text)
            }
            if !streamed.isEmpty { messageRow(.assistant, text: streamed) }
            if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
            if reply != nil, streamed.isEmpty { ProgressView("Replying…") }
            Color.clear.frame(height: 1).id("latest")
          }
          .padding()
          .frame(maxWidth: 760)
          .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.bottom)
        .onChange(of: streamed) { if !streamed.isEmpty { proxy.scrollTo("latest", anchor: .bottom) } }
        .onChange(of: conversation.messages.count) { proxy.scrollTo("latest", anchor: .bottom) }
      }
      .safeAreaInset(edge: .bottom) {
        HStack(alignment: .bottom) {
          TextField("Message", text: $draft, axis: .vertical)
            .lineLimit(1...6)
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
          if let reply {
            Button("Stop", systemImage: "stop.fill") { reply.cancel() }
              .labelStyle(.iconOnly)
              .buttonStyle(.bordered)
          } else {
            Button("Send", systemImage: "arrow.up", action: send)
              .labelStyle(.iconOnly)
              .buttonStyle(.borderedProminent)
              .keyboardShortcut(.return, modifiers: .command)
              .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          }
        }
        .padding()
        .background(.bar)
      }
      .navigationTitle("Incognito Chat")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { reply?.cancel(); dismiss() }
        }
        ToolbarItem(placement: .primaryAction) { providerMenu }
      }
      .overlay {
        if scenePhase != .active {
          Color(uiColor: .systemBackground).ignoresSafeArea()
        }
      }
    }
    .onDisappear { reply?.cancel() }
  }

  private var providerMenu: some View {
    Menu {
      if settings.appleProviderEnabled {
        Button("Apple") { choose(.apple, model: settings.appleModelID) }
      }
      Button("MLX") { choose(.mlx, model: settings.localMLXModelID) }
      if !settings.isOffline {
        ForEach(settings.openAIEndpoints.filter { $0.isEnabled && IncognitoChat.supports($0.kind) }) { endpoint in
          Button(endpoint.displayName) {
            choose(.openAICompatible, model: endpoint.defaultModel, endpointID: endpoint.id)
          }
        }
      }
    } label: {
      Label("Choose Provider", systemImage: "cpu")
    }
    .disabled(reply != nil)
  }

  private func choose(_ provider: ProviderKind, model: String, endpointID: UUID? = nil) {
    conversation.provider = provider
    conversation.modelID = model
    conversation.endpointID = endpointID
    error = nil
  }

  private func messageRow(_ role: ChatRole, text: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(role.displayName).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
      Text(MessageContentFilter.render(text).visibleText).textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func send() {
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard reply == nil, !text.isEmpty else { return }
    if let message = ChatProviderRouter.preflightMessage(conversation: conversation, settings: settings) {
      error = message
      return
    }
    if conversation.provider == .openAICompatible,
      let endpoint = OpenAICompatibleProvider.selectedEndpoint(for: conversation, settings: settings),
      !IncognitoChat.supports(endpoint.kind)
    {
      error = "Choose a model provider that supports incognito chats."
      return
    }
    error = nil
    draft = ""
    conversation.messages.append(ChatMessage(role: .user, text: text))
    var inference = settings
    inference.contextWindowMode = .full
    inference.includeAssistantResponsesInContext = true
    inference.includeReasoningContentInContext = false
    let request = ChatCompletionRequest(conversation: conversation, settings: inference,
      context: "", assistantMessageID: UUID())
    reply = Task {
      defer { streamed = ""; reply = nil }
      do {
        let response = try await IncognitoChat.$active.withValue(true) {
          try await ChatProviderRouter.complete(request: request) { value in streamed = value }
        }
        try Task.checkCancellation()
        conversation.messages.append(ChatMessage(role: .assistant, text: response))
      } catch is CancellationError {
        if !streamed.isEmpty { conversation.messages.append(ChatMessage(role: .assistant, text: streamed)) }
      } catch {
        conversation.messages.removeLast()
        if draft.isEmpty { draft = text }
        self.error = error.localizedDescription
      }
    }
  }
}
