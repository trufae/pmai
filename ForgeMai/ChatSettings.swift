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

/// Keep the sheet presenter mounted when showing the picker dismisses the keyboard.
struct PromptChoices: View {
  let project: Project
  @FocusState.Binding var focused: Bool
  var draft: ChatDraft? = nil
  var run: CodingRun? = nil
  @Environment(Desk.self) private var desk
  @State private var picker: Field?

  private enum Field: String, Identifiable {
    case provider, model, reasoning, variant
    var id: String { rawValue }
    var title: String { self == .reasoning ? "Effort" : rawValue.capitalized }
    var icon: String {
      switch self {
      case .provider: "server.rack"
      case .model: "cpu"
      case .reasoning, .variant: "gauge.with.dots.needle.67percent"
      }
    }
  }

  private var options: [RemoteSessionOption] { run?.options ?? draft?.options ?? [] }
  private var running: Bool { run?.busy == true || run?.remoteActive == true }

  var body: some View {
    HStack(spacing: 6) {
      if focused && !project.hostName.isEmpty {
        chip(.provider, color: .indigo)
        chip(.model, color: .accentColor)
        if options.contains(where: { $0.id == "reasoning" }) || options.isEmpty {
          chip(.reasoning, color: .orange)
        } else if options.contains(where: { $0.id == "variant" }) {
          chip(.variant, color: .orange)
        }
      }
    }
    .frame(maxWidth: 640)
    .disabled(running)
    .task(id: focused) {
      if focused, let draft, draft.options.isEmpty, !project.hostName.isEmpty {
        await draft.preview(project: project, desk: desk)
      }
    }
    .sheet(item: $picker, onDismiss: { focused = true }) { field in
      if let id = run?.id ?? draft?.id {
        ChatSettings(project: project, cwd: run?.record.cwd ?? project.cwd, runID: id,
          sessionID: run?.record.sessionID ?? draft?.sessionID, draft: draft,
          running: running, quick: field.rawValue, options: options) { sessionID, choices in
            if let run { run.configured(sessionID: sessionID, options: choices) }
            else {
              draft?.sessionID = sessionID
              draft?.options = choices
            }
          }
          .presentationDetents([.medium, .large])
          .presentationDragIndicator(.visible)
      }
    }
  }

  private func chip(_ field: Field, color: Color) -> some View {
    let option = options.first { $0.id == field.rawValue }
    let value = option?.currentValue.stringValue
    let choice = option?.choices.first { $0.id == value }
    let selected = choice.flatMap { option?.label(for: $0) } ?? value
    let label = selected == "default" ? field.title : selected ?? field.title
    return Button { picker = field } label: {
      HStack(spacing: 4) {
        Image(systemName: field.icon).foregroundStyle(color)
        Text(verbatim: label).lineLimit(1).truncationMode(.middle).minimumScaleFactor(0.85)
        Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
      }
      .font(.caption.weight(.semibold))
      .padding(.horizontal, 8).frame(minWidth: 68, maxWidth: .infinity, minHeight: 34)
      .background(color.opacity(0.12), in: Capsule())
      .frame(minHeight: 44).contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(field.title).accessibilityValue(label)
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
  var scope: ChatScope? = nil
  var preset: Binding<AgentConfiguration?>? = nil
  var quick: String? = nil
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
  @State private var overrides = AgentConfiguration()
  @State private var changed = Set<String>()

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
        if let scope {
          Section {
            if desk.chatDefaults(scope, project) != nil {
              Button(scope.reset) {
                desk.saveDefaults(nil, scope: scope, project: project)
                dismiss()
              }
            }
          } footer: {
            Text(scope == .global
              ? "Choose from \(project.hostName) for new chats on this device. Project defaults take priority."
              : "Override global defaults for new chats in \(project.title), including its worktrees.")
          }
        } else if preset == nil && quick == nil {
          Section { QuietActivityToggle() }
        }
        if running {
          Section { Text("You can change the model and tools when this turn ends.").foregroundStyle(.secondary) }
        } else if let quick {
          quickChoices(quick).disabled(saving || (!loading && client == nil))
        } else {
          sessionControls.disabled(saving || ((scope != nil || preset != nil) && loading) || (!loading && client == nil))
          if preset == nil, scope == nil, !loading, client != nil, let selection = ChatDefaults(options) {
            Section("New chats") {
              saveButton(selection, .project)
              saveButton(selection, .global)
            }.disabled(saving)
          }
        }
      }
      .offlineIndicator(offline) {
        // Only resume a known session. A lost session/new reply may already have created one.
        if !running && !loading && !saving && (connectedID ?? sessionID) != nil { await connect() }
      }
      .navigationTitle(quickTitle ?? scope?.title ?? (preset == nil ? "Chat settings" : "Agent settings")).navigationBarTitleDisplayMode(.inline)
      .syncing(!running && loading && !offline && !options.contains { option in
        (quick == nil || option.id == quick) && !option.choices.isEmpty
      })
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          if let preset {
            Button("Apply") {
              overrides.capture(options, changed: changed)
              preset.wrappedValue = overrides
              dismiss()
            }.disabled(saving || loading || client == nil || options.isEmpty)
          } else if let scope {
            Button("Save") {
              guard let selection = ChatDefaults(options) else { return }
              desk.saveDefaults(selection, scope: scope, project: project)
              dismiss()
            }.disabled(saving || loading || client == nil || ChatDefaults(options) == nil)
          } else {
            Button("Done") { dismiss() }.disabled(saving)
          }
        }
        if scope != nil || preset != nil {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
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

  private var quickTitle: String? {
    quick == "reasoning" ? "Effort" : quick?.capitalized
  }

  @ViewBuilder private func quickChoices(_ key: String) -> some View {
    if let option = options.first(where: { $0.id == key }), !option.choices.isEmpty {
      let matches = option.choices.filter {
        query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)
      }
      if option.choices.count > 8 {
        TextField("Filter choices", text: $query).autocorrectionDisabled().textInputAutocapitalization(.never)
      }
      if matches.isEmpty { Text("No matching choices").foregroundStyle(.secondary) }
      ForEach(matches) { choice in
        let selected = option.currentValue.stringValue == choice.id
        Button {
          if selected && !loading { dismiss() }
          else { apply(option, .string(choice.id)) }
        } label: {
          HStack {
            Text(verbatim: option.label(for: choice)).foregroundStyle(.primary)
            Spacer()
            if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint) }
          }.frame(minHeight: 40).contentShape(Rectangle())
        }
      }
      if saving { ProgressView("Updating…") }
    } else if !loading {
      Text("This host has no choices for this setting.").foregroundStyle(.secondary)
    }
  }

  private func saveButton(_ selection: ChatDefaults, _ scope: ChatScope) -> some View {
    let saved = desk.chatDefaults(scope, project) == selection
    return Button {
      desk.saveDefaults(selection, scope: scope, project: project)
    } label: {
      HStack {
        Text(scope == .global ? "Set as global default" : "Set as project default")
        Spacer()
        if saved { Image(systemName: "checkmark") }
      }
    }.disabled(saved)
  }

  @ViewBuilder private var sessionControls: some View {
    if options.isEmpty && !loading {
      if client != nil { Text("This host has no chat settings.") }
      else if !offline && !failure.isEmpty { Text(failure).foregroundStyle(.secondary) }
    } else {
      if scope == nil, let agent = options.first(where: { $0.id == "agent" }) {
        Section {
          control(agent)
          if profilesSupported && preset == nil {
            Button("System prompt", systemImage: "text.alignleft") { editingPrompt = true }
          }
        } footer: {
          Text("Switching agents loads the agent’s instructions, model and tools for the next message.")
        }
      }
      Section {
        ForEach(options.filter { option in
          if scope != nil { return ChatDefaults.keys.contains(option.id) }
          return option.id != "agent" && !option.id.hasPrefix("tools.") && option.category?.hasPrefix("tools/") != true
        }) {
          control($0)
        }
      }
      if scope == nil && !toolsDisabled {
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
      let defaults = scope == .global ? desk.chatDefaults(.global, project) : desk.newChatDefaults(project)
      // pmai can list models for its default provider without creating an empty conversation.
      if scope != nil, connectedID == nil, session is ACPClient {
        let catalog = try await session.newChatOptions()
        try Task.checkCancellation()
        if ChatDefaults(catalog) != nil, defaults?.matchesCatalog(catalog) != false {
          options = defaults?.preview(catalog) ?? catalog
          desk.recent.rememberChoices(options, in: checkout)
          offline = false
          return
        }
      }
      let id = try await session.connect()
      try Task.checkCancellation()
      connectedID = id
      var live = try await session.configurationOptions()
      if let saved = preset?.wrappedValue {
        try await saved.settings.apply(to: session)
        live = try await session.configurationOptions()
        overrides = saved
      } else if sessionID == nil, draft != nil || scope != nil || preset != nil, let defaults {
        let available = try await defaults.configure(session, options: &live)
        if !available {
          failure = "The saved AI is unavailable on this host. Check the provider, model and effort."
        }
        try Task.checkCancellation()
        draft?.settings = ChatDefaults(live)?.settings ?? .init()
      }
      try Task.checkCancellation()
      options = live
      configured(id, options)
      if preset == nil, let acp = session as? ACPClient { profilesSupported = await acp.agentProfilesSupported() }
      try Task.checkCancellation()
      desk.recent.rememberChoices(options, in: checkout)
      offline = false
      if let (key, value) = queued {
        queued = nil
        saving = false
        loading = false
        guard let option = options.first(where: { $0.id == key }), option.accepts(value) else {
          failure = "That choice is no longer available on the host."
          return
        }
        if quick != nil && option.currentValue == value { dismiss() }
        else { apply(option, value) }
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
    guard !saving, option.currentValue != value || (quick != nil && loading) else { return }
    if loading {
      queued = (option.id, value)
      saving = true
      return
    }
    guard let client else { return }
    if scope != nil, connectedID == nil, option.id != "provider" {
      if let index = options.firstIndex(where: { $0.id == option.id }) { options[index].currentValue = value }
      return
    }
    saving = true
    Task {
      defer { saving = false }
      do {
        if scope != nil, connectedID == nil {
          connectedID = try await client.connect()
          if let effort = options.first(where: { $0.id == "reasoning" }) {
            _ = try await client.setConfigurationOption(id: effort.id, value: effort.currentValue)
          }
        }
        guard let connectedID else { return }
        options = try await client.setConfigurationOption(id: option.id, value: value)
        desk.recent.rememberChoices(options, in: checkout)
        if preset != nil {
          if option.id == "agent" {
            overrides.values = overrides.values.filter { ["tools.enabled", "tools.review"].contains($0.key) }
            changed.formIntersection(["tools.enabled", "tools.review"])
          }
          changed.insert(option.id)
        }
        draft?.settings.record(option.id, value)
        configured(connectedID, options)
        if quick != nil { dismiss() }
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
    let saved = desk.newChatDefaults(project)
    let cached = desk.recent.chatOptions(in: project)
    options = saved?.preview(cached) ?? cached
    settings = saved?.settings ?? .init()
    do {
      let defaults = try await desk.recent.sharedRead(.chatOptions, in: project) {
        let host = try await desk.host(project)
        let client = try host.makeSession(cwd: project.cwd)
        defer { Task { await client.disconnect() } }
        return try await client.newChatOptions()
      }
      guard !Task.isCancelled, sessionID == nil else { return }
      options = saved?.preview(defaults) ?? defaults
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
      VStack(spacing: 0) {
        if let agent {
          Text(agent.displayName).font(.subheadline.weight(.medium)).lineLimit(1)
          if editable {
            MarkdownEditor(project: project, title: "System prompt", text: $text)
              .editorError($failure)
          } else {
            ScrollView {
              Text(verbatim: text).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
          }
          Text(editable ? "Only this conversation changes. Switching agents replaces these instructions." :
            "Update pmai on the host to edit instructions for this chat.")
            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
        } else if !failure.isEmpty {
          Text(failure).foregroundStyle(.red).padding()
        } else {
          ProgressView()
        }
      }
      .disabled(saving)
      .navigationTitle("System prompt").syncing(saving).navigationBarTitleDisplayMode(.inline)
      .interactiveDismissDisabled(saving || (agent != nil && text != agent?.instructions))
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          if editable { CancelEdit(changed: text != agent?.instructions) { dismiss() }.disabled(saving) }
          else { Button("Close") { dismiss() } }
        }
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
