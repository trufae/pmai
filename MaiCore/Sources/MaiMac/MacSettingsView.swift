import AppKit
import MaiACP
import MaiCore
import MaiStandardTools
import MaiUI
import SwiftUI

private enum MacSettingsEditor: Identifiable {
  case provider(ConfiguredProvider?), mcp(ConfiguredMCPServer?), prompt(PromptCatalog.Entry?), skill(AgentSkill?)
  case host(ACPRemoteHost), connection, acp(ACPCatalogAgent)
  case agent(AgentDefinition?)
  var id: String {
    switch self {
    case .agent(let value): "agent:" + (value?.id ?? "new")
    case .provider(let value): "provider:" + (value?.id ?? "new")
    case .mcp(let value): "mcp:" + (value?.id ?? "new")
    case .prompt(let value): "prompt:" + (value?.id ?? "new")
    case .skill(let value): "skill:" + (value?.id ?? "new")
    case .host(let value): "host:" + value.id.uuidString
    case .acp(let agent): "acp:" + agent.id
    case .connection: "connection"
    }
  }
}

private struct MacSettingsRemoval {
  let title: String
  let message: String
  let action: () -> Void
}

struct MacSettingsView: View {
  @Bindable var workspace: MacWorkspace
  @State private var store: MacSettingsStore
  @AppStorage("mac.settings.pane") private var pane = "general"
  @State private var editor: MacSettingsEditor?
  @State private var removal: MacSettingsRemoval?
  private var appearance = MacAppearance()

  init(workspace: MacWorkspace) {
    self.workspace = workspace
    _store = State(initialValue: MacSettingsStore(home: workspace.home))
  }

  var body: some View {
    HStack(spacing: 0) {
      List(selection: Binding<String?>(get: { pane }, set: { if let value = $0 { pane = value } })) {
        Section("On This Mac") {
          Label("General", systemImage: "gearshape").tag("general")
          Label("Keyboard", systemImage: "keyboard").tag("keyboard")
          Label("Reminders", systemImage: "bell").tag("reminders")
        }
        Section("Chat") {
          Label("Providers", systemImage: "cpu").tag("providers")
          Label("Agents", systemImage: "person.2").tag("agents")
          Label("Prompts", systemImage: "text.bubble").tag("prompts")
          Label("Skills", systemImage: "sparkles").tag("skills")
          Label("MCP Servers", systemImage: "puzzlepiece.extension").tag("mcps")
        }
        Section("Connections") {
          Label("Hosts", systemImage: "network").tag("hosts")
          Label("Serving", systemImage: "server.rack").tag("servers")
        }
      }
      .listStyle(.sidebar)
      .frame(width: 188)
      Divider()
      VStack(spacing: 0) {
        selectedPane.id(pane)
        if let error = store.error {
          HStack(alignment: .top) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.red)
            Text(error).textSelection(.enabled)
            Spacer()
            Button("Dismiss") { store.error = nil }
          }.font(.callout).padding()
        }
      }
      .frame(minWidth: 620, maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(minWidth: 810, idealWidth: 900, minHeight: 480, idealHeight: 600)
    .windowResizeBehavior(.enabled)
    .task {
      workspace.backend.servers.prepare(cwd: workspace.hostID == nil ? workspace.cwd : nil)
      store.prepare(cwd: workspace.hostID == nil ? workspace.cwd : nil)
      do { try await workspace.backend.readHosts() }
      catch { store.error = error.localizedDescription }
    }
    .onReceive(NotificationCenter.default.publisher(for: .macAutoModelSaved)) { notification in
      if editor == nil, let url = notification.object as? URL, store.document?.url == url { store.reload() }
    }
    .sheet(item: $editor) { selection in
      switch selection {
      case .agent(let value): MacSavedAgentEditor(store: store, definition: value)
      case .provider(let value): MacProviderEditor(store: store, provider: value)
      case .mcp(let value): MacMCPEditor(store: store, server: value)
      case .prompt(let value): MacPromptEditor(store: store, entry: value)
      case .skill(let value): MacSkillEditor(store: store, skill: value)
      case .host(let value): MacHostEditor(workspace: workspace, host: value)
      case .acp(let agent): MacProviderEditor(store: store, provider: nil, preset: agent)
      case .connection: MacConnectionSheet(workspace: workspace)
      }
    }
    .alert(removal?.title ?? "Remove Item", isPresented: Binding(
      get: { removal != nil }, set: { if !$0 { removal = nil } }
    )) {
      if let removal { Button("Remove", role: .destructive, action: removal.action) }
      Button("Cancel", role: .cancel) {}
    } message: { Text(removal?.message ?? "") }
  }

  @ViewBuilder private var selectedPane: some View {
    switch pane {
    case "keyboard": keyboard
    case "reminders": reminders
    case "providers": providers
    case "agents": agents
    case "prompts": prompts
    case "skills": skills
    case "mcps": mcps
    case "hosts": hosts
    case "servers": MacServersView(server: workspace.backend.servers)
    default: general
    }
  }

  private var general: some View {
    Form {
      Section("Appearance") {
        HStack {
          ColorPicker("Accent color", selection: appearance.accentBinding, supportsOpacity: false)
          Button("Use System Accent") { appearance.accentHex = "" }
            .disabled(appearance.accentHex.isEmpty)
        }
      }
      Section("Chat Text") {
        MacChatFontSettings()
      }
      Section("Configuration and Data") {
        VStack(alignment: .leading, spacing: 6) {
          LabeledContent("Global configuration") {
            Text(store.globalURL.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
              .help(store.globalURL.path)
          }
          Text("The app and CLI share this file. Workspace settings in pmai.json take priority.")
            .font(.callout).foregroundStyle(.secondary)
        }
        HStack {
          Button("Open Configuration") { NSWorkspace.shared.open(store.globalURL) }
            .disabled(!FileManager.default.fileExists(atPath: store.globalURL.path))
          Button("Show Data in Finder") {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: workspace.home.rootURL.path)
          }.help(workspace.home.rootURL.path)
        }
      }
    }.formStyle(.grouped)
  }

  private var keyboard: some View {
    Form {
      Section("Conversation") {
        LabeledContent("Send message", value: "Return")
        LabeledContent("New line", value: "⇧Return")
        LabeledContent("Stop response", value: "⌘.")
        LabeledContent("Complete prompt or skill", value: "/ or $, then Tab or ⇧Tab")
        LabeledContent("Find in conversation", value: "⌘F")
        LabeledContent("Next or previous match", value: "⌘G or ⇧⌘G")
      }
      Section("Text Size") {
        LabeledContent("Larger or smaller text", value: "⌘+ or ⌘−")
        LabeledContent("Reset text size", value: "⌘0")
      }
      Section("Windows and Workspaces") {
        LabeledContent("New chat", value: "⌘N")
        LabeledContent("New tab", value: "⌘T")
        LabeledContent("Reopen closed tab", value: "⇧⌘T")
        LabeledContent("Select tab", value: "⌘1–9")
        LabeledContent("Close tab or window", value: "⌘W")
        LabeledContent("Open workspace", value: "⇧⌘O")
        LabeledContent("Connect to host", value: "⇧⌘K")
        LabeledContent("Toggle left sidebar", value: "⌘S")
        LabeledContent("Toggle right sidebar (Workspace Tools)", value: "⌃⇧S or ⌘O")
      }
    }.formStyle(.grouped)
  }

  private var reminders: some View {
    Form {
      Section("Assistant tools") {
        MacSettingsScopePicker(store: store)
        Toggle("Allow the assistant to change reminders", isOn: Binding(get: {
          store.configuration.toolSources.filter { $0.kind == MaiStandardToolsPlugin.factoryKind }
            .allSatisfy { $0.options[ReminderTools.writeOption]?.boolValue != false }
        }, set: { enabled in
          store.perform {
            try store.save { configuration in
              let kind = MaiStandardToolsPlugin.factoryKind
              if !configuration.toolSources.contains(where: { $0.kind == kind }) {
                configuration.toolSources.append(.init(id: kind, kind: kind))
              }
              for index in configuration.toolSources.indices where configuration.toolSources[index].kind == kind {
                configuration.toolSources[index].options[ReminderTools.writeOption] = .bool(enabled)
              }
            }
          }
        }))
        .disabled(store.document == nil || store.box != nil)
        if let notice = store.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
      }
      Section("Local reminders") {
        ReminderSettings(notifications: workspace.backend.reminders)
      }
    }
    .formStyle(.grouped)
  }

  private var hosts: some View {
    VStack(spacing: 0) {
      HStack {
        VStack(alignment: .leading, spacing: 4) {
          Text("Saved Hosts").font(.headline)
          Text("Connect to another machine. To share this Mac, use Serving.")
            .font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        Button("Connect Host…", systemImage: "plus") { editor = .connection }
          .buttonStyle(.borderedProminent).disabled(workspace.busy)
      }.padding()
      Form {
        if workspace.hosts.isEmpty { Text("Add a pairing link or connection profile from a pmai or OpenCode host.").foregroundStyle(.secondary) }
        ForEach(workspace.hosts) { host in
          MacSettingsRow(title: host.name, detail: host.url.absoluteString, symbol: "network") {
            Button("Connect") { workspace.selectHost(host.id) }.disabled(workspace.busy)
            Button("Edit…") { editor = .host(host) }.disabled(workspace.busy)
            removeButton {
              removal = .init(title: "Remove \(host.name)?", message: "This disconnects its open chats and removes the saved connection and credentials from this Mac. Remote chats and files are kept.") {
                workspace.removeHost(host) { store.error = $0 }
              }
            }.disabled(workspace.busy)
          }
        }
      }.formStyle(.grouped)
    }
  }

  private var providers: some View {
    MacSettingsPane(store: store, title: "Providers", addTitle: "Add Provider…", add: { editor = .provider(nil) }) {
      Section("ACP coding agents") {
        HStack {
          ForEach(["opencode", "codex", "claude"], id: \.self) { id in
            if let agent = ACPCatalog.agent(id) {
              let existing = store.configuration.providers.first { $0.id == id && $0.kind == ACPConfiguredProviderFactory.providerKind }
              Button(id == "opencode" ? "OpenCode" : id.capitalized,
                systemImage: existing == nil ? "plus" : "pencil") {
                if let existing { editor = .provider(existing) }
                else { editor = .acp(agent) }
              }
            }
          }
          Menu("More ACP…") {
            ForEach(ACPCatalog.agents, id: \.id) { agent in
              Button(agent.displayName) { editor = .acp(agent) }
            }
          }.fixedSize()
        }.buttonStyle(.bordered)
        Text("Save a preset, then choose the provider in Agents or a new chat. Each tool uses its own sign-in.")
          .font(.caption).foregroundStyle(.secondary)
      }
      Section("Configured providers (\(store.configuration.providers.count))") {
        if store.configuration.providers.isEmpty { Text("No providers in this configuration.").foregroundStyle(.secondary) }
        ForEach(store.configuration.providers) { provider in
          MacSettingsRow(title: provider.displayName ?? provider.id,
            detail: [provider.id, provider.kind.rawValue, provider.defaultModel].compactMap { $0 }.joined(separator: " · "), symbol: "cpu") {
            Button("Edit…") { editor = .provider(provider) }
            removeButton {
              removal = .init(title: "Remove \(provider.id)?", message: "Remove this provider from the selected configuration. Providers still used by configured agents must be reassigned before removal.") {
                store.perform { try store.save { try $0.removeProvider(provider.id) } }
              }
            }
          }
        }
      }
    }
  }

  private var mcps: some View {
    MacSettingsPane(store: store, title: "MCP Servers", addTitle: "Add MCP Server…", add: { editor = .mcp(nil) }) {
      if store.configuration.mcpServers.isEmpty { Text("Connect tools from a local command or Streamable HTTP server.").foregroundStyle(.secondary) }
      ForEach(store.configuration.mcpServers) { server in
        MacSettingsRow(title: server.displayName ?? server.id,
          detail: server.kind == "stdio" ? server.command ?? "Local command" : server.url?.absoluteString ?? server.kind,
          symbol: "puzzlepiece.extension") {
          Toggle("Enabled", isOn: Binding(get: { server.enabled }, set: { enabled in
            store.perform { var value = server; value.enabled = enabled; try store.saveMCP(value, replacing: server.id) }
          })).labelsHidden().help("Enable \(server.id)")
          Button("Edit…") { editor = .mcp(server) }
          removeButton {
            removal = .init(title: "Remove \(server.id)?", message: "Remove this MCP server from the selected configuration.") {
              store.perform { try store.save { $0.mcpServers.removeAll { $0.id == server.id } } }
            }
          }
        }
      }
    }
  }

  private var agents: some View {
    VStack(spacing: 0) {
      if let chat = workspace.selected, chat.canEditAgentProfiles, !chat.incognito {
        MacChatAgentSettings(conversation: chat, store: store).id(chat.id)
        Divider()
      }
      MacSettingsPane(store: store, title: "Saved Agents on This Mac", addTitle: "Add Agent…",
        add: { editor = .agent(nil) }) {
        if store.configuration.agents.isEmpty {
          Text("No saved agents in this configuration.")
        }
        ForEach(store.configuration.agents) { agent in
          MacSettingsRow(title: agent.displayName, detail: agent.provider.rawValue + " · " + agent.model,
            symbol: "person") {
            if agent.id == store.configuration.defaultAgent {
              Text("Default").foregroundStyle(.secondary)
            } else if agent.isEnabled {
              Button("Make Default") { store.perform { try store.save { $0.defaultAgent = agent.id } } }
            } else {
              Text("Disabled").foregroundStyle(.secondary)
            }
            Button("Edit…") { editor = .agent(agent) }
            removeButton {
              removal = .init(title: "Remove \(agent.displayName)?",
                message: "This also removes task assignments and subagent references. Open chats keep their settings.") {
                store.perform {
                  try store.save { configuration in
                    configuration.removeAgent(agent.id)
                    if !configuration.agents.contains(where: { $0.id == configuration.defaultAgent && $0.isEnabled }) {
                      configuration.defaultAgent = configuration.agents.first(where: \.isEnabled)?.id
                    }
                  }
                }
              }
            }
            .disabled(agent.isEnabled && store.configuration.agents.filter(\.isEnabled).count < 2)
          }
        }
      }
    }
  }

  private var prompts: some View {
    MacSettingsPane(store: store, title: "Prompts", addTitle: "Add Prompt…", add: { editor = .prompt(nil) }) {
      ForEach([PromptCatalog.Kind.user, .system, .builtin], id: \.self) { kind in
        Section(kind == .user ? "User Prompts" : kind == .system ? "System Prompts" : "Built-in Prompts") {
          ForEach(store.configuration.promptCatalog().entries(of: kind).filter {
            kind != .builtin || store.configuration.userPromptName(matching: $0.name) == nil
          }) { entry in
            let custom = kind == .system ? store.configuration.prompts?.system[entry.name] != nil
              : store.configuration.prompts?.user[entry.name] != nil
            MacSettingsRow(title: entry.name, detail: entry.summary, symbol: "text.bubble") {
              Button(custom ? "Edit…" : "Customize…") { editor = .prompt(entry) }
              if custom && kind != .builtin {
                removeButton {
                  removal = .init(title: "Remove \(entry.name)?", message: "Remove the custom prompt. Any built-in prompt of the same name becomes available again.") {
                    store.perform { try store.removePrompt(entry) }
                  }
                }
              }
            }
          }
        }
      }
    }
  }

  private var skills: some View {
    MacSettingsPane(store: store, title: "Skills", managesSkills: true, addTitle: "Create Skill…", add: { editor = .skill(nil) }) {
      Section {
        HStack {
          Button("Import Skill…", systemImage: "square.and.arrow.down", action: store.importSkill)
          Spacer()
          Button("Show Skills Folder") {
            store.perform {
              let url = try store.skillsRoot(create: true)
              try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
              NSWorkspace.shared.open(url)
            }
          }
        }
        Text(store.box == nil
          ? "Workspace skills override global skills with the same name. Editing keeps supporting files."
          : "These skills belong to the box’s " + (store.box?.sharedConfigurationDirectory == nil ? "private home." : "shared host home."))
          .font(.caption).foregroundStyle(.secondary)
      }
      if store.skills.isEmpty { Text("No skills in this scope. Create one or import an existing skill folder.").foregroundStyle(.secondary) }
      ForEach(store.skills) { skill in
        MacSettingsRow(title: skill.name, detail: skill.description, symbol: "sparkles") {
          Button("Edit…") { editor = .skill(skill) }
          removeButton {
            removal = .init(title: "Remove \(skill.name)?", message: "Delete this skill folder, including its supporting files: \(skill.directoryURL.path)") {
              store.perform { try AgentSkillManager.remove(skill); try store.reloadSkills() }
            }
          }
        }
      }
    }
  }

  private func removeButton(_ action: @escaping () -> Void) -> some View {
    Button("Remove…", role: .destructive, action: action)
  }
}

private struct MacSettingsScopePicker: View {
  let store: MacSettingsStore
  @State private var showing = false
  @State private var query = ""
  @FocusState private var searchFocused: Bool

  private func select(_ scope: MacSettingsScope) {
    showing = false
    guard store.scopeID != scope.id else { return }
    store.scopeID = scope.id
    store.reload()
  }

  private var matches: [MacSettingsScope] {
    guard !query.isEmpty else { return store.scopes }
    return store.scopes.filter {
      $0.name.localizedCaseInsensitiveContains(query) || $0.cwd?.localizedCaseInsensitiveContains(query) == true
    }
  }

  var body: some View {
    Button {
      query = ""
      showing = true
    } label: {
      HStack {
        Image(systemName: store.scope?.cwd == nil ? "globe" : "folder")
        Text(store.scope?.name ?? "Choose configuration").lineLimit(1).truncationMode(.middle)
        Image(systemName: "chevron.down").font(.caption)
      }
    }
    .accessibilityLabel("Configuration")
    .accessibilityValue(store.scope?.name ?? "")
    .help("Choose global or workspace settings")
    .popover(isPresented: $showing) {
      VStack(spacing: 0) {
        TextField("Find a workspace by name or path", text: $query)
          .focused($searchFocused)
          .onAppear { searchFocused = true }
          .onSubmit { if matches.count == 1, let match = matches.first { select(match) } }
          .padding(10)
        Divider()
        List(matches) { scope in
          Button { select(scope) } label: {
            HStack {
              Image(systemName: scope.cwd == nil ? "globe" : "folder").foregroundStyle(.secondary)
              VStack(alignment: .leading) {
                Text(scope.name)
                Text(scope.cwd ?? scope.url.path).font(.caption).foregroundStyle(.secondary)
                  .lineLimit(1).truncationMode(.middle)
              }
              Spacer()
              if store.scopeID == scope.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
          }.buttonStyle(.plain)
        }
        .overlay {
          if matches.isEmpty { Text("No matching workspaces").foregroundStyle(.secondary) }
        }
      }
      .frame(width: 420, height: 360)
      .onExitCommand { showing = false }
    }
  }
}

private struct MacSettingsPane<Content: View>: View {
  @Bindable var store: MacSettingsStore
  let title: String
  var managesSkills = false
  let addTitle: String
  let add: () -> Void
  @ViewBuilder let content: () -> Content

  private var available: Bool { managesSkills ? store.skillsAvailable : store.document != nil }

  var body: some View {
    VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("Configuration").foregroundStyle(.secondary)
          MacSettingsScopePicker(store: store)
          Spacer()
          Button("Reload", systemImage: "arrow.clockwise", action: store.reload).labelStyle(.iconOnly).help("Reload settings from disk")
        }
        if let box = store.box {
          Text(box.sharedConfigurationDirectory == nil
            ? "This configuration is private to the project box."
            : "This box shares its configuration with the host. Edits affect both.")
        }
        if !managesSkills, let url = store.document?.url {
          Text(url.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            .textSelection(.enabled).help(url.path)
        }
        if !managesSkills, store.isNewWorkspace {
          Text("Saving creates workspace settings from the current global configuration.").font(.caption).foregroundStyle(.secondary)
        }
        HStack {
          Text(title).font(.headline)
          Spacer()
          Button(addTitle, systemImage: "plus", action: add)
            .buttonStyle(.borderedProminent).disabled(!available)
        }.padding(.top, 8)
      }.padding()
      if available {
        Form { content() }.formStyle(.grouped)
      } else {
        ContentUnavailableView {
          Label("Configuration unavailable", systemImage: "exclamationmark.triangle")
        } description: {
          Text("Choose another configuration or correct the file and reload.")
        } actions: {
          if store.scopeID != store.globalURL.path {
            Button("Edit Global Settings") { store.scopeID = store.globalURL.path; store.reload() }
          }
        }
      }
      if let notice = store.notice { Text(notice).font(.caption).foregroundStyle(.secondary).padding() }
    }
  }
}

private struct MacSettingsRow<Actions: View>: View {
  let title: String
  let detail: String
  let symbol: String
  @ViewBuilder let actions: Actions

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 22)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.body.weight(.medium))
        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
      }.frame(maxWidth: .infinity, alignment: .leading)
      HStack(spacing: 8) { actions }.buttonStyle(.bordered).fixedSize()
    }.padding(.vertical, 4)
  }
}

private struct MacHostEditor: View {
  let workspace: MacWorkspace
  let host: ACPRemoteHost
  @State private var name: String
  @State private var url: String
  @State private var cwd: String
  @State private var agentAccess: Bool

  init(workspace: MacWorkspace, host: ACPRemoteHost) {
    self.workspace = workspace
    self.host = host
    _name = State(initialValue: host.name)
    _url = State(initialValue: host.url.absoluteString)
    _cwd = State(initialValue: host.cwd)
    _agentAccess = State(initialValue: host.agentAccess == true)
  }

  var body: some View {
    MacSettingsSheet(title: "Edit Host", save: {
      guard let endpoint = try MacSettingsValues.url(url) else { throw JSONRPCError.invalidParams("Enter the host endpoint") }
      let (name, cwd, agentAccess) = (name, cwd, agentAccess)
      let host = host
      try await workspace.backend.withHostStore {
        try $0.update(host, name: name, url: endpoint, cwd: cwd, agentAccess: agentAccess)
      }
      try await workspace.backend.readHosts()
      for chat in workspace.conversations where chat.hostID == host.id { chat.hostName = name }
    }) {
      Form {
        TextField("Name", text: $name)
        LabeledContent("Backend", value: (host.backend ?? .acp).rawValue)
        TextField("Endpoint", text: $url)
        TextField("Default working directory", text: $cwd)
        Toggle("Allow agents to use this host", isOn: $agentAccess)
        Text("Connection changes apply to new connections. Credentials are retained; use Connect Host to import a new pairing profile when credentials change.")
          .font(.caption).foregroundStyle(.secondary)
      }.formStyle(.grouped)
    }
  }
}
