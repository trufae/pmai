import MaiACP
import MaiCore
import MaiUI
import SwiftUI
import UIKit

enum ChatWorkspacePage: String, Identifiable {
  case files, changes, unstaged, untracked, git, agents, terminal, attachments, todos

  var id: Self { self }

  static func available(isRemote: Bool) -> [Self] {
    isRemote ? [.files, .changes, .unstaged, .untracked, .git, .agents, .todos, .terminal]
      : [.files, .attachments, .agents, .todos]
  }

  var title: String {
    switch self {
    case .files: "Files"
    case .changes: "Changes"
    case .unstaged: "Unstaged"
    case .untracked: "Untracked Files"
    case .git: "Git"
    case .agents: "Subagents"
    case .terminal: "Terminal"
    case .attachments: "Attachments"
    case .todos: "Todos"
    }
  }

  var icon: String {
    switch self {
    case .files: "folder"
    case .changes: "arrow.triangle.branch"
    case .unstaged: "text.badge.checkmark"
    case .untracked: "doc.badge.plus"
    case .git: "arrow.triangle.branch"
    case .agents: "person.2"
    case .terminal: "terminal"
    case .attachments: "paperclip"
    case .todos: "checklist"
    }
  }
}

struct ChatWorkspacePanel: View {
  let store: AppStore
  @ObservedObject var storeObservation: AppStoreViewObservation
  let hosts: HostNavigationStore
  let locationOverride: FileBrowserLocation?
  @Binding var page: ChatWorkspacePage
  let isVisible: Bool
  let onClose: () -> Void
  let onInsertPath: (String) -> Void
  let onInsertText: (String) -> Void
  let onBrowseWorktree: (FileBrowserLocation) -> Void
  @State private var fileNavigation: FileBrowserNavigation?
  @State private var visitedPages: Set<ChatWorkspacePage> = []

  private var isRemote: Bool { hosts.selectedHost != nil }
  private var pages: [ChatWorkspacePage] { ChatWorkspacePage.available(isRemote: isRemote) }
  private var currentPage: ChatWorkspacePage { pages.contains(page) ? page : .files }
  private var location: FileBrowserLocation? {
    if let locationOverride { return locationOverride }
    if let host = hosts.selectedHost {
      return .remote(host, cwd: hosts.selectedConversation?.cwd ?? hosts.selectedFolderID ?? host.cwd)
    }
    let conversation = store.currentConversation ?? Conversation()
    return (try? FileWorkspaceTool.context(for: conversation, settings: store.settings)).map {
      .local($0.context)
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Menu {
          Picker("Workspace View", selection: $page) {
            ForEach(pages) { choice in
              Label(choice.title, systemImage: choice.icon).tag(choice)
            }
          }
        } label: {
          VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
              Image(systemName: currentPage.icon)
                .foregroundStyle(Color.accentColor)
              Text(currentPage.title).foregroundStyle(.primary)
              Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            }
            .font(.headline)
            if let subtitle = currentPage == .todos && !isRemote ? "Local chats" : location?.title {
              Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .accessibilityLabel("Workspace View")
        .accessibilityValue(currentPage.title)
        Button(action: onClose) {
          Image(systemName: "xmark")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: 44, height: 44)
            .background(.secondary.opacity(0.1), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close Workspace")
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      Divider()
      if isVisible {
        ZStack {
          ForEach(pages.filter { $0 == currentPage || keepsMounted($0) }) { choice in
            content(for: choice)
              .opacity(choice == currentPage ? 1 : 0)
              .allowsHitTesting(choice == currentPage)
              .accessibilityHidden(choice != currentPage)
          }
        }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        Color.clear.frame(maxHeight: .infinity)
      }
    }
    .background(Color(uiColor: .systemBackground).ignoresSafeArea())
    .onChange(of: isRemote, initial: true) { _, _ in
      if !pages.contains(page) { page = .files }
    }
    .onChange(of: location?.id) { _, _ in fileNavigation = nil }
    .onChange(of: currentPage, initial: true) { _, newPage in visitedPages.insert(newPage) }
  }

  private var selectedRemoteConversation: Conversation? {
    if let chat = hosts.activeChat, chat.conversation.id == hosts.selectedConversationID {
      return chat.presentation
    }
    return hosts.selectedConversation?.presentationMetadata
  }

  private func keepsMounted(_ page: ChatWorkspacePage) -> Bool {
    (page == .files || page == .terminal) && visitedPages.contains(page)
  }

  private enum CodeRevision: Equatable {
    case snapshot(Date?), remote(Int?), responding
  }

  @ViewBuilder private var codeBlocks: some View {
    if isRemote {
      if let chat = hosts.activeChat, chat.conversation.id == hosts.selectedConversationID {
        codeBlocks(revision: chat.responding ? .responding : .remote(chat.presentedTimelineRevision)) {
          chat.presentation.messages
        }
        .id(chat.conversation.id)
      } else if let chat = hosts.selectedConversation {
        codeBlocks(revision: .snapshot(chat.updatedAt)) { await chat.presentationForExport().messages }
          .id(chat.id)
      }
    } else if let id = store.selectedConversationID {
      let revision: CodeRevision = store.isResponding(in: id) ? .responding : .snapshot(store.currentConversation?.updatedAt)
      codeBlocks(revision: revision) {
        (try? await store.conversationPreview(id: id).messages) ?? []
      }
      .id(id)
    }
  }

  private func codeBlocks(revision: CodeRevision, messages: @escaping @MainActor () async -> [ChatMessage]) -> some View {
    ConversationCodeBlocks(revision: revision, load: {
      await ConversationCodeBlock.collect(from: messages()) { ($0.role.rawValue, $0.presentationText) }
    }, copy: { UIPasteboard.general.string = $0 }) { block in
      let appearance = store.settings.appearance
      MessageTextSelectionSheet(
        title: block.title, text: block.code, appearance: appearance,
        initialFontSize: appearance.fontSize, initialLineSpacing: appearance.lineSpacing,
        fontFamily: .monospaced)
    }
  }

  @ViewBuilder private func content(for page: ChatWorkspacePage) -> some View {
    switch page {
    case .files:
      VStack(spacing: 0) {
        if currentPage == .files { codeBlocks }
        if let location, !location.root.isEmpty {
          FileBrowserView(location: location, navigation: fileNavigation, onInsertPath: onInsertPath)
            .id(location.id)
            .environmentObject(store)
        } else {
          ContentUnavailableView("Workspace Unavailable", systemImage: "folder",
            description: Text("Choose a working folder to browse its files."))
        }
      }
    case .changes:
      if let location, location.isRemote, !location.root.isEmpty {
        WorkspaceChangesView(
          location: location, isOffline: store.settings.isOffline, onInsertPath: onInsertPath,
          onShowInFiles: showInFiles)
        .id(location.id)
      } else {
        ContentUnavailableView("No Workspace Selected", systemImage: "arrow.triangle.branch")
      }
    case .unstaged:
      if let conversation = selectedRemoteConversation {
        let chat = hosts.activeChat.flatMap { $0.conversation.id == conversation.id ? $0 : nil }
        WorkspaceReviewsView(conversation: conversation, timelineRevision: chat?.presentedTimelineRevision,
          isResponding: chat?.responding == true,
          remoteLocation: location?.isRemote == true && location?.root.isEmpty == false ? location : nil,
          isOffline: store.settings.isOffline,
          appearance: store.settings.appearance, onReview: onInsertText)
          .id(conversation.id)
          .id(location?.id)
      } else {
        ContentUnavailableView("No Conversation Selected", systemImage: "text.badge.checkmark")
      }
    case .untracked:
      if let location, location.isRemote, !location.root.isEmpty {
        WorkspaceUntrackedFilesView(
          location: location, isOffline: store.settings.isOffline, onShowInFiles: showInFiles)
          .id(location.id)
      } else {
        ContentUnavailableView("No Workspace Selected", systemImage: page.icon)
      }
    case .git:
      if let location, case .remote(let host, let cwd) = location, !cwd.isEmpty {
        if host.requiresApproval == true {
          ContentUnavailableView("Approval Required", systemImage: "lock",
            description: Text("Approve this device on the host to browse its Git repository."))
        } else {
          WorkspaceGitView(location: location, isOffline: store.settings.isOffline,
            onBrowseWorktree: { path in
              if path == cwd {
                showInFiles(FileBrowserNavigation(directory: path))
              } else {
                onBrowseWorktree(.remote(host, cwd: path))
              }
            },
            onOpenWorktree: { path in
              guard hosts.selectedHostID == host.id else { return }
              hosts.selectFolder(path)
              onClose()
            },
            onForkWorktree: hosts.activeChat?.supportsFork == true ? { path in
              guard let source = hosts.activeChat, source.bookmark.id == host.id else { return }
              Task {
                if await hosts.forkConversation(from: source, prompt: "", attachments: [], destinationCwd: path) {
                  onClose()
                }
              }
            } : nil,
            onOpenConversation: { info in
              hosts.openWorkspaceConversation(info, hostID: host.id)
              onClose()
            },
            onSwitchBranch: {
              fileNavigation = nil
              visitedPages.remove(.files)
            }, onLoadWorktree: { worktree in
              hosts.updateWorktree(worktree, for: location)
            })
            .id(location.id)
        }
      } else {
        ContentUnavailableView("No Workspace Selected", systemImage: page.icon)
      }
    case .agents:
      if isRemote {
        if let chat = hosts.activeChat, chat.conversation.id == hosts.selectedConversationID {
          RemoteWorkspaceAgentsView(chat: chat, isOffline: store.settings.isOffline)
            .id(chat.conversation.id)
        } else {
          ContentUnavailableView("No Conversation Selected", systemImage: "person.2")
        }
      } else {
        SubagentProcessesSheet(
          store: store, storeObservation: storeObservation, conversationID: store.selectedConversationID,
          embedded: true)
      }
    case .terminal:
      if case .remote(let host, let cwd) = location, !cwd.isEmpty {
        if host.requiresApproval == true {
          ContentUnavailableView("Approval Required", systemImage: "lock",
            description: Text("Approve this device on the host to open its terminal."))
        } else {
          RemoteTerminalView(location: .init(host: host, cwd: cwd), embedded: true,
            isVisible: currentPage == .terminal)
            .id(location?.id)
            .environmentObject(store)
        }
      } else {
        ContentUnavailableView("No Workspace Selected", systemImage: "terminal")
      }
    case .attachments:
      WorkspaceAttachmentsView(store: store, conversationID: store.selectedConversationID)
    case .todos:
      if isRemote {
        if case .remote(let host, let cwd) = location, !cwd.isEmpty {
          let chat = hosts.activeChat.flatMap {
            $0.conversation.id == hosts.selectedConversationID && $0.conversation.cwd == cwd ? $0 : nil
          }
          WorkspaceTodosView(
            store: store, storeObservation: storeObservation,
            remote: .init(host: host, cwd: cwd, chat: chat),
            canInsert: hosts.selectedConversationID != nil, onInsert: onInsertText)
            .id(location?.id)
            .id(hosts.selectedConversationID)
        } else {
          ContentUnavailableView("No Workspace Selected", systemImage: page.icon)
        }
      } else {
        WorkspaceTodosView(
          store: store, storeObservation: storeObservation, remote: nil,
          canInsert: store.selectedConversationID != nil, onInsert: onInsertText)
      }
    }
  }

  private func showInFiles(_ navigation: FileBrowserNavigation) {
    fileNavigation = navigation
    page = .files
  }
}

struct ChatWorkspaceDrag {
  let panelWidth: CGFloat
  let isOpen: Bool

  static func panelWidth(for chatWidth: CGFloat) -> CGFloat {
    min(500, max(0, chatWidth - 28))
  }

  func canBegin(startX: CGFloat, viewWidth: CGFloat, velocity: CGPoint) -> Bool {
    guard panelWidth > 0, abs(velocity.x) > abs(velocity.y) * 1.15 else { return false }
    // Keep the leading third available to the chat history gesture.
    return isOpen ? velocity.x > 0 : startX > viewWidth / 3
  }

  func offset(translation: CGFloat, direction: CGFloat) -> CGFloat {
    let distance = min(panelWidth, max(0, translation * direction))
    return isOpen ? -distance : distance
  }

  func targetIsOpen(translation: CGFloat, velocity: CGFloat, direction: CGFloat) -> Bool {
    let projectedOffset = offset(translation: translation + velocity * 0.18, direction: direction)
    return abs(projectedOffset) > panelWidth * 0.4 ? !isOpen : isOpen
  }
}

struct ChatWorkspacePan: UIGestureRecognizerRepresentable {
  let isEnabled: Bool
  let drag: ChatWorkspaceDrag
  let onChanged: (CGFloat) -> Void
  let onEnded: (Bool) -> Void

  func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(drag: drag) }

  func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
    let pan = UIPanGestureRecognizer()
    pan.delegate = context.coordinator
    pan.maximumNumberOfTouches = 1
    pan.isEnabled = isEnabled
    return pan
  }

  func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
    context.coordinator.drag = drag
    pan.isEnabled = isEnabled
  }

  func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
    let direction = context.coordinator.direction
    let reference = pan.view?.window
    let translation = pan.translation(in: reference).x
    switch pan.state {
    case .changed:
      onChanged(drag.offset(translation: translation, direction: direction))
    case .ended:
      onEnded(drag.targetIsOpen(
        translation: translation, velocity: pan.velocity(in: reference).x, direction: direction))
    case .cancelled, .failed:
      onEnded(drag.isOpen)
    default: break
    }
  }

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    var drag: ChatWorkspaceDrag
    var direction: CGFloat = -1

    init(drag: ChatWorkspaceDrag) { self.drag = drag }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
      touch.view?.horizontalScrollBlocksPanelSwipe(closingWorkspace: drag.isOpen) != true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      guard let pan = gestureRecognizer as? UIPanGestureRecognizer, let view = pan.view else { return false }
      let velocity = pan.velocity(in: view)
      let startX = pan.location(in: view).x - pan.translation(in: view).x
      guard drag.canBegin(startX: startX, viewWidth: view.bounds.width, velocity: velocity),
        view.window?.textSelectionBlocksPanelSwipe != true
      else {
        return false
      }
      direction = velocity.x > 0 ? 1 : -1
      return true
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
      (other.view as? UIScrollView)?.panGestureRecognizer === other
    }
  }
}

private struct WorkspaceAttachmentsView: View {
  let store: AppStore
  let conversationID: UUID?
  @State private var attachments: [ChatAttachment] = []
  @State private var isLoading = true
  @State private var error: String?
  @State private var selection: ChatAttachment?

  private struct Revision: Equatable {
    let id: UUID?
    let updatedAt: Date?
  }

  var body: some View {
    Group {
      if isLoading {
        ProgressView("Loading attachments…")
      } else if let error {
        ContentUnavailableView("Could Not Load Attachments", systemImage: "paperclip", description: Text(error))
      } else if attachments.isEmpty {
        ContentUnavailableView("No Attachments", systemImage: "paperclip",
          description: Text("Files and images shared in this chat appear here."))
      } else {
        List(attachments) { attachment in
          Button {
            selection = attachment
          } label: {
            WorkspaceAttachmentRow(attachment: attachment)
          }
          .contextMenu {
            Button("Preview", systemImage: "eye") { selection = attachment }
            Button("Copy Filename", systemImage: "doc.on.doc") {
              UIPasteboard.general.string = attachment.filename
            }
            if let text = attachment.text {
              Button("Copy Contents", systemImage: "text.document") { UIPasteboard.general.string = text }
            }
          }
        }
        .listStyle(.plain)
      }
    }
    .task(id: Revision(id: conversationID, updatedAt: store.currentConversation?.updatedAt)) {
      await loadAttachments()
    }
    .sheet(item: $selection) { attachment in
      WorkspaceAttachmentPreview(attachment: attachment, appearance: store.settings.appearance)
    }
  }

  private func loadAttachments() async {
    guard let conversationID else { attachments = []; isLoading = false; return }
    defer { if !Task.isCancelled { isLoading = false } }
    do {
      let chat = try await store.conversationPreview(id: conversationID)
      try Task.checkCancellation()
      var seen = Set<UUID>()
      attachments = chat.messages.reversed().flatMap(\.attachments).filter { seen.insert($0.id).inserted }
      error = nil
    } catch is CancellationError {
    } catch {
      self.error = error.localizedDescription
    }
  }
}

private struct WorkspaceAttachmentRow: View {
  let attachment: ChatAttachment

  var body: some View {
    HStack(spacing: 12) {
      if attachment.kind == .image {
        AttachmentImageThumbnail(attachment: attachment, side: 38, cornerRadius: 8)
      } else {
        Image(systemName: "doc.text")
          .foregroundStyle(Color.accentColor)
          .frame(width: 38, height: 38)
      }
      VStack(alignment: .leading, spacing: 3) {
        Text(attachment.displayName).foregroundStyle(.primary)
        Text(attachment.mimeType).font(.caption).foregroundStyle(.secondary)
      }
      Spacer()
      Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
    }
    .padding(.vertical, 3)
  }
}

private struct WorkspaceAttachmentPreview: View {
  let attachment: ChatAttachment
  let appearance: AppearanceSettings
  @Environment(\.dismiss) private var dismiss
  @State private var image: UIImage?
  @State private var loaded = false

  var body: some View {
    if let text = attachment.text {
      MessageTextSelectionSheet(
        title: attachment.displayName, text: text, appearance: appearance,
        initialFontSize: appearance.fontSize, initialLineSpacing: appearance.lineSpacing,
        fontFamily: appearance.fontFamily(for: .user))
    } else {
      NavigationStack {
        Group {
          if let image {
            Image(uiImage: image).resizable().scaledToFit()
          } else if loaded {
            ContentUnavailableView("Preview Unavailable", systemImage: "photo")
          } else {
            ProgressView()
          }
        }
        .navigationTitle(attachment.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Done") { dismiss() } }
        .task {
          image = await AttachmentImageLoader.shared.image(for: attachment, maxPixelDimension: 4_096)
          loaded = true
        }
      }
    }
  }
}
