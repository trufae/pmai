import Combine

/// A narrow observation boundary for large view trees that use AppStore for actions but should
/// not be invalidated by every unrelated @Published property on the monolithic store.
@MainActor
final class AppStoreViewObservation: ObservableObject {
  enum Scope {
    case application
    case content
    case chat
    case sidebar
    case settings
  }

  @Published private(set) var revision = 0

  private let scope: Scope
  private var cancellables: Set<AnyCancellable> = []
  private weak var connectedStore: AppStore?
  private var invalidationScheduled = false

  init(scope: Scope) {
    self.scope = scope
  }

  func connect(to store: AppStore) {
    guard connectedStore !== store else { return }
    connectedStore = store
    cancellables.removeAll()
    scheduleInvalidation()

    switch scope {
    case .application:
      observe(store.$settings)
    case .content:
      observe(store.$settings)
      observe(store.$networkPathRevision)
      observe(store.$errorMessage)
      observe(store.$commandOutput)
      observe(store.$pendingWebXDCImports)
      observe(store.$showingWebXDCApps)
      observe(store.$toolCallApprovalRequests)
      observe(store.$autocompactionApprovalRequests)
      observe(store.$runLimitRequests)
      observe(store.$longRunningOperationTimeoutRequests)
    case .chat:
      observe(store.$activeConversation)
      observe(store.$conversationSummaries)
      observe(store.$messageBookmarks)
      observe(store.$recentConversationSummaries)
      observe(store.$selectedConversationID)
      observe(store.$settings)
      observe(store.$respondingConversationIDs)
      observe(store.$agentProcesses)
      observe(store.$queuedUserMessagesByConversationID)
      observe(store.$btwQuestions)
      observe(store.$showingVersion)
      observe(store.$followUpSuggestionsByConversationID)
      observe(store.$generatingFollowUpSourceMessageIDsByConversationID)
      observe(store.$isCompacting)
      observe(store.$endpointStatuses)
      observe(store.$endpointModels)
      observe(store.$endpointModelDescriptors)
      observe(store.$localMLXModelIDs)
      observe(store.$mcpStatuses)
      observe(store.$mcpTools)
      observe(store.$mcpResources)
      observe(store.$draftStorageRevision)
      observe(store.$appleAvailabilityReport)
      observe(store.$appleAvailabilityMessage)
      observe(store.$openAPIServerState)
      observe(store.$pendingLaunchAction)
      observe(store.$sharedImportRequestID)
      observe(store.$pendingConversationImportFiles)
      observe(store.$composerFocusRequestID)
      observe(store.$pendingMessageNavigation)
      observe(store.$browserSession)
      observe(store.$closedBrowserURL)
      observe(store.$activeWebXDCSession)
    case .sidebar:
      observe(store.$conversationSummaries)
      observe(store.$messageBookmarks)
      observe(store.$selectedConversationID)
      observe(store.$selectedConversationIDs)
      observe(store.$settings)
      observe(store.$respondingConversationIDs)
      observe(store.$endpointStatuses)
      observe(store.$endpointModels)
      observe(store.$endpointModelDescriptors)
      observe(store.$localMLXModelIDs)
      observe(store.$appleAvailabilityReport)
      observe(store.$appleAvailabilityMessage)
    case .settings:
      // The Settings form reads endpoint/MCP/model state and settings, but must
      // not be invalidated by high-churn chat state (active conversation,
      // streaming, queued messages, scroll/render bookkeeping).
      observe(store.$settings)
      observe(store.$errorMessage)
      observe(store.$isUpdatingMemory)
      observe(store.$conversationSummaries)
      observe(store.$endpointStatuses)
      observe(store.$endpointModels)
      observe(store.$endpointModelDescriptors)
      observe(store.$endpointVoices)
      observe(store.$localMLXModelIDs)
      observe(store.$mcpStatuses)
      observe(store.$mcpTools)
      observe(store.$mcpResources)
      observe(store.$appleAvailabilityReport)
      observe(store.$appleAvailabilityMessage)
      observe(store.$openAPIServerState)
    }
  }

  private func observe<P: Publisher>(_ publisher: P) where P.Failure == Never {
    // AppStore publishes synchronously on the main actor. Refresh once when
    // connecting, then coalesce each burst before scheduling any more work.
    publisher.dropFirst()
      .sink { [weak self] _ in self?.scheduleInvalidation() }
      .store(in: &cancellables)
  }

  private func scheduleInvalidation() {
    guard !invalidationScheduled else { return }
    invalidationScheduled = true
    Task { @MainActor [weak self] in
      await Task.yield()
      guard let self else { return }
      invalidationScheduled = false
      revision &+= 1
    }
  }
}
