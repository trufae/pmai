import AppKit
import MaiACP
import MaiCore
import MaiUI
import SwiftUI
import UniformTypeIdentifiers

struct MacWorkspaceView: View {
  @Bindable var workspace: MacWorkspace
  let openFork: (MacConversation, ACPSessionInfo, String, [MacAttachment]) -> Void
  @State private var columns = NavigationSplitViewVisibility.all
  @State private var showIncognitoSettings = false
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    NavigationSplitView(columnVisibility: $columns) {
      MacSidebar(workspace: workspace).navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 360)
    } detail: {
      detail
        .navigationTitle(workspace.selected?.title ?? "pmai")
        .navigationSubtitle(subtitle)
        .toolbar { workspaceToolbar }
        .inspector(isPresented: $workspace.showInspector) {
          MacWorkspaceInspector(workspace: workspace)
            .inspectorColumnWidth(min: 260, ideal: 320, max: 560)
        }
    }
    .focusedSceneValue(\.macSidebarVisibility, $columns)
    .sheet(isPresented: $workspace.showConnection) { MacConnectionSheet(workspace: workspace) }
    .alert(workspace.error == MacCLI.installationInstructions ? "Install pmai CLI" : "Couldn’t complete the operation", isPresented: Binding(
      get: { workspace.error != nil }, set: { if !$0 { workspace.error = nil } }
    )) {
      if workspace.error == MacCLI.installationInstructions {
        Button("Copy Install Command") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(MacCLI.installCommand, forType: .string)
        }
      }
      Button("OK") { workspace.error = nil }
    } message: { Text(workspace.error ?? "") }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { Task { await workspace.refresh() } }
    }
    .onChange(of: workspace.hosts) { _, _ in
      if workspace.hostID != nil, workspace.host == nil {
        Task { await workspace.refresh() }
      }
    }
  }

  @ViewBuilder private var detail: some View {
    if let conversation = workspace.selected {
      MacChatView(conversation: conversation) { info, prompt, attachments in
        openFork(conversation, info, prompt, attachments)
      }.id(conversation.id)
    } else {
      MacWelcomeView(workspace: workspace)
    }
  }

  @ToolbarContentBuilder private var workspaceToolbar: some ToolbarContent {
    ToolbarItemGroup {
      let pending = workspace.backend.servers.attentionCount
      let serverTitle = pending > 0 ? "\(pending) Pending Requests" : "Serving"
      let serverIcon = pending > 0 ? "person.badge.key.fill" : "server.rack"
      Button(serverTitle, systemImage: serverIcon) { openWindow(id: "servers") }
        .help("Manage serving and remote clients")
      if let conversation = workspace.selected, !conversation.connected && !conversation.busy {
        Button("Reconnect", systemImage: "arrow.clockwise") { workspace.reconnect(conversation) }
      }
      Button("New Chat", systemImage: "square.and.pencil", action: workspace.newChat)
        .help("New Chat (⌘N)").disabled(workspace.cwd.isEmpty || workspace.busy)
      if let conversation = workspace.incognitoConversation {
        if conversation.connected, !conversation.options.isEmpty {
          Button("Chat Settings", systemImage: "slider.horizontal.3") {
            showIncognitoSettings = true
          }.popover(isPresented: $showIncognitoSettings) {
            MacConversationDetails(conversation: conversation)
              .frame(width: 350, height: 240)
          }
        }
        Button("Close Incognito Chat", systemImage: "lock.open", action: workspace.closeIncognito)
      }
    }
    if #available(macOS 26.0, *) { ToolbarSpacer(.fixed) }
    ToolbarItem {
      let title = workspace.showInspector ? "Hide Workspace Tools" : "Show Workspace Tools"
      Button(title, systemImage: "sidebar.right") {
        withAnimation { workspace.showInspector.toggle() }
      }
      .keyboardShortcut("o", modifiers: .command)
      .help("\(title) (⌃⇧S or ⌘O)")
      .disabled(workspace.incognitoConversation != nil)
    }
  }

  private var subtitle: String {
    if let incognito = workspace.incognitoConversation {
      return [incognito.modelName, "This Mac"].compactMap { $0 }.joined(separator: " · ")
    }
    return [workspace.selected?.modelName, workspace.hostName,
      workspace.cwd.isEmpty ? nil : URL(fileURLWithPath: workspace.cwd).lastPathComponent]
      .compactMap { $0 }.joined(separator: " · ")
  }
}

struct MacChatView: View {
  private struct ScrollLayout: Equatable {
    let contentSize: CGSize
    let containerSize: CGSize
    let isNearTop: Bool
  }

  @Bindable var conversation: MacConversation
  var openFork: ((ACPSessionInfo, String, [MacAttachment]) -> Void)? = nil
  @State private var showApps = false
  @State private var followsBottom = true
  @State private var firstVisibleRunID: UUID?
  @State private var scrollPhase = ScrollPhase.idle
  @State private var searchScrollTarget: UUID?
  @State private var historyScrollSession = MacHistoryScrollSession()
  @FocusState private var findFocused: Bool
  @GestureState private var isPinching = false
  @State private var liveTextSize: Double?
  private var typography = MacChatTypography()

  private var firstVisibleIndex: Int {
    let runs = conversation.messageRuns
    return firstVisibleRunID.flatMap { id in runs.firstIndex { $0.id == id } } ?? max(0, runs.count - 8)
  }

  var body: some View {
    VStack(spacing: 0) {
      if conversation.find.isPresented { findBar }
      ScrollViewReader { proxy in
        ScrollView {
          // A bounded eager stack avoids stale height estimates for streaming bubbles.
          VStack(alignment: .leading, spacing: 18) {
            if conversation.messageRuns.isEmpty, conversation.openingHistory {
              ProgressView("Opening conversation…").controlSize(.small).padding(.vertical, 28)
            } else if conversation.messageRuns.isEmpty {
              VStack(alignment: .leading, spacing: 12) {
                Image(systemName: "sparkle").font(.largeTitle).foregroundStyle(.tint)
                Text("What would you like to work on?").font(.title2.weight(.semibold))
                Text(conversation.incognito ? "This chat stays in memory. Tools and project context are off." : conversation.cwd)
                  .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
              }.padding(.vertical, 50)
            }
            ForEach(conversation.messageRuns.suffix(from: firstVisibleIndex)) { run in
              Group {
                if run.isActivity {
                  MacActivityRow(run: run, conversation: conversation,
                    searchQuery: conversation.find.activeQuery,
                    selectedSearchID: conversation.find.isPresented ? conversation.find.selectedID : nil).equatable()
                } else if let message = run.messages.first {
                  MacMessageRow(message: message, conversation: conversation,
                    searchQuery: conversation.find.activeQuery,
                    isSearchSelected: conversation.find.isPresented && message.id == conversation.find.selectedID,
                    isStreaming: conversation.connected && conversation.busy
                      && conversation.messageRuns.last?.id == message.id).equatable()
                }
              }
              .messageScrollBounce(enabled: run.isActivity || run.messages.first?.role != "assistant")
              .background(alignment: .top) {
                MacHistoryScrollMarker(session: historyScrollSession, id: run.id)
              }
              .id(run.id)
            }
            Color.clear.frame(height: 1).id("bottom")
          }
          .frame(maxWidth: 860, alignment: .leading)
          .padding(28)
          .frame(maxWidth: .infinity)
          .background {
            MacChatPaging { atBottom in
              historyScrollSession.cancel()
              searchScrollTarget = nil
              followsBottom = atBottom
              if !atBottom { revealEarlierMessages() }
            }
          }
        }
        .chatScrollBounce(phase: scrollPhase, enabled: !isPinching)
        .simultaneousGesture(chatZoom)
        .onChange(of: isPinching) { _, active in
          // A cancelled gesture has no onEnded callback.
          if !active { liveTextSize = nil }
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .onChange(of: conversation.messageRuns.first?.id, initial: true) { _, _ in
          if firstVisibleRunID == nil || !conversation.messageRuns.contains(where: { $0.id == firstVisibleRunID }) {
            firstVisibleRunID = conversation.messageRuns.suffix(8).first?.id
          }
        }
        .onScrollGeometryChange(for: ScrollLayout.self) { geometry in
          ScrollLayout(contentSize: geometry.contentSize, containerSize: geometry.containerSize,
            isNearTop: geometry.visibleRect.minY < 160)
        } action: { _, layout in
          // Follow layout, including asynchronously parsed Markdown and tool updates.
          // Content growth must never be mistaken for the user scrolling away.
          DispatchQueue.main.async {
            guard scrollPhase == .idle || isPinching else { return }
            historyScrollSession.restore()
            guard !isPinching else { return }
            if let target = searchScrollTarget, conversation.find.isPresented {
              scrollToSearchResult(target, proxy: proxy)
            } else if followsBottom { proxy.scrollTo("bottom", anchor: .bottom) }
            else if layout.isNearTop { revealEarlierMessages() }
          }
        }
        .onScrollPhaseChange { old, phase, context in
          scrollPhase = phase
          guard !isPinching else { return }
          if phase == .interacting {
            historyScrollSession.cancel()
            followsBottom = false
            searchScrollTarget = nil
          } else if phase == .idle, old == .interacting || old == .decelerating {
            if context.geometry.visibleRect.minY < 160, firstVisibleIndex > 0 {
              revealEarlierMessages()
            } else {
              followsBottom = context.geometry.visibleRect.maxY >= context.geometry.contentSize.height - 80
            }
          }
        }
        .onChange(of: followsBottom) { _, follows in
          if follows { historyScrollSession.cancel(); proxy.scrollTo("bottom", anchor: .bottom) }
        }
        .onChange(of: conversation.find.navigationRequest) { _, _ in
          searchScrollTarget = conversation.find.selectedID
          historyScrollSession.cancel()
          guard let id = searchScrollTarget,
            let index = conversation.messageRuns.firstIndex(where: { $0.messages.contains { $0.id == id } }) else { return }
          followsBottom = false
          if index < firstVisibleIndex { firstVisibleRunID = conversation.messageRuns[index].id }
          DispatchQueue.main.async { scrollToSearchResult(id, proxy: proxy) }
        }
        .overlay(alignment: .bottom) {
          if !followsBottom {
            let latest = Button("Latest", systemImage: "arrow.down") {
              searchScrollTarget = nil
              followsBottom = true
              proxy.scrollTo("bottom", anchor: .bottom)
            }
            Group {
              if #available(macOS 26.0, *) {
                latest.buttonStyle(.glass)
              } else {
                latest.buttonStyle(.bordered)
              }
            }.padding()
          }
        }
      }
    }
    .sheet(isPresented: $showApps) { MacWebXDCLauncher(conversation: conversation) }
    .onChange(of: conversation.find.focusRequest) { _, _ in
      DispatchQueue.main.async { findFocused = true }
    }
    .onChange(of: conversation.find.isPresented) { _, presented in
      if !presented { searchScrollTarget = nil; findFocused = false }
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      VStack(spacing: 0) {
        if let error = conversation.error {
          HStack(alignment: .top) {
            Image(systemName: "exclamationmark.triangle")
            Text(error).textSelection(.enabled)
            Spacer()
            Button("Dismiss") { conversation.error = nil }
          }.font(.callout).padding().background(.orange.opacity(0.12))
        }
        if let session = conversation.webXDC, conversation.showWebXDC {
          MacWebXDCRunner(session: session, conversation: conversation)
        }
        MacChatComposerBar(conversation: conversation, showApps: $showApps, send: send)
      }
    }
    .environment(\.liveChatTextSize, liveTextSize)
    .onDisappear { conversation.voice.stop(); conversation.webXDC?.suspendAudio() }
    .background(Color(nsColor: .textBackgroundColor))
    .sheet(isPresented: Binding(get: { conversation.permission != nil }, set: {
      if !$0 { conversation.answerPermission(nil) }
    })) { MacPermissionSheet(conversation: conversation) }
  }

  // Reflow at actual font sizes. Keep the saved size fixed as the gesture
  // baseline and capture the message under the fingers once, before reflow.
  private var chatZoom: some Gesture {
    MagnifyGesture()
      .updating($isPinching) { _, active, transaction in
        transaction.disablesAnimations = true
        active = true
      }
      .onChanged { value in
        let target = MacChatTypography.stepped(MacChatTypography.clamped(typography.size) * value.magnification)
        guard target != (liveTextSize ?? typography.size) else { return }
        if liveTextSize == nil {
          historyScrollSession.prepareForResize(at: value.startAnchor.y)
          followsBottom = false
          searchScrollTarget = nil
        }
        liveTextSize = target
      }
      .onEnded { value in
        typography.resize(to: MacChatTypography.clamped(typography.size) * value.magnification)
        liveTextSize = nil
      }
  }

  private func revealEarlierMessages() {
    guard scrollPhase == .idle, !followsBottom, !isPinching,
      searchScrollTarget == nil, firstVisibleIndex > 0,
      historyScrollSession.prepareForPrepend(id: conversation.messageRuns[firstVisibleIndex].id)
    else { return }
    firstVisibleRunID = conversation.messageRuns[max(0, firstVisibleIndex - 8)].id
  }

  private func scrollToSearchResult(_ id: UUID, proxy: ScrollViewProxy) {
    guard let run = conversation.messageRuns.first(where: { $0.messages.contains { $0.id == id } }) else { return }
    // Activity owns a nested scroll view which reveals the matching tool.
    proxy.scrollTo(run.id, anchor: .top)
  }

  private var findBar: some View {
    @Bindable var find = conversation.find
    return HStack(spacing: 8) {
      Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
      TextField("Find in conversation", text: $find.query)
        .textFieldStyle(.roundedBorder).focused($findFocused)
        .onSubmit { conversation.find.advance() }
        .onExitCommand { conversation.find.close() }
      if conversation.find.searching {
        ProgressView().controlSize(.small)
      } else if !conversation.find.activeQuery.isEmpty {
        Text(conversation.find.matches.isEmpty ? "No matches"
          : "\(conversation.find.position) of \(conversation.find.matches.count) messages")
          .font(.caption).foregroundStyle(.secondary).monospacedDigit()
      }
      Button { conversation.find.advance(backwards: true) } label: { Image(systemName: "chevron.up") }
        .help("Previous matching message (⇧⌘G)").disabled(conversation.find.matches.isEmpty)
      Button { conversation.find.advance() } label: { Image(systemName: "chevron.down") }
        .help("Next matching message (⌘G)").disabled(conversation.find.matches.isEmpty)
      Button { conversation.find.close() } label: { Image(systemName: "xmark") }
        .help("Close search (Escape)")
    }
    .buttonStyle(.borderless).padding(10).background(.bar)
  }

  private func send() {
    if !conversation.incognito, let openFork, let prompt = PromptSlashCommand.argument(for: "fork", in: conversation.draft) {
      conversation.fork(prompt: prompt, open: openFork)
    } else {
      conversation.send()
      followsBottom = true
    }
  }
}

// Draft changes should only invalidate the input bar, not the transcript.
private struct MacChatComposerBar: View {
  @Bindable var conversation: MacConversation
  @Binding var showApps: Bool
  let send: () -> Void
  private var typography = MacChatTypography()

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let app = conversation.webXDC, !conversation.showWebXDC {
        Button { conversation.showWebXDC = true } label: { Label("Open " + app.app.name, systemImage: "app") }
          .buttonStyle(.borderless)
      }
      if conversation.connecting {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text(conversation.sendOnConnect ? "Sending when connected…" : "Connecting…")
          if conversation.sendOnConnect {
            Button("Cancel Send", action: conversation.cancelPendingSend).buttonStyle(.borderless)
          }
        }.font(.callout).foregroundStyle(.secondary)
      }
      if conversation.voice.isActive { MacVoiceStatus(conversation: conversation) }
      if conversation.importingAttachments {
        ProgressView("Preparing attachments…").controlSize(.small)
      }
      if !conversation.attachments.isEmpty {
        ScrollView(.horizontal) {
          HStack(spacing: 8) {
            ForEach(conversation.attachments) { attachment in
              HStack(spacing: 6) {
                Label(attachment.name, systemImage: attachment.symbol).lineLimit(1)
                Button {
                  conversation.attachments.removeAll { $0.id == attachment.id }
                } label: { Image(systemName: "xmark") }
                  .buttonStyle(.plain).help("Remove \(attachment.name)")
                  .accessibilityLabel("Remove \(attachment.name)")
              }
              .font(typography.font(.caption1)).padding(8)
              .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
          }
        }
      }
      HStack(alignment: .center, spacing: 12) {
        Menu {
          if !conversation.incognito {
            Button("Webxdc Apps…", systemImage: "app") { showApps = true }
            Divider()
          }
          Button("Images…", systemImage: "photo") { chooseAttachments(images: true) }
          Button("Documents and Files…", systemImage: "doc") { chooseAttachments() }
          if !conversation.incognito, conversation.hostID == nil {
            Button("Folder…", systemImage: "folder") { chooseAttachments(folders: true) }
          }
        } label: {
          Image(systemName: "plus").frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(conversation.importingAttachments)
        .help("Start a webxdc app or attach files").accessibilityLabel("Add attachments or apps")
        MacComposer(text: $conversation.draft, prompts: conversation.prompts,
          aliases: conversation.incognito ? nil : conversation.aliases, submit: send)
          .id(conversation.id)
          .zIndex(1)
          .overlay(alignment: .topLeading) {
            if conversation.draft.isEmpty {
              Text("Message pmai…").font(typography.messageFont(for: "user")).foregroundStyle(.tertiary)
                .padding(.top, 6).allowsHitTesting(false)
            }
          }
        if !conversation.incognito { MacVoiceButton(conversation: conversation) }
        Group {
          if conversation.busy && !conversation.canSendOnConnect {
            Button(action: conversation.stop) { Label("Stop", systemImage: "stop.fill") }
              .help("Stop response (⌘.)")
          } else {
            Button(action: send) { Label("Send", systemImage: "arrow.up") }
              .keyboardShortcut(.return, modifiers: .command)
              .disabled(!conversation.canSend && !conversation.canSendOnConnect)
              .help(conversation.connecting ? "Send when connected" : "Return sends. Shift-Return adds a new line.")
          }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.circle)
        .controlSize(.regular)
      }
    }
    .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 8)
    .background { composerBackground }
    .frame(maxWidth: 860)
    .padding(.horizontal, 28).padding(.top, 10).padding(.bottom, 14)
    .frame(maxWidth: .infinity)
  }

  private func chooseAttachments(images: Bool = false, folders: Bool = false) {
    let panel = NSOpenPanel()
    panel.title = folders ? "Attach Folders" : images ? "Attach Images" : "Attach Documents and Files"
    panel.prompt = "Attach"
    panel.canChooseFiles = !folders
    panel.canChooseDirectories = folders
    panel.allowsMultipleSelection = true
    if images { panel.allowedContentTypes = [.image] }
    panel.begin { response in
      if response == .OK { conversation.importAttachments(panel.urls) }
    }
  }

  private var composerBackground: some View {
    let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
    return Group {
      if #available(macOS 26.0, *) {
        shape.fill(.clear).glassEffect(.regular, in: shape)
      } else {
        shape.fill(.regularMaterial)
          .overlay { shape.strokeBorder(.secondary.opacity(0.2), lineWidth: 1) }
      }
    }
    .allowsHitTesting(false)
  }
}
