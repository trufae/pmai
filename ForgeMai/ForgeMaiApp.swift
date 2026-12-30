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
}

struct Credentials: Codable {
  var token = ""
  var host: RemoteHostConnection?
}

@MainActor @Observable final class Desk {
  private struct Snapshot: Codable {
    var projects: [Project] = []
    var current: UUID?
    var tasks: [CodingTask] = []
  }

  private let file = URL.applicationSupportDirectory.appending(path: "desk.json")
  private var snapshot = Snapshot()
  var projects: [Project] { snapshot.projects }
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
    runs.removeAll { $0.id == run.id }
    save()
  }
  var failure: String?
  var tab = 0
  var adding = false
  var profiles: [ConfiguredProvider] = []
  private var loaded = false

  init() {
    #if DEBUG && targetEnvironment(simulator)
    if let screen = SimulatorPreview.screen {
      let project = SimulatorPreview.project
      snapshot = Snapshot(projects: [project], current: project.id)
      tab = screen == "tasks" ? 1 : 0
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
      tab = current == nil ? 3 : 0
      loaded = true
    } catch { failure = error.localizedDescription }
  }

  func makeRun(_ task: CodingTask) -> CodingRun {
    let queue = UserQuestions()
    questions[task.id] = queue
    return CodingRun(task, onQuestion: { try await queue.ask($0) }) { [weak self] in self?.save() }
  }

  func save() {
    guard loaded else { failure = "Could not load your saved projects."; return }
    do {
      snapshot.tasks = runs.map(\.record)
      try JSONEncoder().encode(snapshot).write(to: file, options: [.atomic, .completeFileProtection])
    } catch { failure = error.localizedDescription }
  }

  func choose(_ project: Project) {
    snapshot.current = project.id
    tab = 0
    save()
  }

  func put(_ project: Project, credentials: Credentials) async throws {
    try await DeviceKeychain.shared.setSecret(JSONEncoder().encode(credentials), for: project.id)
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
    for run in runs where run.record.project == project.id { questions.removeValue(forKey: run.id)?.cancelAll() }
    runs.removeAll { $0.record.project == project.id }
    if snapshot.current == project.id { snapshot.current = projects.first?.id }
    save()
  }

  func credentials(_ project: Project) async throws -> Credentials {
    guard let data = try await DeviceKeychain.shared.secret(project.id) else {
      throw JSONRPCError.invalidParams("Reconnect this project in Projects.")
    }
    return try JSONDecoder().decode(Credentials.self, from: data)
  }

  func forge(_ project: Project) async throws -> Forge {
    #if DEBUG && targetEnvironment(simulator)
    if SimulatorPreview.screen != nil { return try SimulatorPreview.forge() }
    #endif
    let credentials = try await credentials(project)
    return try Forge(project.kind, server: project.server, project: project.repo, token: credentials.token)
  }

  func host(_ project: Project) async throws -> RemoteHostConnection {
    guard var host = try await credentials(project).host else {
      throw JSONRPCError.invalidParams("Add a pmai connection in Projects first.")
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
          case "code": PreviewCode()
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
        Tab("Inbox", systemImage: "tray", value: 0) {
          NavigationStack { Inbox(project: project) }.id(project)
        }
        Tab("Tasks", systemImage: "checklist", value: 1) {
          NavigationStack { Tasks(project: project) }.id(project)
        }.badge(desk.runs.filter { $0.record.project == project.id && ($0.permission != nil || desk.pending($0).waiting) }.count)
        Tab("Code", systemImage: "chevron.left.forwardslash.chevron.right", value: 2) {
          NavigationStack { Workspace(project: project) }.id(project)
        }
      }
      Tab("Projects", systemImage: "folder", value: 3) {
        NavigationStack { Projects() }
      }
    }
    .sheet(isPresented: $desk.adding) { ProjectForm() }
    .alert("ForgeMai", isPresented: Binding(get: { desk.failure != nil }, set: { if !$0 { desk.failure = nil } })) {
      Button("OK") { desk.failure = nil }
    } message: { Text(desk.failure ?? "") }
  }
}
