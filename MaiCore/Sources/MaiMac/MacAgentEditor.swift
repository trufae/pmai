import MaiCore
import SwiftUI

struct MacAgentEdit: Identifiable {
  let id = UUID()
  var agent: AgentDefinition
  let creating: Bool
}

struct MacAgentEditor: View {
  @Bindable var conversation: MacConversation
  let creating: Bool
  @State private var agent: AgentDefinition
  @State private var saving = false
  @State private var error: String?
  @Environment(\.dismiss) private var dismiss

  init(conversation: MacConversation, edit: MacAgentEdit) {
    self.conversation = conversation
    creating = edit.creating
    _agent = State(initialValue: edit.agent)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(creating ? "New Agent" : "Edit Agent").font(.title2.bold())
      Text(creating
        ? "Start with this chat’s model, reasoning, and tools. Your new agent will be selected when you save."
        : "Save this chat’s model, reasoning, tool selection, and prompt to the agent. Other open chats keep their settings.")
        .foregroundStyle(.secondary)
      Form {
        TextField("Name", text: $agent.displayName)
        TextField("Description", text: $agent.description, axis: .vertical).lineLimit(2...3)
        LabeledContent("Model", value: agent.model)
        MacAgentReasoning(options: $agent.options,
          supportsBudget: conversation.options.contains { $0.isThinkingBudget })
        VStack(alignment: .leading, spacing: 6) {
          Text("System prompt").font(.headline)
          TextEditor(text: $agent.instructions)
            .font(.body).frame(minHeight: 150, maxHeight: 260)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
        }
        Toggle("Include workspace context", isOn: Binding(
          get: { agent.systemContext != false }, set: { agent.systemContext = $0 }))
        if let prompt = agent.systemPrompt,
          let others = conversation.agentProfiles?.agents.filter({ $0.id != agent.id && $0.systemPrompt == prompt }),
          !others.isEmpty {
          Text("This prompt is also used by \(others.map(\.displayName).joined(separator: ", ")). Editing it updates those profiles.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
      HStack {
        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        if saving { ProgressView().controlSize(.small) }
        Button(creating ? "Create Agent" : "Save Agent") {
          saving = true
          error = nil
          Task {
            do {
              agent.displayName = agent.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
              try await conversation.saveAgentProfile(agent, creating: creating)
              dismiss()
            } catch { self.error = error.localizedDescription }
            saving = false
          }
        }.keyboardShortcut(.defaultAction)
          .disabled(agent.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .textFieldStyle(.roundedBorder).padding(24).frame(width: 500)
    .disabled(saving).interactiveDismissDisabled(saving)
  }
}

struct MacChatAgentSettings: View {
  let conversation: MacConversation
  let store: MacSettingsStore
  @State private var edit: MacAgentEdit?
  @State private var deleting = false

  var body: some View {
    if let profiles = conversation.agentProfiles {
      let current = profiles.current
      let saved = profiles.agents.contains { $0.id == current.id }
      HStack {
        VStack(alignment: .leading) {
          Text("Current chat · " + conversation.hostName).font(.caption).foregroundStyle(.secondary)
          Text(current.displayName).font(.headline)
        }
        Spacer()
        Button("New from Chat…") {
          var copy = current
          copy.id = "agent-" + UUID().uuidString.lowercased()
          copy.displayName = "New Agent"
          copy.systemPrompt = copy.id
          copy.description = ""
          edit = .init(agent: copy, creating: true)
        }
        Button("Edit Current Agent…") { edit = .init(agent: current, creating: false) }
          .disabled(!saved)
        if conversation.hostID != nil {
          Button("Delete Remote Agent…", role: .destructive) { deleting = true }
            .disabled(!saved || profiles.agents.filter(\.isEnabled).count < 2)
        }
      }
      .padding()
      .disabled(conversation.busy || !conversation.connected)
      .sheet(item: $edit, onDismiss: { store.reload() }) {
        MacAgentEditor(conversation: conversation, edit: $0)
      }
      .alert("Delete \(current.displayName) on \(conversation.hostName)?", isPresented: $deleting) {
        Button("Delete", role: .destructive) { conversation.deleteAgentProfile(current.id) }
        Button("Cancel", role: .cancel) {}
      }
    }
  }
}

struct MacSavedAgentEditor: View {
  let store: MacSettingsStore
  let creating: Bool
  @State private var agent: AgentDefinition

  init(store: MacSettingsStore, definition: AgentDefinition?) {
    self.store = store
    creating = definition == nil
    _agent = State(initialValue: definition ?? AgentDefinition(id: "", displayName: "",
      provider: ProviderID(store.configuration.providers.first?.id ?? ""), model: ""))
  }

  var body: some View {
    MacSettingsSheet(title: creating ? "Add Agent" : "Edit Agent", save: {
      try MacSettingsStore.identifier(agent.id)
      agent.displayName = agent.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
      agent.model = agent.model.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !agent.displayName.isEmpty, !agent.model.isEmpty, !agent.provider.rawValue.isEmpty else {
        throw MaiConfigurationError.invalidFile("Enter a name, provider and model.")
      }
      try store.save { configuration in
        if creating && configuration.agents.contains(where: { $0.id == agent.id }) {
          throw MaiConfigurationError.duplicateIdentifier(kind: "agent", id: agent.id)
        }
        configuration.upsertAgent(agent)
      }
    }) {
      Form {
        TextField("Identifier", text: $agent.id).disabled(!creating)
        TextField("Name", text: $agent.displayName)
        TextField("Description", text: $agent.description, axis: .vertical)
        Picker("Provider", selection: $agent.provider) {
          ForEach(store.configuration.providers) { provider in
            Text(provider.id).tag(ProviderID(provider.id))
          }
        }
        if store.configuration.providers.isEmpty { Text("Configure a provider before adding an agent.") }
        TextField("Model", text: $agent.model)
        let endpoint = store.configuration.providers.first { $0.id == agent.provider.rawValue }
        MacAgentReasoning(options: $agent.options, supportsBudget: ThinkingBudgetSupport(
          provider: "\(agent.provider.rawValue) \(endpoint?.displayName ?? "")",
          baseURL: endpoint?.baseURL?.absoluteString ?? "") != .unavailable)
        Toggle("Enabled", isOn: $agent.isEnabled)
          .disabled(creating || agent.id == store.configuration.defaultAgent)
        Toggle("Include workspace context", isOn: Binding(
          get: { agent.systemContext != false }, set: { agent.systemContext = $0 }))
        Picker("System prompt", selection: Binding(get: { agent.systemPrompt }, set: { name in
          agent.systemPrompt = name
          if let name, let prompt = store.configuration.systemPrompt(named: name) {
            agent.instructions = prompt.text
          }
        })) {
          Text("Only this agent").tag(String?.none)
          ForEach(store.configuration.systemPrompts) { prompt in
            Text(prompt.name).tag(Optional(prompt.name))
          }
        }
        if agent.systemPrompt != nil {
          Text("Edits update the named prompt and every agent that uses it. Choose “Only this agent” to keep a separate copy.")
            .font(.caption).foregroundStyle(.secondary)
        }
        MacSettingsText(title: "Instructions", text: $agent.instructions, height: 180)
      }.formStyle(.grouped)
    }
  }
}

private struct MacAgentReasoning: View {
  @Binding var options: GenerationOptions
  let supportsBudget: Bool

  var body: some View {
    Picker("Reasoning effort", selection: Binding(
      get: { options.reasoningEffort ?? "default" },
      set: { options.reasoningEffort = $0 == "default" ? nil : $0 }
    )) {
      Text("Provider default").tag("default")
      ForEach(ReasoningEffort.allCases) { level in
        Text(level == .automatic ? "Auto (adapt to task)" : level.displayName).tag(level.rawValue)
      }
      if let custom = options.reasoningEffort, !ReasoningEffort.names.contains(custom) {
        Text(custom).tag(custom)
      }
    }
    if supportsBudget || options.thinkingBudget != nil {
      HStack {
        TextField("Thinking budget (tokens)", text: Binding(
          get: { options.thinkingBudget.map(String.init) ?? "" },
          set: { value in
            if value.isEmpty { options.thinkingBudget = nil }
            else if let parsed = ThinkingBudgetSupport.parse(value) { options.thinkingBudget = parsed < 0 ? nil : parsed }
          }), prompt: Text("Provider default"))
        Button("Reset") { options.thinkingBudget = nil }.disabled(options.thinkingBudget == nil)
      }
      Text(supportsBudget ? "Zero requests thinking off. Clear the field to remove the limit."
        : "This provider ignores positive budgets.")
        .font(.caption).foregroundStyle(.secondary)
    }
  }
}
