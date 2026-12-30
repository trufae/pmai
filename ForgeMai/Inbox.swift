import MaiACP
import MaiCoding
import MaiForge
import SwiftUI

struct Inbox: View {
  let project: Project
  @Environment(Desk.self) private var desk
  @State private var board = Board.pulls
  @State private var state = TicketState.open
  @State private var query = ""
  @State private var items: [Ticket] = []
  @State private var counts: [String: LineCounts] = [:]
  @State private var next: Int?
  @State private var loading = false
  @State private var offline = false
  @State private var failedPage = 1
  @State private var failure = ""
  @State private var editing = false
  @State private var milestones = false
  @State private var conversation: Ticket?
  @State private var renaming: Ticket?
  @State private var assigning: Ticket?
  @State private var labeling: Ticket?
  @State private var generation = UUID()
  @State private var refresh = UUID()
  @State private var loaded: String?
  private var queueKey: String { "\(board)-\(state)-\(refresh)" }
  private var boards: [Board] { project.kind == .gitea ? [.pulls, .issues] : Board.allCases }
  private var isGHSA: Bool { board == .advisories && project.kind == .github }

  var body: some View {
    VStack {
      Picker("Queue", selection: $board) {
        ForEach(boards, id: \.self) { board in
          Text(board == .advisories && project.kind == .gitlab ? "Confidential" : board.rawValue).tag(board)
        }
      }.pickerStyle(.segmented).padding(.horizontal)
      queue
    }
    .navigationTitle(project.repo).navigationBarTitleDisplayMode(.inline)
    .syncing(loading && items.isEmpty && !offline)
    .offlineIndicator(offline) { if !loading { await load(failedPage) } }
    .workspaceSwipes(.inbox)
    .modifier(FloatingSearch(text: $query, prompt: "Search loaded \(board.rawValue.lowercased())"))
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        if !isGHSA {
          Button("Milestones", systemImage: "flag") { milestones = true }
          Menu {
            Picker("State", selection: $state) {
              Text("Open").tag(TicketState.open)
              Text("Closed").tag(TicketState.closed)
              if board == .pulls { Text("Merged").tag(TicketState.merged) }
            }
          } label: {
            HStack(spacing: 4) {
              Text(state.rawValue)
              Image(systemName: "chevron.down").font(.caption2)
            }
          }
        }
        if board != .pulls { Button("New", systemImage: "plus") { editing = true } }
      }
    }
    .sheet(isPresented: $milestones) { Milestones(project: project) { refresh = UUID() } }
    .sheet(isPresented: $editing) {
      TicketForm(project: project, board: board, item: nil) { _ in refresh = UUID() }
    }
    .navigationDestination(item: $conversation) { item in
      TicketDetail(project: project, ticket: item, comments: true) { refresh = UUID() }
    }
    .sheet(item: $assigning) { item in
      Milestones(project: project, ticket: item) { refresh = UUID() }
    }
    .sheet(item: $labeling) { item in
      NavigationStack {
        TicketLabels(project: project, ticket: item) { names in
          if let index = items.firstIndex(where: { $0.id == item.id }) { items[index].labels = names }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) { Button("Done") { labeling = nil } }
        }
      }
    }
    .sheet(item: $renaming) { item in
      TicketForm(project: project, board: .pulls, item: item, titleOnly: true) { updated in
        if let index = items.firstIndex(where: { $0.id == updated.id }) {
          if updated.revision != item.revision { counts[item.id] = nil }
          items[index] = updated
        }
      }
      .presentationDetents([.medium, .large])
    }
    .onChange(of: board) { query = ""; state = .open }
    .task(id: queueKey) { if loaded != queueKey { await load(1) } }
  }

  private var queue: some View {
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
      Section {
        ForEach(items.filter(matches)) { item in
          if item.board != .advisories {
            link(item)
              .contextMenu {
                if item.board == .pulls {
                  Button("View conversation", systemImage: "bubble.left.and.bubble.right") { conversation = item }
                  Button("Edit title", systemImage: "pencil") { renaming = item }
                }
                Button("Milestone", systemImage: "flag") { assigning = item }
                Button("Edit labels", systemImage: "tag") { labeling = item }
                Divider()
                Button("Copy title", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.title }
                if let url = item.url { ShareLink(item: url) }
              } preview: { preview(item) }
              .task(id: item) { await loadCounts(item) }
          } else { link(item) }
        }
        if !failure.isEmpty {
          Text(failure).foregroundStyle(.secondary)
        } else if !loading && !offline && items.isEmpty && next == nil { Text("Nothing here").foregroundStyle(.secondary) }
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
    .contentMargins(.top, 0, for: .scrollContent)
    .refreshable { await load(1) }
  }

  private func matches(_ item: Ticket) -> Bool {
    query.isEmpty || ([item.id, item.title, item.author, item.severity ?? "", item.milestone?.title ?? "", item.state] + (item.labels ?? []))
      .contains { $0.localizedCaseInsensitiveContains(query) }
  }

  private func link(_ item: Ticket) -> some View {
    NavigationLink {
      TicketDetail(project: project, ticket: item) { refresh = UUID() }
    } label: { row(item) }
  }

  private func preview(_ item: Ticket) -> some View {
    let excerpt = String(item.body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
    return VStack(alignment: .leading, spacing: 10) {
      row(item)
      if !excerpt.isEmpty {
        Divider()
        Text((try? AttributedString(markdown: excerpt, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
          ?? AttributedString(excerpt))
          .font(.subheadline).lineLimit(6)
      }
    }
    .padding().frame(width: 310, alignment: .leading)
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
      if let milestone = item.milestone {
        Label(milestone.title, systemImage: "flag").font(.caption).foregroundStyle(.secondary)
      }
      if let labels = item.labels, !labels.isEmpty {
        Label(labels.joined(separator: " · "), systemImage: "tag").font(.caption).foregroundStyle(.tint)
      }
      HStack {
        Text(item.author)
        Spacer()
        if let comments = item.comments, comments > 0 {
          Label(String(comments), systemImage: "bubble.left")
        }
        if item.board == .pulls, let stats = counts[item.id] {
          stats.badge
        }
        if let severity = item.severity { Text(severity.capitalized).foregroundStyle(.orange) }
        if let head = item.revision { Text(String(head.prefix(7))).monospaced() }
      }.font(.caption).foregroundStyle(.secondary)
    }.padding(.vertical, 4)
  }

  private func loadCounts(_ item: Ticket) async {
    guard item.board == .pulls, counts[item.id] == nil else { return }
    let request = loaded
    do {
      let stats: LineCounts
      if let supplied = LineCounts(item) { stats = supplied }
      else { stats = try await LineCounts.fetch(item, from: desk.forge(project)) }
      guard !Task.isCancelled, loaded == request else { return }
      counts[item.id] = stats
    } catch {
      // A missing or restricted patch must not hide an otherwise readable PR.
    }
  }

  private func load(_ page: Int) async {
    let request = UUID()
    generation = request
    let selected = board
    let requestedState = state
    if page == 1 && loaded != queueKey { items = []; counts = [:]; next = nil }
    loading = true
    failure = ""
    defer { if generation == request { loading = false } }
    do {
      let forge = try await desk.forge(project)
      var cursor = page
      var result = try await forge.list(selected, page: cursor, state: requestedState)
      // A server page can contain only merged pulls, or only unmerged ones.
      while result.items.isEmpty && result.hasMore && cursor < page + 4 {
        guard !Task.isCancelled, generation == request else { return }
        cursor += 1
        result = try await forge.list(selected, page: cursor, state: requestedState)
      }
      guard !Task.isCancelled, generation == request, selected == board, requestedState == state else { return }
      offline = false
      if page == 1 {
        let unchanged = Set(items).intersection(result.items)
        let retained = Set(unchanged.map(\.id))
        counts = counts.filter { retained.contains($0.key) }
        loaded = queueKey
        items = []
      }
      let ids = Set(items.map(\.id))
      items += result.items.filter { !ids.contains($0.id) }
      next = result.hasMore ? cursor + 1 : nil
    } catch {
      guard generation == request, !Task.isCancelled else { return }
      failedPage = page
      offline = connectionLost(error)
      failure = offline ? "" : error.localizedDescription
    }
  }
}

private struct LineCounts {
  let added: Int
  let removed: Int

  init?(_ item: Ticket) {
    guard let added = item.additions, let removed = item.deletions else { return nil }
    self.added = added
    self.removed = removed
  }

  private init(patch: String) {
    let lines = WorkspaceChanges.parsePatch(patch).files.lazy.flatMap(\.lines)
    added = lines.count { $0.kind == .addition }
    removed = lines.count { $0.kind == .deletion }
  }

  static func fetch(_ item: Ticket, from forge: Forge) async throws -> Self {
    if forge.kind != .gitlab {
      let detail = try await forge.detail(item)
      guard detail.revision == item.revision else { throw ForgeError.changed }
      if let stats = Self(detail) { return stats }
    }
    try Task.checkCancellation()
    return try await Self(patch: forge.diff(item))
  }

  var badge: some View {
    HStack(spacing: 5) {
      Text("+\(added)").foregroundStyle(.green)
      Text("−\(removed)").foregroundStyle(.red)
    }
    .font(.caption.monospacedDigit().weight(.semibold))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(added) additions, \(removed) deletions")
  }
}

struct TicketForm: View {
  let project: Project
  let board: Board
  let item: Ticket?
  var titleOnly = false
  let saved: (Ticket) -> Void
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var title = ""
  @State private var initialized = false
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
          HStack {
            TextField("Title", text: $title, axis: .vertical)
            EditorAI(project: project, field: "Title", text: $title)
          }
          if !titleOnly {
            MarkdownEditor(project: project, title: "Description", text: $bodyText, minimum: 180)
          }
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
        Button(button) { commit() }.disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
          (titleOnly && title == item?.title) || (isDraft && bodyText.isEmpty))
      }.disabled(busy)
      .navigationTitle(titleOnly ? "Edit title" : board == .advisories ? "Private report" : board == .pulls ? "Edit pull request" : "Issue")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { Button("Cancel") { dismiss() }.disabled(busy) }
      .interactiveDismissDisabled(busy || title != (item?.title ?? "") || bodyText != (item?.body ?? ""))
      .onAppear {
        guard !initialized else { return }
        initialized = true
        title = item?.title ?? ""
        bodyText = item?.body ?? ""
        package = project.repo
      }
    }
  }

  private func commit() {
    busy = true
    Task {
      defer { busy = false }
      do {
        let forge = try await desk.forge(project)
        if titleOnly, let item {
          saved(try await forge.renamePull(item, title: title))
        } else if let item {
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
