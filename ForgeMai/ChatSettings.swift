import MaiACP
import MaiCore
import MaiCoding
import SwiftUI

private extension RemoteSessionOption {
  func label(for choice: Choice) -> String {
    let generic = choice.name.hasPrefix(choice.id + " · ") || choice.name == "OpenAI-compatible"
    return id == "provider" && generic ? choice.id : choice.name
  }
}

struct ChatSettings: View {
  let project: Project
  let cwd: String
  let runID: UUID
  let sessionID: String?
  var draft: ChatDraft? = nil
  var toolsDisabled = false
  var running = false
  @State var options: [RemoteSessionOption]
  let configured: (String, [RemoteSessionOption]) -> Void
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var client: (any RemoteSessionClient)?
  @State private var connectedID: String?
  @State private var queued: (String, JSONValue)?
  @State private var loading = true
  @State private var offline = false
  @State private var saving = false
  @State private var failure = ""
  @State private var query = ""
  @State private var profilesSupported = false
  @State private var editingPrompt = false

  private var checkout: Project {
    var checkout = project
    checkout.cwd = cwd
    return checkout
  }

  private var tools: [RemoteSessionOption] {
    options.filter { $0.category?.hasPrefix("tools/") == true || $0.id.hasPrefix("tools.tool.") }
  }

  private var toolsEnabled: Bool {
    options.first { $0.id == "tools.enabled" }?.currentValue.boolValue ?? true
  }

  var body: some View {
    NavigationStack {
      List {
        Section { QuietActivityToggle() }
        if running {
          Section { Text("You can change the model and tools when this turn ends.").foregroundStyle(.secondary) }
        } else {
          sessionControls.disabled(saving || (!loading && client == nil))
        }
      }
      .offlineIndicator(offline) {
        // Only resume a known session. A lost session/new reply may already have created one.
        if !running && !loading && !saving && (connectedID ?? sessionID) != nil { await connect() }
      }
      .navigationTitle("Chat settings").syncing(!running && loading && !offline && options.isEmpty).navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }.disabled(saving)
        }
      }
    }
    .sheet(isPresented: $editingPrompt) {
      if let acp = client as? ACPClient {
        ChatInstructions(project: project, client: acp, draft: draft)
      }
    }
    .interactiveDismissDisabled(saving)
    .alert("Chat settings", isPresented: Binding(get: { !failure.isEmpty }, set: { if !$0 { failure = "" } })) {
      Button("OK") { failure = "" }
    } message: { Text(failure) }
    .task(id: running) {
      guard !running else { return }
      if options.isEmpty {
        options = desk.recent.cachedChoices(in: checkout)
      }
      await connect()
    }
    .onDisappear {
      if let client { Task { await client.disconnect() } }
    }
  }

  @ViewBuilder private var sessionControls: some View {
    if options.isEmpty && !loading {
      if client != nil { Text("This host has no chat settings.") }
      else if !offline && !failure.isEmpty { Text(failure).foregroundStyle(.secondary) }
    } else {
      if let agent = options.first(where: { $0.id == "agent" }) {
        Section {
          control(agent)
          if profilesSupported {
            Button("System prompt", systemImage: "text.alignleft") { editingPrompt = true }
          }
        } footer: {
          Text("Switching agents loads the agent’s instructions, model and tools for the next message.")
        }
      }
      Section {
        ForEach(options.filter { $0.id != "agent" && !$0.id.hasPrefix("tools.") && $0.category?.hasPrefix("tools/") != true }) {
          control($0)
        }
      }
      if !toolsDisabled {
        Section {
          ForEach(options.filter { $0.id == "tools.enabled" || $0.id == "tools.review" }) { control($0) }
          if !tools.isEmpty {
            NavigationLink {
              toolList
            } label: {
              LabeledContent("Tools", value: String(tools.filter { $0.currentValue.boolValue == true }.count))
            }.disabled(!toolsEnabled)
          }
        }
      }
    }
  }

  private var toolList: some View {
    let matches = tools.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
    let groups = Dictionary(grouping: matches) { option in
      option.category?.hasPrefix("tools/") == true ? String((option.category ?? "").dropFirst(6)) : "Other"
    }
    return List {
      ForEach(groups.keys.sorted(), id: \.self) { group in
        Section(group) {
          ForEach(groups[group] ?? []) { option in control(option) }
        }
      }
    }
    .disabled(saving)
    .navigationTitle("Tools")
    .bottomSearch(text: $query, prompt: "Search tools")
  }

  @ViewBuilder private func control(_ option: RemoteSessionOption) -> some View {
    if let enabled = option.currentValue.boolValue {
      Toggle(option.name, isOn: Binding(get: { enabled }, set: { apply(option, .bool($0)) }))
    } else if !option.choices.isEmpty {
      let selected = option.currentValue.stringValue
      Picker(option.id == "reasoning" ? "Effort" : option.name,
        selection: Binding(get: { selected }, set: { if let value = $0 { apply(option, .string(value)) } })) {
        if selected == nil { Text("Select…").tag(nil as String?) }
        ForEach(option.choices) { choice in
          Text(verbatim: option.label(for: choice)).tag(Optional(choice.id))
        }
      }
    }
  }

  private func connect() async {
    loading = true
    defer { loading = false }
    do {
      let host = try await desk.host(project)
      try Task.checkCancellation()
      let session = try host.makeSession(cwd: cwd, sessionID: connectedID ?? sessionID, resumeID: runID.uuidString)
      client = session
      let id = try await session.connect()
      try Task.checkCancellation()
      connectedID = id
      if sessionID == nil { configured(id, options) }
      options = try await session.configurationOptions()
      if let acp = session as? ACPClient { profilesSupported = await acp.agentProfilesSupported() }
      try Task.checkCancellation()
      desk.recent.rememberChoices(options, in: checkout)
      configured(id, options)
      offline = false
      if let (key, value) = queued {
        queued = nil
        saving = false
        loading = false
        guard let option = options.first(where: { $0.id == key }), option.accepts(value) else {
          failure = "That choice is no longer available on the host."
          return
        }
        apply(option, value)
      }
    } catch {
      await client?.disconnect()
      client = nil
      queued = nil
      saving = false
      guard !Task.isCancelled else { return }
      offline = connectionLost(error)
      failure = offline ? "" : error.localizedDescription
    }
  }

  private func apply(_ option: RemoteSessionOption, _ value: JSONValue) {
    guard !saving, option.currentValue != value else { return }
    if loading {
      queued = (option.id, value)
      saving = true
      return
    }
    guard let client, let connectedID else { return }
    saving = true
    Task {
      defer { saving = false }
      do {
        options = try await client.setConfigurationOption(id: option.id, value: value)
        desk.recent.rememberChoices(options, in: checkout)
        draft?.settings.record(option.id, value)
        configured(connectedID, options)
      } catch { failure = error.localizedDescription }
    }
  }
}


@Observable @MainActor final class ChatDraft {
  let id = UUID()
  var sessionID: String?
  var showingSettings = false
  var options: [RemoteSessionOption] = []
  var settings = CodingSettings()
  var models: [String: String] = [:]

  func profile(_ original: ConfiguredProvider) -> ConfiguredProvider {
    var profile = original
    if let model = models[profile.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
      profile.defaultModel = model
    }
    return profile
  }

  func preview(project: Project, desk: Desk) async {
    guard sessionID == nil else { return }
    if options.isEmpty { options = desk.recent.chatOptions(in: project) }
    do {
      let defaults = try await desk.recent.sharedRead(.chatOptions, in: project) {
        let host = try await desk.host(project)
        let client = try host.makeSession(cwd: project.cwd)
        defer { Task { await client.disconnect() } }
        return try await client.newChatOptions()
      }
      guard !Task.isCancelled, sessionID == nil else { return }
      options = defaults
    } catch {
      // Older and offline hosts can still be opened explicitly from Chat settings.
    }
  }
}

struct DraftChatControls: View {
  let title: String
  let project: Project
  let draft: ChatDraft
  let providerID: String
  var toolsDisabled = false
  @Environment(Desk.self) private var desk
  @State private var editingModel = false

  @ViewBuilder var body: some View {
    if providerID.isEmpty && !project.hostName.isEmpty {
      ChatControls(title: title, project: project, cwd: project.cwd, runID: draft.id,
        sessionID: draft.sessionID, options: draft.options, draft: draft, toolsDisabled: toolsDisabled) { id, options in
          draft.sessionID = id
          draft.options = options
        }
        .task { await draft.preview(project: project, desk: desk) }
    } else if let profile = desk.profiles.first(where: { $0.id == providerID }) {
      let provider = profile.displayName ?? profile.id
      let model = draft.profile(profile).defaultModel ?? "Select model"
      Button { editingModel = true } label: {
        ChatTitle(title: title, summary: provider + " · " + model)
      }
      .buttonStyle(.plain)
      .sheet(isPresented: $editingModel) {
        NavigationStack {
          Form {
            Section(provider) {
              TextField("Model ID", text: Binding(get: { draft.models[providerID] ?? profile.defaultModel ?? "" },
                set: { draft.models[providerID] = $0 }))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
              Button("Use provider default") { draft.models[providerID] = nil }
            }
          }
          .navigationTitle("Chat settings").navigationBarTitleDisplayMode(.inline)
          .toolbar { Button("Done") { editingModel = false } }
        }
        .presentationDetents([.medium, .large])
      }
    } else {
      Text(title).font(.headline)
    }
  }
}

struct ChatTitle: View {
  let title: String
  let summary: String
  var editable = true

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 4) {
        Text(verbatim: title.isEmpty ? "Chat" : title).font(.headline)
        if editable { Image(systemName: "chevron.down").font(.caption2.bold()) }
      }
      Text(verbatim: summary).font(.caption2).foregroundStyle(.secondary)
        .minimumScaleFactor(0.8).truncationMode(.tail)
    }
    .lineLimit(1).frame(minHeight: 44).contentShape(Rectangle())
    .accessibilityElement(children: .combine)
    .accessibilityLabel(editable ? Text(title) + Text(", Chat settings") : Text(title))
    .accessibilityValue(summary)
  }
}

struct ChatControls: View {
  let title: String
  let project: Project
  let cwd: String
  let runID: UUID
  let sessionID: String?
  let options: [RemoteSessionOption]
  var fallbackSummary: String? = nil
  var running = false
  var draft: ChatDraft? = nil
  var toolsDisabled = false
  let configured: (String, [RemoteSessionOption]) -> Void
  @State private var showing = false

  private var summary: String {
    let labels = ["provider", "model", "reasoning", "variant", "agent"].compactMap { key -> String? in
      guard let option = options.first(where: { $0.id == key }) else { return nil }
      guard let value = option.currentValue.stringValue else { return nil }
      if key == "reasoning" && value == "default" { return nil }
      guard let choice = option.choices.first(where: { $0.id == value }) else { return value }
      return option.label(for: choice)
    }
    return labels.isEmpty ? (fallbackSummary ?? "Chat settings") : labels.joined(separator: " · ")
  }

  private var presented: Binding<Bool> {
    guard let draft else { return $showing }
    return Binding(get: { draft.showingSettings }, set: { draft.showingSettings = $0 })
  }

  var body: some View {
    Button { presented.wrappedValue = true } label: {
      ChatTitle(title: title, summary: summary)
    }
    .buttonStyle(.plain)
    .sheet(isPresented: presented) {
      ChatSettings(project: project, cwd: cwd, runID: runID, sessionID: sessionID,
        draft: draft, toolsDisabled: toolsDisabled, running: running, options: options, configured: configured)
    }
  }
}

private struct ChatInstructions: View {
  let project: Project
  let client: ACPClient
  let draft: ChatDraft?
  @Environment(\.dismiss) private var dismiss
  @State private var agent: AgentDefinition?
  @State private var text = ""
  @State private var editable = false
  @State private var saving = false
  @State private var failure = ""

  var body: some View {
    NavigationStack {
      Form {
        if let agent {
          Section {
            if editable {
              MarkdownEditor(project: project, title: "System prompt", text: $text, minimum: 250)
            } else {
              Text(verbatim: text).textSelection(.enabled)
            }
          } header: {
            Text(agent.displayName)
          } footer: {
            Text(editable ? "Only this conversation changes. Switching agents replaces these instructions." :
              "Update pmai on the host to edit instructions for this chat.")
          }
        }
        if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      }
      .disabled(saving)
      .navigationTitle("System prompt").syncing(agent == nil && failure.isEmpty).navigationBarTitleDisplayMode(.inline)
      .interactiveDismissDisabled(saving || (agent != nil && text != agent?.instructions))
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(saving) }
        if editable, let agent {
          ToolbarItem(placement: .confirmationAction) {
            Button("Save") { save(agent) }.disabled(saving || text == agent.instructions)
          }
        }
      }
      .task {
        guard agent == nil else { return }
        do {
          let profiles = try await client.agentProfiles()
          agent = profiles.current
          text = profiles.current.instructions
          editable = profiles.canEditSessionInstructions == true
        } catch { failure = error.localizedDescription }
      }
    }
  }

  private func save(_ original: AgentDefinition) {
    saving = true
    Task {
      defer { saving = false }
      do {
        _ = try await client.setSessionInstructions(text, replacing: original)
        draft?.settings.instructions = text
        dismiss()
      } catch { failure = error.localizedDescription }
    }
  }
}
