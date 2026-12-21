import AppKit
import MaiCLI
import MaiCore
import UserNotifications
import SwiftUI

/// Explicit command-line arguments still enter the shared CLI for diagnostics.
/// The GUI launches the installed pmai from PATH for local conversations.
@main
enum MaiMacEntry {
  @MainActor static func main() async {
    if CommandLine.arguments.dropFirst().contains(where: { !$0.hasPrefix("-psn_") }) {
      await MaiCLI.main()
    } else {
      // Let AppKit repeat held letters instead of showing the accent picker.
      UserDefaults.standard.register(defaults: ["ApplePressAndHoldEnabled": false])
      MaiMacApp.main()
    }
  }
}

@MainActor
struct MaiMacApp: App {
  @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var delegate
  @State private var backend = MacBackend()
  @State private var tabs = MacWindowTabs()
  private var appearance = MacAppearance()

  var body: some Scene {
    WindowGroup("pmai", id: "workspace", for: UUID.self) { $requestID in
      MacWorkspaceWindow(backend: backend, tabs: tabs, requestID: requestID, delegate: delegate)
        .onAppear { delegate.backend = backend }
    }
    .defaultSize(width: 1180, height: 780)
    .commands {
      MacWorkspaceCommands(backend: backend, tabs: tabs)
      MacChatFontCommands()
      MacFindCommands()
      MacVoiceCommands()
    }
    Settings {
      MacSettingsWindow(backend: backend)
        .modifier(MacWritingToolsDisabled())
        .tint(appearance.accentColor)
        .accentColor(appearance.accentColor)
    }
    .windowResizability(.contentMinSize)
    Window("Serving", id: "servers") {
      MacServersView(server: backend.servers)
        .frame(minWidth: 660, minHeight: 560)
        .onExitCommand { NSApp.keyWindow?.performClose(nil) }
        .tint(appearance.accentColor)
        .onAppear {
          delegate.backend = backend
          backend.servers.prepare(cwd: backend.activeWorkspace?.hostID == nil ? backend.activeWorkspace?.cwd : nil)
        }
    }
    .defaultSize(width: 760, height: 720)
  }
}

private struct MacWritingToolsDisabled: ViewModifier {
  func body(content: Content) -> some View {
    if #available(macOS 15.4, *) {
      content.writingToolsBehavior(.disabled).writingToolsAffordanceVisibility(.hidden)
    } else {
      content.writingToolsBehavior(.disabled)
    }
  }
}

private struct MacWorkspaceWindow: View {
  let tabs: MacWindowTabs
  let requestID: UUID?
  let delegate: MacAppDelegate
  @StateObject private var launch: MacWindowLaunch
  @Environment(\.openWindow) private var openWindow

  init(backend: MacBackend, tabs: MacWindowTabs, requestID: UUID?, delegate: MacAppDelegate) {
    self.tabs = tabs
    self.requestID = requestID
    self.delegate = delegate
    // Create the workspace once, lazily, even when the scene redraws.
    _launch = StateObject(wrappedValue: tabs.launch(for: requestID, backend: backend))
  }

  var body: some View {
    MacWorkspaceContent(tabs: tabs, launch: launch, requestID: requestID)
      .onAppear {
        let backend = launch.workspace.backend
        let action = openWindow
        delegate.newTab = { tabs.newTab(backend: backend) { action(id: "workspace", value: $0) } }
      }
  }
}

struct MacWorkspaceContent: View {
  let tabs: MacWindowTabs
  let launch: MacWindowLaunch
  let requestID: UUID?
  @Environment(\.openWindow) private var openWindow
  private var appearance = MacAppearance()
  private var workspace: MacWorkspace { launch.workspace }

  var body: some View {
    MacWorkspaceView(workspace: workspace) { conversation, info, prompt, attachments in
      tabs.openFork(info, from: conversation, in: workspace, prompt: prompt, attachments: attachments) {
        openWindow(id: "workspace", value: $0)
      }
    }
      .background {
        MacWindowTitle(tabs: tabs, launch: launch, requestID: requestID)
          .frame(width: 0, height: 0)
      }
      .modifier(MacWritingToolsDisabled())
      .tint(appearance.accentColor)
      .accentColor(appearance.accentColor)
      .frame(minWidth: 780, minHeight: 520)
      .focusedSceneValue(\.macWorkspace, workspace)
      .task { await workspace.restore() }
  }
}

// Title changes only affect the native window bridge.
private struct MacWindowTitle: View {
  let tabs: MacWindowTabs
  let launch: MacWindowLaunch
  let requestID: UUID?

  var body: some View {
    MacWindowTabBridge(tabs: tabs, launch: launch, requestID: requestID,
      title: launch.workspace.selected?.title ?? "pmai")
  }
}

private struct MacSettingsWindow: View {
  let backend: MacBackend
  @State private var fallbackWorkspace: MacWorkspace

  init(backend: MacBackend) {
    self.backend = backend
    _fallbackWorkspace = State(initialValue: MacWorkspace(backend: backend))
  }

  var body: some View {
    MacSettingsView(workspace: backend.activeWorkspace ?? fallbackWorkspace)
      .onExitCommand { NSApp.keyWindow?.performClose(nil) }
  }
}

private struct MacWorkspaceKey: FocusedValueKey {
  typealias Value = MacWorkspace
}

private struct MacSidebarVisibilityKey: FocusedValueKey {
  typealias Value = Binding<NavigationSplitViewVisibility>
}

extension FocusedValues {
  var macWorkspace: MacWorkspace? {
    get { self[MacWorkspaceKey.self] }
    set { self[MacWorkspaceKey.self] = newValue }
  }

  var macSidebarVisibility: Binding<NavigationSplitViewVisibility>? {
    get { self[MacSidebarVisibilityKey.self] }
    set { self[MacSidebarVisibilityKey.self] = newValue }
  }
}

private struct MacWorkspaceCommands: Commands {
  let backend: MacBackend
  let tabs: MacWindowTabs
  @Environment(\.openWindow) private var openWindow
  @FocusedValue(\.macWorkspace) private var workspace
  @FocusedBinding(\.macSidebarVisibility) private var sidebarVisibility

  var body: some Commands {
    CommandGroup(replacing: .newItem) {
      Button("New Chat") { workspace?.newChat() }.keyboardShortcut("n")
        .disabled(workspace == nil || workspace?.cwd.isEmpty == true || workspace?.busy == true)
      Button("New Incognito Chat") { workspace?.newIncognitoChat() }
        .keyboardShortcut("n", modifiers: [.command, .option])
        .disabled(workspace == nil || workspace?.busy == true)
      Button("New Window") { openWindow(id: "workspace") }
        .keyboardShortcut("n", modifiers: [.command, .shift])
      Button("New Tab") { tabs.newTab(backend: backend) { openWindow(id: "workspace", value: $0) } }
        .keyboardShortcut("t", modifiers: .command)
      Button("Reopen Closed Tab") { tabs.reopenLast { openWindow(id: "workspace", value: $0) } }
        .keyboardShortcut("t", modifiers: [.command, .shift])
        .disabled(!tabs.canReopen)
      Button("Open Workspace…") { workspace?.chooseFolder() }
        .keyboardShortcut("o", modifiers: [.command, .shift])
        .disabled(workspace == nil)
      Button("Connect to Host…") { workspace?.showConnection = true }
        .keyboardShortcut("k", modifiers: [.command, .shift])
        .disabled(workspace == nil)
    }
    // Preserve the system full-screen command and its Globe+F shortcut.
    CommandGroup(before: .sidebar) {
      Button("Toggle Sidebar") {
        withAnimation {
          sidebarVisibility = sidebarVisibility == .detailOnly ? .all : .detailOnly
        }
      }
      .keyboardShortcut("s", modifiers: .command)
      .disabled(sidebarVisibility == nil)
      Button(workspace?.showInspector == true ? "Hide Workspace Tools" : "Show Workspace Tools") {
        withAnimation { workspace?.showInspector.toggle() }
      }
      .keyboardShortcut("s", modifiers: [.control, .shift])
      .disabled(workspace == nil || workspace?.incognitoConversation != nil)
      Menu("Workspace Tools") {
        ForEach(workspace?.inspectorPages ?? MacWorkspacePage.available(isRemote: false)) { page in
          Button(page.title, systemImage: page.icon) {
            withAnimation { workspace?.showWorkspacePage(page) }
          }
        }
      }
      .disabled(workspace == nil)
    }
    CommandGroup(before: .windowList) {
      ForEach(1...9, id: \.self) { number in
        Button("Select Tab \(number)") { tabs.selectTab(at: number - 1) }
          .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
          .disabled(workspace == nil)
      }
    }
    CommandMenu("Conversation") {
      Button("Stop Response") { workspace?.selected?.stop() }.keyboardShortcut(".")
        .disabled(workspace?.selected?.busy != true)
      Button("Refresh Conversations") { Task { await workspace?.refresh() } }
        .keyboardShortcut("r", modifiers: [.command, .shift])
        .disabled(workspace == nil)
      Button("Open in Terminal") { workspace?.openTerminal() }
        .disabled(workspace == nil || workspace?.hostID != nil || workspace?.cwd.isEmpty == true
          || workspace?.incognitoConversation != nil)
    }
    CommandMenu("Serving") {
      Button("Serving Settings…") { openWindow(id: "servers") }
      if backend.servers.attentionCount > 0 {
        Button("Review \(backend.servers.attentionCount) Pending Requests…") { openWindow(id: "servers") }
      }
      Button("Stop Server") { backend.servers.stop() }
        .disabled(!backend.servers.snapshot.running && !backend.servers.busy)
    }
  }
}

@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  weak var backend: MacBackend? {
    didSet {
      guard reminderMonitor == nil, let backend else { return }
      reminderMonitor = Task { await backend.reminders.monitor() }
    }
  }
  var newTab: (() -> Void)?
  private var terminating = false
  private var updateCheck: Task<Void, Never>?
  private var reminderMonitor: Task<Void, Never>?

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSWindow.allowsAutomaticWindowTabbing = false
    UNUserNotificationCenter.current().delegate = self
    updateCheck = Task {
      // A failed background check should never interrupt startup or offline use.
      guard let update = try? await CLIUpdater.availableUpdate(), !Task.isCancelled else { return }
      let alert = NSAlert()
      alert.messageText = "pmai \(update.version) is available"
      alert.informativeText = "Open the GitHub release page to download the new macOS DMG and replace pmai in Applications."
      alert.addButton(withTitle: "Open GitHub")
      alert.addButton(withTitle: "Later")
      if alert.runModal() == .alertFirstButtonReturn {
        NSWorkspace.shared.open(update.url)
      }
    }
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    AppleReminderNotifications.owns(notification.request.identifier) ? [.banner, .list, .sound] : []
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    if let backend { Task { await backend.reminders.refresh() } }
  }

  @objc func newWindowForTab(_ sender: Any?) { newTab?() }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    updateCheck?.cancel()
    guard !terminating, let backend else { return .terminateNow }
    terminating = true
    Task {
      await backend.close()
      reminderMonitor?.cancel()
      await reminderMonitor?.value
      await backend.reminders.refresh()
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
}
