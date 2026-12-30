import MaiACP
import MaiCoding
import MaiForge
import SwiftUI

private extension Project {
  var inboxBoards: [Board] { kind == .gitea ? [.pulls, .issues] : Board.allCases }
}

struct Inbox: View {
  let project: Project
  @Environment(Desk.self) private var desk
  @State private var board = Board.pulls
  @State private var filters: [Board: TicketState] = [:]
  @State private var totals: [Board: [TicketState: Int]] = [:]
  @State private var partial: [Board: Int] = [:]
  @State private var refresh: [Board: UUID] = [:]
  @State private var editing = false
  @State private var milestones = false
  @State private var showingCI = false
  @State private var showingReleases = false
  private var boards: [Board] { project.inboxBoards }
  private var isGHSA: Bool { board == .advisories && project.kind == .github }

  private func tabTitle(_ queue: Board) -> String {
    let name = switch queue {
    case .pulls: "PR"
    case .issues: "Issues"
    case .advisories: project.kind == .gitlab ? "Private" : "Adv"
    }
    let selected = filters[queue] ?? .open
    if let count = totals[queue]?[selected] { return "\(name) (\(count))" }
    if let count = partial[queue] { return "\(name) (\(count)+)" }
    return name
  }

  var body: some View {
    VStack {
      Picker("Queue", selection: $board) {
        ForEach(boards, id: \.self) { board in
          Text(tabTitle(board)).tag(board)
        }
      }.pickerStyle(.segmented).padding(.horizontal)
        .subtabSwipes($board, in: boards)
      TabView(selection: $board) {
        ForEach(boards, id: \.self) { queue in
          InboxQueue(project: project, board: queue, selected: board == queue,
            filters: $filters, totals: $totals, partial: $partial, refresh: $refresh, editing: $editing)
            .tag(queue)
        }
      }
      .tabViewStyle(.page(indexDisplayMode: .never))
    }
    .onChange(of: desk.tabReselections[.inbox]) { board = .pulls }
    .navigationTitle(project.shortTitle).navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        if !isGHSA {
          Menu {
            Picker("State", selection: Binding(get: { filters[board] ?? .open }, set: { filters[board] = $0 })) {
              Text("Open").tag(TicketState.open)
              Text("Closed").tag(TicketState.closed)
              if board == .pulls { Text("Merged").tag(TicketState.merged) }
            }
          } label: {
            HStack(spacing: 4) {
              Text((filters[board] ?? .open).rawValue)
              Image(systemName: "chevron.down").font(.caption2)
            }
          }
        }
        Menu {
          if board != .pulls {
            Button(isGHSA ? "New advisory" : board == .advisories ? "New confidential issue" : "New issue", systemImage: "plus") { editing = true }
          }
          if !isGHSA { Button("Milestones", systemImage: "flag") { milestones = true } }
          if project.kind == .github {
            Button("CI runs", systemImage: "play.rectangle") { showingCI = true }
            Button("Releases", systemImage: "tag") { showingReleases = true }
            if project.server == ForgeKind.github.defaultServer && (project.supportsRemoteGH || desk.githubAccounts.count > 1) {
              Menu("GitHub account", systemImage: "person.crop.circle") {
                if project.supportsRemoteGH {
                  Button {
                    desk.useRemoteGH(true, for: project)
                  } label: {
                    Label("gh on \(project.hostName)", systemImage: project.useRemoteGH == true ? "checkmark" : "terminal")
                  }
                  .disabled(project.useRemoteGH == true)
                  if project.accountID == nil {
                    Button { desk.useRemoteGH(false, for: project) } label: {
                      Label("Project token or public", systemImage: project.useRemoteGH == true ? "key" : "checkmark")
                    }
                    .disabled(project.useRemoteGH != true)
                  }
                }
                ForEach(desk.githubAccounts) { account in
                  Button { desk.selectAccount(account, for: project) } label: {
                    if project.useRemoteGH != true && account.id == project.accountID { Label(account.name, systemImage: "checkmark") }
                    else { Text(account.name) }
                  }
                  .disabled(project.useRemoteGH != true && account.id == project.accountID)
                }
              }
            }
          }
        } label: { Label("Repository actions", systemImage: "ellipsis.circle") }
      }
    }
    .navigationDestination(isPresented: $showingCI) { ActionsView(project: project) }
    .navigationDestination(isPresented: $showingReleases) { Releases(project: project) }
    .sheet(isPresented: $milestones) {
      Milestones(project: project) {
        desk.recent.invalidate(project)
        for queue in boards { refresh[queue] = UUID() }
      }
    }
    .sheet(isPresented: $editing) {
      TicketForm(project: project, board: board, item: nil) { _ in desk.recent.invalidate(project); refresh[board] = UUID() }
    }
  }
}

private struct InboxQueue: View {
  let project: Project
  let board: Board
  let selected: Bool
  @Binding var filters: [Board: TicketState]
  @Binding var totals: [Board: [TicketState: Int]]
  @Binding var partial: [Board: Int]
  @Binding var refresh: [Board: UUID]
  @Binding var editing: Bool
  @Environment(Desk.self) private var desk
  @State private var query = ""
  @State private var items: [Ticket] = []
  @State private var checks: [String: PullCheck] = [:]
  @State private var counts: [String: LineCounts] = [:]
  @State private var comments: [String: Int] = [:]
  @State private var next: Int?
  @State private var loading = false
  @State private var offline = false
  @State private var failedPage = 1
  @State private var failure = ""
  @State private var renaming: Ticket?
  @State private var assigning: Ticket?
  @State private var labeling: Ticket?
  @State private var generation = UUID()
  @State private var loaded: String?
  private var state: TicketState { filters[board] ?? .open }
  private var queueKey: String { "\(state)-\(refresh[board]?.uuidString ?? "")" }
  private var isGHSA: Bool { board == .advisories && project.kind == .github }
  private var checkRevisions: [String] {
    guard selected, !loading, board == .pulls, project.kind == .github else { return [] }
    return items.compactMap(\.revision)
  }

  var body: some View {
    queue
      .syncing(selected && loading && items.isEmpty && !offline)
      .offlineIndicator(selected && offline) { if !loading { await load(failedPage) } }
      .bottomSearch(text: $query, prompt: "Search loaded \(board.rawValue.lowercased())")
      .sheet(item: $assigning) { item in
        Milestones(project: project, ticket: item) { invalidate() }
      }
      .sheet(item: $labeling) { item in
        NavigationStack {
          TicketLabels(project: project, ticket: item) { names in
            desk.recent.invalidate(project)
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
          desk.recent.invalidate(project)
          if let index = items.firstIndex(where: { $0.id == updated.id }) {
            if updated.revision != item.revision { counts[item.id] = nil }
            items[index] = updated
          }
        }
        .presentationDetents([.medium, .large])
      }
      .task(id: !selected || loading ? nil : generation) {
        guard selected, !loading, loaded == queueKey else { return }
        await loadTotals()
      }
      .task(id: loading ? nil : generation) {
        guard !loading, loaded == queueKey, next != nil, board != .advisories else { return }
        await loadPins()
      }
      .task(id: checkRevisions) {
        if !checkRevisions.isEmpty { await loadChecks() }
      }
      .task(id: queueKey) { if loaded != queueKey { await load(1, refresh: false) } }
  }

  private var queue: some View {
    List {
      Section {
        let marks = desk.marks(for: project)
        let visible = items.filter(matches).pinnedFirst { marks[project.markKey($0)]?.pinned == true }
        ForEach(visible) { item in
          if item.board != .advisories {
            link(item)
              .markedRow(marks[project.markKey(item)])
              .contextMenu {
                ItemMarkMenu(project: project, key: project.markKey(item))
                Divider()
                if item.board == .pulls {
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
        } else if !loading && !offline && visible.isEmpty {
          if !query.isEmpty {
            ContentUnavailableView.search(text: query).listRowSeparator(.hidden)
          } else if next == nil {
            ContentUnavailableView {
              Label(isGHSA ? "No advisories" : "No " + state.rawValue.lowercased() + " " + (board == .advisories ? "private issues" : board.rawValue.lowercased()),
                systemImage: isGHSA ? "shield" : "book.closed")
            } actions: {
              if !isGHSA && state != .open { Button("Show open") { filters[board] = .open } }
              else if board == .issues { Button("New issue") { editing = true } }
            }.listRowSeparator(.hidden)
          }
        }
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
    .listStyle(.plain)
    .loadAtBottom { if let next, selected && !loading && !offline { await load(next) } }
    .contentMargins(.top, 0, for: .scrollContent)
    .refreshable { await load(1) }
  }

  private func matches(_ item: Ticket) -> Bool {
    query.isEmpty || desk.marks(for: project)[project.markKey(item)]?.emoji == query
      || ([item.id, item.title, item.author, item.severity ?? "", item.milestone?.title ?? "", item.state] + (item.labels ?? []))
      .contains { $0.localizedCaseInsensitiveContains(query) }
  }

  private func link(_ item: Ticket) -> some View {
    NavigationLink {
      TicketDetail(project: project, ticket: item, counts: counts[item.id]) { invalidate() }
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
    let runs = desk.conversations(for: item, in: project)
    let identifier = item.id.hasPrefix("GHSA-") ? item.id : "#\(item.id)"
    return HStack(alignment: .top, spacing: 10) {
      VStack(spacing: 5) {
        ContributorAvatar(project: project, name: item.author, avatar: item.avatar)
        if item.board == .pulls, let sha = item.revision, let check = checks[sha] {
          check.dot
        }
      }
      VStack(alignment: .leading, spacing: 5) {
        Text(item.title).font(.headline).lineLimit(3)
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 7) {
            desk.marks(for: project)[project.markKey(item)]?.badge
            Text(identifier).monospacedDigit().layoutPriority(1)
            if !item.author.isEmpty { Text(item.author).lineLimit(1) }
            Spacer(minLength: 0)
            if item.board == .pulls {
              HStack(spacing: 3) {
                Image(systemName: "sparkles")
                Text(String(runs.count)).monospacedDigit()
              }
              .fixedSize()
              .accessibilityElement(children: .ignore)
              .accessibilityLabel(runs.count == 1 ? "1 AI conversation" : "\(runs.count) AI conversations")
            }
            if let count = comments[item.id] ?? item.comments, count > 0 { CommentCount(count: count) }
            if let severity = item.severity { Text(severity.capitalized).foregroundStyle(.orange) }
          }
          HStack(spacing: 7) {
            TicketTime(ticket: item)
            if item.board == .pulls, let stats = counts[item.id] {
              Spacer(minLength: 0)
              stats.badge.fixedSize()
            }
          }
        }.font(.caption).foregroundStyle(.secondary)
        if item.milestone != nil || item.labels?.isEmpty == false {
          HStack(spacing: 10) {
            if let milestone = item.milestone { Label(milestone.title, systemImage: "flag") }
            if let labels = item.labels, !labels.isEmpty {
              Label(labels.joined(separator: " · "), systemImage: "tag")
            }
          }.lineLimit(1).font(.caption).foregroundStyle(.secondary)
        }
        if !runs.isEmpty || isGHSA {
          HStack {
            TicketActivityBadge(states: runs.map { desk.conversationStatus($0) })
            if isGHSA { Text(item.state).foregroundStyle(.secondary) }
          }.font(.caption.weight(.medium))
        }
      }
    }.padding(.vertical, 4)
  }

  private func invalidate() {
    desk.recent.invalidate(project)
    refresh[board] = UUID()
  }

  private func loadChecks() async {
    guard let forge = try? await desk.forge(project) else { return }
    var pending = items.filter { checks[$0.revision ?? ""] == nil || checks[$0.revision ?? ""] == .running }
    while !pending.isEmpty {
      for start in stride(from: 0, to: pending.count, by: 50) {
        let batch = Array(pending.dropFirst(start).prefix(50))
        guard let results = try? await forge.pullChecks(batch), !Task.isCancelled else { return }
        checks.merge(results) { _, latest in latest }
      }
      pending = items.filter { checks[$0.revision ?? ""] == .running }
      guard !pending.isEmpty else { return }
      do { try await Task.sleep(for: .seconds(60)) } catch { return }
    }
  }

  private func loadCounts(_ item: Ticket) async {
    guard item.board == .pulls else { return }
    let needsComments = project.kind == .github && comments[item.id] == nil && item.comments == nil
    guard counts[item.id] == nil || needsComments else { return }
    let request = loaded
    do {
      let stats: LineCounts
      if let supplied = LineCounts(item) { counts[item.id] = supplied }
      if let supplied = counts[item.id], !needsComments { stats = supplied }
      else {
        let forge = try await desk.forge(project)
        if forge.kind != .gitlab {
          let detail = try await desk.recent.read(.detail(item), in: project) { try await forge.detail(item) }
          guard !Task.isCancelled, loaded == request, detail.revision == item.revision else { return }
          comments[item.id] = detail.comments
          if let supplied = LineCounts(detail) ?? counts[item.id] { counts[item.id] = supplied; return }
        }
        let changes = try await desk.reviewPatch(item, project: project)
        stats = await Task.detached { LineCounts(changes) }.value
      }
      guard !Task.isCancelled, loaded == request else { return }
      counts[item.id] = stats
    } catch {
      // A missing or restricted patch must not hide an otherwise readable PR.
    }
  }

  private func loadPins() async {
    let prefix = project.markPrefix(board)
    let request = generation
    let missing = desk.marks(for: project).compactMap { key, mark in
      mark.pinned && key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : nil
    }.filter { id in !items.contains { $0.id == id } }
    guard !missing.isEmpty, let forge = try? await desk.forge(project) else { return }
    for id in missing.sorted() {
      guard !Task.isCancelled, generation == request else { return }
      let selected = board
      guard let item = try? await desk.recent.read(.pinnedTicket(selected, id), in: project, fetch: {
        try await forge.pinnedTicket(selected, id: id)
      }), !Task.isCancelled, generation == request, desk.marks(for: project)[prefix + id]?.pinned == true else { continue }
      let status = item.state == "opened" ? "open" : item.state
      if status == state.rawValue.lowercased() && !items.contains(where: { $0.id == id }) {
        items.append(item)
      }
    }
  }

  private func loadTotals() async {
    guard let forge = try? await desk.forge(project) else { return }
    for queue in project.inboxBoards {
      let selected = filters[queue] ?? .open
      if queue == board && next == nil { continue }
      if queue != board && totals[queue]?[selected] != nil { continue }
      guard !Task.isCancelled else { return }
      if let count = try? await forge.total(queue, state: selected), !Task.isCancelled {
        totals[queue, default: [:]][selected] = count
      }
    }
  }

  private func load(_ page: Int, refresh: Bool = true) async {
    let request = UUID()
    generation = request
    let selected = board
    let requestedState = state
    if page == 1 && loaded != queueKey { items = []; counts = [:]; comments = [:]; next = nil; partial[board] = nil }
    loading = true
    failure = ""
    defer { if generation == request { loading = false } }
    do {
      let (result, cursor) = try await desk.recent.read(.board(selected, requestedState, page), in: project,
        refresh: refresh, cost: { $0.0.items.reduce(0) { $0 + 2048 + $1.body.utf8.count } }) {
          let forge = try await desk.forge(project)
          var cursor = page
          var result = try await forge.list(selected, page: cursor, state: requestedState)
          // A server page can contain only merged pulls, or only unmerged ones.
          while result.items.isEmpty && result.hasMore && cursor < page + 4 {
            guard !Task.isCancelled, generation == request else { throw CancellationError() }
            cursor += 1
            result = try await forge.list(selected, page: cursor, state: requestedState)
          }
          return (result, cursor)
        }
      guard !Task.isCancelled, generation == request, selected == board, requestedState == state else { return }
      offline = false
      if page == 1 {
        let unchanged = Set(items).intersection(result.items)
        let retained = Set(unchanged.map(\.id))
        checks = [:]
        counts = counts.filter { retained.contains($0.key) }
        comments = comments.filter { retained.contains($0.key) }
        loaded = queueKey
        items = []
      }
      let ids = Set(items.map(\.id))
      items += result.items.filter { !ids.contains($0.id) }
      next = result.hasMore ? cursor + 1 : nil
      partial[board] = next == nil ? nil : items.count
      if next == nil { totals[selected, default: [:]][requestedState] = items.count }
    } catch {
      guard generation == request, !Task.isCancelled else { return }
      failedPage = page
      offline = connectionLost(error)
      failure = offline ? "" : error.localizedDescription
    }
  }
}

private extension PullCheck {
  var dot: some View {
    let (color, label): (Color, String) = switch self {
    case .failed: (.red, "CI failed")
    case .passed: (.green, "CI passed")
    case .notRun: (.gray, "CI not run")
    case .running: (.orange, "CI running")
    }
    return Circle().fill(color).frame(width: 8, height: 8)
      .accessibilityLabel(label)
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
