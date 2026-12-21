import Foundation
import MaiACP
import MaiCore
import Observation

/// Connections and transcripts belong to the app, independently of its windows.
@MainActor @Observable
final class MacBackend {
  nonisolated private static let hostIO = DispatchQueue(
    label: "io.github.trufae.mai.mac-hosts", qos: .userInitiated)
  let home: AgentHome
  let servers: MacServerStore
  let reminders: AppleReminderNotifications
  var hosts: [ACPRemoteHost] = []
  var boxes: [ProjectBox] = []
  private var boxSessions: [UUID: [ACPSessionInfo]] = [:]
  @ObservationIgnored private(set) var conversations: [MacConversation] = []
  let workspaces = NSHashTable<MacWorkspace>.weakObjects()
  @ObservationIgnored var sidebarCache: MacSidebar.PreparedSessions?

  func addConversation(_ chat: MacConversation) {
    conversations.append(chat)
    for workspace in workspaces.allObjects where workspace.hostID == chat.hostID && workspace.cwd == chat.cwd {
      workspace.conversationsChanged()
    }
  }

  func removeConversations(where matches: (MacConversation) -> Bool) {
    // A chat may also be selected in another window or a reopenable tab.
    for workspace in workspaces.allObjects {
      workspace.clearSelection(where: matches)
    }
    conversations.removeAll(where: matches)
    for workspace in workspaces.allObjects { workspace.conversationsChanged() }
  }

  var snapshots: [UUID?: ACPWorkspaceSnapshot] = [:] {
    didSet {
      sidebarCache = nil
      snapshotRevision += 1
    }
  }
  private(set) var snapshotRevision = 0
  private var refreshIDs: [UUID?: UUID] = [:]
  private var hostReadRevision = 0
  weak var activeWorkspace: MacWorkspace?
  private var preparation: Task<Void, Error>?

  init() {
    let home = AgentHome.resolve()
    self.home = home
    servers = MacServerStore(home: home)
    reminders = AppleReminderNotifications(store: ReminderStore(directory: home.rootURL))
  }

  @discardableResult
  func readHosts() async throws -> [ACPRemoteHost] {
    hostReadRevision += 1
    let revision = hostReadRevision
    let loaded = try await withHostStore { try $0.hosts() }
    if revision == hostReadRevision { hosts = loaded }
    return loaded
  }

  var hostStore: ACPRemoteHostStore { .init(directory: home.rootURL.appendingPathComponent("remotes")) }

  func withHostStore<T: Sendable>(
    _ operation: @escaping @Sendable (ACPRemoteHostStore) throws -> T
  ) async throws -> T {
    let store = hostStore
    try Task.checkCancellation()
    return try await withCheckedThrowingContinuation { continuation in
      Self.hostIO.async { continuation.resume(with: Result { try operation(store) }) }
    }
  }

  func prepare() async throws {
    if preparation == nil {
      preparation = Task {
        try await ForwirohRemote.shared.configure(
          directory: home.rootURL.appendingPathComponent("forwiroh-client"), name: "pmai for Mac")
      }
    }
    try await preparation?.value
  }

  func refresh(hostID: UUID?) async throws {
    let request = UUID()
    refreshIDs[hostID] = request
    let loadedHosts = try await readHosts()
    if let hostID {
      guard refreshIDs[hostID] == request, !Task.isCancelled else { return }
      guard let host = loadedHosts.first(where: { $0.id == hostID }) else {
        snapshots[hostID] = nil
        return
      }
      let client = try await withHostStore { try $0.connection(for: host).makeSession() }
      do {
        let snapshot = try await client.workspace() ?? .init()
        try Task.checkCancellation()
        if refreshIDs[hostID] == request, hosts.contains(host) { snapshots[hostID] = snapshot }
      }
      catch { await client.disconnect(); throw error }
      await client.disconnect()
    } else {
      guard refreshIDs[nil] == request else { return }
      let result = try await Self.localSnapshot(home: home, cached: boxSessions, previous: snapshots[nil])
      guard refreshIDs[nil] == request, !Task.isCancelled else { return }
      boxes = result.boxes
      boxSessions = result.sessions
      if let snapshot = result.snapshot { snapshots[nil] = snapshot }
      if let failure = result.failure { throw failure }
    }
  }

  // Keep the project index, box discovery and session merging off the UI actor.
  @concurrent private static func localSnapshot(home: AgentHome, cached: [UUID: [ACPSessionInfo]],
    previous: ACPWorkspaceSnapshot?) async throws -> (boxes: [ProjectBox], sessions: [UUID: [ACPSessionInfo]],
      snapshot: ACPWorkspaceSnapshot?, failure: Error?)
  {
    var boxSessions = cached
    let manager = ProjectBoxes(home: home, environment: MacCLI.environment)
    let boxes = try manager.list()
    var local = try await AgentHomeACPWorkspace(home: home).snapshot()
    var failure: Error?
    for box in boxes where box.enabled {
      local.sessions.removeAll { $0.cwd == box.project || $0.cwd.hasPrefix(box.project + "/") }
      do {
        if try await manager.isRunning(box) {
          let cwd = URL(fileURLWithPath: box.project)
          let launch = try manager.launchCommand(box, arguments: ["--acp"], cwd: cwd)
          let client = ACPClient(configuration: .init(command: launch.command,
            arguments: launch.arguments, environment: MacCLI.environment,
            workingDirectory: cwd, remoteWorkingDirectory: box.project, readClientFiles: false))
          do {
            let guest = try await client.workspace() ?? .init()
            boxSessions[box.id] = guest.sessions.filter { $0.cwd == box.project || $0.cwd.hasPrefix(box.project + "/") }
          } catch { await client.disconnect(); throw error }
          await client.disconnect()
        }
      } catch { failure = error }
      local.sessions += boxSessions[box.id] ?? []
    }
    // Cross-boundary moves cannot be handled by a single ACP worker.
    if boxes.contains(where: \.enabled) { local.canMoveSessions = false }
    return (boxes, boxSessions, local == previous ? nil : local, failure)
  }

  func close() async {
    await servers.close()
    for conversation in conversations { conversation.stop() }
    for conversation in conversations { await conversation.close() }
  }
}
