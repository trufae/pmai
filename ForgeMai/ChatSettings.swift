import MaiACP
import MaiCore
import SwiftUI

struct ChatSettings: View {
  let project: Project
  let cwd: String
  let runID: UUID
  let sessionID: String?
  let configured: (String, [RemoteSessionOption]) -> Void
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var client: (any RemoteSessionClient)?
  @State private var connectedID: String?
  @State private var options: [RemoteSessionOption] = []
  @State private var loading = true
  @State private var offline = false
  @State private var saving = false
  @State private var failure = ""
  @State private var query = ""
  @State private var profilesSupported = false
  @State private var editingPrompt = false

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
      .disabled(saving)
      .offlineIndicator(offline) {
        // Only resume a known session. A lost session/new reply may already have created one.
        if !loading && !saving && (connectedID ?? sessionID) != nil { await connect() }
      }
      .navigationTitle("Chat settings").syncing(loading && !offline && options.isEmpty).navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }.disabled(saving)
        }
      }
    }
    .sheet(isPresented: $editingPrompt) {
      if let acp = client as? ACPClient {
        ChatInstructions(project: project, client: acp)
      }
    }
    .interactiveDismissDisabled(saving)
    .alert("Chat settings", isPresented: Binding(get: { !failure.isEmpty }, set: { if !$0 { failure = "" } })) {
      Button("OK") { failure = "" }
    } message: { Text(failure) }
    .task { await connect() }
    .onDisappear {
      if let client { Task { await client.disconnect() } }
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
    } else if let selected = option.currentValue.stringValue, !option.choices.isEmpty {
      Picker(option.id == "reasoning" ? "Effort" : option.name,
        selection: Binding(get: { selected }, set: { apply(option, .string($0)) })) {
        ForEach(option.choices) { choice in
          let generic = choice.name.hasPrefix(choice.id + " · ") || choice.name == "OpenAI-compatible"
          Text(verbatim: option.id == "provider" && generic ? choice.id : choice.name).tag(choice.id)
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
      if options.isEmpty { configured(id, []) }
      options = try await session.configurationOptions()
      if let acp = session as? ACPClient { profilesSupported = await acp.agentProfilesSupported() }
      configured(id, options)
      offline = false
    } catch {
      await client?.disconnect()
      client = nil
      guard !Task.isCancelled else { return }
      offline = connectionLost(error)
      failure = offline ? "" : error.localizedDescription
    }
  }

  private func apply(_ option: RemoteSessionOption, _ value: JSONValue) {
    guard !saving, let client, let connectedID, option.currentValue != value else { return }
    saving = true
    Task {
      defer { saving = false }
      do {
        options = try await client.setConfigurationOption(id: option.id, value: value)
        configured(connectedID, options)
      } catch { failure = error.localizedDescription }
    }
  }
}


struct ChatControls: View {
  let title: String
  let project: Project
  let cwd: String
  let runID: UUID
  let sessionID: String?
  let options: [RemoteSessionOption]
  let configured: (String, [RemoteSessionOption]) -> Void
  @State private var showing = false

  private var summary: String {
    let labels = ["agent", "model", "reasoning"].compactMap { key -> String? in
      guard let option = options.first(where: { $0.id == key }) else { return nil }
      return option.choices.first { $0.id == option.currentValue.stringValue }?.name
    }
    return labels.isEmpty ? "Chat settings" : labels.joined(separator: " · ")
  }

  var body: some View {
    Button { showing = true } label: {
      VStack(spacing: 0) {
        HStack(spacing: 4) {
          Text(verbatim: title.isEmpty ? "Chat" : title).font(.headline)
          Image(systemName: "chevron.down").font(.caption2.bold())
        }
        Text(verbatim: summary).font(.caption2).foregroundStyle(.secondary).truncationMode(.middle)
      }
      .lineLimit(1).frame(minHeight: 44).contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(Text(title) + Text(", Chat settings"))
    .accessibilityValue(summary)
    .sheet(isPresented: $showing) {
      ChatSettings(project: project, cwd: cwd, runID: runID, sessionID: sessionID, configured: configured)
    }
  }
}

private struct ChatInstructions: View {
  let project: Project
  let client: ACPClient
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
        dismiss()
      } catch { failure = error.localizedDescription }
    }
  }
}
