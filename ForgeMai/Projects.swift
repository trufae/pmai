import MaiACP
import MaiCoding
import MaiCore
import MaiForge
import SwiftUI

struct Projects: View {
  @Environment(Desk.self) private var desk
  @State private var editing: Project?
  @State private var removing: Project?

  var body: some View {
    List {
      ForEach(desk.projects) { project in
        HStack {
          Button { desk.choose(project) } label: {
            VStack(alignment: .leading, spacing: 5) {
              Text(project.repo).font(.headline)
              Text([project.kind.rawValue, project.hostName].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.secondary)
              if !project.cwd.isEmpty { Text(project.cwd).font(.caption.monospaced()).lineLimit(1) }
            }
          }.buttonStyle(.plain)
          Spacer()
          if project == desk.current { Image(systemName: "checkmark").foregroundStyle(.tint) }
          Button("Edit") { editing = project }.buttonStyle(.borderless)
        }
        .swipeActions { Button("Remove", role: .destructive) { removing = project } }
      }
      Section("PocketMai providers") {
        ForEach(desk.profiles) { profile in
          LabeledContent(profile.displayName ?? profile.id, value: profile.defaultModel ?? "")
        }
        if desk.profiles.isEmpty {
          Text("Share compatible profiles in PocketMai → Settings → Providers. Remote agents use their host’s model.")
            .font(.footnote).foregroundStyle(.secondary)
        }
      }
    }
    .navigationTitle("Projects")
    .toolbar { Button("Add project", systemImage: "plus") { desk.adding = true } }
    .sheet(item: $editing) { ProjectForm(existing: $0) }
    .confirmationDialog("Remove project, credentials and local tasks?", isPresented:
      Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible,
      presenting: removing) { project in
        Button("Remove \(project.repo)", role: .destructive) {
          Task { do { try await desk.remove(project) } catch { desk.failure = error.localizedDescription } }
        }
      }
  }
}

struct ProjectForm: View {
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var project: Project
  @State private var keys = Credentials()
  @State private var link = ""
  @State private var errorText = ""
  @State private var loading: Bool
  @State private var saving = false
  @State private var signingIn = false
  private let editing: Bool

  init(existing: Project? = nil) {
    _project = State(initialValue: existing ?? Project())
    editing = existing != nil
    _loading = State(initialValue: existing != nil)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section("Repository") {
          Picker("Service", selection: $project.kind) {
            ForEach(ForgeKind.allCases, id: \.self) { Text($0.rawValue) }
          }
          .disabled(editing)
          .onChange(of: project.kind) { project.server = project.kind.defaultServer }
          TextField("HTTPS server", text: $project.server).keyboardType(.URL).disabled(editing)
            .onChange(of: project.server) { keys.token = "" }
          TextField("owner/repository", text: $project.repo).disabled(editing)
        }
        Section("Authentication") {
          if project.kind == .github && project.server == ForgeKind.github.defaultServer {
            Button("Sign in with GitHub", systemImage: "person.badge.key") { signingIn = true }
          }
          SecureField("Access token (optional for public repos)", text: $keys.token)
          if !keys.token.isEmpty { Button("Clear token", role: .destructive) { keys.token = "" } }
        }
        Section {
          if let host = keys.host {
            LabeledContent("Paired with", value: host.name)
            Button("Disconnect", role: .destructive) { keys.host = nil; project.cwd = "" }
          }
          SecureField("Paste pmai-acp:// connection link", text: $link)
          TextField("Remote checkout (optional)", text: $project.cwd)
        } header: { Text("Remote pmai") } footer: {
          Text("Run /remote serve --path . in pmai. Paste the connection link, then approve ForgeMai on the host. Leave the path blank to use the shared folder.")
        }
        if saving { ProgressView("Saving project…") }
        if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
      }
      .disabled(loading || saving)
      .textInputAutocapitalization(.never).autocorrectionDisabled()
      .navigationTitle(editing ? "Edit project" : "New project").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { save() }.disabled(loading || saving || project.repo.isEmpty)
        }
      }
      .interactiveDismissDisabled(saving)
      .sheet(isPresented: $signingIn) { GitHubSignIn(token: $keys.token) }
      .task {
        guard editing else { return }
        do { keys = try await desk.credentials(project); loading = false }
        catch { errorText = error.localizedDescription }
      }
    }
  }

  private func save() {
    saving = true
    Task {
      defer { saving = false }
      do {
        project.repo = project.repo.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try Forge(project.kind, server: project.server, project: project.repo)
        if !link.isEmpty {
          keys.host = try await CodingWorkspace.pair(link, id: project.id)
          link = ""
        }
        project.hostName = keys.host?.name ?? ""
        if let host = keys.host {
          if project.cwd.isEmpty { project.cwd = host.cwd }
          guard RemoteWorkspacePath.isAbsolute(project.cwd) else {
            throw JSONRPCError.invalidParams("Enter an absolute path on the remote host.")
          }
        }
        try await desk.put(project, credentials: keys)
        dismiss()
      } catch { errorText = error.localizedDescription }
    }
  }
}

private struct GitHubSignIn: View {
  @Environment(\.dismiss) private var dismiss
  @Binding var token: String
  @AppStorage("githubClientID") private var clientID = ""
  @State private var includePrivate = false
  @State private var challenge: GitHubLogin.Challenge?
  @State private var active = false
  @State private var errorText = ""

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("OAuth app client ID", text: $clientID)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
          Toggle("Include private repositories", isOn: $includePrivate)
          Link("GitHub OAuth app settings", destination: URL(string: "https://github.com/settings/developers")!)
        } footer: { Text("Enable Device Flow for the OAuth app. Never enter a client secret.") }
        .disabled(active)
        if let challenge {
          Section("Enter this code on GitHub") {
            Text(challenge.code).font(.title.monospaced().bold()).textSelection(.enabled)
            Button("Copy code") { UIPasteboard.general.string = challenge.code }
            Link("Open GitHub in browser", destination: challenge.verificationURL)
            ProgressView("Waiting for authorization…")
          }
        } else {
          Button("Continue with GitHub") { active = true }.disabled(clientID.isEmpty || active)
        }
        if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
      }
      .navigationTitle("Sign in with GitHub").navigationBarTitleDisplayMode(.inline)
      .toolbar { Button("Cancel") { dismiss() } }
      .task(id: active) {
        guard active else { return }
        do {
          let login = GitHubLogin(clientID: clientID)
          let code = try await login.start(privateRepos: includePrivate)
          challenge = code
          let value = try await login.authorize(code)
          try Task.checkCancellation()
          token = value
          dismiss()
        } catch {
          challenge = nil
          active = false
          errorText = error.localizedDescription
        }
      }
    }
  }
}
