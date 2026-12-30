import MaiCoding
import MaiForge
import SwiftUI

struct Inbox: View {
  let project: Project
  @Environment(Desk.self) private var desk
  @State private var board = Board.pulls
  @State private var closed = false
  @State private var query = ""
  @State private var items: [Ticket] = []
  @State private var next: Int?
  @State private var loading = false
  @State private var failure = ""
  @State private var editing = false
  @State private var generation = UUID()
  @State private var refresh = UUID()
  private var boards: [Board] { project.kind == .gitea ? [.pulls, .issues] : Board.allCases }
  private var isGHSA: Bool { board == .advisories && project.kind == .github }

  var body: some View {
    List {
      if project.kind == .github && project.server == ForgeKind.github.defaultServer &&
        desk.githubAccounts.count > 1 {
        Menu {
          ForEach(desk.githubAccounts) { account in
            Button(account.name) { desk.selectAccount(account, for: project) }
          }
        } label: {
          Label(desk.githubAccounts.first { $0.id == project.accountID }?.name ?? "Choose GitHub account",
            systemImage: "person.crop.circle")
        }
      }
      Picker("Queue", selection: $board) {
        ForEach(boards, id: \.self) { board in
          Text(board == .advisories && project.kind == .gitlab ? "Confidential" : board.rawValue).tag(board)
        }
      }.pickerStyle(.segmented).listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
      Section(isGHSA ? "Security advisories" : closed ? "Closed" : "Open") {
        ForEach(items.filter(matches)) { item in
          NavigationLink {
            TicketDetail(project: project, ticket: item) { refresh = UUID() }
          } label: { row(item) }
        }
        if loading { ProgressView() }
        else if !failure.isEmpty {
          Text(failure).foregroundStyle(.secondary)
          Button("Retry") { refresh = UUID() }
        } else if items.isEmpty { Text("Nothing here").foregroundStyle(.secondary) }
        if let next, !loading { Button("Load more") { Task { await load(next) } } }
        if isGHSA && !loading && project.server == ForgeKind.github.defaultServer {
          DisclosureGroup("Missing private advisories?") {
            Text("Check that your GitHub account can access these advisories and that its token includes this repository with Repository security advisories set to Read. Choose Read and write to edit drafts.")
              .font(.footnote)
            Link("Manage GitHub tokens", destination: URL(string: "https://github.com/settings/personal-access-tokens")!)
          }
        }
      }
    }
    .navigationTitle(project.repo).navigationBarTitleDisplayMode(.inline)
    .toolbarTitleMenu {
      let active = Set(desk.runs.filter(\.busy).map { $0.record.project }).union([project.id])
      let unpinned = desk.projects.filter { $0.pinned != true }
      projectChoices("Pinned", desk.projects.filter { $0.pinned == true })
      projectChoices("Active", unpinned.filter { active.contains($0.id) })
      projectChoices("Recent", Array(unpinned.filter { !active.contains($0.id) }.prefix(6)))
    }
    .bottomSearch(text: $query, prompt: "Search loaded \(board.rawValue.lowercased())")
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        if !isGHSA {
          Button(closed ? "Show open" : "Show closed", systemImage: closed ? "archivebox.fill" : "archivebox") {
            closed.toggle()
          }
        }
        if board != .pulls { Button("New", systemImage: "plus") { editing = true } }
      }
    }
    .sheet(isPresented: $editing) {
      TicketForm(project: project, board: board, item: nil) { _ in refresh = UUID() }
    }
    .onChange(of: board) { query = ""; closed = false }
    .task(id: "\(board)-\(closed)-\(refresh)") { await load(1) }
    .refreshable { await load(1) }
  }

  @ViewBuilder private func projectChoices(_ title: String, _ choices: [Project]) -> some View {
    if !choices.isEmpty {
      Section(title) {
        ForEach(choices) { choice in
          Button {
            desk.choose(choice)
            if !choice.repo.isEmpty { desk.tab = 0 }
          } label: {
            let name = choice.hostName.isEmpty ? choice.title : "\(choice.title) · \(choice.hostName)"
            Label(name, systemImage: choice.id == project.id ? "checkmark" : choice.repo.isEmpty ? "folder" : "tray")
          }
        }
      }
    }
  }

  private func matches(_ item: Ticket) -> Bool {
    query.isEmpty || ([item.id, item.title, item.author, item.severity ?? "", item.state] + (item.labels ?? []))
      .contains { $0.localizedCaseInsensitiveContains(query) }
  }

  private func row(_ item: Ticket) -> some View {
    let run = desk.runs.first { $0.record.project == project.id && $0.record.context == item.url?.absoluteString && item.url != nil }
    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        Label(item.id.hasPrefix("GHSA-") ? item.id : "#\(item.id)", systemImage: item.board == .advisories ? "lock.shield" :
          item.board == .pulls ? "arrow.triangle.pull" : "circle.dotted")
          .foregroundStyle(.tint)
        Spacer()
        Text(run?.record.state.rawValue ?? item.state).foregroundStyle(.secondary)
      }.font(.caption.weight(.medium))
      Text(item.title).font(.headline).lineLimit(3)
      if let labels = item.labels, !labels.isEmpty {
        Label(labels.joined(separator: " · "), systemImage: "tag").font(.caption).foregroundStyle(.tint)
      }
      HStack {
        Text(item.author)
        Spacer()
        if let severity = item.severity { Text(severity.capitalized).foregroundStyle(.orange) }
        if let head = item.revision { Text(String(head.prefix(7))).monospaced() }
      }.font(.caption).foregroundStyle(.secondary)
    }.padding(.vertical, 4)
  }

  private func load(_ page: Int) async {
    let request = UUID()
    generation = request
    let selected = board
    let archived = closed
    if page == 1 { items = []; next = nil }
    loading = true
    failure = ""
    defer { if generation == request { loading = false } }
    do {
      let forge = try await desk.forge(project)
      let result = try await forge.list(selected, page: page, closed: archived)
      guard !Task.isCancelled, generation == request, selected == board, archived == closed else { return }
      let ids = Set(items.map(\.id))
      items += result.items.filter { !ids.contains($0.id) }
      next = result.hasMore ? page + 1 : nil
    } catch { if generation == request && !Task.isCancelled { failure = error.localizedDescription } }
  }
}

struct TicketForm: View {
  let project: Project
  let board: Board
  let item: Ticket?
  let saved: (Ticket) -> Void
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var title = ""
  @State private var bodyText = ""
  @State private var severity = "moderate"
  @State private var package = ""
  @State private var ecosystem = "other"
  @State private var affected = ""
  @State private var patched = ""
  @State private var busy = false
  @State private var failure = ""
  private var isDraft: Bool { board == .advisories && project.kind == .github }
  private var button: String {
    if item != nil { return "Save" }
    if isDraft { return "Create draft" }
    return board == .advisories ? "Create confidential issue" : "Create issue"
  }

  var body: some View {
    NavigationStack {
      Form {
        Section(project.repo) {
          TextField("Title", text: $title, axis: .vertical)
          TextEditor(text: $bodyText).font(.body.monospaced()).frame(minHeight: 180).autocorrectionDisabled()
        }
        if isDraft && item == nil {
          Section("Affected package") {
            TextField("Package", text: $package)
            TextField("Ecosystem", text: $ecosystem).textInputAutocapitalization(.never)
            Picker("Severity", selection: $severity) {
              ForEach(["low", "moderate", "high", "critical"], id: \.self) { Text($0) }
            }
            TextField("Affected versions", text: $affected)
            TextField("Patched versions", text: $patched)
          }
        }
        if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
        Button(button) { commit() }.disabled(title.isEmpty || (isDraft && bodyText.isEmpty))
      }.disabled(busy)
      .navigationTitle(board == .advisories ? "Private report" : "Issue")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { Button("Cancel") { dismiss() }.disabled(busy) }
      .interactiveDismissDisabled(busy || title != (item?.title ?? "") || bodyText != (item?.body ?? ""))
      .onAppear { title = item?.title ?? ""; bodyText = item?.body ?? ""; package = project.repo }
    }
  }

  private func commit() {
    busy = true
    Task {
      defer { busy = false }
      do {
        let forge = try await desk.forge(project)
        if let item {
          if board == .advisories { try await forge.editDraft(item, title: title, description: bodyText) }
          else { try await forge.update(item, title: title, body: bodyText) }
          saved(item)
        } else if board == .advisories {
          saved(try await forge.draftAdvisory(title: title, description: bodyText, severity: severity,
            package: package, ecosystem: ecosystem, affected: affected, patched: patched))
        } else { saved(try await forge.create(title: title, body: bodyText)) }
        dismiss()
      } catch { failure = error.localizedDescription }
    }
  }
}
