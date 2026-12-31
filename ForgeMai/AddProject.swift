import SwiftUI

struct AddProject: View {
  @Environment(Desk.self) private var desk
  @State private var folders: [UUID: [Project]] = [:]
  @State private var failures: [UUID: String] = [:]
  @State private var loading: Set<UUID> = []
  @State private var query = ""
  @State private var manual = false
  @State private var error = ""

  private var machines: [Connection] { desk.connections.filter { $0.kind == .machine } }

  var body: some View {
    List {
      ForEach(machines) { machine in
        let matches = folders[machine.id, default: []].filter { $0.matches(query) }
        if !matches.isEmpty || failures[machine.id] != nil || loading.contains(machine.id) {
          Section {
            ForEach(matches) { project in
              let saved = desk.projects.first { $0.machineID == machine.id && $0.cwd == project.cwd }
              Button {
                Task {
                  do { try await desk.open(project) }
                  catch { self.error = error.localizedDescription }
                }
              } label: {
                HStack(spacing: 12) {
                  Image(systemName: project.systemImage).font(.title3).foregroundStyle(.tint)
                    .frame(width: 24).accessibilityHidden(true)
                  VStack(alignment: .leading, spacing: 4) {
                    Text(saved?.title ?? project.title).font(.headline)
                    Text(project.cwd).font(.caption.monospaced()).foregroundStyle(.secondary)
                      .lineLimit(1).truncationMode(.middle)
                  }
                  Spacer()
                  if saved != nil {
                    Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Already added")
                  }
                }.contentShape(Rectangle())
              }.buttonStyle(.plain)
            }
            if let message = failures[machine.id] {
              Label(message, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.orange)
            }
          } header: {
            HStack {
              Label(machine.name, systemImage: "desktopcomputer")
              Spacer()
              if loading.contains(machine.id) { Text("Syncing…").font(.caption) }
            }
          }
        }
      }
      if !query.isEmpty && loading.isEmpty && !machines.isEmpty &&
        !folders.values.contains(where: { $0.contains { $0.matches(query) } }) {
        ContentUnavailableView.search(text: query)
      }
    }
    .overlay {
      if machines.isEmpty {
        ContentUnavailableView("No paired machines", systemImage: "desktopcomputer",
          description: Text("Pair a pmai machine in Settings → Connections or enter a repository manually above."))
      }
    }
    .navigationTitle("Add project").navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button("Manual") { manual = true }
          .accessibilityLabel("Add repository manually")
      }
    }
    .bottomSearch(text: $query, prompt: "Search remote projects")
    .task(id: machines.map(\.id)) { await refresh() }
    .refreshable { await refresh() }
    .sheet(isPresented: $manual) { ProjectForm() }
    .alert("Couldn’t open project", isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
      Button("OK") { error = "" }
    } message: { Text(error) }
  }

  private func refresh() async {
    await withTaskGroup(of: Void.self) { group in
      for machine in machines {
        group.addTask { await load(machine) }
      }
    }
  }

  private func load(_ machine: Connection) async {
    guard loading.insert(machine.id).inserted else { return }
    defer { loading.remove(machine.id) }
    do {
      #if DEBUG && targetEnvironment(simulator)
      if SimulatorPreview.screen == "addProject" {
        let names = machine.name == "Studio" ? ["editor", "documentation"] : ["website"]
        folders[machine.id] = names.map { Project(cwd: "/src/" + $0, hostName: machine.name, machineID: machine.id) }
        return
      }
      #endif
      let keys = try await desk.credentials(machine.id)
      let projects = try await machine.projects(using: keys)
      guard !Task.isCancelled else { return }
      folders[machine.id] = projects
      failures[machine.id] = nil
    } catch {
      guard !Task.isCancelled else { return }
      failures[machine.id] = connectionLost(error) ? "Offline" : error.localizedDescription
    }
  }
}
