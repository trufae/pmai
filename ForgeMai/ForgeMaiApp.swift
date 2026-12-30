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
  var folderName: String?
  var pinned: Bool?
  var followsOrigin: Bool?
  var detectsOrigin: Bool { followsOrigin ?? repo.isEmpty }

  var title: String { repo.isEmpty ? folderName ?? (cwd as NSString).lastPathComponent : repo }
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
  private struct Snapshot: Codable {
    var projects: [Project] = []
    var connections: [Connection]?
    var current: UUID?
    var tasks: [CodingTask] = []
    var activity: [UUID: RepositoryActivity]?
    var seenRuns: [UUID: Date]?
  }

  private let file = URL.applicationSupportDirectory.appending(path: "desk.json")
  private var snapshot = Snapshot()
  var projects: [Project] { snapshot.projects }
  var connections: [Connection] { snapshot.connections ?? [] }
  var current: Project? { projects.first { $0.id == snapshot.current } }
  var runs: [CodingRun] = []
  private var questions: [UUID: UserQuestions] = [:]
  func pending(_ run: CodingRun) -> UserQuestions {
    if let existing = questions[run.id] { return existing }
    let queue = UserQuestions()
    questions[run.id] = queue
    return queue
  }

  func forget(_ run: CodingRun) {
    guard !run.busy else { return }
    questions.removeValue(forKey: run.id)?.cancelAll()
    snapshot.seenRuns?[run.id] = nil
    runs.removeAll { $0.id == run.id }
    save()
  }
  var failure: String?
  var tab = 0
  var profiles: [ConfiguredProvider] = []
  private var loaded = false

  init() {
    #if DEBUG && targetEnvironment(simulator)
    if let screen = SimulatorPreview.screen {
      let project = SimulatorPreview.project
      snapshot = Snapshot(projects: [project], current: project.id)
      switch screen {
      case "tasks": tab = 1
      case "files":
        tab = 2
        let machine = Connection(kind: .machine, name: "Studio")
        snapshot.connections = [machine, Connection(kind: .github, name: "GitHub")]
        snapshot.projects[0].repo = ""
        snapshot.projects[0].hostName = machine.name
        snapshot.projects[0].machineID = machine.id
      case "notifications": tab = 4
      case "projects":
        tab = 3
        snapshot.projects[0].pinned = true
        snapshot.connections = [Connection(kind: .machine, name: "Studio"), Connection(kind: .github, name: "GitHub")]
      default: tab = 0
      }
      runs = ["Review cursor restoration", "Run editor tests", "Simplify the diff renderer"].enumerated().map { i, name in
        var task = CodingTask(project: project.id, title: name, cwd: project.cwd, prompt: name)
        task.state = i == 0 ? .draft : .done
        task.updated = Date().addingTimeInterval(-Double(i + 1) * 120)
        return makeRun(task)
      }
      return
    }
    #endif
    do {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      if FileManager.default.fileExists(atPath: file.path) {
        snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
      }
      runs = snapshot.tasks.map { makeRun($0) }
      tab = 3
      loaded = true
    } catch { failure = error.localizedDescription }
  }

  var activity: [UUID: RepositoryActivity] { snapshot.activity ?? [:] }
  var seenRuns: [UUID: Date] { snapshot.seenRuns ?? [:] }

  func markRead(_ entries: [Notice]) {
    if snapshot.seenRuns == nil { snapshot.seenRuns = [:] }
    for entry in entries where !entry.read {
      if entry.run != nil {
        snapshot.seenRuns?[entry.id] = entry.date
      } else if let index = snapshot.activity?[entry.project.id]?.notices.firstIndex(where: { $0.id == entry.id }) {
        snapshot.activity?[entry.project.id]?.notices[index].read = true
      }
    }
    save()
  }

  func refresh(_ project: Project) async throws {
    let previous = activity[project.id] ?? RepositoryActivity()
    var result = try await forge(project).activity(since: previous)
    try Task.checkCancellation()
    guard projects.contains(where: { $0.id == project.id && $0.accountID == project.accountID && $0.repo == project.repo }) else { return }
    let read = Set(activity[project.id]?.notices.filter(\.read).map(\.id) ?? [])
    for i in result.notices.indices where read.contains(result.notices[i].id) { result.notices[i].read = true }
    if snapshot.activity == nil { snapshot.activity = [:] }
    snapshot.activity?[project.id] = result
    save()
  }

  func makeRun(_ task: CodingTask) -> CodingRun {
    let queue = UserQuestions()
    questions[task.id] = queue
    return CodingRun(task, onQuestion: { try await queue.ask($0) }) { [weak self] in self?.save() }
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
    snapshot.current = project.id
    tab = project.repo.isEmpty || project.followsOrigin == true ? 2 : 0
    save()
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

  func selectAccount(_ account: Connection, for project: Project) {
    guard project.kind == .github, project.server == ForgeKind.github.defaultServer,
      githubAccounts.contains(account), let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
    snapshot.projects[index].accountID = account.id
    save()
  }

  func pin(_ project: Project) {
    guard let index = snapshot.projects.firstIndex(where: { $0.id == project.id }) else { return }
    snapshot.projects[index].pinned = project.pinned != true
    save()
  }

  func store(_ connection: Connection, keys: Credentials) async throws {
    try await DeviceKeychain.shared.setSecret(JSONEncoder().encode(keys), for: connection.id)
    snapshot.connections = connections.filter { $0.id != connection.id } + [connection]
    save()
  }

  func remove(_ connection: Connection) async throws {
    guard !projects.contains(where: { $0.machineID == connection.id || $0.accountID == connection.id }) else {
      throw JSONRPCError.invalidParams("Unlink or remove projects using this connection first.")
    }
    try await DeviceKeychain.shared.setSecret(nil, for: connection.id)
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
    if projects.first(where: { $0.id == project.id })?.repo != project.repo {
      snapshot.activity?[project.id] = nil
    }
    snapshot.projects.removeAll { $0.id == project.id }
    snapshot.projects.insert(project, at: 0)
    choose(project)
  }

  func remove(_ project: Project) async throws {
    guard !runs.contains(where: { $0.record.project == project.id && $0.busy }) else {
      throw JSONRPCError.invalidParams("Stop the project's running tasks first.")
    }
    try await DeviceKeychain.shared.setSecret(nil, for: project.id)
    snapshot.projects.removeAll { $0.id == project.id }
    snapshot.activity?[project.id] = nil
    for run in runs where run.record.project == project.id {
      snapshot.seenRuns?[run.id] = nil
      questions.removeValue(forKey: run.id)?.cancelAll()
    }
    runs.removeAll { $0.record.project == project.id }
    if snapshot.current == project.id { snapshot.current = projects.first?.id }
    save()
  }

  func credentials(_ id: UUID) async throws -> Credentials {
    guard let data = try await DeviceKeychain.shared.secret(id) else {
      throw JSONRPCError.invalidParams("Reconnect in Connections.")
    }
    return try JSONDecoder().decode(Credentials.self, from: data)
  }

  func forge(_ project: Project) async throws -> Forge {
    #if DEBUG && targetEnvironment(simulator)
    if SimulatorPreview.screen != nil { return try SimulatorPreview.forge() }
    #endif
    guard project.accountID == nil || (project.kind == .github && project.server == ForgeKind.github.defaultServer)
    else { throw ForgeError.invalidProject }
    let credentials = try await credentials(project.accountID ?? project.id)
    return try Forge(project.kind, server: project.server, project: project.repo, token: credentials.token)
  }

  func host(_ project: Project) async throws -> RemoteHostConnection {
    guard var host = try await credentials(project.machineID ?? project.id).host else {
      throw JSONRPCError.invalidParams("Add a pmai connection in Connections first.")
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
          case "review": PreviewReview()
          case "code", "markdown": PreviewCode()
          case "advisory":
            TicketForm(project: SimulatorPreview.project, board: .advisories, item: nil) { _ in }
          case "project": ProjectForm()
          case "prompt":
            TaskComposer(project: Project(repo: "example/editor", cwd: "/src/editor", hostName: "Studio"),
              title: "Keep the cursor visible when switching files", source: SimulatorPreview.diff, initial: .review)
          default: Home()
          }
        }
        .environment(desk)
        .allowsHitTesting(false)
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

struct Home: View {
  @Environment(Desk.self) private var desk
  var body: some View {
    @Bindable var desk = desk
    TabView(selection: $desk.tab) {
      if let project = desk.current {
        if !project.repo.isEmpty {
          Tab("Inbox", systemImage: "tray", value: 0) {
            NavigationStack { Inbox(project: project) }.id(project)
          }
        }
        Tab("Chats", systemImage: "bubble.left.and.bubble.right", value: 5) {
          NavigationStack { Chats(project: project) }.id(project.id)
        }
        Tab("Tasks", systemImage: "checklist", value: 1) {
          NavigationStack { Tasks(project: project) }.id(project)
        }.badge(desk.runs.filter { $0.record.project == project.id && ($0.permission != nil || desk.pending($0).waiting) }.count)
        Tab("Code", systemImage: "chevron.left.forwardslash.chevron.right", value: 2) {
          NavigationStack { Workspace(project: project) }.id(project.id)
        }
      }
      Tab("Notifications", systemImage: "bell", value: 4) {
        NavigationStack { NotificationsView() }
      }.badge(desk.notices.filter { !$0.read }.count)
      Tab("Connections", systemImage: "network", value: 3) {
        NavigationStack { Connections() }
      }
    }
    .alert("ForgeMai", isPresented: Binding(get: { desk.failure != nil }, set: { if !$0 { desk.failure = nil } })) {
      Button("OK") { desk.failure = nil }
    } message: { Text(desk.failure ?? "") }
  }
}
