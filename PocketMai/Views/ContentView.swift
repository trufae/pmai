import MaiACP
import MaiCore
import MaiUI
import SwiftUI
import UIKit

struct ContentView: View {
  let store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @StateObject private var screenshotService = ChatScreenshotService()
  @StateObject private var contentStoreObservation = AppStoreViewObservation(scope: .content)
  @StateObject private var chatStoreObservation = AppStoreViewObservation(scope: .chat)
  @StateObject private var sidebarStoreObservation = AppStoreViewObservation(scope: .sidebar)
  @StateObject private var settingsStoreObservation = AppStoreViewObservation(scope: .settings)
  @State private var showingSettings = false
  @State private var showingIncognito = false
  @State private var workspacePage: ChatWorkspacePage = .files
  @State private var workspaceLocationOverride: FileBrowserLocation?
  @State private var showingWorkspace = false
  @State private var workspaceIsMounted = false
  @State private var workspaceContentIsActive = false
  @State private var workspaceDragOffset: CGFloat = 0
  @State private var workspaceTransitionGeneration = 0
  @State private var remoteFolderPickerHost: RemoteAgentBookmark?
  @State private var showingHistory = false
  @State private var isHistoryPanelMounted = false
  @State private var showingFolders = false
  @State private var isFoldersPanelMounted = false
  @State private var showingHosts = false
  @State private var isHostsPanelMounted = false
  @State private var hosts = HostNavigationStore(preferences: .standard)
  @State private var historyDragOffset: CGFloat = 0
  @State private var drawerTransitionGeneration = 0
  @State private var sidebarSelectionGeneration = 0
  @State private var isShowingBookmarksFolder = false
  @State private var sidebarIsCollapsed = false
  @State private var creatingWebXDCApp = false
  @State private var keyboardNavigation = false

  private struct RemoteConnectionLifecycle: Equatable {
    let phase: ScenePhase
    let airplaneModeEnabled: Bool
    let networkPathRevision: Int
  }

  private struct WorktreeLookup: Equatable {
    let locationID: String?
    let canConnect: Bool
    let networkPathRevision: Int
  }

  private var remoteConnectionLifecycle: RemoteConnectionLifecycle {
    .init(phase: scenePhase, airplaneModeEnabled: store.settings.airplaneModeEnabled,
      networkPathRevision: store.networkPathRevision)
  }

  private func chatNavigation(in layout: AdaptiveChatLayout, height: CGFloat) -> some View {
    NavigationStack {
      ChatViewContent(
        key: ChatView.RenderInvalidationKey(
          isLandscape: layout.chatWidth > height,
          selectedConversationID: store.selectedConversationID,
          selectedConversationIsLoading: store.selectedConversationIsLoading,
          appearance: store.settings.appearance,
          renderMarkdownInChat: store.settings.renderMarkdownInChat,
          renderMarkdownImagesInChat: store.settings.renderMarkdownImagesInChat,
          sidebarIsPinned: layout.pinsSidebar,
          canPinSidebar: layout.canPinSidebar)
      ) {
        ChatView(
          storeObservation: chatStoreObservation,
          remoteChat: hosts.selectedHost.flatMap { host in
            hosts.selectedConversation.map {
              RemoteAgentChat(
                bookmark: host, conversation: $0, isOffline: { store.settings.isOffline })
            }
          },
          store: store,
          remoteHosts: hosts.selectedHost == nil ? nil : hosts,
          onShowHistory: { toggleHistoryPanel(in: layout) },
          onNewChat: {
            if hosts.selectedHost == nil {
              newLocalConversation()
            } else {
              newRemoteConversation()
            }
          },
          onNewIncognitoChat: newIncognitoChat,
          onRemoteChatReady: { hosts.activeChat = $0 },
          onShowRemoteFolders: { setDrawerDepth(2, animation: historyPanelAnimation) },
          onShowWorkspace: { showWorkspace($0) }
        )
      }
      .equatable()
      .environment(\.chatKeyboardActive, keyboardShortcutsEnabled && !keyboardNavigation
        && !showingWorkspace && (layout.pinsSidebar || !showingHistory))
      .id(
        hosts.selectedHost.map {
          "\($0.id):\($0.url):\($0.revision?.uuidString ?? ""):\(hosts.selectedConversationID?.uuidString ?? "")"
        } ?? "local")
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var panelLayout: some View {
    GeometryReader { proxy in
      let layout = AdaptiveChatLayout(
        width: proxy.size.width, isRegularWidth: horizontalSizeClass == .regular,
        sidebarIsCollapsed: sidebarIsCollapsed)
      let panelWidth = layout.panelWidth
      let requestedDepth = showingHosts ? 3 : (showingFolders ? 2 : (showingHistory ? 1 : 0))
      let drawerDepth = max(requestedDepth, layout.pinsSidebar ? 1 : 0)
      let basePanelOffset = CGFloat(drawerDepth) * panelWidth
      let panelOffset = min(max(basePanelOffset + historyDragOffset, 0), panelWidth * 3)
      let sidebarOffset = layout.pinsSidebar ? 0 : max(panelOffset - panelWidth, 0)
      let foldersOffset = layout.pinsSidebar ? 0 : max(panelOffset - panelWidth * 2, 0)
      let revealProgress = min(panelOffset / panelWidth, 1)
      let hostsVisible = layout.pinsSidebar ? drawerDepth == 3 : panelOffset > panelWidth * 2
      let foldersVisible = layout.pinsSidebar ? drawerDepth == 2 : panelOffset > panelWidth
      let historyVisible = layout.pinsSidebar ? drawerDepth == 1 : panelOffset > 0
      let workspaceWidth = ChatWorkspaceDrag.panelWidth(for: layout.chatWidth)
      let workspaceOffset = min(max((showingWorkspace ? workspaceWidth : 0) + workspaceDragOffset, 0), workspaceWidth)

      ZStack(alignment: .leading) {
        if isHostsPanelMounted {
          HostsView(hosts: hosts, onSelectHost: selectHost)
            .equatable()
            .environment(\.sidebarKeyboardActive, keyboardNavigation && hostsVisible && keyboardShortcutsEnabled)
            .ignoresSafeArea(.container, edges: .horizontal)
            .frame(width: panelWidth).frame(maxHeight: .infinity)
            .background { SidebarPanelBackground() }
            .transition(.identity)
            .opacity(layout.pinsSidebar && !hostsVisible ? 0 : 1)
            .allowsHitTesting(panelOffset >= panelWidth * 3)
            .accessibilityHidden(panelOffset < panelWidth * 3)
            .zIndex(-1)
        }
        if isFoldersPanelMounted {
          Group {
            if hosts.selectedHost != nil {
              RemoteFoldersView(
                hosts: hosts, isOffline: store.settings.isOffline,
                onShowHosts: { setDrawerDepth(3, animation: historyPanelAnimation) },
                onSelectFolder: { cwd in
                  setDrawerDepth(1, animation: historyPanelAnimation) {
                    hosts.selectFolder(cwd)
                    hosts.resumeConnections(isOffline: store.settings.isOffline)
                  }
                }, onChooseFolder: { remoteFolderPickerHost = hosts.selectedHost },
                isVisible: foldersVisible && !showingHosts,
                onBrowseFiles: { browseFiles(cwd: $0) },
                onOpenTerminal: { showRemoteTerminal(cwd: $0) })
                .equatable()
            } else {
              ConversationFoldersView(
                storeObservation: sidebarStoreObservation,
                store: store,
                isShowingBookmarks: isShowingBookmarksFolder,
                onSelectFolder: { folderID in
                  sidebarSelectionGeneration += 1
                  setDrawerDepth(1, animation: historyPanelAnimation) {
                    isShowingBookmarksFolder = false
                    store.selectConversationFolder(folderID)
                  }
                },
                onSelectBookmarks: {
                  isShowingBookmarksFolder = true
                  setDrawerDepth(1, animation: historyPanelAnimation)
                },
                onShowHosts: { setDrawerDepth(3, animation: historyPanelAnimation) },
                onBrowseFiles: { browseFiles(folderID: $0) }
              )
              .equatable()
            }
          }
          .environment(\.sidebarKeyboardActive, keyboardNavigation && foldersVisible && !showingHosts && keyboardShortcutsEnabled)
          .ignoresSafeArea(.container, edges: .horizontal)
          .frame(width: panelWidth)
          .frame(maxHeight: .infinity)
          .background { SidebarPanelBackground() }
          .transition(.identity)
          .opacity(layout.pinsSidebar && !foldersVisible ? 0 : 1)
          .allowsHitTesting(panelOffset >= panelWidth * 2 && panelOffset < panelWidth * 3)
          .accessibilityHidden(panelOffset < panelWidth * 2 || panelOffset >= panelWidth * 3)
          .geometryGroup()
          .offset(x: foldersOffset)
          .zIndex(0)
        }

        if isHistoryPanelMounted {
          Group {
            if hosts.selectedHost != nil {
              RemoteConversationsView(
                hosts: hosts,
                onShowFolders: { setDrawerDepth(2, animation: historyPanelAnimation) },
                onSelectConversation: { id in
                  closeHistoryPanel { hosts.selectConversation(id) }
                },
                onNewChat: newRemoteConversation,
                onShowSettings: { showingSettings = true },
                isVisible: historyVisible && !showingFolders)
                .equatable()
            } else {
              SidebarView(
                storeObservation: sidebarStoreObservation,
                store: store,
                showingSettings: $showingSettings,
                isShowingBookmarks: $isShowingBookmarksFolder,
                isVisible: historyVisible && !showingFolders,
                onSelectConversation: selectConversationFromSidebar,
                onSelectBookmarkedMessage: selectBookmarkedMessageFromSidebar,
                onNewChat: newLocalConversation,
                onShowFolders: { setDrawerDepth(2, animation: historyPanelAnimation) },
                onDismiss: { closeHistoryPanel() }
              )
              .equatable()
            }
          }
          .environment(\.sidebarKeyboardActive, keyboardNavigation && historyVisible && !showingFolders && keyboardShortcutsEnabled)
          .ignoresSafeArea(.container, edges: .horizontal)
          .frame(width: panelWidth)
          .frame(maxHeight: .infinity)
          .background { SidebarPanelBackground() }
          .overlay { SidebarDistanceTone(progress: revealProgress) }
          .transition(.identity)
          .opacity(layout.pinsSidebar && !historyVisible ? 0 : 1)
          .allowsHitTesting(panelOffset >= panelWidth && panelOffset < panelWidth * 2)
          .accessibilityHidden(panelOffset < panelWidth || panelOffset >= panelWidth * 2)
          .geometryGroup()
          .offset(x: sidebarOffset)
          .zIndex(1)
        }

        if workspaceIsMounted {
          workspacePanel
            .frame(width: workspaceWidth)
            .frame(maxHeight: .infinity)
            .gesture(workspaceCloseGesture(width: workspaceWidth))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.trailing, layout.pinsSidebar ? 8 : 0)
            .padding(.vertical, layout.pinsSidebar ? 8 : 0)
            .ignoresSafeArea(.container, edges: .horizontal)
            .allowsHitTesting(showingWorkspace)
            .accessibilityHidden(!showingWorkspace)
            .zIndex(1.5)
        }

        ZStack {
          ChatScreenBackground()

          chatNavigation(in: layout, height: proxy.size.height)
        }
        .ignoresSafeArea(.container, edges: .horizontal)
        .frame(width: layout.chatWidth)
        .frame(maxHeight: .infinity)
        .allowsHitTesting(!showingWorkspace && (layout.pinsSidebar || panelOffset == 0))
        .accessibilityHidden(showingWorkspace)
        .gesture(ChatWorkspacePan(
          isEnabled: !showingWorkspace && panelOffset <= (layout.pinsSidebar ? panelWidth : 0)
            && keyboardShortcutsEnabled,
          drag: ChatWorkspaceDrag(panelWidth: workspaceWidth, isOpen: false), onChanged: { offset in
            if offset > 0, !workspaceIsMounted {
              workspaceTransitionGeneration += 1
              workspaceLocationOverride = nil
              workspaceIsMounted = true
            }
            workspaceDragOffset = offset
          }, onEnded: { open in
            if !showingWorkspace { setWorkspaceVisible(open) }
          }))
        .overlay {
          // Keep one scrim across interrupted swipes instead of inserting/removing fades.
          Color.black.opacity(layout.pinsSidebar ? 0 : Double(revealProgress) * 0.25)
            .ignoresSafeArea(.container)
            .contentShape(Rectangle())
            .allowsHitTesting(!layout.pinsSidebar && panelOffset > 0)
            .accessibilityHidden(true)
            .onTapGesture { closeHistoryPanel() }
        }
        .mask {
          RoundedRectangle(
            cornerRadius: layout.pinsSidebar ? 24 : (panelOffset > 0 || workspaceOffset > 0 ? 28 : 0),
            style: .continuous)
            .ignoresSafeArea(.container, edges: layout.pinsSidebar ? [] : .all)
        }
        .overlay {
          if layout.pinsSidebar {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
              .strokeBorder(.primary.opacity(0.06), lineWidth: 1)
              .allowsHitTesting(false)
          }
        }
        .padding(.leading, layout.sidebarInset)
        .padding(.vertical, layout.pinsSidebar ? 8 : 0)
        .padding(.trailing, layout.pinsSidebar ? 8 : 0)
        // Move the opaque background, mask, and native scroll views as one surface.
        .geometryGroup()
        .offset(x: (layout.pinsSidebar ? 0 : panelOffset) - workspaceOffset)
        .overlay(alignment: .leading) {
          if showingWorkspace {
            Color.black.opacity(0.24)
              .frame(width: max(0, layout.chatWidth - workspaceWidth))
              .ignoresSafeArea(.container, edges: .vertical)
              .padding(.leading, layout.sidebarInset)
              .onTapGesture { setWorkspaceVisible(false) }
              .gesture(workspaceCloseGesture(width: workspaceWidth))
              .accessibilityHidden(true)
          }
        }
        .zIndex(2)
      }
      .background(Color(uiColor: .systemGroupedBackground))
      .background { keyboardShortcuts(in: layout, depth: drawerDepth) }
      .background {
        HistoryPanelPanBridge(
          isEnabled: !showingWorkspace && workspaceDragOffset == 0
            && !layout.pinsSidebar && !showingSettings && store.activeToolCallApprovalRequest == nil
            && store.activeAutocompactionApprovalRequest == nil
            && store.activeRunLimitRequest == nil
            && store.activeLongRunningOperationTimeoutRequest == nil,
          hapticsEnabled: store.settings.appearance.hapticsEnabled,
          drawerDepth: drawerDepth,
          panelWidth: panelWidth,
          onChanged: { offset in
            // A new drag can reveal panels before the previous settling animation finishes.
            drawerTransitionGeneration += 1
            let nextOffset = min(max(CGFloat(drawerDepth) * panelWidth + offset, 0), panelWidth * 3)
            if nextOffset > 0 {
              mountHistoryPanel()
            }
            if nextOffset > panelWidth {
              isFoldersPanelMounted = true
            }
            if nextOffset > panelWidth * 2 { isHostsPanelMounted = true }
            historyDragOffset = offset
          },
          onEnded: { depth in
            setDrawerDepth(depth, animation: historyPanelAnimation, hapticOnCompletion: false)
          }
        )
      }
      .onChange(of: layout.pinsSidebar, initial: true) { _, pinsSidebar in
        // Keep ChatView in the same hierarchy so resizing preserves its composer,
        // live voice session, and scroll position.
        historyDragOffset = 0
        if pinsSidebar { mountHistoryPanel() }
      }
    }
  }

  private var contentWithSheets: some View {
    panelLayout.sheet(isPresented: $showingSettings) {
      SettingsView(store: store, storeObservation: settingsStoreObservation)
        .environmentObject(store)
    }
    .fullScreenCover(isPresented: $showingIncognito) {
      IncognitoChatView(settings: store.settings)
    }
    .onChange(of: showingIncognito) { _, isPresented in
      screenshotService.isIncognitoPresented = isPresented
    }
    .sheet(item: $remoteFolderPickerHost) { host in
      FileBrowserView(location: .remote(host, cwd: host.cwd), onSelectRemoteFolder: { cwd in
        selectRemoteFolder(cwd, on: host)
      }).environmentObject(store)
    }
    .sheet(item: pendingConversationImportFileBinding) { file in
      NavigationStack {
        SettingsImportView(initialFile: file) {
          store.finishConversationImportFile(id: file.id)
        }
      }
      .environmentObject(store)
    }
    .sheet(
      isPresented: Binding(
        get: { store.showingWebXDCApps },
        set: { store.showingWebXDCApps = $0 }),
      onDismiss: {
        store.pendingWebXDCImports.removeAll()
        if creatingWebXDCApp {
          creatingWebXDCApp = false
          openWebXDCBuilder()
        }
      }
    ) {
      WebXDCAppsPanel(onCreate: {
        creatingWebXDCApp = true
        store.showingWebXDCApps = false
      })
        .environmentObject(store)
    }
    .onChange(of: showingSettings) { _, isShowing in
      // The chat view keeps rendering behind the sheet; pausing streamed-text
      // publications while Settings is open stops the message list from doing
      // main-thread layout/scroll work ~8×/sec and starving the Settings UI.
      store.streamingTextStore.setPublishingSuspended(isShowing)
    }
  }

  private var contentWithApprovals: some View {
    contentWithSheets.fullScreenCover(item: approvalBinding) { approval in
      Group {
        switch approval {
        case .tool(let request): ToolCallApprovalView(request: request)
        case .compaction(let request): AutocompactionApprovalView(request: request)
        }
      }
      .environmentObject(store)
      .interactiveDismissDisabled()
    }
    .userQuestions(store.questions)
    .onChange(of: store.activeToolCallApprovalRequest?.id) { _, requestID in
      // An approval is a blocking decision. Dismiss any ordinary sheet so the
      // confirmation cannot be queued behind it while the assistant waits.
      if requestID != nil { showingSettings = false }
    }
    .onChange(of: store.activeAutocompactionApprovalRequest?.id) { _, requestID in
      if requestID != nil { showingSettings = false }
    }
    .onChange(of: store.activeRunLimitRequest?.id) { _, requestID in
      if requestID != nil { showingSettings = false }
    }
  }

  private var contentWithRunAlerts: some View {
    contentWithApprovals.alert(
      store.activeRunLimitRequest?.kind.title ?? "Run limit reached",
      isPresented: runLimitBinding,
      presenting: store.activeRunLimitRequest
    ) { request in
      Button("Continue without this limit") {
        store.resolveRunLimit(id: request.id, decision: .continueWithoutLimit)
      }
      Button("Stop", role: .cancel) {
        store.resolveRunLimit(id: request.id, decision: .stop)
      }
    } message: { request in
      Text("\(request.conversationTitle) is paused at \(request.limit). Continue turns off this limit for this chat until the app closes. Stop keeps the work so far.")
    }
    .alert(
      store.activeLongRunningOperationTimeoutRequest?.context.promptTitle
        ?? "Operation is still running",
      isPresented: longRunningOperationTimeoutBinding,
      presenting: store.activeLongRunningOperationTimeoutRequest
    ) { request in
      Button("Continue") {
        store.continueLongRunningOperation(id: request.id)
      }
      Button("Skip") {
        store.skipLongRunningOperation(id: request.id)
      }
      Button("Interrupt", role: .destructive) {
        store.interruptLongRunningOperation(id: request.id)
      }
    } message: { request in
      Text(request.context.promptMessage)
    }
  }

  private var contentWithCommandOutput: some View {
    contentWithRunAlerts.sheet(isPresented: Binding(
      get: { store.commandOutput != nil },
      set: { if !$0 { store.commandOutput = nil } }
    )) {
      NavigationStack {
        ScrollView {
          Text(store.commandOutput ?? "")
            .font(.body.monospaced()).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .navigationTitle("Command output")
        .toolbar { Button("Done") { store.commandOutput = nil } }
      }
    }
    .errorAlert(
      "Error", message: Binding(get: { store.errorMessage }, set: { store.errorMessage = $0 }),
      isEnabled: store.activeToolCallApprovalRequest == nil
        && store.activeAutocompactionApprovalRequest == nil
        && store.activeRunLimitRequest == nil)
  }

  var body: some View {
    contentWithCommandOutput.background(ChatScreenshotServiceInstaller(service: screenshotService))
    .onAppear {
      contentStoreObservation.connect(to: store)
      chatStoreObservation.connect(to: store)
      settingsStoreObservation.connect(to: store)
      screenshotService.store = store
      store.drainPendingSharedLaunchCommand()
    }
    .onChange(of: scenePhase) { _, phase in
      store.handleScenePhaseChange(phase)
      if phase == .active {
        store.refreshAppleIntelligenceAvailabilityInBackground()
        store.refreshLocalMLXModelsInBackground()
        store.drainPendingSharedLaunchCommand()
      }
    }
    .task(id: remoteConnectionLifecycle) { await updateRemoteConnections() }
    .task(id: WorktreeLookup(locationID: hosts.selectedWorkspaceLocation?.id,
      canConnect: scenePhase != .background && !store.settings.isOffline
        && hosts.selectedHost?.requiresApproval != true, networkPathRevision: store.networkPathRevision)) {
      if scenePhase != .background, !store.settings.isOffline, let location = hosts.selectedWorkspaceLocation {
        await hosts.refreshWorktree(for: location)
      }
    }
    .onChange(of: hosts.remotes.connections.map(\.id)) { _, ids in
      if let id = hosts.selectedHostID, !ids.contains(id) {
        hosts.selectHost(nil, isOffline: store.settings.isOffline)
      }
    }
    .onChange(of: hosts.selectedHost?.revision) { _, _ in
      if hosts.selectedHost != nil {
        hosts.selectHost(hosts.selectedHostID, isOffline: store.settings.isOffline)
      }
    }
    .tint(selectedHostTint)
    .accentColor(selectedHostTint)
    .environment(hosts)
  }

  private var keyboardShortcutsEnabled: Bool {
    !showingSettings && remoteFolderPickerHost == nil && store.pendingConversationImportFiles.isEmpty
      && !store.showingWebXDCApps && store.commandOutput == nil
      && store.activeToolCallApprovalRequest == nil
      && store.activeAutocompactionApprovalRequest == nil && store.activeRunLimitRequest == nil
      && store.activeLongRunningOperationTimeoutRequest == nil
  }

  @ViewBuilder
  private func keyboardShortcuts(in layout: AdaptiveChatLayout, depth: Int) -> some View {
    if keyboardShortcutsEnabled {
      KeyboardAction(title: "Settings", key: ",") { showingSettings = true }
      KeyboardAction(title: "Focus Message", key: "l") {
        setWorkspaceVisible(false)
        closeHistoryPanel { store.requestComposerFocus() }
      }
      KeyboardAction(title: "Toggle Workspace", key: "e", modifiers: [.command, .control]) {
        if showingWorkspace { setWorkspaceVisible(false) } else { showWorkspace(workspacePage) }
      }
      if showingWorkspace {
        KeyboardAction(title: "Close Workspace", key: .escape, modifiers: []) {
          setWorkspaceVisible(false)
        }
      }
      KeyboardAction(title: "New Chat", key: "n") {
        if hosts.selectedHost == nil { newLocalConversation() } else { newRemoteConversation() }
      }
      .disabled(store.selectedConversationIsLoading || hosts.selectedHost?.requiresApproval == true)
      KeyboardAction(title: "New Incognito Chat", key: "n", modifiers: [.command, .option]) {
        newIncognitoChat()
      }
      KeyboardAction(title: "Toggle Sidebar", key: "s", modifiers: [.command, .control]) {
        if keyboardNavigation {
          if layout.pinsSidebar { sidebarIsCollapsed = true }
          closeHistoryPanel()
        } else {
          sidebarIsCollapsed = false
          keyboardNavigation = true
          setDrawerDepth(max(depth, 1), animation: historyPanelAnimation)
        }
      }
      KeyboardAction(title: "Back to Folders or Hosts", key: "[") {
        sidebarIsCollapsed = false
        keyboardNavigation = true
        setDrawerDepth(min(depth + 1, 3), animation: historyPanelAnimation)
      }
      if showingHistory || keyboardNavigation {
        KeyboardAction(title: "Forward to Chat", key: "]") {
          if depth > 1 {
            keyboardNavigation = true
            setDrawerDepth(depth - 1, animation: historyPanelAnimation)
          } else {
            closeHistoryPanel()
          }
        }
        KeyboardAction(title: "Close Sidebar", key: .escape, modifiers: []) {
          closeHistoryPanel()
        }
      }
    }
  }

  private func updateRemoteConnections() async {
    await hosts.restoreSelection()
    guard !Task.isCancelled else { return }
    if store.settings.airplaneModeEnabled {
      hosts.suspendConnections()
      await ForwirohRemote.shared.closeWhenOffline()
    } else if scenePhase == .background {
      hosts.suspendConnections()
    } else if scenePhase == .active {
      // A transient NWPath update can recover without closing the endpoint.
      await ForwirohRemote.shared.networkChanged()
      guard !Task.isCancelled else { return }
      hosts.resumeConnections(isOffline: store.settings.isOffline)
    }
  }

  private var selectedHostTint: Color? {
    guard let host = hosts.selectedHost else { return store.effectiveTintColor }
    return host.accentColor.flatMap { ConversationFolderTint(rawIdentifier: $0) }?.color
      ?? store.settings.appearance.tintColor
  }

  private func selectConversationFromSidebar(_ id: UUID) {
    guard id != store.selectedConversationID else {
      store.markConversationRead(id: id)
      closeHistoryPanel()
      return
    }

    sidebarSelectionGeneration += 1
    let selectionGeneration = sidebarSelectionGeneration
    Task {
      await store.preloadConversation(id: id)
    }
    closeHistoryPanel {
      guard sidebarSelectionGeneration == selectionGeneration else { return }
      Task { @MainActor in
        guard sidebarSelectionGeneration == selectionGeneration else { return }
        await store.selectConversation(id: id)
      }
    }
  }

  private var pendingConversationImportFileBinding: Binding<PendingConversationImportFile?> {
    Binding {
      store.pendingConversationImportFiles.first
    } set: { file in
      guard case .none = file,
        let current = store.pendingConversationImportFiles.first
      else { return }
      store.finishConversationImportFile(id: current.id)
    }
  }

  private func selectBookmarkedMessageFromSidebar(
    conversationID: UUID,
    messageID: UUID
  ) {
    sidebarSelectionGeneration += 1
    let selectionGeneration = sidebarSelectionGeneration

    if conversationID == store.selectedConversationID {
      store.markConversationRead(id: conversationID)
      closeHistoryPanel {
        guard sidebarSelectionGeneration == selectionGeneration else { return }
        store.requestNavigationToMessage(messageID, in: conversationID)
      }
      return
    }

    Task {
      await store.preloadConversation(id: conversationID)
    }
    closeHistoryPanel {
      guard sidebarSelectionGeneration == selectionGeneration else { return }
      Task { @MainActor in
        guard sidebarSelectionGeneration == selectionGeneration else { return }
        await store.selectConversation(id: conversationID)
        guard sidebarSelectionGeneration == selectionGeneration else { return }
        store.requestNavigationToMessage(messageID, in: conversationID)
      }
    }
  }

  private func closeHistoryPanel(completion: (() -> Void)? = nil) {
    setDrawerDepth(0, animation: historyPanelAnimation, completion: completion)
  }

  private func selectHost(_ id: UUID?) {
    sidebarSelectionGeneration += 1
    setDrawerDepth(2, animation: historyPanelAnimation) {
      hosts.selectHost(id, isOffline: store.settings.isOffline)
    }
  }

  private func newRemoteConversation() {
    closeHistoryPanel { _ = hosts.newConversation() }
  }

  private func selectRemoteFolder(_ cwd: String, on host: RemoteAgentBookmark) {
    closeHistoryPanel {
      guard let selected = hosts.selectedHost, selected.id == host.id,
        selected.revision == host.revision, selected.requiresApproval != true,
        !store.settings.isOffline else { return }
      hosts.remotes.addFolder(hostID: host.id, cwd: cwd)
      hosts.selectFolder(cwd)
      hosts.resumeConnections(isOffline: store.settings.isOffline)
    }
  }

  private func newLocalConversation() {
    sidebarSelectionGeneration += 1
    closeHistoryPanel {
      isShowingBookmarksFolder = false
      store.newConversation()
    }
  }

  private func newIncognitoChat() {
    setWorkspaceVisible(false)
    closeHistoryPanel { showingIncognito = true }
  }

  private func openWebXDCBuilder() {
    sidebarSelectionGeneration += 1
    hosts.selectHost(nil, isOffline: store.settings.isOffline)
    isShowingBookmarksFolder = false
    setWorkspaceVisible(false)
    closeHistoryPanel()
    store.newWebXDCConversation()
  }

  private func browseFiles(folderID: String? = nil, cwd: String? = nil) {
    do {
      let location: FileBrowserLocation
      if let host = hosts.selectedHost {
        location = .remote(host, cwd: cwd ?? hosts.selectedFolderID ?? host.cwd)
      } else {
        var conversation = store.currentConversation ?? Conversation()
        if let folderID { conversation.folderID = folderID; conversation.workingFolder = nil }
        let resolved = try FileWorkspaceTool.context(for: conversation, settings: store.settings)
        location = .local(resolved.context)
      }
      showWorkspace(.files, location: location)
    } catch { store.errorMessage = error.localizedDescription }
  }

  private func showRemoteTerminal(host: RemoteAgentBookmark? = nil, cwd: String? = nil) {
    guard let host = host ?? hosts.selectedHost else { return }
    guard host.requiresApproval != true else {
      store.errorMessage = "Approve this device on the remote host first."
      return
    }
    guard !store.settings.isOffline else {
      store.errorMessage = "Turn off Airplane Mode in Settings to open a remote terminal."
      return
    }
    showWorkspace(.terminal, location: .remote(host, cwd: cwd ?? hosts.selectedFolderID ?? host.cwd))
  }

  private var workspacePanel: some View {
    ChatWorkspacePanel(
      store: store, storeObservation: chatStoreObservation, hosts: hosts,
      locationOverride: workspaceLocationOverride, page: $workspacePage,
      isVisible: workspaceContentIsActive,
      onClose: { setWorkspaceVisible(false) },
      onInsertPath: { path in
        let id = hosts.selectedHost == nil ? store.selectedConversationID : hosts.selectedConversationID
        guard let id else { return }
        setWorkspaceVisible(false) { store.insertWorkspacePath(path, in: id) }
      },
      onInsertText: { text in
        let id = hosts.selectedHost == nil ? store.selectedConversationID : hosts.selectedConversationID
        guard let id else { return }
        setWorkspaceVisible(false) { store.insertWorkspaceText(text, in: id) }
      },
      onBrowseWorktree: { showWorkspace(.files, location: $0) })
  }

  private func workspaceCloseGesture(width: CGFloat) -> ChatWorkspacePan {
    ChatWorkspacePan(
      isEnabled: showingWorkspace && keyboardShortcutsEnabled,
      drag: ChatWorkspaceDrag(panelWidth: width, isOpen: true),
      onChanged: { workspaceDragOffset = $0 },
      onEnded: { open in
        if showingWorkspace { setWorkspaceVisible(open) }
      })
  }

  private func showWorkspace(_ page: ChatWorkspacePage, location: FileBrowserLocation? = nil) {
    workspacePage = page
    workspaceLocationOverride = location
    closeHistoryPanel()
    setWorkspaceVisible(true)
  }

  private func setWorkspaceVisible(_ visible: Bool, completion: (() -> Void)? = nil) {
    guard visible || workspaceIsMounted else { completion?(); return }
    workspaceTransitionGeneration += 1
    let generation = workspaceTransitionGeneration
    if visible {
      workspaceIsMounted = true
      workspaceContentIsActive = true
      if !showingWorkspace {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
      }
    }
    withAnimation(historyPanelAnimation, completionCriteria: .removed) {
      showingWorkspace = visible
      workspaceDragOffset = 0
    } completion: {
      guard generation == workspaceTransitionGeneration else { return }
      if !visible {
        workspaceIsMounted = false
        workspaceContentIsActive = false
        workspaceLocationOverride = nil
      }
      completion?()
    }
  }

  private func toggleHistoryPanel(in layout: AdaptiveChatLayout) {
    if layout.canPinSidebar {
      withAnimation(historyPanelAnimation) { sidebarIsCollapsed.toggle() }
      setDrawerDepth(0, animation: historyPanelAnimation)
    } else {
      setDrawerDepth(showingHistory ? 0 : 1, animation: historyPanelAnimation)
    }
  }

  private var historyPanelAnimation: Animation {
    reduceMotion ? .linear(duration: 0) : .interactiveSpring(response: 0.32, dampingFraction: 0.86)
  }

  private func setDrawerDepth(
    _ requestedDepth: Int,
    animation: Animation,
    hapticOnCompletion: Bool = true,
    completion: (() -> Void)? = nil
  ) {
    let depth = min(max(requestedDepth, 0), 3)
    if depth > 0 && showingWorkspace { setWorkspaceVisible(false) }
    let restoreFocus = depth == 0 && keyboardNavigation
    if depth == 0 { keyboardNavigation = false }
    drawerTransitionGeneration += 1
    let transitionGeneration = drawerTransitionGeneration
    if depth > 0 {
      mountHistoryPanel()
    }
    if depth > 1 {
      isFoldersPanelMounted = true
    }
    if depth > 2 { isHostsPanelMounted = true }
    let previousDepth = showingHosts ? 3 : (showingFolders ? 2 : (showingHistory ? 1 : 0))
    withAnimation(animation, completionCriteria: .removed) {
      showingHistory = depth > 0
      showingFolders = depth > 1
      showingHosts = depth > 2
      historyDragOffset = 0
    } completion: {
      // An interrupted swipe must not apply an obsolete selection or start a connection.
      guard drawerTransitionGeneration == transitionGeneration else { return }
      if hapticOnCompletion && previousDepth != depth {
        store.sidebarVisibilitySettled()
      }
      // Retain lazily mounted panels, including their scroll and search state.
      completion?()
      if restoreFocus { store.requestComposerFocus() }
    }
  }

  private func mountHistoryPanel() {
    guard !isHistoryPanelMounted else { return }
    sidebarStoreObservation.connect(to: store)
    isHistoryPanelMounted = true
  }

  private enum ApprovalPresentation: Identifiable {
    case tool(ToolCallApprovalRequest)
    case compaction(AutocompactionApprovalRequest)

    var id: UUID {
      switch self {
      case .tool(let request): request.id
      case .compaction(let request): request.id
      }
    }
  }

  private var approvalBinding: Binding<ApprovalPresentation?> {
    Binding(
      get: {
        if let request = store.activeToolCallApprovalRequest {
          // The visible runner presents approvals above its web view.
          if store.activeWebXDCSession?.pocketmai.isActive == true { return nil }
          return .tool(request)
        }
        if let request = store.activeAutocompactionApprovalRequest { return .compaction(request) }
        return nil
      },
      set: { _ in }
    )
  }

  private var longRunningOperationTimeoutBinding: Binding<Bool> {
    Binding(
      // Keep the approval surface foremost; the timeout decision remains queued
      // and is presented as soon as the approval is resolved.
      get: {
        store.activeToolCallApprovalRequest == nil
          && store.activeAutocompactionApprovalRequest == nil
          && store.activeRunLimitRequest == nil
          && store.activeWebXDCSession?.pocketmai.isActive != true
          && store.activeLongRunningOperationTimeoutRequest != nil
      },
      set: { _ in })
  }

  private var runLimitBinding: Binding<Bool> {
    Binding(
      get: {
        store.activeToolCallApprovalRequest == nil
          && store.activeAutocompactionApprovalRequest == nil
          && store.activeWebXDCSession?.pocketmai.isActive != true
          && store.activeRunLimitRequest != nil
      },
      set: { _ in })
  }
}

/// Use the safe-area width of this window, including during Split View resizing.
struct AdaptiveChatLayout {
  let width: CGFloat
  let isRegularWidth: Bool
  var sidebarIsCollapsed = false

  var canPinSidebar: Bool { isRegularWidth && width >= 740 }
  var pinsSidebar: Bool { canPinSidebar && !sidebarIsCollapsed }
  var panelWidth: CGFloat {
    if pinsSidebar { return min(320, width * 0.36) }
    // A narrow multitasking window must still leave a tappable piece of chat.
    return max(1, min(max(width * 0.82, 280), 390, width - 44))
  }
  var sidebarInset: CGFloat { pinsSidebar ? panelWidth + 12 : 0 }
  var chatWidth: CGFloat { max(0, width - sidebarInset - (pinsSidebar ? 8 : 0)) }
}

struct HistoryPanelDrag {
  let startingDepth: Int
  let panelWidth: CGFloat

  func offset(for translation: CGFloat) -> CGFloat {
    // Dragging and settling must share the same adjacent-panel limits, or a
    // long swipe overshoots and then visibly snaps in the opposite direction.
    let minimum = -CGFloat(min(startingDepth, 1)) * panelWidth
    let maximum = CGFloat(min(3 - startingDepth, 1)) * panelWidth
    return min(max(translation, minimum), maximum)
  }

  func targetDepth(translation: CGFloat, velocity: CGFloat) -> Int {
    let projectedOffset = offset(for: translation + velocity * 0.18)
    return Int((CGFloat(startingDepth) + projectedOffset / panelWidth).rounded())
  }
}

extension UIView {
  func horizontalScrollBlocksPanelSwipe(closingWorkspace: Bool = false) -> Bool {
    var view: UIView? = self
    while let child = view {
      if let scroll = child as? UIScrollView, scroll.isScrollEnabled,
        scroll.contentSize.width > scroll.bounds.width,
        !closingWorkspace || scroll.contentOffset.x > -scroll.adjustedContentInset.left
      {
        return true
      }
      view = child.superview
    }
    return false
  }
}

extension UIWindow {
  var textSelectionBlocksPanelSwipe: Bool {
    if InlineMessageSelection.isActive(in: self) { return true }
    // Query the focused input without walking every message view on a pan.
    let query = PanelSelectionQuery()
    UIApplication.shared.sendAction(#selector(UIView.pmaiCheckSelection(_:)), to: nil, from: query, for: nil)
    return query.window === self
  }
}

private final class PanelSelectionQuery: NSObject {
  weak var window: UIWindow?
}

private extension UIView {
  @objc func pmaiCheckSelection(_ query: PanelSelectionQuery) {
    if let input = self as? UITextInput, input.selectedTextRange?.isEmpty == false {
      query.window = window
    }
  }
}

private struct HistoryPanelPanBridge: UIViewRepresentable {
  let isEnabled: Bool
  let hapticsEnabled: Bool
  let drawerDepth: Int
  let panelWidth: CGFloat
  let onChanged: (CGFloat) -> Void
  let onEnded: (Int) -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator(
      isEnabled: isEnabled,
      hapticsEnabled: hapticsEnabled,
      drawerDepth: drawerDepth,
      panelWidth: panelWidth,
      onChanged: onChanged,
      onEnded: onEnded)
  }

  func makeUIView(context: Context) -> HierarchyTrackingView {
    let view = HierarchyTrackingView()
    view.isUserInteractionEnabled = false
    view.onHierarchyChange = { [weak coordinator = context.coordinator] view in
      coordinator?.installIfNeeded(from: view)
    }
    return view
  }

  func updateUIView(_ view: HierarchyTrackingView, context: Context) {
    context.coordinator.isEnabled = isEnabled
    context.coordinator.hapticsEnabled = hapticsEnabled
    context.coordinator.drawerDepth = drawerDepth
    context.coordinator.panelWidth = panelWidth
    context.coordinator.onChanged = onChanged
    context.coordinator.onEnded = onEnded
    context.coordinator.installIfNeeded(from: view)
  }

  static func dismantleUIView(_ view: HierarchyTrackingView, coordinator: Coordinator) {
    view.onHierarchyChange = nil
    coordinator.uninstall()
  }

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    var isEnabled: Bool {
      didSet { panGesture?.isEnabled = isEnabled }
    }
    var hapticsEnabled: Bool
    var drawerDepth: Int
    var panelWidth: CGFloat
    var onChanged: (CGFloat) -> Void
    var onEnded: (Int) -> Void

    private weak var installedView: UIView?
    private var panGesture: UIPanGestureRecognizer?
    private var drag = HistoryPanelDrag(startingDepth: 0, panelWidth: 300)
    private lazy var limitHaptic = UIImpactFeedbackGenerator(style: .light)
    private var didHitLimit = false

    init(
      isEnabled: Bool,
      hapticsEnabled: Bool,
      drawerDepth: Int,
      panelWidth: CGFloat,
      onChanged: @escaping (CGFloat) -> Void,
      onEnded: @escaping (Int) -> Void
    ) {
      self.isEnabled = isEnabled
      self.hapticsEnabled = hapticsEnabled
      self.drawerDepth = drawerDepth
      self.panelWidth = panelWidth
      self.onChanged = onChanged
      self.onEnded = onEnded
    }

    func installIfNeeded(from hostView: UIView) {
      guard let target = hostView.window else { return }
      guard target !== installedView || panGesture == nil else {
        panGesture?.isEnabled = isEnabled
        return
      }

      uninstall()
      let gesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
      gesture.cancelsTouchesInView = true
      gesture.maximumNumberOfTouches = 1
      gesture.delegate = self
      gesture.isEnabled = isEnabled
      target.addGestureRecognizer(gesture)
      installedView = target
      panGesture = gesture
    }

    func uninstall() {
      if let panGesture, let installedView {
        installedView.removeGestureRecognizer(panGesture)
      }
      panGesture = nil
      installedView = nil
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
      guard let view = recognizer.view else { return }
      let translation = recognizer.translation(in: view)
      switch recognizer.state {
      case .began:
        drag = HistoryPanelDrag(
          startingDepth: drawerDepth,
          panelWidth: panelWidth)
        didHitLimit = false
        if hapticsEnabled { limitHaptic.prepare() }
        dismissContextMenus(in: view)
        onChanged(0)
      case .changed, .ended:
        let offset = drag.offset(for: translation.x)
        if hapticsEnabled, !didHitLimit, abs(offset) == drag.panelWidth {
          didHitLimit = true
          limitHaptic.impactOccurred()
        }
        if recognizer.state == .changed {
          onChanged(offset)
        } else {
          let velocity = recognizer.velocity(in: view)
          onEnded(drag.targetDepth(translation: translation.x, velocity: velocity.x))
        }
      case .cancelled, .failed:
        onEnded(drag.startingDepth)
      default:
        break
      }
    }

    private func dismissContextMenus(in view: UIView) {
      for case let interaction as UIContextMenuInteraction in view.interactions {
        interaction.dismissMenu()
      }
      for subview in view.subviews {
        dismissContextMenus(in: subview)
      }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
      drawerDepth != 0 || touch.view?.horizontalScrollBlocksPanelSwipe() != true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      guard isEnabled, let pan = gestureRecognizer as? UIPanGestureRecognizer,
        let view = pan.view as? UIWindow
      else { return false }

      let location = pan.location(in: view)
      let translation = pan.translation(in: view)
      let velocity = pan.velocity(in: view)
      let startX = location.x - translation.x
      guard abs(velocity.x) > abs(velocity.y) * 1.15 else { return false }
      let canSwipe = switch drawerDepth {
      case 0: startX <= view.bounds.width / 3 && velocity.x > 0
      case 1, 2: velocity.x < 0 || startX <= panelWidth
      default: velocity.x < 0
      }
      return canSwipe && !view.textSelectionBlocksPanelSwipe
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      !isScrollViewPanGesture(otherGestureRecognizer)
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      // Give the drawer the first decision on horizontal edge pans. Otherwise
      // the scroll view begins simultaneously and flashes its vertical indicator.
      gestureRecognizer === panGesture && isScrollViewPanGesture(otherGestureRecognizer)
    }

    private func isScrollViewPanGesture(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      guard let scrollView = gestureRecognizer.view as? UIScrollView else { return false }
      return gestureRecognizer === scrollView.panGestureRecognizer
    }
  }
}

private final class HierarchyTrackingView: UIView {
  var onHierarchyChange: ((UIView) -> Void)?

  override func didMoveToSuperview() {
    super.didMoveToSuperview()
    notifyHierarchyChange()
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    notifyHierarchyChange()
  }

  private func notifyHierarchyChange() {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      onHierarchyChange?(self)
    }
  }
}

struct ChatScreenBackground: View {
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  var body: some View {
    ZStack {
      Color(uiColor: .systemBackground)
      if !reduceTransparency {
        EllipticalGradient(
          colors: [Color.accentColor.opacity(0.12), .clear],
          center: .topLeading, startRadiusFraction: 0, endRadiusFraction: 0.85)
        EllipticalGradient(
          colors: [Color.accentColor.opacity(0.06), .clear],
          center: .bottomTrailing, startRadiusFraction: 0, endRadiusFraction: 0.7)
      }
    }
    .ignoresSafeArea()
    .allowsHitTesting(false)
  }
}

private struct AutocompactionApprovalView: View {
  @EnvironmentObject private var store: AppStore
  let request: AutocompactionApprovalRequest
  @State private var showingModelSettings = false
  @State private var confirmingClear = false

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Text(request.conversationTitle).font(.headline)
          Text(
            "This chat has about \(request.estimatedTokens) tokens, above its \(request.threshold)-token compaction threshold."
          )
          Text(
            "Compacting replaces older messages with a summary and keeps your latest message. Choose how to continue."
          )
        }
        Section("Model") {
          Button("Change chat model…") {
            Task {
              await store.selectConversation(id: request.conversationID)
              showingModelSettings = true
            }
          }
          Picker(
            "Compaction agent",
            selection: Binding(
              get: { store.settings.taskAgents.compact ?? "" },
              set: {
                store.settings.taskAgents.compact = $0.isEmpty ? nil : $0
                store.saveSettings()
              })
          ) {
            Text("Current conversation agent").tag("")
            ForEach(store.settings.agents) { agent in
              Text(agent.name).tag(agent.id.uuidString.lowercased())
            }
          }
        }
        Section {
          Button("Compact and continue") {
            store.resolveAutocompactionApproval(id: request.id, decision: .compact)
          }
          Button("Continue without compacting") {
            store.resolveAutocompactionApproval(
              id: request.id, decision: .continueWithoutCompacting)
          }
          Button("Stop response", role: .cancel) {
            store.resolveAutocompactionApproval(id: request.id, decision: .cancelRun)
          }
          Button("Clear chat and continue…", role: .destructive) { confirmingClear = true }
        } footer: {
          Text(
            "Continuing without compaction keeps all messages for this response. The prompt can appear again on your next message."
          )
        }
      }
      .navigationTitle("Compact this chat?")
      .sheet(isPresented: $showingModelSettings) {
        ConversationModelSettingsView().environmentObject(store)
      }
      .alert("Clear this chat?", isPresented: $confirmingClear) {
        Button("Clear chat and continue", role: .destructive) {
          store.clearChatForAutocompaction(id: request.id)
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("Earlier messages will be removed. Your latest message and its attachments will start the chat, and the response will continue.")
      }
    }
  }
}

struct ToolCallApprovalView: View {
  @EnvironmentObject private var store: AppStore
  let request: ToolCallApprovalRequest
  @State private var toolCallText: String
  @State private var selectedSkill: String
  @State private var validationError: String?

  init(request: ToolCallApprovalRequest) {
    self.request = request
    _toolCallText = State(initialValue: request.originalText)
    _selectedSkill = State(initialValue: request.skillSelection?.proposed.name ?? "")
  }

  var body: some View {
    NavigationStack {
      VStack(alignment: .leading, spacing: 14) {
        Label(
          request.skillSelection == nil ? request.callName : "Use a skill for this task?",
          systemImage: request.skillSelection == nil ? "wrench.and.screwdriver" : "sparkles"
        )
        .font(.headline)
        .lineLimit(2)
        if let conversationTitle = request.conversationTitle {
          Text(conversationTitle)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        if let selection = request.skillSelection {
          Picker("Skill", selection: $selectedSkill) {
            ForEach(selection.skills, id: \.name) { skill in
              Text(
                skill.annotations.title
                  ?? String(skill.name.dropFirst(MaiSkillTools.toolPrefix.count))
              )
              .tag(skill.name)
            }
          }
          .pickerStyle(.menu)
          Text(selection.skills.first(where: { $0.name == selectedSkill })?.description ?? "")
            .font(.subheadline)
          if let task = selection.proposed.argumentValues["arguments"]?.stringValue, !task.isEmpty {
            Text(task)
              .font(.body)
              .textSelection(.enabled)
          }
        } else {
          TextEditor(text: $toolCallText)
            .font(.system(.body, design: .monospaced))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .scrollContentBackground(.hidden)
            .padding(8)
            .frame(minHeight: 260)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        if let validationError {
          Text(validationError)
            .font(.footnote)
            .foregroundStyle(.red)
        }
        Spacer(minLength: 0)
      }
      .padding()
      .navigationTitle(request.skillSelection == nil ? "Confirm Tool Call" : "Confirm Skill")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) {
            store.cancelToolCallApproval(id: request.id)
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(request.skillSelection == nil ? "Run" : "Accept") {
            validationError =
              request.skillSelection == nil
              ? store.approveToolCall(id: request.id, editedText: toolCallText)
              : store.approveSkill(id: request.id, toolName: selectedSkill)
          }
        }
        ToolbarItem(placement: .bottomBar) {
          Button("Stop", role: .destructive) {
            store.interruptToolCallApproval(id: request.id)
          }
        }
      }
    }
  }
}

// Stacked panels need a solid surface, including while another panel slides over them.
private struct SidebarPanelBackground: View {
  var body: some View {
    Color(uiColor: .systemGroupedBackground)
      .ignoresSafeArea(.container)
  }
}
