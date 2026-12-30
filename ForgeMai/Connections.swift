import MaiACP
import MaiCoding
import MaiCore
import MaiForge
import MaiWorkspaceUI
import SwiftUI
import VisionKit

struct TokenField: View {
  @Binding var token: String
  var github = true
  @State private var access = Access.contributor

  private enum Access: String, CaseIterable {
    case read = "Read only", contributor = "Contributor", all = "All features"

    var url: URL {
      var form = URLComponents(string: "https://github.com/settings/personal-access-tokens/new")!
      var permissions = ["issues", "pull_requests", "contents", "actions", "repository_advisories"]
      if self == .all { permissions.append("administration") }
      form.queryItems = [URLQueryItem(name: "name", value: "ForgeMai")] +
        permissions.map { URLQueryItem(name: $0, value: self == .read ? "read" : "write") }
      return form.url!
    }
  }

  var body: some View {
    Section {
      if github && token.isEmpty {
        Picker("Access", selection: $access) {
          ForEach(Access.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        if access == .all {
          Text("Editing the repository description requires Administration write access. This also allows changes to other repository settings.")
            .font(.footnote).foregroundStyle(.secondary)
        }
        Link("Create token on GitHub", destination: access.url)
      }
      HStack {
        SecureField("Personal access token", text: $token)
        if token.isEmpty {
          PasteButton(payloadType: String.self) { values in
            token = values.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          }
        }
      }
      if !token.isEmpty { Button("Clear token", role: .destructive) { token = "" } }
      if github {
        Link("Manage existing tokens", destination: URL(string: "https://github.com/settings/personal-access-tokens")!)
      }
    } footer: {
      if github && token.isEmpty {
        Text(access == .read
          ? "Select the owner and repositories on GitHub, then generate and paste the read-only token."
          : "Select the owner and repositories on GitHub. Review write access to issues, pull requests, contents, Actions and advisories, then generate and paste the token.")
      }
    }
  }
}

struct ConnectionForm: View {
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State var connection: Connection
  var select: ((Project) -> Void)? = nil
  @State private var token = ""
  @State private var link = ""
  @State private var scanning = false
  @State private var saving = false
  @State private var error = ""
  @State private var saved = false
  private var machine: Bool { connection.kind == .machine }
  private var profile: ACPRemoteConnection? {
    try? ACPRemoteConnection.parse(link.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  var body: some View {
    NavigationStack {
      Form {
        if machine {
          Section {
            if DataScannerViewController.isSupported {
              Button("Scan host QR code", systemImage: "qrcode.viewfinder") { scanning = true }
            }
            if let profile {
              LabeledContent("Host", value: profile.name)
              Text(profile.cwd).font(.caption.monospaced())
              Button("Clear connection link") { link = "" }
            } else {
              SecureField("Paste pmai-acp:// connection link", text: $link)
            }
          } footer: {
            Text("Run /remote serve --path . in pmai. Scan or paste the link, tap Pair, then approve with /remote accept on the machine.")
          }
        } else {
          TextField("Account label", text: $connection.name)
          TokenField(token: $token)
        }
        if saving { ProgressView(machine ? "Waiting for host approval…" : "Saving…") }
        if !error.isEmpty { Text(error).foregroundStyle(.red) }
      }
      .disabled(saving)
      .textInputAutocapitalization(.never).autocorrectionDisabled()
      .navigationTitle(machine ? "Pair pmai machine" : "GitHub account")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
        ToolbarItem(placement: .confirmationAction) {
          Button(machine ? "Pair" : "Save") { save() }
            .disabled(saving || (machine ? profile == nil : token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
        }
      }
      .interactiveDismissDisabled(saving)
      .sheet(isPresented: $scanning) {
        HostQRScanner { code in
          scanning = false
          guard (try? ACPRemoteConnection.parse(code)) != nil else {
            error = "Scan the connection QR code from /remote serve."
            return
          }
          error = ""
          link = code
        } onFailure: { message in
          scanning = false
          error = message
        }
      }
      .navigationDestination(isPresented: $saved) {
        ConnectionBrowser(connection: connection, close: { dismiss() }, select: select)
      }
    }
  }

  private func save() {
    saving = true
    Task {
      defer { saving = false }
      do {
        var keys = Credentials()
        if machine {
          let host = try await CodingWorkspace.pair(link, id: connection.id)
          keys.host = host
          connection.name = host.name
        } else {
          keys.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
          if connection.name.isEmpty { connection.name = "GitHub" }
        }
        try await desk.store(connection, keys: keys)
        saved = true
      } catch { self.error = error.localizedDescription }
    }
  }
}

extension Connection {
  func projects(using keys: Credentials) async throws -> [Project] {
    guard let host = keys.host, case .remote(let client, _) = try host.workspace() else {
      throw JSONRPCError.invalidParams("Pair this machine again.")
    }
    var folders: [ACPWorkspaceFolder]
    do { folders = try await client.workspace()?.folders ?? [] }
    catch { await client.disconnect(); throw error }
    await client.disconnect()
    if !folders.contains(where: { $0.cwd == host.cwd }) {
      folders.insert(.init(cwd: host.cwd, name: (host.cwd as NSString).lastPathComponent), at: 0)
    }
    return folders.map {
      Project(cwd: $0.cwd, hostName: name, machineID: id, folderName: $0.name)
    }
  }
}

struct ConnectionBrowser: View {
  let connection: Connection
  let close: () -> Void
  var select: ((Project) -> Void)? = nil
  @Environment(Desk.self) private var desk
  @State private var query = ""
  @State private var items: [Project] = []
  @State private var loading = false
  @State private var offline = false
  @State private var failedPage = 1
  @State private var error = ""
  @State private var next: Int?
  private var machine: Bool { connection.kind == .machine }

  var body: some View {
    List {
      let matches = items.filter { $0.matches(query) }
      if !query.isEmpty && matches.isEmpty && !loading && !offline && error.isEmpty {
        ContentUnavailableView.search(text: query).listRowSeparator(.hidden)
      }
      ForEach(matches) { project in
        HStack {
          Button {
            if let select { select(project) } else { open(project) }
          } label: { ProjectLabel(project: project) }.buttonStyle(.plain)
          Spacer()
          if select == nil {
            Button("Pin and open", systemImage: "pin") { open(project, pin: true) }
              .labelStyle(.iconOnly).buttonStyle(.borderless)
          }
        }
      }
      if !error.isEmpty {
        Text(error).foregroundStyle(.red)
      } else if !loading && !offline && items.isEmpty && query.isEmpty { Text("No projects available.") }
      if let next, !loading { Button("Load more") { Task { await load(next) } } }
    }
    .listStyle(.plain)
    .loadAtBottom { if let next, !loading && !offline { await load(next) } }
    .navigationTitle(connection.name).syncing(loading && !offline && items.isEmpty)
    .offlineIndicator(offline) { await load(failedPage) }
    .navigationBarTitleDisplayMode(.inline)
    .bottomSearch(text: $query, prompt: machine ? "Search projects" : "Search loaded repositories")
    .toolbar { Button("Done") { close() } }
    .task { if items.isEmpty { await load(1) } }
    .refreshable { await load(1) }
  }

  private func open(_ project: Project, pin: Bool = false) {
    Task {
      do { try await desk.open(project, pin: pin); close() }
      catch { self.error = error.localizedDescription }
    }
  }

  private func load(_ page: Int) async {
    guard !loading else { return }
    loading = true
    error = ""
    defer { loading = false }
    do {
      let keys = try await desk.credentials(connection.id)
      if machine {
        items = try await connection.projects(using: keys)
      } else {
        let result = try await Forge.githubRepositories(token: keys.token, page: page)
        if page == 1 { items = [] }
        let existing = Set(items.map(\.repo))
        items += result.items.filter { !existing.contains($0) }.map { Project(repo: $0, accountID: connection.id) }
        next = result.hasMore ? page + 1 : nil
      }
      offline = false
    } catch {
      guard !Task.isCancelled else { return }
      failedPage = page
      offline = connectionLost(error)
      self.error = offline ? "" : error.localizedDescription
    }
  }
}
