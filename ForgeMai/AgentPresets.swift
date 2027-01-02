import MaiACP
import MaiCoding
import MaiCore
import MaiForge
import SwiftUI

struct AgentPreset: Identifiable, Codable {
  var id = UUID()
  var name = ""
  var prompt = ""
  // Provider IDs and tool permissions are local to a paired machine.
  var configurations: [UUID: AgentConfiguration] = [:]

  static let starters = [
    AgentPreset(name: "Code review", prompt: Shortcut.review.prompt),
    AgentPreset(name: "Follow-ups", prompt: """
      Find related bugs, missing tests and small follow-ups. Separate blockers from optional improvements. \
      Cite the evidence and avoid duplicating work already discussed. Do not edit or publish.
      """),
    AgentPreset(name: "Plan only", prompt: Shortcut.plan.prompt),
  ]
}

struct AgentConfiguration: Codable {
  var values: [String: JSONValue] = [:]

  var summary: String {
    var labels = (["agent"] + ChatDefaults.keys).compactMap { values[$0]?.stringValue }
    if values["tools.enabled"]?.boolValue == false { labels.append("Tools off") }
    else if values.keys.contains(where: { $0.hasPrefix("tools.") }) { labels.append("Custom tools") }
    return labels.isEmpty ? "Host defaults" : labels.joined(separator: " · ")
  }

  var settings: CodingSettings {
    var result = CodingSettings()
    // Changing the agent resets the provider; changing provider resets the model.
    let first = ["agent"] + ChatDefaults.keys
    for key in first + values.keys.filter({ !first.contains($0) }).sorted() {
      if let value = values[key] { result.record(key, value) }
    }
    return result
  }

  mutating func capture(_ options: [RemoteSessionOption], changed: Set<String>) {
    // Don't turn every tool advertised by one server into an explicit permission.
    let keys = Set(ChatDefaults.keys).union(changed).union(values.keys)
    values.removeAll()
    for option in options where keys.contains(option.id) && option.currentValue != .null {
      values[option.id] = option.currentValue
    }
  }
}

struct AgentPresets: View {
  let project: Project?
  @Environment(Desk.self) private var desk
  @State private var draft: AgentPreset?

  var body: some View {
    List {
      Section {
        ForEach(desk.agentPresets) { preset in
          Button { draft = preset } label: {
            VStack(alignment: .leading, spacing: 4) {
              Text(verbatim: preset.name).font(.headline)
              Text(verbatim: preset.prompt).lineLimit(2).foregroundStyle(.secondary)
            }
          }
        }
        .onDelete { desk.agentPresets.remove(atOffsets: $0) }
        .onMove { desk.agentPresets.move(fromOffsets: $0, toOffset: $1) }
        Button("Add agent", systemImage: "plus") { draft = AgentPreset() }
      } footer: {
        Text("Long press an issue or pull request to run an agent. The first three appear as shortcuts. Each run starts a separate chat.")
      }
    }
    .navigationTitle("Agent presets")
    .toolbar { EditButton() }
    .sheet(item: $draft) { preset in
      AgentPresetEditor(preset: preset, project: project)
    }
  }
}

private struct AgentPresetEditor: View {
  @State var preset: AgentPreset
  let project: Project?
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var configuring = false
  @State private var session = UUID()

  private var name: String { preset.name.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var duplicate: Bool {
    desk.agentPresets.contains { $0.id != preset.id && $0.name.caseInsensitiveCompare(name) == .orderedSame }
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Agent name", text: $preset.name)
          if duplicate { Text("Name already in use").foregroundStyle(.red) }
          HStack(alignment: .top) {
            TextField("Prompt", text: $preset.prompt, axis: .vertical)
              .lineLimit(4...12).autocorrectionDisabled()
            ExpandDraft(project: project, title: "Prompt", text: $preset.prompt)
          }
          Menu("Use a prompt", systemImage: "text.badge.plus") {
            ForEach(Shortcut.allCases.filter { $0 != .ask }) { action in
              Button(action.rawValue) { preset.prompt = action.prompt }
            }
            ForEach(desk.prompts.keys.sorted(), id: \.self) { key in
              Button("/" + key) { preset.prompt = desk.prompts[key] ?? "" }
            }
          }
        } header: { Text("Instructions") } footer: {
          Text("Includes the description, first page of comments and PR diff.")
        }
        if let project, !project.hostName.isEmpty {
          let machine = project.machineID ?? project.id
          Section {
            Button {
              session = UUID()
              configuring = true
            } label: {
              VStack(alignment: .leading, spacing: 4) {
                Label("Model, effort and tools", systemImage: "slider.horizontal.3")
                Text(preset.configurations[machine]?.summary ?? "Use chat defaults").font(.caption).foregroundStyle(.secondary)
              }
            }
            if preset.configurations[machine] != nil {
              Button("Use chat defaults") { preset.configurations[machine] = nil }
            }
          } header: { Text(project.hostName) } footer: {
            Text("Prompts are shared across projects. Model and tool overrides apply only on this machine.")
          }
          .sheet(isPresented: $configuring) {
            ChatSettings(project: project, cwd: project.cwd, runID: session, sessionID: nil,
              preset: $preset.configurations[machine], options: desk.recent.cachedChoices(in: project)) { _, _ in }
          }
        } else {
          Text("Link a pmai machine to configure the model and tools.").foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Agent preset").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            preset.name = name
            if let index = desk.agentPresets.firstIndex(where: { $0.id == preset.id }) {
              desk.agentPresets[index] = preset
            } else {
              desk.agentPresets.append(preset)
            }
            dismiss()
          }.disabled(name.isEmpty || duplicate || preset.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }
  }
}

struct AgentLaunch: Identifiable {
  let id = UUID()
  let ticket: Ticket
  var quick: AgentPreset? = nil
}

struct AgentLauncher: View {
  let project: Project
  let request: AgentLaunch
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var selected: Set<UUID>
  @State private var pending: [AgentPreset]
  @State private var failure = ""

  init(project: Project, request: AgentLaunch) {
    self.project = project
    self.request = request
    let quick = project.hostName.isEmpty ? nil : request.quick
    _selected = State(initialValue: quick.map { Set([$0.id]) } ?? [])
    _pending = State(initialValue: quick.map { [$0] } ?? [])
  }

  private var chosen: [AgentPreset] { desk.agentPresets.filter { selected.contains($0.id) } }

  var body: some View {
    NavigationStack {
      List {
        if !pending.isEmpty {
          ProgressView("Preparing #\(request.ticket.id)…")
        } else {
          if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
          Section {
            ForEach(desk.agentPresets) { preset in
              let checked = selected.contains(preset.id)
              Button {
                if !selected.insert(preset.id).inserted { selected.remove(preset.id) }
              } label: {
                HStack {
                  Image(systemName: checked ? "checkmark.circle.fill" : "circle").accessibilityHidden(true)
                  VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: preset.name).font(.headline)
                    Text(preset.configurations[project.machineID ?? project.id]?.summary ?? "Chat defaults")
                      .font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: preset.prompt).lineLimit(3).foregroundStyle(.secondary)
                  }
                }.frame(minHeight: 44).contentShape(Rectangle())
              }.accessibilityAddTraits(checked ? .isSelected : [])
            }
          } header: { Text(verbatim: "#\(request.ticket.id) · \(request.ticket.title)") }
          footer: {
            Text(project.hostName.isEmpty ? "Link a pmai machine to this project first."
              : "Each agent starts a separate chat on \(project.hostName) in the current checkout. Open the chat dock to follow them.")
          }
          NavigationLink("Manage presets") { AgentPresets(project: project) }
        }
      }
      .navigationTitle("Run agents").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Run (\(chosen.count))") { pending = chosen }
            .disabled(chosen.isEmpty || !pending.isEmpty || project.hostName.isEmpty)
        }
      }
    }
    .task(id: pending.map(\.id)) {
      guard !pending.isEmpty else { return }
      do {
        try await desk.launchAgents(pending, for: request.ticket, in: project)
        dismiss()
      } catch {
        guard !Task.isCancelled else { return }
        failure = error.localizedDescription
        pending = []
      }
    }
  }
}

extension Desk {
  func launchAgents(_ presets: [AgentPreset], for ticket: Ticket, in project: Project) async throws {
    guard !presets.isEmpty, ticket.board != .advisories else { return }
    let forge = try await self.forge(project)
    async let discussion = forge.replies(ticket, page: 1)
    let item = try await forge.detail(ticket)
    let context = ticket.conversationKey(in: project)
    var parts = [context, item.title, item.author, item.body]
    if item.board == .pulls {
      if let revision = item.revision { parts.append(revision) }
      parts.append(try await reviewPatch(item, project: project).patch)
    }
    let page = try await discussion
    parts += page.items.map { "\($0.author): \($0.body)" }
    if page.hasMore { parts.append("[Further comments not included]") }
    let reference = parts.joined(separator: "\n\n")
    try Task.checkCancellation()
    for preset in presets.reversed() {
      let run = startLinkedChat(in: project, title: "\(preset.name) · #\(item.id) \(item.title)",
        context: context, prompt: preset.prompt, reference: reference, preset: preset)
      minimize(DockedChat(project: project, run: run, onResult: nil))
    }
  }

  func startLinkedChat(in project: Project, title: String, context: String, pullContext: String? = nil,
    prompt: String, reference: String, preset: AgentPreset? = nil, draft: ChatDraft? = nil) -> CodingRun {
    let input = prompt + referenceSeparator + reference
    var record = CodingTask(project: project.id, title: title, cwd: project.cwd, prompt: input, context: context,
      id: draft?.id ?? UUID())
    record.sessionID = draft?.sessionID
    record.pullContext = pullContext
    let run = makeRun(record)
    runs.insert(run, at: 0)
    let settings = preset?.configurations[project.machineID ?? project.id]?.settings
      ?? newChatDefaults(project)?.settings ?? CodingSettings()
    run.run(prompt: input, settings: record.sessionID == nil ? settings : .init(), initialOptions: draft?.options) { [self] in
      try await host(project)
    }
    return run
  }
}
