import MaiACP
import MaiCore
import MaiForge
import SwiftUI

extension Project {
  func matches(_ query: String) -> Bool {
    query.isEmpty || [title, hostName, cwd, folderName ?? "", repo.isEmpty ? "" : kind.rawValue]
      .contains { $0.localizedCaseInsensitiveContains(query) }
  }
}

struct ProjectLabel: View {
  let project: Project
  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: project.systemImage).font(.title3).foregroundStyle(.tint)
        .frame(width: 24).padding(.top, 2).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(project.title).font(.headline)
        Text([project.repo.isEmpty ? "" : project.kind.rawValue, project.hostName]
          .filter { !$0.isEmpty }.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary)
        if !project.cwd.isEmpty { Text(project.cwd).font(.caption.monospaced()).lineLimit(1) }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
  }
}

struct SettingsView: View {
  enum Page: String, CaseIterable, Identifiable {
    var id: String { rawValue }
    case projects = "Projects", connections = "Connections", app = "App"
  }

  @State private var page: Page
  @State private var adding = false
  @State private var connectionQuery = ""

  init(initial: Page = .app) {
    _page = State(initialValue: initial)
  }

  @Environment(Desk.self) private var desk
  @State private var details: Project?
  @State private var editing: Project?
  @State private var removing: Project?
  @State private var connecting: Connection?
  @State private var browsing: Connection?
  @State private var disconnecting: Connection?
  @State private var query = ""
  @AppStorage("discussion.font") private var discussionFont = DiscussionFont.system
  @AppStorage("markdown.wrapCode") private var wrapCode = false
  @AppStorage("diff.wrapLines") private var wrapDiffs = false
  @AppStorage("files.wrapLines") private var wrapFiles = true

  private var starting: Bool { desk.projects.isEmpty && desk.connections.isEmpty }

  var body: some View {
    VStack(spacing: 0) {
      if starting {
        welcome
      } else {
        Picker("Settings", selection: $page) {
          ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 8)
        switch page {
        case .app: preferences
        case .connections: connections
        case .projects: projects
        }
      }
    }
    .navigationDestination(item: $details) { ProjectDetails(project: $0) }
    .navigationTitle(starting ? "" : "Settings").navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarLeading) {
        if starting {
          NavigationLink { preferences.navigationTitle("App settings") } label: {
            Label("App settings", systemImage: "gearshape")
          }
        } else if page == .connections && !desk.connections.isEmpty {
          Menu("Add connection", systemImage: "plus") { addConnection }
        }
      }
    }
    .navigationDestination(isPresented: $adding) { AddProject() }
    .sheet(item: $connecting) { ConnectionForm(connection: $0) }
    .sheet(item: $browsing) { source in
      NavigationStack { ConnectionBrowser(connection: source, close: { browsing = nil }) }
    }
    .sheet(item: $editing) { ProjectForm(project: $0) }
    .confirmationDialog("Remove connection?", isPresented:
      Binding(get: { disconnecting != nil }, set: { if !$0 { disconnecting = nil } }),
      presenting: disconnecting) { source in
        Button("Remove \(source.name)", role: .destructive) {
          Task { do { try await desk.remove(source) } catch { desk.failure = error.localizedDescription } }
        }
      }
    .confirmationDialog("Remove saved project and local tasks?", isPresented:
      Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible,
      presenting: removing) { project in
        Button("Remove \(project.title)", role: .destructive) {
          Task { do { try await desk.remove(project) } catch { desk.failure = error.localizedDescription } }
        }
      }
  }

  private var welcome: some View {
    ScrollView {
      VStack(spacing: 24) {
        VStack(spacing: 10) {
          if let icon = UIImage(named: "AppIcon60x60") {
            Image(uiImage: icon).resizable().frame(width: 76, height: 76)
              .clipShape(RoundedRectangle(cornerRadius: 17)).accessibilityHidden(true)
          }
          Text("ForgeMai").font(.largeTitle.bold())
          Text("Choose how to open your first project.").foregroundStyle(.secondary)
        }.multilineTextAlignment(.center)
        VStack(spacing: 12) {
          startOption("Pair a pmai machine", "Scan a QR code to work with files, chats and tasks.", "qrcode.viewfinder") {
            connecting = Connection(kind: .machine, name: "")
          }
          startOption("Connect GitHub", "Use a token to browse repositories, issues and pull requests.", "key") {
            connecting = Connection(kind: .github, name: "")
          }
          startOption("Open a repository", "Enter a GitHub, GitLab or Gitea project by name.", "folder") {
            editing = Project()
          }
        }
        privacyPolicy
      }.frame(maxWidth: 480).padding(.horizontal, 20).padding(.vertical, 30)
        .frame(maxWidth: .infinity)
    }
  }

  private func startOption(_ title: String, _ detail: String, _ icon: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 14) {
        Image(systemName: icon).font(.title2).foregroundStyle(.tint).frame(width: 28)
        VStack(alignment: .leading, spacing: 4) {
          Text(title).font(.headline)
          Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
      }.padding(16).background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
    }.buttonStyle(.plain)
  }

  private var privacyPolicy: some View {
    NavigationLink("Privacy Policy") {
      ScrollView {
        if let url = Bundle.main.url(forResource: "Privacy", withExtension: "txt"),
           let policy = try? String(contentsOf: url, encoding: .utf8) {
          Text(policy).textSelection(.enabled).padding()
        }
        Link("Contact support", destination: URL(string: "https://github.com/trufae/pmai/issues")!)
          .padding(.bottom)
      }
      .navigationTitle("Privacy Policy")
    }
  }

  private var appVersion: String {
    let info = Bundle.main.infoDictionary
    let version = info?["CFBundleShortVersionString"] as? String ?? "—"
    guard let build = info?["CFBundleVersion"] as? String else { return version }
    return "\(version) (\(build))"
  }

  private var preferences: some View {
    List {
      Section {
        QuietActivityToggle()
      } header: { Text("Chats") } footer: {
        Text("Quiet mode groups tools and reasoning in one expandable row.")
      }
      if let host = desk.projects.first(where: { !$0.hostName.isEmpty }) {
        ChatDefaultsButton(project: host, scope: .global)
      }
      NavigationLink { PromptSettings() } label: { Label("Chat prompts", systemImage: "text.bubble") }
      Section("Bodies and comments") {
        Picker("Font", selection: $discussionFont) {
          ForEach(DiscussionFont.allCases, id: \.self) { font in
            Text(font.rawValue).tag(font)
          }
        }
      }
      Section("Text wrapping") {
        Toggle("Source files", isOn: $wrapFiles)
        Toggle("Diffs", isOn: $wrapDiffs)
        Toggle("Markdown code blocks", isOn: $wrapCode)
      }
      DisclosureGroup("PocketMai providers") {
        ForEach(desk.profiles) { profile in
          LabeledContent(profile.displayName ?? profile.id, value: profile.defaultModel ?? "")
        }
        if desk.profiles.isEmpty {
          Text("Share compatible profiles in PocketMai → Settings → Providers. Remote agents use their host’s model.")
            .font(.footnote).foregroundStyle(.secondary)
        }
      }
      Section("Versions") {
        LabeledContent("ForgeMai", value: appVersion)
        LabeledContent("MaiCore", value: MaiCoreRelease.version)
        LabeledContent("Forwiroh", value: ForwirohRemote.version)
      }.textSelection(.enabled)
      privacyPolicy
    }
  }

  @ViewBuilder private var addConnection: some View {
    Button("Pair pmai machine", systemImage: "qrcode.viewfinder") {
      connecting = Connection(kind: .machine, name: "")
    }
    Button("Add GitHub account", systemImage: "key") {
      connecting = Connection(kind: .github, name: "")
    }
  }

  @ViewBuilder private var connections: some View {
    if desk.connections.isEmpty {
      ContentUnavailableView {
        Label("No connections", systemImage: "network")
      } actions: {
        addConnection
      }
    } else {
      List {
        let matches = desk.connections.filter {
          connectionQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(connectionQuery)
        }
        if matches.isEmpty { ContentUnavailableView.search(text: connectionQuery) }
        ForEach(matches) { source in
          Button { browsing = source } label: {
            HStack {
              Label(source.name, systemImage: source.kind == .machine ? "desktopcomputer" : "chevron.left.forwardslash.chevron.right")
              Spacer()
              Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
            }.contentShape(Rectangle())
          }.buttonStyle(.plain)
          .contextMenu {
            Button(source.kind == .machine ? "Pair again" : "Update token", systemImage: "key") { connecting = source }
            Button("Remove", systemImage: "trash", role: .destructive) { disconnecting = source }
          }
          .swipeActions {
            Button("Remove", role: .destructive) { disconnecting = source }
            Button(source.kind == .machine ? "Pair again" : "Update token") { connecting = source }
          }
        }
      }
      .bottomSearch(text: $connectionQuery, prompt: "Search connections")
    }
  }

  private var projects: some View {
    List {
      Button { adding = true } label: {
        Label("Add project", systemImage: "plus").font(.headline)
          .frame(maxWidth: .infinity, minHeight: 32)
      }
      .listRowBackground(Color.accentColor.opacity(0.13))
      let matches = desk.projects.filter { $0.matches(query) }
      let pinned = matches.filter { $0.pinned == true }
      let others = matches.filter { $0.pinned != true }
      if !pinned.isEmpty { Section("Pinned") { rows(pinned) } }
      if !others.isEmpty {
        Section("Projects") { rows(others) }
      }
      if !query.isEmpty && matches.isEmpty { Text("No matching saved projects.") }
    }
    .bottomSearch(text: $query, prompt: "Search projects")
  }

  private func rows(_ projects: [Project]) -> some View {
    ForEach(projects) { project in
      HStack {
        Button { desk.choose(project) } label: { ProjectLabel(project: project) }.buttonStyle(.plain)
        if project.id == desk.current?.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
        Button(project.pinned == true ? "Unpin" : "Pin", systemImage: project.pinned == true ? "pin.fill" : "pin") {
          desk.pin(project)
        }.labelStyle(.iconOnly).buttonStyle(.borderless)
        Menu {
          Button("Project details", systemImage: "info.circle") { details = project }
          Button("Edit project", systemImage: "pencil") { editing = project }
          Button("Remove project", systemImage: "trash", role: .destructive) { removing = project }
        } label: {
          Label("Project actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly).frame(minWidth: 40, minHeight: 44)
        }
      }
      .swipeActions { Button("Remove", role: .destructive) { removing = project } }
    }
  }
}

struct LinkMachine: View {
  let project: Project
  @State private var linking = false

  var body: some View {
    Button("Link a machine", systemImage: "desktopcomputer") { linking = true }
      .buttonStyle(.borderedProminent)
      .sheet(isPresented: $linking) { ProjectForm(project: project, linking: true) }
  }
}

struct ProjectForm: View {
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State var project = Project()
  var linking = false
  @State private var pairing: Connection?
  @State private var keys = Credentials()
  @State private var browsing: Connection?
  @State private var errorText = ""
  @State private var loading = true
  @State private var saving = false
  private var editing: Bool { desk.projects.contains { $0.id == project.id } }
  private var hasRepo: Bool { desk.projects.first { $0.id == project.id }?.repo == project.repo && !project.repo.isEmpty }
  private var github: Bool { project.kind == .github && project.server == ForgeKind.github.defaultServer }

  var body: some View {
    NavigationStack {
      Form {
        if linking {
          Section {
            Text(project.title).font(.headline)
          } footer: {
            Text("Choose the folder for this repository on your machine, then save the link.")
          }
        }
        if !linking {
          Section("Repository") {
            if project.followsOrigin == true && !project.repo.isEmpty {
              Text("Linked from Git origin").foregroundStyle(.secondary)
              Button("Unlink repository") {
                project.repo = ""
                project.accountID = nil
                project.followsOrigin = false
              }
            }
            if project.repo.isEmpty && !project.hostName.isEmpty {
              Toggle("Link GitHub from Git origin", isOn: Binding(get: { project.detectsOrigin },
                set: { project.followsOrigin = $0 }))
            }
            if !hasRepo {
              ForEach(desk.connections.filter { $0.kind == .github }) { source in
                Button("Browse \(source.name)") { browsing = source }
              }
            }
            Picker("Service", selection: $project.kind) {
              ForEach(ForgeKind.allCases, id: \.self) { Text($0.rawValue) }
            }
            .disabled(hasRepo)
            .onChange(of: project.kind) { project.server = project.kind.defaultServer }
            if hasRepo {
              Text(project.repo).textSelection(.enabled)
              if project.server != project.kind.defaultServer { Text(project.server).foregroundStyle(.secondary) }
            } else {
              TextField("owner/repository", text: $project.repo)
              DisclosureGroup(project.server == project.kind.defaultServer ? "Server" : project.server) {
                TextField("HTTPS server", text: $project.server).keyboardType(.URL)
              }
              .onChange(of: project.server) { keys.token = ""; if !github { project.accountID = nil } }
            }
            if github && project.useRemoteGH != true && !desk.githubAccounts.isEmpty {
              Picker("Authentication", selection: $project.accountID) {
                Text("Project token or public").tag(nil as UUID?)
                ForEach(desk.connections.filter { $0.kind == .github }) { Text($0.name).tag(Optional($0.id)) }
              }
            }
          }
          if project.useRemoteGH != true && project.accountID == nil && !project.repo.isEmpty {
            TokenField(token: $keys.token, github: github)
          }
        }
        if linking || editing || !project.hostName.isEmpty {
          Section("Remote pmai") { machineOptions }
        } else {
          DisclosureGroup("Link a machine (optional)") { machineOptions }
        }
        if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
      }
      .disabled(loading || saving)
      .textInputAutocapitalization(.never).autocorrectionDisabled()
      .navigationTitle(linking ? "Link a machine" : editing ? "Edit project" : "New project").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { save() }.disabled(loading || saving || ((linking || project.repo.isEmpty) && project.hostName.isEmpty))
        }
      }
      .interactiveDismissDisabled(saving)
      .sheet(item: $pairing) { source in
        ConnectionForm(connection: source) { selected in
          selectFolder(selected)
          pairing = nil
        }
      }
      .sheet(item: $browsing) { source in
        NavigationStack {
          ConnectionBrowser(connection: source, close: { browsing = nil }) { selected in
            if source.kind == .machine {
              selectFolder(selected)
            } else {
              project.kind = .github
              project.server = ForgeKind.github.defaultServer
              project.repo = selected.repo
              project.accountID = source.id
            }
            browsing = nil
          }
        }
      }
      .task {
        do {
          if editing { keys = try await desk.credentials(project.id) }
          loading = false
        } catch { errorText = error.localizedDescription }
      }
    }
  }

  @ViewBuilder private var machineOptions: some View {
    if !project.hostName.isEmpty {
      LabeledContent("Machine", value: project.hostName)
      if project.supportsRemoteGH {
        Toggle("Use GitHub CLI on this machine", isOn: Binding(get: { project.useRemoteGH == true },
          set: { project.useRemoteGH = $0 ? true : nil }))
        if project.useRemoteGH == true {
          Text("Uses the machine’s signed-in gh account for GitHub reads and writes. Requires run_shell.")
            .font(.footnote).foregroundStyle(.secondary)
        }
      }
      TextField("Remote checkout", text: $project.cwd)
      if !linking && !project.repo.isEmpty {
        Button("Unlink machine") {
          project.followsOrigin = false
          project.useRemoteGH = nil
          project.machineID = nil
          project.cwd = ""
          project.hostName = ""
          project.folderName = nil
          keys.host = nil
        }
      }
    }
    ForEach(desk.connections.filter { $0.kind == .machine }) { source in
      Button("Choose folder on \(source.name)", systemImage: "folder") { browsing = source }
    }
    if project.hostName.isEmpty {
      Button("Pair a pmai machine", systemImage: "qrcode.viewfinder") {
        pairing = Connection(kind: .machine, name: "")
      }
    }
  }

  private func selectFolder(_ selected: Project) {
    if project.machineID != selected.machineID { project.useRemoteGH = nil }
    project.machineID = selected.machineID
    project.hostName = selected.hostName
    project.cwd = selected.cwd
    project.folderName = selected.folderName
    keys.host = nil
  }

  private func save() {
    saving = true
    Task {
      defer { saving = false }
      do {
        if !project.supportsRemoteGH { project.useRemoteGH = nil }
        project.repo = project.repo.trimmingCharacters(in: .whitespacesAndNewlines)
        if !project.repo.isEmpty {
          _ = try Forge(project.kind, server: project.server, project: project.repo)
        } else {
          guard !project.hostName.isEmpty else { throw ForgeError.invalidProject }
          project.accountID = nil
          keys.token = ""
        }
        if !project.hostName.isEmpty && !RemoteWorkspacePath.isAbsolute(project.cwd) {
          throw JSONRPCError.invalidParams("Enter an absolute path on the remote host.")
        }
        let original = desk.projects.first { $0.id == project.id }
        if !project.repo.isEmpty && (original?.repo != project.repo || (!keys.token.isEmpty && project.accountID == nil)) {
          project.followsOrigin = false
        }
        keys.token = project.accountID == nil ? keys.token.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let previous = desk.tab
        try await desk.put(project, credentials: keys)
        if linking { desk.tab = previous }
        dismiss()
      } catch { errorText = error.localizedDescription }
    }
  }
}
