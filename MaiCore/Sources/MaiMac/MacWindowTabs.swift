import AppKit
import MaiACP
import Observation
import SwiftUI

@MainActor
final class MacWindowLaunch: ObservableObject {
  let workspace: MacWorkspace

  init(workspace: MacWorkspace) {
    self.workspace = workspace
  }
}

/// Each native tab has its own navigation, while the backend owns shared chats.
@MainActor @Observable
final class MacWindowTabs: NSObject {
  private struct Entry {
    weak var window: NSWindow?
    let workspace: MacWorkspace
    let controller: NSWindowController?
  }

  @ObservationIgnored private var windows: [ObjectIdentifier: Entry] = [:]
  @ObservationIgnored private var pending: [UUID: MacWindowLaunch] = [:]
  private var closed: [MacWorkspace] = []

  var canReopen: Bool { !closed.isEmpty }

  override init() {
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(windowClosed(_:)),
      name: NSWindow.willCloseNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged(_:)),
      name: NSWindow.didChangeOcclusionStateNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(windowActivated(_:)),
      name: NSWindow.didBecomeKeyNotification, object: nil)
  }

  func launch(for id: UUID?, backend: MacBackend) -> MacWindowLaunch {
    if let id, let launch = pending[id] { return launch }
    return MacWindowLaunch(workspace: MacWorkspace(backend: backend))
  }

  func newTab(backend: MacBackend, openWindow: (UUID) -> Void) {
    let parent = activeWindow
    let workspace = MacWorkspace(backend: backend, inheriting: parent.flatMap {
      windows[ObjectIdentifier($0)]?.workspace
    })
    open(workspace, beside: parent, openWindow: openWindow) { workspace.openInheritedChat() }
  }

  func openFork(_ info: ACPSessionInfo, from conversation: MacConversation, in source: MacWorkspace,
    prompt: String, attachments: [MacAttachment], openWindow: (UUID) -> Void) {
    let workspace = MacWorkspace(backend: source.backend, inheriting: source)
    workspace.hostID = conversation.hostID
    workspace.cwd = info.cwd
    let parent = windows.values.first { $0.workspace === source }?.window
    open(workspace, beside: parent, openWindow: openWindow) {
      workspace.open(info, forkPrompt: prompt, attachments: attachments)
    }
  }

  func reopenLast(openWindow: (UUID) -> Void) {
    guard let workspace = closed.popLast() else { return }
    open(workspace, beside: activeWindow, openWindow: openWindow)
  }

  @discardableResult
  func selectTab(at index: Int) -> Bool {
    guard let tabs = activeWindow?.tabbedWindows, tabs.indices.contains(index) else { return false }
    tabs[index].makeKeyAndOrderFront(nil)
    return true
  }

  private var activeWindow: NSWindow? {
    for window in [NSApp.keyWindow, NSApp.mainWindow].compactMap({ $0 }) {
      if windows[ObjectIdentifier(window)] != nil { return window }
    }
    return nil
  }

  private func open(_ workspace: MacWorkspace, beside parent: NSWindow?, openWindow: (UUID) -> Void,
    prepare: () -> Void = {}) {
    if let parent {
      // Join the native group before showing the tab. SwiftUI's openWindow
      // presents a standalone window before its content mounts.
      let launch = MacWindowLaunch(workspace: workspace)
      let window = NSWindow(contentRect: parent.contentRect(forFrameRect: parent.frame),
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        backing: .buffered, defer: true)
      window.contentMinSize = NSSize(width: 780, height: 520)
      window.collectionBehavior = .fullScreenPrimary
      window.toolbarStyle = .unified
      let controller = NSWindowController(window: window)
      attach(window, launch: launch, requestID: nil, controller: controller)
      // AppKit synchronously lays out the tab group during insertion. Let it
      // settle the frame before mounting SwiftUI or publishing a new chat.
      parent.addTabbedWindow(window, ordered: .above)
      prepare()
      let content = NSHostingController(rootView:
        MacWorkspaceContent(tabs: self, launch: launch, requestID: nil))
      // The parent supplies the frame and the window already has a minimum.
      // Avoid measuring the entire workspace for a preferred tab size.
      content.sizingOptions = []
      if let bounds = window.contentView?.bounds { content.view.frame = bounds }
      window.contentViewController = content
      window.makeKeyAndOrderFront(nil)
      return
    }
    prepare()
    let id = UUID()
    pending[id] = MacWindowLaunch(workspace: workspace)
    openWindow(id)
  }

  func attach(_ window: NSWindow, launch: MacWindowLaunch, requestID: UUID?,
    controller: NSWindowController? = nil) {
    let key = ObjectIdentifier(window)
    guard windows[key] == nil else { return }
    window.tabbingIdentifier = "pmai-workspace"
    window.tabbingMode = .automatic
    windows[key] = Entry(window: window, workspace: launch.workspace, controller: controller)
    launch.workspace.windowVisible = window.occlusionState.contains(.visible)
    if window.isKeyWindow { launch.workspace.backend.activeWorkspace = launch.workspace }
    if let requestID { pending[requestID] = nil }
  }

  // A native tab can become key without a SwiftUI scene activation.
  @objc private func windowActivated(_ notification: Notification) {
    guard let window = notification.object as? NSWindow,
      let workspace = windows[ObjectIdentifier(window)]?.workspace else { return }
    workspace.backend.activeWorkspace = workspace
  }

  @objc private func visibilityChanged(_ notification: Notification) {
    guard let window = notification.object as? NSWindow else { return }
    windows[ObjectIdentifier(window)]?.workspace.windowVisible = window.occlusionState.contains(.visible)
  }

  @objc private func windowClosed(_ notification: Notification) {
    guard let window = notification.object as? NSWindow,
      let entry = windows.removeValue(forKey: ObjectIdentifier(window)) else { return }
    entry.workspace.windowVisible = false
    entry.workspace.closeIncognito()
    // Keep navigation and the selected conversation, including its unsent draft.
    // Closing a tab never stops or disconnects the shared conversation.
    closed.append(entry.workspace)
  }
}

struct MacWindowTabBridge: NSViewRepresentable {
  let tabs: MacWindowTabs
  let launch: MacWindowLaunch
  let requestID: UUID?
  let title: String

  func makeNSView(context: Context) -> WindowProbe { WindowProbe() }

  func updateNSView(_ view: WindowProbe, context: Context) {
    view.tabs = tabs
    view.workspace = launch.workspace
    view.attach = { window in
      tabs.attach(window, launch: launch, requestID: requestID)
      if window.title != title { window.title = title }
      if window.tab.title != title { window.tab.title = title }
    }
    view.updateWindow()
  }

  final class WindowProbe: NSView {
    weak var tabs: MacWindowTabs?
    weak var workspace: MacWorkspace?
    var attach: ((NSWindow) -> Void)?

    // Native tabs and the AppKit composer can have focus before SwiftUI
    // enables workspace commands. Route shortcuts from the key window itself.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      guard let window, window.isKeyWindow, window.attachedSheet == nil,
        let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
      let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
      if flags == .command, let number = Int(key), (1...9).contains(number) {
        return tabs?.selectTab(at: number - 1) == true
      }
      guard (flags == [.control, .shift] && key == "s") || (flags == .command && key == "o"),
        let workspace, workspace.incognitoConversation == nil else { return false }
      withAnimation { workspace.showInspector.toggle() }
      return true
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      updateWindow()
    }
    func updateWindow() {
      // The registry is not observed; registration need not schedule another render.
      guard let window else { return }
      attach?(window)
    }
  }
}
