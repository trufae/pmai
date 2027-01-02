import MaiACP
import MaiCoding
import MaiCore
import MaiForge
import MaiUI
import SwiftUI

struct Project: Codable, Identifiable, Hashable {
  var id = UUID()
  var kind = ForgeKind.github
  var server = ForgeKind.github.defaultServer
  var repo = ""
  var cwd = ""
  var hostName = ""
  var machineID: UUID?
  var accountID: UUID?
  var useRemoteGH: Bool?
  var supportsRemoteGH: Bool {
    kind == .github && server == ForgeKind.github.defaultServer && !hostName.isEmpty
  }
  var folderName: String?
  var pinned: Bool?
  var followsOrigin: Bool?
  var detectsOrigin: Bool { followsOrigin ?? repo.isEmpty }

  // Pinning only changes the switcher. Keep the current tab and its navigation stack.
  var navigationIdentity: Project {
    var copy = self
    copy.pinned = nil
    return copy
  }

  var title: String { repo.isEmpty ? folderName ?? (cwd as NSString).lastPathComponent : repo }
  var shortTitle: String { title.split(separator: "/").last.map(String.init) ?? title }
  var systemImage: String { repo.isEmpty ? "folder" : "book.closed" }
}

struct Connection: Codable, Identifiable, Hashable {
  enum Kind: String, Codable { case machine, github }
  var id = UUID()
  let kind: Kind
  var name: String
}

struct Credentials: Codable {
  var token = ""
  var host: RemoteHostConnection?
}

@MainActor @Observable final class Desk {
  @ObservationIgnored private var remoteGitHub: [UUID: RemoteGitHub] = [:]
  @ObservationIgnored var recent = RecentReads()
  private struct Snapshot: Codable {
    var projects: [Project] = []
    var connections: [Connection]?
    var current: UUID?
    var tasks: [CodingTask] = []
    var descriptions: [UUID: String]?
    var activity: [UUID: RepositoryActivity]?
    var reactions: [UUID: [String: String]]?
    var prompts: [String: String]?
    var agentPresets: [AgentPreset]?
    var chatDefaults: ChatDefaults?
    var projectDefaults: [UUID: ChatDefaults]?
    var marks: [UUID: [String: ItemMark]]?
    var ticketActions: [String: String]?
    var reviewDrafts: Set<String>?
    var seenRuns: [UUID: Date]?
    var clearedAlerts: [UUID: Date]?
  }

  private let file = URL.applicationSupportDirectory.appending(path: "desk.json")
  private var snapshot = Snapshot()
  var projects: [Project] { snapshot.projects }
  var connections: [Connection] { snapshot.connections ?? [] }
  var current: Project? { projects.first { $0.id == snapshot.current } }
  var runs: [CodingRun] = []
  var docked: [DockedChat] = []
  var reopened: DockedChat?
  var retryChat: DockedChat?
  var lastOpenedChat: [UUID: [String: UUID]] = [:]
  @ObservationIgnored private var inputs: [UUID: ConversationInput] = [:]

  func input(for run: CodingRun) -> ConversationInput {
    if let input = inputs[run.id] { return input }
    let input = ConversationInput()
    inputs[run.id] = input
    return input
  }

  private var questions: [UUID: UserQuestions] = [:]
  func pending(_ run: CodingRun) -> UserQuestions {
    if let existing = questions[run.id] { return existing }
    let queue = UserQuestions()
    questions[run.id] = queue
    return queue
  }

  func forget(_ run: CodingRun) {
    guard !run.busy else { return }
    undock(run.id)
    inputs[run.id] = nil
    questions.removeValue(forKey: run.id)?.cancelAll()
    snapshot.seenRuns?[run.id] = nil
    snapshot.reactions?[run.id] = nil
    snapshot.marks?[run.record.project]?["alert/" + run.id.uuidString] = nil
    runs.removeAll { $0.id == run.id }
    save()
  }
  var failure: String?
  var tab: WorkTab = .inbox
  var alertFilterProjectID: UUID?
  var alertFilterAll = false
  var alertsProjectID: UUID? {
    alertFilterAll ? nil : (alertFilterProjectID ?? current?.id)
  }
  var worktree: String?
  var activeTicketRuns: [UUID: Date] = [:]
  var settings: SettingsView.Page?
  var profiles: [ConfiguredProvider] = []
  private var loaded = false

  init() {
    #if DEBUG && targetEnvironment(simulator)
    if let screen = SimulatorPreview.screen {
      let project = SimulatorPreview.project
      if screen == "welcome" { return }
      snapshot = Snapshot(projects: [project], current: project.id)
      switch screen {
      case "inbox":
        let prefix = project.markPrefix(.pulls)
        snapshot.marks = [project.id: [prefix + "42": ItemMark(pinned: true, tint: .blue),
                                       prefix + "35": ItemMark(tint: .orange)]]
      case "link": tab = .code
      case "tasks", "chats": tab = .chats
      case "files", "changes":
        tab = .code
        let machine = Connection(kind: .machine, name: "Studio")
        snapshot.connections = [machine, Connection(kind: .github, name: "GitHub")]
        snapshot.projects[0].repo = ""
        snapshot.projects[0].hostName = machine.name
        snapshot.projects[0].machineID = machine.id
      case "notifications": tab = .notifications
      case "addProject":
        let machine = Connection(kind: .machine, name: "Studio")
        snapshot.projects[0].machineID = machine.id
        snapshot.connections = [machine, Connection(kind: .machine, name: "Laptop"), Connection(kind: .github, name: "GitHub")]
      case "settings", "connections", "projects":
        settings = SettingsView.Page(rawValue: screen.capitalized) ?? .app
        snapshot.projects[0].pinned = true
        snapshot.connections = [Connection(kind: .machine, name: "Studio"), Connection(kind: .github, name: "GitHub")]
      default: tab = .inbox
      }
      runs = ["Review cursor restoration", "Run editor tests", "Simplify the diff renderer"].enumerated().map { i, name in
        let linked = ((screen == "inbox" || screen == "reviewForm") && i == 1) ||
          ((screen == "dock" || screen == "question") && i == 0)
        var task = CodingTask(project: project.id, title: name, cwd: project.cwd, prompt: name,
          context: linked ? "https://github.com/example/editor/pull/42" : nil)
        task.state = i == 0 ? .draft : .done
        if screen == "chats" {
          task.sessionID = "preview-\(i)"
          if i == 1 { task.state = .stopped }
          if i == 2 { task.cwd = "/src/another-project" }
        } else if ["conversation", "dock", "question"].contains(screen) {
          task.state = .done
          task.prompt = "How do I keep the cursor visible when switching files?"
          if screen == "dock" { task.prompt += referenceSeparator + SimulatorPreview.diff }
          task.result = """
            ## Restore the selection
            Save the **cursor position** for each file before switching.

            1. Load the new buffer.
            2. Clamp the offset to its length.
            3. Scroll to the restored selection.

            ```swift
            let end = text.utf16.count
            let index = min(offset, end)
            view.selectedRange = NSRange(
              location: index, length: 0
            )
            ```
            """
        }
        task.updated = Date().addingTimeInterval(-Double(i + 1) * 120)
        if linked { activeTicketRuns[task.id] = task.updated }
        return makeRun(task)
      }
      if screen == "dock" || screen == "question" {
        var remote = project
        remote.hostName = "Studio"
        reopened = DockedChat(project: remote, run: runs[0], onResult: nil)
        if screen == "question" {
          let queue = pending(runs[0])
          Task {
            let data = Data(#"{"question":"Which file should I check?","type":"text"}"#.utf8)
            if let question = try? JSONDecoder().decode(UserQuestion.self, from: data) {
              _ = try? await queue.ask(question)
            }
          }
        }
      }
      if screen == "chats" { lastOpenedChat[project.id] = [project.cwd: runs[1].record.id] }
      return
    }
    #endif
    do {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      if FileManager.default.fileExists(atPath: file.path) {
        snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
      }
      runs = snapshot.tasks.map { makeRun($0) }
      tab = current?.repo.isEmpty == true ? .code : .inbox
      loaded = true
    } catch { failure = error.localizedDescription }
  }

  var activity: [UUID: RepositoryActivity] { snapshot.activity ?? [:] }
  var seenRuns: [UUID: Date] { snapshot.seenRuns ?? [:] }

  var notices: [Notice] {
    let cleared = snapshot.clearedAlerts ?? [:]
    return allNotices.filter { cleared[$0.id] != $0.date }
  }

  func clearAlerts(_ entries: [Notice]) {
    // Preserve polling baselines. A later turn in the same chat has a new date.
    var cleared = snapshot.clearedAlerts ?? [:]
    for entry in entries { cleared[entry.id] = entry.date }
    let live = Set(allNotices.map(\.id))
    snapshot.clearedAlerts = cleared.filter { live.contains($0.key) }
    save()
  }

  private func setSeen(_ id: UUID, at date: Date?) {
    if snapshot.seenRuns == nil { snapshot.seenRuns = [:] }
    snapshot.seenRuns?[id] = date
  }

  func markRunRead(_ id: UUID, at date: Date) {
    guard seenRuns[id] != date else { return }
    setSeen(id, at: date)
    save()
  }

  func markRead(_ entries: [Notice], read: Bool = true) {
    for entry in entries where entry.read != read {
      if entry.run != nil {
        setSeen(entry.id, at: read ? entry.date : nil)
      } else if entry.release != nil {
        if let index = activity[entry.project.id]?.releases?.firstIndex(where: { $0.id == entry.id }) {
          snapshot.activity?[entry.project.id]?.releases?[index].read = read
        }
      } else if let index = snapshot.activity?[entry.project.id]?.notices.firstIndex(where: { $0.id == entry.id }) {
        snapshot.activity?[entry.project.id]?.notices[index].read = read
      }
    }
    save()
  }

  func refreshReleases(_ project: Project) async throws {
    let previous = activity[project.id]?.releases
    var releases = try await forge(project).releases(since: previous)
    try Task.checkCancellation()
    guard projects.contains(project) else { return }
    var latest = activity[project.id] ?? RepositoryActivity()
    let read = Dictionary(uniqueKeysWithValues: (latest.releases ?? []).map { ($0.id, $0.read) })
    for i in releases.indices {
      if let value = read[releases[i].id] { releases[i].read = value }
    }
    latest.releases = releases
    if snapshot.activity == nil { snapshot.activity = [:] }
    snapshot.activity?[project.id] = latest
    save()
  }

  func refresh(_ project: Project) async throws {
    let previous = activity[project.id] ?? RepositoryActivity()
    var result = try await forge(project).activity(since: previous)
    try Task.checkCancellation()
    guard projects.contains(where: { $0.id == project.id && $0.useRemoteGH == project.useRemoteGH && $0.accountID == project.accountID && $0.repo == project.repo }) else { return }
    let read = Dictionary(uniqueKeysWithValues: (activity[project.id]?.notices ?? []).map { ($0.id, $0.read) })
    for i in result.notices.indices {
      if let value = read[result.notices[i].id] { result.notices[i].read = value }
    }
    if snapshot.activity == nil { snapshot.activity = [:] }
    result.releases = activity[project.id]?.releases
    snapshot.activity?[project.id] = result
    save()
  }

  func makeRun(_ task: CodingTask) -> CodingRun {
    let queue = UserQuestions()
    questions[task.id] = queue
    return CodingRun(task, onQuestion: { try await queue.ask($0) }) { [weak self] in self?.save() }
  }

  func reaction(run: UUID, message: String) -> String? {
    snapshot.reactions?[run]?[message]
  }

  func react(_ emoji: String, run: UUID, message: String) {
    if snapshot.reactions == nil { snapshot.reactions = [:] }
    let value = reaction(run: run, message: message) == emoji ? nil : emoji
    snapshot.reactions?[run, default: [:]][message] = value
    save()
  }

  func chatDefaults(_ scope: ChatScope, _ project: Project) -> ChatDefaults? {
    scope == .global ? snapshot.chatDefaults : snapshot.projectDefaults?[project.id]
  }

  func newChatDefaults(_ project: Project) -> ChatDefaults? {
    snapshot.projectDefaults?[project.id] ?? snapshot.chatDefaults
  }

  func saveDefaults(_ value: ChatDefaults?, scope: ChatScope, project: Project) {
    if scope == .global {
      snapshot.chatDefaults = value
    } else {
      if snapshot.projectDefaults == nil { snapshot.projectDefaults = [:] }
      snapshot.projectDefaults?[project.id] = value
    }
    save()
  }

  var agentPresets: [AgentPreset] {
    get { snapshot.agentPresets ?? AgentPreset.starters }
    set { snapshot.agentPresets = newValue; save() }
  }

  var prompts: [String: String] { snapshot.prompts ?? [:] }

  func savePrompts(_ prompts: [String: String]) {
    snapshot.prompts = prompts
    save()
  }

  func ticketAction(_ key: String) -> TicketAction? {
    snapshot.ticketActions?[key].flatMap(TicketAction.init(rawValue:))
  }

  func setTicketAction(_ action: TicketAction?, for key: String) {
    if snapshot.ticketActions == nil { snapshot.ticketActions = [:] }
    snapshot.ticketActions?[key] = action?.rawValue
    save()
  }

  func hasReviewDraft(_ key: String) -> Bool { snapshot.reviewDrafts?.contains(key) == true }

  func setReviewDraft(_ present: Bool, for key: String) {
    guard present != hasReviewDraft(key) else { return }
    if present {
      if snapshot.reviewDrafts == nil { snapshot.reviewDrafts = [] }
      snapshot.reviewDrafts?.insert(key)
    } else { snapshot.reviewDrafts?.remove(key) }
    save()
  }

  func marks(for project: Project) -> [String: ItemMark] {
    snapshot.marks?[project.id] ?? [:]
  }

  func mergeMarks(_ incoming: [String: ItemMark], into project: Project) {
    var merged = marks(for: project)
    merged.merge(incoming) { current, imported in
      ItemMark(pinned: current.pinned || imported.pinned, tint: imported.tint ?? current.tint,
        emoji: imported.emoji ?? current.emoji)
    }
    if snapshot.marks == nil { snapshot.marks = [:] }
    snapshot.marks?[project.id] = merged
    save()
  }

  func setMark(_ mark: ItemMark, for key: String, in project: Project) {
    if snapshot.marks == nil { snapshot.marks = [:] }
    snapshot.marks?[project.id, default: [:]][key] = mark == ItemMark() ? nil : mark
    save()
  }

  func save() {
    #if DEBUG && targetEnvironment(simulator)
    if SimulatorPreview.screen != nil { return }
    #endif
    guard loaded else { failure = "Could not load your saved projects."; return }
    do {
      snapshot.tasks = runs.map(\.record)
      try JSONEncoder().encode(snapshot).write(to: file, options: [.atomic, .completeFileProtection])
    } catch { failure = error.localizedDescription }
  }

  func choose(_ project: Project) {
    guard let index = snapshot.projects.firstIndex(where: { $0.id == project.id }) else { return }
    let selected = snapshot.projects.remove(at: index)
    snapshot.projects.insert(selected, at: 0)
    if snapshot.current != project.id { worktree = nil }
    snapshot.current = project.id
    alertFilterProjectID = nil
    alertFilterAll = false
    settings = nil
    tab = project.repo.isEmpty || project.followsOrigin == true ? .code : .inbox
    save()
  }

  func selectAlerts(project: UUID?) {
    alertFilterAll = project == nil
    alertFilterProjectID = project
    tab = .notifications
  }

  var githubAccounts: [Connection] { connections.filter { $0.kind == .github } }

  func bindOrigin(_ repository: String?, to project: Project) {
    guard project.detectsOrigin, let index = projects.firstIndex(where: { $0.id == project.id }),
      projects[index] == project else { return }
    var linked = project
    if let repository {
      guard (try? Forge(.github, server: ForgeKind.github.defaultServer, project: repository)) != nil else { return }
      linked.kind = .github
      linked.server = ForgeKind.github.defaultServer
      linked.repo = repository
      linked.followsOrigin = true
      if project.repo != repository || project.accountID == nil {
        let known = Set(projects.filter {
          $0.kind == .github && $0.server == linked.server && $0.repo.caseInsensitiveCompare(repository) == .orderedSame
        }.compactMap(\.accountID))
        linked.accountID = known.count == 1 ? known.first : (githubAccounts.count == 1 ? githubAccounts.first?.id : nil)
      }
    } else {
      guard project.followsOrigin == true else { return }
      linked.repo = ""
      linked.accountID = nil
    }
    guard linked != project else { return }
    if linked.repo != project.repo { snapshot.activity?[project.id] = nil }
    snapshot.projects[index] = linked
    save()
  }

  func description(for project: Project) -> String { snapshot.descriptions?[project.id] ?? "" }

  func setDescription(_ text: String, for project: Project) {
    if snapshot.descriptions == nil { snapshot.descriptions = [:] }
    snapshot.descriptions?[project.id] = text
    save()
  }

  func pin(_ project: Project) {
    guard let index = snapshot.projects.firstIndex(where: { $0.id == project.id }) else { return }
    snapshot.projects[index].pinned = project.pinned != true
    save()
  }

  func store(_ connection: Connection, keys: Credentials) async throws {
    try await DeviceKeychain.shared.setSecret(JSONEncoder().encode(keys), for: connection.id)
    recent = RecentReads()
    remoteGitHub[connection.id] = nil
    snapshot.connections = connections.filter { $0.id != connection.id } + [connection]
    save()
  }

  func remove(_ connection: Connection) async throws {
    guard !projects.contains(where: { $0.machineID == connection.id || $0.accountID == connection.id }) else {
      throw JSONRPCError.invalidParams("Unlink or remove projects using this connection first.")
    }
    try await DeviceKeychain.shared.setSecret(nil, for: connection.id)
    recent = RecentReads()
    remoteGitHub[connection.id] = nil
    snapshot.connections?.removeAll { $0.id == connection.id }
    save()
  }

  func open(_ project: Project, pin: Bool = false) async throws {
    if let saved = projects.first(where: {
      if let machine = project.machineID { return $0.machineID == machine && $0.cwd == project.cwd }
      return $0.accountID == project.accountID && $0.repo == project.repo
    }) {
      if pin && saved.pinned != true { self.pin(saved) }
      choose(saved)
    } else {
      var new = project
      new.pinned = pin
      try await put(new, credentials: Credentials())
    }
  }

  func put(_ project: Project, credentials: Credentials) async throws {
    try await DeviceKeychain.shared.setSecret(JSONEncoder().encode(credentials), for: project.id)
    recent = RecentReads()
    remoteGitHub[project.id] = nil
    let original = projects.first(where: { $0.id == project.id })
    if original?.repo != project.repo || original?.useRemoteGH != project.useRemoteGH ||
      original?.accountID != project.accountID || original?.machineID != project.machineID {
      snapshot.activity?[project.id] = nil
    }
    snapshot.projects.removeAll { $0.id == project.id }
    snapshot.projects.insert(project, at: 0)
    worktree = nil
    choose(project)
  }

  func remove(_ project: Project) async throws {
    guard !runs.contains(where: { $0.record.project == project.id && $0.busy }) else {
      throw JSONRPCError.invalidParams("Stop the project's running tasks first.")
    }
    try await DeviceKeychain.shared.setSecret(nil, for: project.id)
    recent = RecentReads()
    remoteGitHub[project.id] = nil
    snapshot.projects.removeAll { $0.id == project.id }
    snapshot.activity?[project.id] = nil
    for run in runs where run.record.project == project.id {
      snapshot.seenRuns?[run.id] = nil
      snapshot.reactions?[run.id] = nil
      undock(run.id)
      inputs[run.id] = nil
      questions.removeValue(forKey: run.id)?.cancelAll()
    }
    lastOpenedChat[project.id] = nil
    snapshot.descriptions?[project.id] = nil
    snapshot.projectDefaults?[project.id] = nil
    snapshot.marks?[project.id] = nil
    runs.removeAll { $0.record.project == project.id }
    if alertFilterProjectID == project.id { alertFilterProjectID = nil }
    if snapshot.current == project.id {
      worktree = nil
      snapshot.current = projects.first?.id
      tab = current?.repo.isEmpty == true ? .code : .inbox
      if current == nil { settings = nil }
    }
    save()
  }

  func credentials(_ id: UUID) async throws -> Credentials {
    guard let data = try await DeviceKeychain.shared.secret(id) else {
      throw JSONRPCError.invalidParams("Reconnect in Settings.")
    }
    return try JSONDecoder().decode(Credentials.self, from: data)
  }

  func forge(_ project: Project) async throws -> Forge {
    #if DEBUG && targetEnvironment(simulator)
    if SimulatorPreview.screen != nil { return try SimulatorPreview.forge() }
    #endif
    guard project.accountID == nil || (project.kind == .github && project.server == ForgeKind.github.defaultServer)
    else { throw ForgeError.invalidProject }
    if project.useRemoteGH == true {
      return try await Forge(project.kind, server: project.server, project: project.repo, cli: remoteCLI(project))
    }
    let credentials = try await credentials(project.accountID ?? project.id)
    var fallback: Forge.RemoteFallback?
    if project.supportsRemoteGH {
      fallback = { [self] in try await remoteCLI(project) }
    }
    return try Forge(project.kind, server: project.server, project: project.repo, token: credentials.token,
      remoteFallback: fallback)
  }

  func remoteCLI(_ project: Project) async throws -> GitHubCLI {
    guard project.supportsRemoteGH else { throw ForgeError.invalidProject }
    let key = project.machineID ?? project.id
    if remoteGitHub[key] == nil {
      let connection = try await host(project)
      if remoteGitHub[key] == nil { remoteGitHub[key] = try RemoteGitHub(connection) }
    }
    guard let remote = remoteGitHub[key] else { throw ForgeError.invalidProject }
    return remote.transport(cwd: project.cwd)
  }

  func host(_ project: Project) async throws -> RemoteHostConnection {
    guard var host = try await credentials(project.machineID ?? project.id).host else {
      throw JSONRPCError.invalidParams("Pair a pmai machine in Settings first.")
    }
    host.cwd = project.cwd
    return host
  }
}

@main struct ForgeMaiApp: App {
  @State private var desk = Desk()
  @Environment(\.scenePhase) private var phase

  var body: some Scene {
    WindowGroup {
      #if DEBUG && targetEnvironment(simulator)
      if let preview = SimulatorPreview.screen {
        Group {
          switch preview {
          case "review", "reviewForm", "discussion", "edit": PreviewReview()
          case "code", "markdown": PreviewCode()
          case "worktrees":
            WorktreeList(connection: SimulatorPreview.files(), project: SimulatorPreview.project,
              repository: .constant(SimulatorPreview.repository), cwd: SimulatorPreview.project.cwd, select: { _ in }, create: {})
          case "ci": NavigationStack { ActionsView(project: SimulatorPreview.project) }
          case "release": NavigationStack { ReleaseFromAlert(project: SimulatorPreview.project, tag: "v1.2", url: nil) }
          case "releases": NavigationStack { Releases(project: SimulatorPreview.project) }
          case "details": NavigationStack { ProjectDetails(project: SimulatorPreview.project) }
          case "milestones": Milestones(project: SimulatorPreview.project) {}
          case "tools": PreviewToolRows()
          case "conversation":
            NavigationStack { RunDetail(project: SimulatorPreview.project, run: desk.runs[0]) }
          case "advisory":
            TicketForm(project: SimulatorPreview.project, board: .advisories, item: nil) { _ in }
          case "project": ProjectForm()
          case "addProject": NavigationStack { AddProject() }
          case "token": ConnectionForm(connection: Connection(kind: .github, name: ""))
          case "prompt": PreviewReview()
          default: Home()
          }
        }
        .environment(desk)
        .allowsHitTesting(ProcessInfo.processInfo.environment["FORGEMAI_INTERACTIVE_PREVIEW"] == "1")
        .onAppear {
          let marker = URL.documentsDirectory.appending(path: "preview-ready")
          try? Data(preview.utf8).write(to: marker, options: .atomic)
        }
      } else { root }
      #else
      root
      #endif
    }
  }

  private var root: some View {
    Home().environment(desk)
      .onChange(of: phase, initial: true) {
        if phase == .active {
          Task {
            do { desk.profiles = try await DeviceKeychain.shared.profiles() }
            catch { desk.profiles = []; desk.failure = error.localizedDescription }
          }
        } else if phase == .background {
          desk.profiles = []
          desk.save()
        }
      }
      .task {
        do { try await ForwirohRemote.shared.configure(
          directory: URL.applicationSupportDirectory.appending(path: "Forwiroh"), name: "ForgeMai") }
        catch { desk.failure = error.localizedDescription }
      }
  }
}

enum WorkTab: Hashable {
  case inbox, code, chats, notifications
}

struct Home: View {
  @Environment(Desk.self) private var desk
  @State private var showingAlertProjects = false
  @State private var keyboardVisible = false

  var body: some View {
    @Bindable var desk = desk
    VStack(spacing: 0) {
      if let project = desk.current {
        TabView(selection: $desk.tab) {
          if !project.repo.isEmpty {
            Tab("Repository", systemImage: "book.closed", value: WorkTab.inbox) {
              NavigationStack { Inbox(project: project).modifier(ProjectTools(project: project)) }
                .modifier(TicketActivityMonitor(project: project)).id(project.navigationIdentity)
            }
          }
          Tab("Code", systemImage: "chevron.left.forwardslash.chevron.right", value: WorkTab.code) {
            NavigationStack { Workspace(project: project).modifier(ProjectTools(project: project)) }.id(project.id)
          }
          Tab("Chats", systemImage: "bubble.left.and.bubble.right", value: WorkTab.chats) {
            let folder = chatFolder(project)
            NavigationStack {
              ChatWorkspace(project: project, folder: folder).modifier(ProjectTools(project: project))
            }.id(folder.navigationIdentity)
          }.badge(desk.runs.filter { $0.record.project == project.id && ($0.permission != nil || desk.pending($0).waiting) }.count)
          Tab("Alerts", systemImage: "bell", value: WorkTab.notifications) {
            NavigationStack { NotificationsView().toolbar { settingsButton } }
          }.badge(desk.notices.count { !$0.read })
        }
      } else {
        NavigationStack { SettingsView(initial: .connections) }
      }
      if !keyboardVisible { ChatDock() }
    }
    .onChange(of: desk.tab) {
      // TabView can keep the outgoing tab's first responder alive.
      UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
      keyboardVisible = true
    }
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
      keyboardVisible = false
    }
    .sheet(item: $desk.reopened) { chat in
      TaskComposer(project: chat.project, title: chat.run.record.title, resumed: chat.run, onResult: chat.onResult)
    }
    .sheet(item: $desk.retryChat) { chat in
      TaskComposer(project: chat.project, title: chat.run.record.title,
        initialPrompt: chat.run.record.prompt, context: chat.run.record.context, onResult: chat.onResult)
    }
    .sheet(item: $desk.settings) { settingsPage in
      NavigationStack {
        SettingsView(initial: settingsPage).toolbar {
          ToolbarItem(placement: .confirmationAction) { Button("Done") { desk.settings = nil } }
        }
      }
    }
    .sheet(isPresented: $showingAlertProjects) { AlertProjectsView() }
    .background(TabBarBridge(keyboardVisible: keyboardVisible) { showingAlertProjects = true }
      .frame(width: 1, height: 1).allowsHitTesting(false))
    .alert("ForgeMai", isPresented: Binding(get: { desk.failure != nil }, set: { if !$0 { desk.failure = nil } })) {
      Button("OK") { desk.failure = nil }
    } message: { Text(desk.failure ?? "") }
  }

  private func chatFolder(_ project: Project) -> Project {
    var folder = project
    if let tree = desk.worktree { folder.cwd = tree }
    return folder
  }

  private var settingsButton: some ToolbarContent {
    ToolbarItem(placement: .topBarLeading) {
      Button("Settings", systemImage: "gearshape") { desk.settings = .app }
    }
  }
}

private struct ProjectTools: ViewModifier {
  @State private var details = false
  @Environment(Desk.self) private var desk
  let project: Project

  func body(content: Content) -> some View {
    content
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button("Settings", systemImage: "gearshape") { desk.settings = .app }
        }
      }
      .navigationDestination(isPresented: $details) { ProjectDetails(project: project) }
      .toolbarTitleMenu {
        TerminalLink(project: project)
        Button("Project details", systemImage: "info.circle") { details = true }
        Button(project.pinned == true ? "Unpin project" : "Pin project",
          systemImage: project.pinned == true ? "pin.slash" : "pin") { desk.pin(project) }
        Button("All projects", systemImage: "folder") { desk.settings = .projects }
        Divider()
        let active = Set(desk.runs.filter(\.busy).map { $0.record.project }).union([project.id])
        let unpinned = desk.projects.filter { $0.pinned != true }
        projectChoices("Pinned", desk.projects.filter { $0.pinned == true })
        projectChoices("Active", unpinned.filter { active.contains($0.id) })
        projectChoices("Recent", Array(unpinned.filter { !active.contains($0.id) }.prefix(6)))
      }
  }

  @ViewBuilder private func projectChoices(_ title: String, _ choices: [Project]) -> some View {
    if !choices.isEmpty {
      Section(title) {
        ForEach(choices) { choice in
          Button {
            let previous = desk.tab
            desk.choose(choice)
            if previous != .inbox || !choice.repo.isEmpty { desk.tab = previous }
          } label: {
            let name = choice.hostName.isEmpty ? choice.title : "\(choice.title) · \(choice.hostName)"
            Label(name, systemImage: choice.id == project.id ? "checkmark" : choice.systemImage)
          }
        }
      }
    }
  }
}

/// Let the scroll view track the fingers. Commit selection only after settling,
/// so a partial swipe cannot resize the pages or swap toolbars under the drag.
struct SlidingPages<Page: Hashable & Sendable, Content: View>: View {
  let pages: [Page]
  @Binding var selection: Page
  @ViewBuilder let content: (Page) -> Content
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var position: Page?

  // Start on the selected page even before SwiftUI resolves the scroll target IDs.
  private var initialAnchor: UnitPoint {
    let index = pages.firstIndex(of: selection) ?? 0
    return UnitPoint(x: CGFloat(index) / CGFloat(max(1, pages.count - 1)), y: 0)
  }

  var body: some View {
    ScrollView(.horizontal) {
      HStack(spacing: 0) {
        ForEach(pages, id: \.self) { page in
          VStack(spacing: 0) { content(page) }
            .containerRelativeFrame(.horizontal)
            .accessibilityHidden(page != selection)
            .id(page)
        }
      }
      .scrollTargetLayout()
    }
    .scrollIndicators(.hidden, axes: .horizontal)
    .scrollTargetBehavior(.paging)
    .defaultScrollAnchor(initialAnchor, for: .initialOffset)
    .scrollPosition(id: $position, anchor: .center)
    .onScrollPhaseChange { _, phase in
      if phase == .idle, let position, position != selection { selection = position }
    }
    .onChange(of: selection) {
      UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
      guard position != selection else { return }
      withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.23)) { position = selection }
    }
  }
}

struct PagedLists<Page: Hashable & Sendable, Content: View>: View {
  let title: String
  let pages: [Page]
  @Binding var selection: Page
  let label: (Page) -> String
  var badges: [Page: Int]? = nil
  @ViewBuilder let content: (Page) -> Content

  var body: some View {
    VStack {
      Picker(title, selection: $selection) {
        ForEach(pages, id: \.self) { page in
          let count = badges?[page] ?? 0
          Text(label(page)).tag(page)
            .accessibilityValue(count > 0 ? "\(count) unread" : "")
        }
      }
      .pickerStyle(.segmented)
      .overlay(alignment: .top) {
        if let badges {
          HStack(spacing: 0) {
            ForEach(pages, id: \.self) { page in
              Color.clear.frame(height: 0).overlay(alignment: .trailing) {
                if let count = badges[page], count > 0 {
                  Text("\(count)").font(.caption2.bold().monospacedDigit())
                    .foregroundStyle(.white).padding(.horizontal, 4)
                    .frame(minWidth: 17, minHeight: 17)
                    .background(.red, in: Capsule()).fixedSize()
                }
              }
            }
          }
          .dynamicTypeSize(...DynamicTypeSize.large)
          .allowsHitTesting(false).accessibilityHidden(true)
        }
      }
      .padding(.top, badges == nil ? 0 : 9).padding(.horizontal)
      SlidingPages(pages: pages, selection: $selection, content: content)
    }
  }
}

extension View {
  func workspaceSwipes(_ tab: WorkTab, enabled: Bool = true) -> some View {
    modifier(WorkspaceSwipes(tab: tab, enabled: enabled))
  }
}

private struct WorkspaceSwipes: ViewModifier {
  @Environment(Desk.self) private var desk
  @Environment(\.layoutDirection) private var direction
  let tab: WorkTab
  let enabled: Bool

  func body(content: Content) -> some View {
    content.simultaneousGesture(DragGesture(minimumDistance: 32).onEnded { drag in
      let dx = drag.translation.width * (direction == .leftToRight ? 1 : -1)
      guard enabled, drag.startLocation.x > 32,
        abs(dx) > 70, abs(dx) > abs(drag.translation.height) * 2 else { return }
      guard desk.tab == tab else { return }
      let target: WorkTab
      switch (tab, dx < 0) {
      case (.inbox, true), (.chats, false): target = .code
      case (.code, true): target = .chats
      case (.code, false) where desk.current?.repo.isEmpty == false: target = .inbox
      default: return
      }
      desk.tab = target
    })
  }
}
