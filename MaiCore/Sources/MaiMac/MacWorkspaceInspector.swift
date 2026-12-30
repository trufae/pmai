import AppKit
import MaiACP
import MaiCore
import MaiStandardTools
import MaiUI
import SwiftUI

enum MacWorkspacePage: String, Identifiable {
  case files, changes, untracked, git, reviews, terminal, attachments, agents, todos, details

  var id: Self { self }

  static func available(isRemote: Bool) -> [Self] {
    if !isRemote { return [.files, .changes, .reviews, .untracked, .git, .attachments, .agents, .todos, .terminal, .details] }
    return [.files, .changes, .reviews, .untracked, .git, .agents, .todos, .terminal, .details]
  }

  var title: String {
    switch self {
    case .files: "Files"
    case .changes: "Changes"
    case .reviews: "Issue & PR Reviews"
    case .untracked: "Untracked Files"
    case .git: "Git"
    case .terminal: "Terminal"
    case .attachments: "Attachments"
    case .agents: "Subagents"
    case .todos: "Todos"
    case .details: "Conversation Details"
    }
  }

  var icon: String {
    switch self {
    case .files: "folder"
    case .changes: "doc.badge.ellipsis"
    case .reviews: "text.badge.checkmark"
    case .untracked: "doc.badge.plus"
    case .git: "arrow.triangle.branch"
    case .terminal: "terminal"
    case .attachments: "paperclip"
    case .agents: "person.2"
    case .todos: "checklist"
    case .details: "slider.horizontal.3"
    }
  }
}

struct MacWorkspaceLocation: Sendable {
  struct ID: Equatable, Hashable {
    let host: ACPRemoteHost?
    let cwd: String

    func hash(into hasher: inout Hasher) {
      hasher.combine(host?.id)
      hasher.combine(cwd)
    }
  }

  let host: ACPRemoteHost?
  let hostStore: ACPRemoteHostStore
  let home: AgentHome
  let cwd: String

  var id: ID { ID(host: host, cwd: cwd) }
  var isRemote: Bool { host != nil }
  var name: String { ACPWorkspaceFolder.displayName(for: cwd) }

  func at(_ path: String) -> Self {
    Self(host: host, hostStore: hostStore, home: home, cwd: path)
  }

  @concurrent private func connection(worker: Bool) async throws -> WorkspaceConnection {
    try Task.checkCancellation()
    if let host { return try hostStore.connection(for: host).workspace(cwd: cwd) }
    if worker {
      let configuration = try await MacWorkspace.localConfiguration(home: home, cwd: cwd, inspector: true)
      return .remote(ACPClient(configuration: configuration), cwd: cwd)
    }
    return .local(MaiWorkspaceFiles(configuration: .init(
      rootURL: URL(fileURLWithPath: cwd, isDirectory: true), displayName: name)))
  }

  @MainActor func use<Value: Sendable>(worker: Bool = false, _ operation: (WorkspaceConnection) async throws -> Value) async throws -> Value {
    let connection = try await connection(worker: worker)
    do {
      let result = try await operation(connection)
      await connection.close()
      return result
    } catch {
      await connection.close()
      throw error
    }
  }
}

struct MacWorkspaceInspector: View {
  @Bindable var workspace: MacWorkspace
  @State private var fileDestination: FileDestination?
  @State private var filesVisited = false
  @State private var terminalVisited = false

  private struct FileDestination {
    let scope: MacWorkspaceLocation.ID
    let path: String
    let file: String?
    let id = UUID()
  }

  private var page: MacWorkspacePage {
    workspace.inspectorPages.contains(workspace.inspectorPage) ? workspace.inspectorPage : .files
  }

  private var insertPath: ((String) -> Void)? {
    guard workspace.selected != nil else { return nil }
    return { path in insertPathInDraft(path) }
  }

  var body: some View {
    let location = workspace.inspectorLocation
    let destination = fileDestination.flatMap { $0.scope == location?.id ? $0 : nil }
    let fileLocation = destination.flatMap { destination in location?.at(destination.path) } ?? location
    VStack(spacing: 0) {
      header(location: page == .files ? fileLocation : location)
      Divider()
      if workspace.showInspector, page == .files, let chat = workspace.selected, !chat.incognito {
        ConversationCodeBlocks(revision: chat.busy ? nil : chat.messageRevision, load: {
          await ConversationCodeBlock.collect(from: chat.messages) { ($0.role, $0.text) }
        }, copy: macCopyWorkspaceText) { block in
          MacWorkspacePreviewSheet(title: block.title) { .text(block.code) }
        }
        .id(chat.id)
      }
      // A retained file browser or terminal can be taller than the active page.
      ZStack(alignment: .top) {
        if workspace.showInspector, let fileLocation, let location, filesVisited || page == .files {
          files(location: fileLocation, workspacePath: location.cwd, destination: destination)
        }
        if page != .terminal && page != .files {
          content(location: location)
        } else if location == nil {
          noWorkspace
        }
        if workspace.showInspector, let location, terminalVisited || page == .terminal {
          terminal(location: location)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
    .onChange(of: location?.id) { _, _ in
      fileDestination = nil
      resetVisitedPages()
    }
    .onChange(of: page, initial: true) { _, page in
      if page == .files { filesVisited = true }
      if page == .terminal { terminalVisited = true }
    }
    .onChange(of: workspace.showInspector) { _, shown in
      if shown { resetVisitedPages() }
    }
  }

  private func resetVisitedPages() {
    filesVisited = page == .files
    terminalVisited = page == .terminal
  }

  private func header(location: MacWorkspaceLocation?) -> some View {
    let selection = Binding<MacWorkspacePage>(get: { page }, set: { workspace.inspectorPage = $0 })
    return VStack(alignment: .leading, spacing: 6) {
      Picker("Workspace View", selection: selection) {
        ForEach(workspace.inspectorPages) { page in
          Label(page.title, systemImage: page.icon).tag(page)
        }
      }
      .pickerStyle(.menu)
      .labelsHidden()
      .accessibilityLabel("Workspace View")
      .help("Choose a workspace view")

      if let location {
        Text("\(workspace.hostName) · \(location.name)")
          .font(.caption).foregroundStyle(.secondary)
          .lineLimit(1).truncationMode(.middle).help(location.cwd)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 12).padding(.vertical, 10)
  }

  private func files(location: MacWorkspaceLocation, workspacePath: String, destination: FileDestination?) -> some View {
    let visible = page == .files
    let back: (() -> Void)? = location.cwd == workspacePath ? nil : { fileDestination = nil }
    return MacWorkspaceFilesView(location: location, initialFile: destination?.file,
      backToWorkspace: back, insertPath: insertPath)
      .id(destination?.id)
      .id(location.id)
      .opacity(visible ? 1 : 0)
      .disabled(!visible)
      .allowsHitTesting(visible)
      .accessibilityHidden(!visible)
  }

  private func terminal(location: MacWorkspaceLocation) -> some View {
    let visible = page == .terminal
    return Group {
      if location.host?.backend == .openCode {
        MacWorkspaceCommandView(location: location)
      } else {
        MacWorkspaceTerminal(location: location, home: workspace.home, visible: visible)
          .id(location.isRemote ? nil : workspace.backend.boxes.first {
            $0.enabled && (location.cwd == $0.project || location.cwd.hasPrefix($0.project + "/"))
          }?.id)
      }
    }
    .id(location.id)
    .opacity(visible ? 1 : 0)
    .disabled(!visible)
    .allowsHitTesting(visible)
    .accessibilityHidden(!visible)
  }

  private var noWorkspace: some View {
    ContentUnavailableView("No Workspace Selected", systemImage: page.icon,
      description: Text("Choose a folder to use workspace tools."))
  }

  @ViewBuilder private func content(location: MacWorkspaceLocation?) -> some View {
    switch page {
    case .details, .agents, .attachments:
      if let chat = workspace.selected {
        Group {
          switch page {
          case .details: MacConversationDetails(conversation: chat)
          case .agents: MacWorkspaceAgents(conversation: chat)
          default: MacWorkspaceAttachments(conversation: chat)
          }
        }
        .id(chat.id)
      } else {
        ContentUnavailableView("No Chat Selected", systemImage: page.icon,
          description: Text("Open a chat to use this view."))
      }
    default:
      if let location {
        switch page {
        case .todos:
          MacWorkspaceTodos(location: location, home: workspace.home, conversation: workspace.selected)
            .id(location.id)
        case .changes:
          MacWorkspaceChanges(location: location, insert: insertPath,
            showFile: { root, path in browse(root, file: path, from: location) })
            .id(location.id)
        case .untracked:
          MacWorkspaceUntracked(location: location) { path in
            browse(location.cwd, file: path, from: location)
          }
          .id(location.id)
        case .git:
          MacWorkspaceGit(location: location, browse: { root in browse(root, from: location) },
            openWorktree: { path in
              workspace.selectFolder(path)
              workspace.newChat()
            }, forkWorktree: workspace.selected?.canSend == true && location.host?.backend != .openCode ? { path in
              workspace.selected?.fork(prompt: "", destinationCwd: path) { info, prompt, attachments in
                workspace.selectFolder(info.cwd)
                workspace.open(info, forkPrompt: prompt, attachments: attachments)
              }
            } : nil, openConversation: { info in
              workspace.selectFolder(info.cwd)
              workspace.open(info)
            }, switchedBranch: {
              fileDestination = nil
              filesVisited = false
            })
            .id(location.id)
        case .reviews:
          MacWorkspaceReviews(location: location, conversation: workspace.selected)
            .id(location.id)
            .id(workspace.selectedID)
        default:
          EmptyView()
        }
      } else {
        noWorkspace
      }
    }
  }

  private func browse(_ root: String, file: String? = nil, from location: MacWorkspaceLocation) {
    fileDestination = FileDestination(scope: location.id, path: root, file: file)
    workspace.inspectorPage = .files
  }

  private func insertPathInDraft(_ path: String) {
    let longestTicks = path.split(whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
    let fence = String(repeating: "`", count: longestTicks + 1)
    let padding = path.first == "`" || path.last == "`" || path.first == " " || path.last == " " ? " " : ""
    workspace.selected?.appendToDraft("\(fence)\(padding)\(path)\(padding)\(fence)")
  }
}

extension MacConversation {
  func appendToDraft(_ text: String) {
    if !draft.isEmpty, draft.last?.isWhitespace == false { draft += "\n" }
    draft += text
  }
}

@MainActor
func macCopyWorkspaceText(_ text: String) {
  NSPasteboard.general.clearContents()
  NSPasteboard.general.setString(text, forType: .string)
}

struct MacWorkspaceRefresh: View {
  var title = "Refresh"
  var action: () -> Void

  var body: some View {
    Button(title, systemImage: "arrow.clockwise", action: action)
      .labelStyle(.iconOnly).buttonStyle(.borderless).help(title)
  }
}

struct MacWorkspaceError: View {
  let message: String

  var body: some View {
    Label(message, systemImage: "exclamationmark.circle")
      .font(.callout).foregroundStyle(.secondary)
      .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
      .padding(12)
  }
}
