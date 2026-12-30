import AppKit
import Foundation
import MaiACP
import MaiCore
import MaiCLI
import MaiDocuments
import Observation

enum MacSidebarSection: String, CaseIterable {
  case hosts = "Hosts", folders = "Folders", conversations = "Conversations"
}

@MainActor @Observable
final class MacWorkspace {
  let backend: MacBackend
  var home: AgentHome { backend.home }
  var hosts: [ACPRemoteHost] {
    get { backend.hosts }
    set { backend.hosts = newValue }
  }
  var hostID: UUID?
  var cwd = ""
  var snapshot: ACPWorkspaceSnapshot {
    backend.snapshots[hostID] ?? .init()
  }
  // Always read the shared registry, but coalesce its notifications while
  // this tab is covered. Selection and running conversations remain live.
  @ObservationIgnored private var conversationsPending = false
  @ObservationIgnored var windowVisible = true {
    didSet { if windowVisible && conversationsPending { conversationsChanged() } }
  }

  var conversations: [MacConversation] {
    access(keyPath: \.conversations)
    return backend.conversations
  }

  func conversationsChanged() {
    conversationsPending = !windowVisible
    if windowVisible { withMutation(keyPath: \.conversations) {} }
  }

  // Observing a selection must not subscribe the whole window to new chats.
  private var currentChat: MacConversation?
  var selectedID: UUID? { currentChat?.id }

  private func resetSelection() {
    closeIncognito()
    currentChat = nil
  }

  func clearSelection(where matches: (MacConversation) -> Bool) {
    if let currentChat, matches(currentChat) { self.currentChat = nil }
  }

  private(set) var incognitoConversation: MacConversation?
  var search = ""
  var focusConversationSearch = false
  var sidebarSection: MacSidebarSection? = .folders
  var showArchived = false
  var busy = false
  private(set) var pairingEmoji: String?
  var isRefreshing: Bool { refreshRequest != nil }
  var error: String?
  var showConnection = false
  var showInspector = false
  var inspectorPage = MacWorkspacePage.files
  private var restored = false
  private let inheritedLocation: Bool
  private var refreshRequest: (id: UUID, hostID: UUID?)?
  private var selectionRefresh: Task<Void, Never>?
  private var navigationRevision = 0

  init(backend: MacBackend, inheriting source: MacWorkspace? = nil) {
    self.backend = backend
    let source = source ?? backend.activeWorkspace
    inheritedLocation = source != nil
    backend.workspaces.add(self)
    if let source {
      hostID = source.hostID
      cwd = source.cwd
      sidebarSection = source.sidebarSection
      showArchived = source.showArchived
      inspectorPage = source.inspectorPage
    }
  }

  var selected: MacConversation? { incognitoConversation ?? currentChat }
  var host: ACPRemoteHost? { hosts.first { $0.id == hostID } }
  var hostName: String { host?.name ?? "This Mac" }
  var inspectorLocation: MacWorkspaceLocation? {
    guard incognitoConversation == nil else { return nil }
    let path = selected?.cwd ?? cwd
    guard !path.isEmpty, hostID == nil || host != nil else { return nil }
    return MacWorkspaceLocation(host: host, hostStore: backend.hostStore, home: home, cwd: path)
  }
  var inspectorPages: [MacWorkspacePage] {
    incognitoConversation == nil ? MacWorkspacePage.available(isRemote: hostID != nil) : []
  }

  func showWorkspacePage(_ page: MacWorkspacePage) {
    guard incognitoConversation == nil else { return }
    inspectorPage = page
    showInspector = true
  }

  func unlistedConversations(listed: Set<String>) -> [MacConversation] {
    guard !showArchived else { return [] }
    return conversations.filter { chat in
      chat.hostID == hostID && chat.cwd == cwd
        && chat.sessionID.map { !listed.contains($0) } != false
        && (search.isEmpty || chat.title.localizedCaseInsensitiveContains(search))
    }
  }

  func conversation(for session: ACPSessionInfo) -> MacConversation? {
    conversations.first { $0.hostID == hostID && $0.cwd == session.cwd && $0.sessionID == session.sessionID }
  }

  // Mount the composer on the first frame of an inherited tab. The ACP
  // connection runs separately and does not have to finish before typing.
  func openInheritedChat() {
    guard inheritedLocation, selected == nil, !cwd.isEmpty, hostID == nil || host != nil,
      backend.snapshots[hostID]?.folders.contains(where: { $0.cwd == cwd }) == true else { return }
    newChat()
  }

  func restore() async {
    guard !restored else { return }
    restored = true
    openInheritedChat()
    if selected != nil { return }
    busy = true
    do {
      try await backend.prepare()
      try await backend.readHosts()
    } catch {
      busy = false
      self.error = error.localizedDescription
      return
    }
    busy = false
    do {
      if !inheritedLocation {
        hostID = UserDefaults.standard.string(forKey: "mac.host").flatMap(UUID.init(uuidString:))
        cwd = UserDefaults.standard.string(forKey: "mac.cwd") ?? ""
      }
      if host == nil { hostID = nil }
      let revision = navigationRevision
      await refresh()
      guard revision == navigationRevision, selectedID == nil else { return }
      if hostID == nil, cwd.isEmpty {
        let home = home
        let project = try await backend.withHostStore { _ in
          try home.openProject(atWorkingDirectory: AgentHome.userHomeDirectory())
        }
        guard revision == navigationRevision, selectedID == nil else { return }
        cwd = project.workingDirectory
        await refresh()
        guard revision == navigationRevision, selectedID == nil else { return }
      }
      newChat()
    } catch { self.error = error.localizedDescription }
  }

  func refresh(force: Bool = false) async {
    guard restored, !busy else { return }
    if !force, let refreshRequest, refreshRequest.hostID == hostID { return }
    let request = UUID()
    let target = hostID
    let revision = navigationRevision
    refreshRequest = (request, target)
    defer { if refreshRequest?.id == request { refreshRequest = nil } }
    do {
      try await backend.refresh(hostID: target)
      guard refreshRequest?.id == request, revision == navigationRevision else { return }
      if target != nil, host == nil {
        hostID = nil
        cwd = ""
        resetSelection()
        try await backend.refresh(hostID: nil)
        guard refreshRequest?.id == request, revision == navigationRevision else { return }
      }
      if selectedID == nil, !snapshot.folders.contains(where: { $0.cwd == cwd }) {
        cwd = snapshot.folders.first?.cwd ?? host?.cwd ?? ""
      }
      remember()
    } catch {
      if !Task.isCancelled, refreshRequest?.id == request, revision == navigationRevision {
        self.error = error.localizedDescription
      }
    }
  }

  func selectHost(_ id: UUID?) {
    guard !busy else { return }
    sidebarSection = .folders
    search = ""
    showArchived = false
    if hostID == id { return }
    navigationRevision += 1
    hostID = id
    cwd = snapshot.folders.first?.cwd ?? host?.cwd ?? ""
    resetSelection()
    remember()
    selectionRefresh?.cancel()
    selectionRefresh = Task { [weak self] in await self?.refresh(force: true) }
  }

  func selectFolder(_ path: String) {
    guard !busy else { return }
    sidebarSection = .conversations
    search = ""
    showArchived = false
    if cwd == path { return }
    navigationRevision += 1
    cwd = path
    resetSelection()
    remember()
  }

  func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.prompt = "Open Workspace"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    guard !busy else { return }
    do {
      _ = try home.openProject(atWorkingDirectory: url)
      navigationRevision += 1
      hostID = nil
      cwd = url.path
      sidebarSection = .conversations
      search = ""
      showArchived = false
      resetSelection()
      Task { await refresh() }
    } catch { self.error = error.localizedDescription }
  }

  func open(_ info: ACPSessionInfo? = nil, forkPrompt: String? = nil, attachments: [MacAttachment] = []) {
    guard !busy, !cwd.isEmpty, hostID == nil || host != nil else { return }
    closeIncognito()
    sidebarSection = .conversations
    showArchived = info?.isArchived == true
    if let info, let existing = conversations.first(where: {
      $0.hostID == hostID && $0.sessionID == info.sessionID && $0.cwd == info.cwd
    }) {
      currentChat = existing
      remember()
      return
    }
    let conversation = MacConversation(hostID: hostID, hostName: hostName,
      cwd: info?.cwd ?? cwd, sessionID: info?.sessionID, title: info?.title ?? "New Chat", home: home)
    let prepare = prepareConnection(for: conversation)
    let backend = backend
    let hostID = hostID
    conversation.didChange = { [weak self, weak backend] in
      self?.remember()
      Task {
        do { try await backend?.refresh(hostID: hostID) }
        catch { self?.error = error.localizedDescription }
      }
    }
    backend.addConversation(conversation)
    currentChat = conversation
    remember()
    if let forkPrompt {
      conversation.connectFork(prompt: forkPrompt, attachments: attachments, preparing: prepare)
    } else {
      conversation.connect(preparing: prepare)
    }
  }

  func newChat() { open() }

  func newIncognitoChat() {
    guard !busy else { return }
    closeIncognito()
    let conversation = MacConversation(hostID: nil, hostName: "This Mac", cwd: "",
      sessionID: nil, title: "Incognito Chat", home: home, incognito: true)
    showInspector = false
    incognitoConversation = conversation
    conversation.connect(preparing: prepareConnection(for: conversation))
  }

  func closeIncognito() {
    guard let conversation = incognitoConversation else { return }
    incognitoConversation = nil
    Task { await conversation.close() }
  }

  func reconnect(_ conversation: MacConversation) {
    conversation.connect(preparing: prepareConnection(for: conversation))
  }

  func select(_ conversation: MacConversation) {
    guard !busy else { return }
    closeIncognito()
    currentChat = conversation
    sidebarSection = .conversations
    remember()
  }

  func manage(_ session: ACPSessionInfo, action: ACPSessionAction, title: String? = nil) {
    manage([session], action: action, title: title)
  }

  func manage(_ sessions: [ACPSessionInfo], action: ACPSessionAction, title: String? = nil,
    destinationCwd: String? = nil) {
    let chats = sessions.compactMap { conversation(for: $0) }
    guard !busy, !sessions.isEmpty, !chats.contains(where: \.busy),
      sessions.allSatisfy({ $0.cwd == cwd }) else { return }
    if action == .move {
      guard snapshot.canMoveSessions == true, let destinationCwd, destinationCwd != cwd,
        snapshot.folders.contains(where: { $0.cwd == destinationCwd }) else { return }
    }
    busy = true
    // Reserve every selected chat before suspending, including chats displayed
    // in other windows, so a turn cannot begin halfway through the batch.
    for chat in chats { chat.busy = true }
    Task {
      defer { for chat in chats { chat.busy = false } }
      var failures: [String] = []
      var fork: ACPSessionInfo?
      for session in sessions {
        let chat = conversation(for: session)
        var temporaryClient: (any RemoteSessionClient)?
        do {
          let client: any RemoteSessionClient
          if let active = chat?.client, chat?.connected == true {
            client = active
          } else {
            if let host {
              client = try await backend.withHostStore { try $0.connection(for: host).makeSession(cwd: session.cwd) }
            } else {
              client = ACPClient(configuration: try await Self.localConfiguration(home: home, cwd: session.cwd))
            }
            temporaryClient = client
          }
          let result: ACPSessionInfo?
          if action == .move, let destinationCwd {
            result = try await client.moveSession(session.sessionID, cwd: session.cwd, destinationCwd: destinationCwd)
          } else {
            result = try await client.manageSession(session.sessionID, cwd: session.cwd, action: action, title: title)
          }
          if action == .rename, let title { chat?.title = title }
          if action == .delete || action == .archive || action == .move, let chat {
            await chat.close()
            backend.removeConversations { $0.id == chat.id }
          }
          if action == .fork { fork = result }
        } catch {
          failures.append("\(session.title): \(error.localizedDescription)")
        }
        await temporaryClient?.disconnect()
      }
      busy = false
      await refresh(force: true)
      if let fork { open(fork) }
      if !failures.isEmpty { self.error = failures.joined(separator: "\n") }
      remember()
    }
  }

  func closeConversation(_ chat: MacConversation) {
    guard !busy else { return }
    busy = true
    Task {
      await chat.close()
      backend.removeConversations { $0.id == chat.id }
      busy = false
      await refresh()
    }
  }

  func renameHost(_ host: ACPRemoteHost, to name: String) {
    Task {
      do {
        try await backend.withHostStore { try $0.rename(host, to: name) }
        try await backend.readHosts()
        for chat in conversations where chat.hostID == host.id { chat.hostName = name }
      } catch { self.error = error.localizedDescription }
    }
  }

  func removeHost(_ host: ACPRemoteHost, onError: ((String) -> Void)? = nil) {
    guard !busy else { return }
    busy = true
    Task {
      do {
        for chat in conversations where chat.hostID == host.id { await chat.close() }
        try await backend.withHostStore { try $0.remove(host) }
        backend.snapshots[host.id] = nil
        backend.removeConversations { $0.hostID == host.id }
        if hostID == host.id {
          hostID = nil
          cwd = ""
          resetSelection()
        }
        sidebarSection = .hosts
      } catch {
        if let onError { onError(error.localizedDescription) }
        else { self.error = error.localizedDescription }
      }
      busy = false
      await refresh(force: true)
    }
  }

  func box(for folder: ACPWorkspaceFolder) -> ProjectBox? {
    backend.boxes.filter { folder.cwd == $0.project || folder.cwd.hasPrefix($0.project + "/") }
      .max { $0.project.count < $1.project.count }
  }

  func chooseBoxConfiguration(for folder: ACPWorkspaceFolder) {
    let panel = NSOpenPanel()
    panel.title = "Choose a configuration to copy into the box, including its credentials"
    panel.prompt = "Create Box"
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    if panel.runModal() == .OK, let url = panel.url {
      manageBox("create", folder: folder, configuration: url)
    }
  }

  func manageBox(_ action: String, folder: ACPWorkspaceFolder, configuration: URL? = nil) {
    guard hostID == nil, !busy else { return }
    let project = box(for: folder)?.project ?? folder.cwd
    let affected = conversations.filter { $0.hostID == nil && ($0.cwd == project || $0.cwd.hasPrefix(project + "/")) }
    guard !affected.contains(where: { $0.busy }) else {
      error = "Stop active conversations before changing this project's box."
      return
    }
    busy = true
    Task {
      do {
        for chat in affected { await chat.close() }
        backend.removeConversations { chat in affected.contains(where: { $0.id == chat.id }) }
        let arguments = [action] + (configuration.map { ["--config", $0.path] } ?? [])
        let result = try await BoxCLI.run(arguments, home: home,
          directory: URL(fileURLWithPath: folder.cwd), environment: MacCLI.environment)
        if action == "diff" {
          let panel = NSSavePanel()
          panel.nameFieldStringValue = "box.patch"
          if panel.runModal() == .OK, let url = panel.url { try Data((result + "\n").utf8).write(to: url) }
        }
      } catch { self.error = error.localizedDescription }
      busy = false
      await refresh()
      resetSelection()
      if ["create", "on", "off"].contains(action) { newChat() }
    }
  }

  func renameFolder(_ folder: ACPWorkspaceFolder, to name: String) {
    guard hostID == nil, !busy else { return }
    do {
      guard var project = try home.loadProject(atWorkingDirectory: URL(fileURLWithPath: folder.cwd)) else { return }
      project.name = name
      try home.saveProject(project)
      Task { await refresh() }
    } catch { self.error = error.localizedDescription }
  }

  func forgetFolder(_ folder: ACPWorkspaceFolder) {
    guard hostID == nil, !busy else { return }
    busy = true
    Task {
      do {
        for chat in conversations where chat.hostID == nil && chat.cwd == folder.cwd { await chat.close() }
        if let project = try home.loadProject(atWorkingDirectory: URL(fileURLWithPath: folder.cwd)) {
          _ = try home.forgetProject(id: project.id)
        }
        backend.removeConversations { $0.hostID == nil && $0.cwd == folder.cwd }
        if cwd == folder.cwd { cwd = ""; resetSelection() }
        sidebarSection = .folders
      } catch { self.error = error.localizedDescription }
      busy = false
      await refresh()
    }
  }

  private func prepareConnection(for conversation: MacConversation) -> @MainActor () async throws -> any RemoteSessionClient {
    { [weak self, weak conversation] in
      guard let self, let conversation else { throw CancellationError() }
      let profile: RemoteHostConnection?
      if let hostID = conversation.hostID {
        guard let host = hosts.first(where: { $0.id == hostID }) else {
          throw JSONRPCError.invalidParams("This remote host is no longer saved.")
        }
        profile = try await backend.withHostStore { try $0.connection(for: host) }
      } else {
        profile = nil
      }
      try Task.checkCancellation()
      return try await makeClient(profile: profile, conversation: conversation)
    }
  }

  private func makeClient(profile: RemoteHostConnection?, conversation: MacConversation) async throws -> any RemoteSessionClient {
    let update: @Sendable (JSONValue) async -> Void = { [weak conversation] in await conversation?.receive($0) }
    let ask: @Sendable (UserQuestion) async throws -> UserQuestion.Answer = { [weak conversation] question in
      guard let conversation else { throw CancellationError() }
      return try await conversation.questions.ask(question)
    }
    let permission: @Sendable (JSONValue) async throws -> String? = { [weak conversation] in
      await conversation?.askPermission($0)
    }
    let disconnect: @Sendable () async -> Void = { [weak conversation] in await conversation?.disconnected() }
    if let profile {
      return try profile.makeSession(cwd: conversation.cwd, sessionID: conversation.sessionID,
        onUpdate: update, onQuestion: ask, onPermission: permission, onDisconnect: disconnect)
    }
    let configuration = conversation.incognito ? try incognitoConfiguration()
      : try await Self.localConfiguration(home: home, cwd: conversation.cwd, sessionID: conversation.sessionID)
    try Task.checkCancellation()
    return ACPClient(configuration: configuration, onUpdate: update, onQuestion: ask, onPermission: permission, onDisconnect: disconnect)
  }

  private func incognitoConfiguration() throws -> ACPClient.Configuration {
    let environment = MacCLI.environment
    let directory = FileManager.default.temporaryDirectory
    // The app's own executable also runs the shared CLI when launched with flags.
    let executable = try Bundle.main.executableURL?.path
      ?? MacCLI.executable(environment: environment, workingDirectory: directory)
    var configuration = ACPClient.Configuration(command: executable,
      arguments: ["--acp", "--incognito", "--home", home.rootURL.path],
      environment: environment, workingDirectory: directory, permission: .reject,
      readClientFiles: false)
    configuration.requiresIncognito = true
    configuration.forwardTools = false
    return configuration
  }

  @concurrent static func localConfiguration(home: AgentHome, cwd: String, sessionID: String? = nil,
    inspector: Bool = false)
    async throws -> ACPClient.Configuration
  {
    var environment = MacCLI.environment
    let directory = URL(fileURLWithPath: cwd, isDirectory: true)
    let boxed = try ProjectBoxes(home: home, environment: environment).find(at: directory)?.enabled == true
    if !boxed { environment[WebXDCAuthoringTools.workerEnvironmentKey] = "1" }
    let executable: String
    if boxed {
      executable = "pmai"
    } else if inspector, let bundled = Bundle.main.executableURL {
      executable = bundled.path
    } else {
      executable = try MacCLI.executable(environment: environment, workingDirectory: directory)
    }
    var arguments = ["--acp", "--home", home.rootURL.path]
    // CLI startup restores the chat's runtime configuration before registering
    // providers, agents, MCP and skills. ACP then opens that same conversation.
    if let sessionID { arguments += ["--resume", sessionID] }
    var configuration = ACPClient.Configuration(command: executable,
      arguments: arguments, environment: environment,
      workingDirectory: directory, permission: .reject,
      readClientFiles: false, sessionID: sessionID)
    try configuration.restrictProjectBoxAccess()
    return configuration
  }

  func pair(_ invitation: String, name: String) async throws {
    guard !busy else { return }
    busy = true
    defer { busy = false; pairingEmoji = nil }
    var profile: RemoteHostConnection
    if let link = try? OpenCodePairingLink.parse(invitation) {
      profile = .init(try await link.redeem())
    } else {
      let parsed = try ACPRemoteConnection.parse(invitation)
      profile = .init(parsed)
      if parsed.requiresApproval == true {
        let client = try parsedClient(parsed)
        do {
          profile.token = try await client.requestPairing(clientID: UUID().uuidString, name: "pmai for Mac") { @MainActor [weak self] emoji in
            self?.pairingEmoji = emoji
          }
        } catch { await client.disconnect(); throw error }
        await client.disconnect()
        profile.requiresApproval = false
      }
    }
    let pairedProfile = profile
    let host = try await backend.withHostStore { try $0.pair(pairedProfile, name: name.isEmpty ? nil : name) }
    try await backend.readHosts()
    hostID = host.id
    cwd = host.cwd
    resetSelection()
    sidebarSection = .folders
    search = ""
    showArchived = false
    remember()
  }

  private func parsedClient(_ profile: ACPRemoteConnection) throws -> ACPClient {
    ACPClient(configuration: .init(command: profile.name, permission: .reject,
      remoteWorkingDirectory: profile.cwd, readClientFiles: false,
      webSocketURL: profile.url, bearerToken: profile.token, forwirohInvitation: profile.forwirohInvitation))
  }

  func remember() {
    guard backend.activeWorkspace === self else { return }
    let defaults = UserDefaults.standard
    if defaults.string(forKey: "mac.host") != hostID?.uuidString {
      defaults.set(hostID?.uuidString, forKey: "mac.host")
    }
    if defaults.string(forKey: "mac.cwd") != cwd { defaults.set(cwd, forKey: "mac.cwd") }
  }

  func openTerminal() {
    guard incognitoConversation == nil, hostID == nil, !cwd.isEmpty else { return }
    // Transfer this conversation to the terminal only after its writer has
    // disconnected. Two front ends must not write the same transcript.
    let conversation = selected
    Task {
      await conversation?.close()
      await launchTerminal(cwd: conversation?.cwd ?? cwd, sessionID: conversation?.sessionID)
    }
  }

  func openTerminal(in folder: ACPWorkspaceFolder) {
    guard hostID == nil else { return }
    Task { await launchTerminal(cwd: folder.cwd, sessionID: nil) }
  }

  func openTerminal(_ session: ACPSessionInfo) {
    guard hostID == nil, !busy else { return }
    let chat = conversation(for: session)
    Task {
      await chat?.close()
      await launchTerminal(cwd: session.cwd, sessionID: session.sessionID)
    }
  }

  private func launchTerminal(cwd: String, sessionID: String?) async {
    func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    do {
      let directory = URL(fileURLWithPath: cwd, isDirectory: true)
      let boxes = ProjectBoxes(home: home, environment: MacCLI.environment)
      var arguments: [String]
      if let box = try boxes.find(at: directory), box.enabled {
        let launch = try boxes.launchCommand(box,
          arguments: sessionID.map { ["--resume", $0] } ?? [], cwd: directory, tty: true)
        arguments = [launch.command] + launch.arguments
      } else {
        let executable = try MacCLI.executable(environment: MacCLI.environment, workingDirectory: directory)
        arguments = [executable, "--home", home.rootURL.path]
        if let sessionID { arguments += ["--resume", sessionID] }
      }
      let command = "#!/bin/sh\nexport PATH=" + quote(MacCLI.environment["PATH"] ?? "/usr/bin:/bin") + "\ncd " + quote(cwd) + " || exit 1\nexec " + arguments.map(quote).joined(separator: " ") + "\n"
      let file = FileManager.default.temporaryDirectory.appendingPathComponent("pmai-\(UUID()).command")
      try command.write(to: file, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
      if let therm2 = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.pancake.therm2") {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["-e", file.path]
        // An existing Therm2 instance does not process new startup arguments.
        configuration.createsNewApplicationInstance = true
        _ = try await NSWorkspace.shared.openApplication(at: therm2, configuration: configuration)
      } else {
        NSWorkspace.shared.open(file)
      }
    } catch { self.error = error.localizedDescription }
  }

}
