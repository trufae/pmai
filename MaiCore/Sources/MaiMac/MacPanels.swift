import AppKit
import MaiACP
import MaiCore
import SwiftUI

struct MacConversationDetails: View {
  @Bindable var conversation: MacConversation
  @State private var toolSearch = ""
  @Environment(\.openSettings) private var openSettings
  @AppStorage("mac.settings.pane") private var settingsPane = "general"

  private var agentOption: RemoteSessionOption? {
    conversation.options.first { $0.category == "agent" || $0.id == "agent" || $0.category == "mode" }
  }
  private var toolOptions: [RemoteSessionOption] {
    conversation.options.filter { $0.id.hasPrefix("tools.") || $0.category == "tools" || $0.category?.hasPrefix("tools/") == true }
  }
  private var modelOptions: [RemoteSessionOption] {
    conversation.options.filter { $0.id != agentOption?.id && !toolOptions.contains($0) }
  }
  private var unavailable: Bool { conversation.busy || !conversation.connected }

  var body: some View {
    Form {
      if !conversation.incognito {
        Section {
          if let option = agentOption { optionControl(option).disabled(unavailable) }
          if let current = conversation.agentProfiles?.current {
            if !current.description.isEmpty {
              Text(current.description).font(.callout).foregroundStyle(.secondary)
            }
            DisclosureGroup("System prompt") {
              Text(current.instructions.isEmpty ? "No system prompt" : current.instructions)
                .font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
          }
          Button("Manage Agents…", systemImage: "gearshape") {
            settingsPane = "agents"
            openSettings()
          }
        }
      }
      if !modelOptions.isEmpty {
        Section("This chat") {
          ForEach(modelOptions) { option in optionControl(option) }
        }.disabled(unavailable)
      }
      if !toolOptions.isEmpty {
        Section {
          DisclosureGroup {
            ForEach(toolOptions.filter { $0.category?.hasPrefix("tools/") != true && !$0.id.hasPrefix("tools.tool.") }) {
              optionControl($0)
            }
            TextField("Find a tool", text: $toolSearch).textFieldStyle(.roundedBorder)
            let tools = toolOptions.filter {
              ($0.id.hasPrefix("tools.tool.") || $0.category?.hasPrefix("tools/") == true)
                && (toolSearch.isEmpty || $0.name.localizedCaseInsensitiveContains(toolSearch)
                  || ($0.description?.localizedCaseInsensitiveContains(toolSearch) ?? false))
            }
            ForEach(toolGroups(tools), id: \.self) { group in
              Text(group).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 8)
              ForEach(tools.filter { toolGroup($0) == group }) { option in
                optionControl(option).help(option.description ?? option.name)
                  .disabled(toolOptions.first(where: { $0.id == "tools.enabled" })?.currentValue.boolValue == false)
              }
            }
            if tools.isEmpty { Text("No matching tools").font(.caption).foregroundStyle(.secondary) }
          } label: {
            HStack {
              Text("Tools")
              Spacer()
              Text("\(toolOptions.filter { $0.id.hasPrefix("tools.tool.") && $0.currentValue.boolValue == true }.count) enabled")
                .font(.caption).foregroundStyle(.secondary)
            }
          }
        }.disabled(unavailable)
      }
      if !conversation.incognito {
        Section {
          DisclosureGroup("Workspace") {
            LabeledContent("Host", value: conversation.hostName)
            Text(conversation.cwd).font(.caption).textSelection(.enabled)
          }
        }
      }
    }.formStyle(.grouped)
  }

  private func toolGroup(_ option: RemoteSessionOption) -> String {
    option.category?.hasPrefix("tools/") == true ? String(option.category!.dropFirst(6)) : "Other"
  }

  private func toolGroups(_ options: [RemoteSessionOption]) -> [String] {
    Array(Set(options.map(toolGroup))).sorted()
  }

  @ViewBuilder private func optionControl(_ option: RemoteSessionOption) -> some View {
    if option.isThinkingBudget {
      MacBudgetField(current: option.currentValue.stringValue ?? "default", hint: option.description) {
        conversation.setOption(option, value: .string($0))
      }
      .id(option.currentValue.stringValue)
    } else if option.isBoolean {
      Toggle(option.name, isOn: Binding(get: { option.currentValue.boolValue ?? false },
        set: { conversation.setOption(option, value: .bool($0)) }))
    } else {
      VStack(alignment: .leading, spacing: 4) {
        Text(option.name).font(.caption).foregroundStyle(.secondary)
        Picker(option.name, selection: Binding(get: { option.currentValue.stringValue ?? "" },
          set: { conversation.setOption(option, value: .string($0)) })) {
          let groups = option.choices.reduce(into: [String]()) { groups, choice in
            if let group = choice.group, !groups.contains(group) { groups.append(group) }
          }
          ForEach(option.choices.filter { $0.group == nil }) { choice in Text(choice.name).tag(choice.id) }
          ForEach(groups, id: \.self) { group in
            Section(group) {
              ForEach(option.choices.filter { $0.group == group }) { choice in Text(choice.name).tag(choice.id) }
            }
          }
        }.pickerStyle(.menu).labelsHidden().frame(maxWidth: .infinity)
      }
    }
  }
}

/// Keep partial edits local. A remote session update is sent only on Apply or Return.
struct MacBudgetField: View {
  let current: String
  let hint: String?
  let submit: (String) -> Void
  @State private var draft: String

  init(current: String, hint: String?, submit: @escaping (String) -> Void) {
    self.current = current
    self.hint = hint
    self.submit = submit
    _draft = State(initialValue: current == "default" ? "" : current)
  }

  private var value: String? {
    guard !draft.isEmpty else { return "default" }
    return ThinkingBudgetSupport.parse(draft).map { $0 < 0 ? "default" : String($0) }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      Text("Thinking budget (tokens)").font(.caption).foregroundStyle(.secondary)
      HStack {
        TextField("Provider default", text: $draft)
          .textFieldStyle(.roundedBorder)
          .accessibilityLabel("Thinking budget in tokens")
          .onSubmit { if let value, value != current { submit(value) } }
        Button("Apply") { if let value { submit(value) } }
          .disabled(value == nil || value == current)
        Button("Reset") { draft = ""; if current != "default" { submit("default") } }
          .disabled(current == "default" && draft.isEmpty)
      }
      if value == nil { Text("Enter a nonnegative whole number.").font(.caption).foregroundStyle(.red) }
      else if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
    }
  }
}

struct MacPermissionSheet: View {
  @Bindable var conversation: MacConversation

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Label("Permission Required", systemImage: "hand.raised").font(.title2.weight(.semibold))
      Text("\(conversation.hostName) · \(conversation.title)").foregroundStyle(.secondary)
      if let request = conversation.permission?.objectValue {
        let tool = request["toolCall"]?.objectValue
        Text(tool?["title"]?.stringValue ?? "The agent is requesting permission to continue.").font(.headline)
        if let input = tool?["rawInput"], let data = try? JSONEncoder().encode(input),
          let text = String(data: data, encoding: .utf8) {
          ScrollView { Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            .frame(maxHeight: 240)
        }
        HStack {
          Button("Cancel", role: .cancel) { conversation.answerPermission(nil) }.keyboardShortcut(.cancelAction)
          Spacer()
          ForEach(Array((request["options"]?.arrayValue ?? []).enumerated()), id: \.offset) { _, option in
            if let fields = option.objectValue, let id = fields["optionId"]?.stringValue {
              Button(fields["name"]?.stringValue ?? id) { conversation.answerPermission(id) }
            }
          }
        }
      }
    }.padding(24).frame(width: 560)
  }
}

struct MacConnectionSheet: View {
  @Bindable var workspace: MacWorkspace
  @Environment(\.dismiss) private var dismiss
  @State private var invitation = ""
  @State private var name = ""
  @State private var connecting = false
  @State private var error: String?
  @State private var operation: Task<Void, Never>?

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Label("Connect to a Host", systemImage: "network").font(.title2.weight(.semibold))
      Text("Paste a pairing link or connection profile from pmai’s /remote command, or an OpenCode pairing link.")
        .foregroundStyle(.secondary)
      TextField("Name (optional)", text: $name)
      SecureField("Pairing link or profile", text: $invitation)
      if connecting {
        if let emoji = workspace.pairingEmoji {
          Text(emoji).font(.title2)
          Text("Accept the device only if the host shows the same emoji in order.")
        } else {
          HStack { ProgressView().controlSize(.small); Text("Connecting… Approve the device on your host if requested.") }
        }
      }
      if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
      HStack {
        Button("Cancel") { operation?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        Button("Connect") {
          connecting = true
          error = nil
          operation = Task {
            do {
              try await workspace.pair(invitation, name: name)
              try Task.checkCancellation()
              dismiss()
              await workspace.refresh()
            } catch { self.error = error.localizedDescription }
            connecting = false
          }
        }.keyboardShortcut(.defaultAction).disabled(connecting || invitation.isEmpty)
      }
    }.textFieldStyle(.roundedBorder).padding(24).frame(width: 540)
      .onDisappear { operation?.cancel() }
  }
}
