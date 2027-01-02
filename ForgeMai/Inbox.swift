import MaiACP
import MaiCoding
import MaiForge
import MaiUI
import SwiftUI

private extension Project {
  var inboxBoards: [Board] { kind == .gitlab ? Board.allCases : [.pulls, .issues] }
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
  @State private var showingAdvisories = false
  @State private var creatingAdvisory = false

  private func tabTitle(_ queue: Board) -> String {
    let name = switch queue {
    case .pulls: "PR"
    case .issues: "Issues"
    case .advisories: "Private"
    }
    let selected = filters[queue] ?? .open
    if let count = totals[queue]?[selected] { return "\(name) (\(count))" }
    if let count = partial[queue] { return "\(name) (\(count)+)" }
    return name
  }

  var body: some View {
    PagedLists(title: "Queue", pages: boards, selection: $board, label: tabTitle) { queue in
      InboxQueue(project: project, board: queue, selected: board == queue,
        filters: $filters, totals: $totals, partial: $partial, refresh: $refresh, editing: $editing)
    }
    .navigationTitle(project.shortTitle).navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          Picker("State", selection: Binding(get: { filters[board] ?? .open }, set: { filters[board] = $0 })) {
            Text("Open").tag(TicketState.open)
            Text("Closed").tag(TicketState.closed)
            if board == .pulls { Text("Merged").tag(TicketState.merged) }
          }.pickerStyle(.inline)
          Divider()
          if board != .pulls {
            Button(board == .advisories ? "New confidential issue" : "New issue", systemImage: "plus") { editing = true }
          }
          TerminalLink(project: project)
          Button("Milestones", systemImage: "flag") { milestones = true }
          if project.kind == .github {
            Button("Advisories", systemImage: "shield") { showingAdvisories = true }
            Button("CI runs", systemImage: "play.rectangle") { showingCI = true }
            Button("Releases", systemImage: "tag") { showingReleases = true }
          }
        } label: { Label("Repository actions", systemImage: "ellipsis.circle") }
      }
    }
    .navigationDestination(isPresented: $showingAdvisories) {
      InboxQueue(project: project, board: .advisories, selected: true,
        filters: $filters, totals: $totals, partial: $partial, refresh: $refresh, editing: $creatingAdvisory)
        .navigationTitle("Advisories").navigationBarTitleDisplayMode(.inline)
        .toolbar {
          Button("New advisory", systemImage: "plus") { creatingAdvisory = true }
        }
        .sheet(isPresented: $creatingAdvisory) {
          TicketForm(project: project, board: .advisories, item: nil) { _ in
            desk.recent.invalidate(project)
            refresh[.advisories] = UUID()
          }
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
  @State private var markPicker: PrivateMarkPicker?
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
  @State private var statuses: [String: InboxStatus] = [:]
  @State private var checks: [String: PullCheck] = [:]
  @State private var counts: [String: LineCounts] = [:]
  @State private var comments: [String: Int] = [:]
  @State private var next: Int?
  @State private var loading = false
  @State private var offline = false
  @State private var failedPage = 1
  @State private var failure = ""
  @State private var launch: AgentLaunch?
  @State private var renaming: Ticket?
  @State private var assigning: Ticket?
  @State private var labeling: Ticket?
  @State private var generation = UUID()
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private struct QueueKey: Equatable {
    let state: TicketState
    let revision: UUID?
  }
  @State private var loaded: QueueKey?
  @State private var lastPage = 1
  @State private var retainedPins = Set<String>()
  @State private var refreshStatuses = false
  private var state: TicketState { filters[board] ?? .open }
  private var queueKey: QueueKey { QueueKey(state: state, revision: refresh[board]) }
  private var isGHSA: Bool { board == .advisories && project.kind == .github }
  private var statusIDs: [String] {
    guard selected, !loading, project.kind == .github, board == .pulls || (board == .issues && state == .open)
    else { return [] }
    return items.compactMap(\.nodeID)
  }

  var body: some View {
    queue
      .offlineIndicator(selected && offline) { if !loading { await load(failedPage) } }
      .bottomSearch(text: $query, prompt: "Search loaded \(board.rawValue.lowercased())")
      .sheet(item: $markPicker) { $0 }
      .sheet(item: $launch) { AgentLauncher(project: project, request: $0) }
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
      .task(id: !selected || loading ? nil : generation) {
        guard selected, !loading, loaded == queueKey, next != nil, board != .advisories else { return }
        await loadPins()
      }
      .task(id: statusIDs) {
        if !statusIDs.isEmpty { await loadStatuses() }
      }
      .task(id: board == .advisories && !selected ? nil : queueKey) {
        guard board != .advisories || selected, loaded != queueKey else { return }
        await load(1, refresh: false)
      }
  }

  private var queue: some View {
    List {
      Section {
        let marks = desk.marks(for: project)
        let visible = items.filter(matches).pinnedFirst { marks[project.markKey($0)]?.pinned == true }
        DayRows(items: visible, date: { marks[project.markKey($0)]?.pinned == true ? nil : $0.postedAt }) { item in
          if item.board != .advisories {
            link(item)
              .markedRow(marks[project.markKey(item)])
              .accessibilityAction(named: "Run agents") { launch = AgentLaunch(ticket: item) }
              .contextMenu { ticketMenu(item) } preview: { preview(item) }
              .task(id: selected ? item : nil) { if selected { await loadCounts(item) } }
          } else { link(item) }
        }
        if !failure.isEmpty {
          Text(failure).foregroundStyle(.secondary)
        } else if !offline && items.isEmpty && loaded == nil {
          ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
        } else if !offline && visible.isEmpty {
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
        if let next { Button("Load more") { Task { await load(next) } }.disabled(loading) }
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

  @ViewBuilder private func ticketMenu(_ item: Ticket) -> some View {
    Menu("Agents", systemImage: "sparkles") {
      if !project.hostName.isEmpty {
        ForEach(desk.agentPresets.prefix(3)) { preset in
          Button(preset.name, systemImage: "play") { launch = AgentLaunch(ticket: item, quick: preset) }
        }
      }
      Button("Run agents…", systemImage: "person.2") { launch = AgentLaunch(ticket: item) }
    }
    if state == .open { statusMenu(item) }
    Menu("Pin, emoji & color", systemImage: "paintpalette") {
      ItemMarkMenu(project: project, key: project.markKey(item), markPicker: $markPicker)
    }
    Menu("Edit", systemImage: "pencil") {
      if item.board == .pulls {
        Button("Edit title", systemImage: "pencil") { renaming = item }
      }
      Button("Milestone", systemImage: "flag") { assigning = item }
      Button("Edit labels", systemImage: "tag") { labeling = item }
    }
    Menu("Copy & share", systemImage: "square.and.arrow.up") {
      Button("Copy title", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.title }
      if let url = item.url {
        Button("Copy link", systemImage: "link") { UIPasteboard.general.url = url }
        ShareLink(item: url)
      }
    }
  }

  private func preview(_ item: Ticket) -> some View {
    let excerpt = String(item.body.visibleMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
    return VStack(alignment: .leading, spacing: 10) {
      row(item)
      if !excerpt.isEmpty {
        Divider()
        InlineMarkdown(excerpt)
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
        }.font(.caption).foregroundStyle(.secondary)
        if let milestone = item.milestone { MilestoneBadge(milestone: milestone) }
        if let labels = item.labels, !labels.isEmpty {
          Label(labels.joined(separator: " · "), systemImage: "tag")
            .lineLimit(1).font(.caption).foregroundStyle(.secondary)
        }
        if state == .open || !runs.isEmpty || isGHSA || counts[item.id] != nil {
          HStack {
            if state == .open && item.board != .advisories {
              statusBadge(item, runs: runs)
            }
            TicketActivityBadge(states: runs.map { desk.conversationStatus($0) })
            if isGHSA { Text(item.state).foregroundStyle(.secondary) }
            if item.board == .pulls, let stats = counts[item.id] {
              Spacer(minLength: 0)
              stats.badge.fixedSize()
            }
          }.font(.caption.weight(.medium))
        }
      }
    }.padding(.vertical, 4)
  }

  private func invalidate() {
    desk.recent.invalidate(project)
    refresh[board] = UUID()
  }

  private func loadStatuses() async {
    guard let forge = try? await desk.forge(project) else { return }
    var pending = items.filter {
      guard let id = $0.nodeID else { return false }
      if refreshStatuses { return true }
      if state != .open { return checks[$0.revision ?? ""] == nil || checks[$0.revision ?? ""] == .running }
      return statuses[id] == nil || checks[$0.revision ?? ""] == .running
    }
    while !pending.isEmpty {
      for start in stride(from: 0, to: pending.count, by: 50) {
        let batch = Array(pending.dropFirst(start).prefix(50))
        if state == .open, let results = try? await forge.inboxStatuses(batch) {
          guard !Task.isCancelled else { return }
          statuses.merge(results) { _, latest in latest }
          for status in results.values {
            if let head = status.head { checks[head] = status.check }
          }
        } else {
          guard board == .pulls, !Task.isCancelled,
            let results = try? await forge.pullChecks(batch), !Task.isCancelled else { return }
          checks.merge(results) { _, latest in latest }
          for item in batch { if let id = item.nodeID { statuses[id] = nil } }
        }
      }
      refreshStatuses = false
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
          if item.milestone == nil, let milestone = detail.milestone, let index = items.firstIndex(of: item) {
            items[index].milestone = milestone
          }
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
    }.filter { id in retainedPins.contains(id) || !items.contains { $0.id == id } }
    guard !missing.isEmpty, let forge = try? await desk.forge(project) else { return }
    for id in missing.sorted() {
      guard !Task.isCancelled, generation == request else { return }
      let selected = board
      guard let item = try? await desk.recent.read(.pinnedTicket(selected, id), in: project, refresh: retainedPins.contains(id), fetch: {
        try await forge.pinnedTicket(selected, id: id)
      }), !Task.isCancelled, generation == request, desk.marks(for: project)[prefix + id]?.pinned == true else { continue }
      let status = item.state == "opened" ? "open" : item.state
      retainedPins.remove(id)
      if status != state.rawValue.lowercased() {
        withAnimation(rowAnimation) { items.removeAll { $0.id == id } }
      } else if let i = items.firstIndex(where: { $0.id == id }) {
        items[i] = item
      } else {
        withAnimation(rowAnimation) { items.append(item) }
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

  private var rowAnimation: Animation? {
    reduceMotion ? nil : .easeInOut(duration: 0.22)
  }

  private func load(_ page: Int, refresh: Bool = true) async {
    let request = UUID()
    generation = request
    let key = queueKey
    let replacing = page == 1
    // A changed filter is a different queue. A refresh token is not.
    if replacing, let previous = loaded?.state, previous != key.state {
      loaded = nil
      items = []
      next = nil
      partial[board] = nil
      lastPage = 1
    }
    loading = true
    failure = ""
    defer { if generation == request { loading = false } }
    do {
      // Stage the full visible range before changing the list, even on a multi-page refresh.
      let forge = try await desk.forge(project)
      var updated = replacing ? [] : items
      let initialCount = updated.count
      var ids = Set(updated.map(\.id))
      var cursor = page
      var more = false
      repeat {
        let current = cursor
        let result: Page<Ticket> = try await desk.recent.read(.board(board, key.state, current), in: project,
          refresh: refresh, cost: { $0.items.reduce(0) { $0 + 2048 + $1.body.utf8.count } }) {
            try await forge.list(board, page: current, state: key.state)
          }
        guard !Task.isCancelled, generation == request, queueKey == key else { return }
        updated += result.items.filter { ids.insert($0.id).inserted }
        more = result.hasMore
        cursor += 1
        // Some server pages contain only tickets excluded by the current filter.
      } while more && (cursor <= lastPage || (updated.count == initialCount && cursor < page + 5))

      offline = false
      if replacing {
        // Keep off-page pins in place while loadPins verifies them.
        let marks = desk.marks(for: project)
        let pins = more ? items.filter { !ids.contains($0.id) && marks[project.markKey($0)]?.pinned == true } : []
        retainedPins = Set(pins.map(\.id))
        updated += pins
        let retained = Set(items).intersection(updated)
        let retainedIDs = Set(retained.map(\.id))
        let nodes = Set(retained.compactMap(\.nodeID))
        let heads = Set(retained.compactMap(\.revision))
        statuses = statuses.filter { nodes.contains($0.key) }
        checks = checks.filter { heads.contains($0.key) }
        refreshStatuses = true
        counts = counts.filter { retainedIDs.contains($0.key) }
        comments = comments.filter { retainedIDs.contains($0.key) }
      }
      let animate = loaded != nil && !items.elementsEqual(updated, by: { $0.id == $1.id })
      loaded = key
      lastPage = cursor - 1
      withAnimation(animate ? rowAnimation : nil) {
        if items != updated { items = updated }
        next = more ? cursor : nil
      }
      partial[board] = more ? updated.count : nil
      if !more { totals[board, default: [:]][key.state] = updated.count }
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
  let titleOnly: Bool
  let saved: (Ticket) -> Void
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var title: String
  @FocusState private var titleFocused: Bool
  @State private var bodyText: String
  @State private var severity = "moderate"
  @State private var package: String
  @State private var ecosystem = "other"
  @State private var affected = ""
  @State private var patched = ""
  @State private var busy = false
  @State private var failure = ""

  init(project: Project, board: Board, item: Ticket?, titleOnly: Bool = false, saved: @escaping (Ticket) -> Void) {
    self.project = project
    self.board = board
    self.item = item
    self.titleOnly = titleOnly
    self.saved = saved
    _title = State(initialValue: item?.title ?? "")
    _bodyText = State(initialValue: item?.body ?? "")
    _package = State(initialValue: project.repo)
  }

  private var isDraft: Bool { board == .advisories && project.kind == .github }
  private var button: String {
    if item != nil { return "Save" }
    if isDraft { return "Create draft" }
    return board == .advisories ? "Create confidential issue" : "Create issue"
  }

  private var changed: Bool {
    title != (item?.title ?? "") || bodyText != (item?.body ?? "") ||
      (isDraft && item == nil && (package != project.repo || ecosystem != "other" ||
        severity != "moderate" || !affected.isEmpty || !patched.isEmpty))
  }

  private var titleField: some View {
    HStack {
      TextField("Title", text: $title, axis: .vertical).font(.headline).lineLimit(1...3)
        .focused($titleFocused)
      EditorAI(project: project, field: "Title", text: $title).labelStyle(.iconOnly)
    }
  }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        if isDraft && item == nil {
          Form {
            Section(project.repo) {
              titleField
              HStack(alignment: .top) {
                TextField("Description", text: $bodyText, axis: .vertical).lineLimit(3...8)
                ExpandDraft(project: project, title: "Description", text: $bodyText, discussion: true)
              }
            }
            Section("Affected package") {
              TextField("Package", text: $package)
              TextField("Ecosystem", text: $ecosystem).textInputAutocapitalization(.never)
              Picker("Severity", selection: $severity) {
                ForEach(["low", "moderate", "high", "critical"], id: \.self) { Text($0) }
              }
              TextField("Affected versions", text: $affected)
              TextField("Patched versions", text: $patched)
            }
          }.scrollDismissesKeyboard(.interactively)
        } else {
          Text(project.repo).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16)
          titleField.padding(.leading, 16).padding(.trailing, 8)
          Divider()
          if titleOnly { Spacer() }
          else {
            MarkdownEditor(project: project, title: "Description", text: $bodyText,
              discussion: true, autofocus: item != nil)
          }
        }
      }
      .disabled(busy).syncing(busy).editorError($failure)
      .navigationTitle(titleOnly ? "Edit title" : board == .advisories ? "Private report" : board == .pulls ? "Edit pull request" : "Issue")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { CancelEdit(changed: changed) { dismiss() }.disabled(busy) }
        ToolbarItem(placement: .confirmationAction) {
          Button(item == nil ? "Create" : "Save") { commit() }.accessibilityLabel(button)
            .disabled(busy || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
              (item != nil && !changed) || (isDraft && bodyText.isEmpty))
        }
      }
      .interactiveDismissDisabled(busy || changed)
      .onAppear { if item == nil || titleOnly { titleFocused = true } }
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

extension Ticket {
  // A new head invalidates private decisions about the old patch.
  func triageKey(in project: Project) -> String {
    "\(project.id)/\(project.markKey(self))/\(revision ?? "")"
  }
}

private extension InboxQueue {
  func statusMenu(_ item: Ticket) -> some View {
    let key = item.triageKey(in: project)
    let selected = desk.ticketAction(key)
    let options: [TicketAction] = item.board == .pulls
      ? [.new, .review, .reply, .waiting, .waitingReview, .unsent, .reviewed, .changes, .merge]
      : [.new, .triage, .reply, .waiting, .waitingReply, .reviewed]
    return Menu("Private status", systemImage: "checklist") {
      Button("Automatic", systemImage: selected == nil ? "checkmark" : "wand.and.stars") {
        desk.setTicketAction(nil, for: key)
      }
      ForEach(options, id: \.self) { action in
        Button(action.rawValue, systemImage: selected == action ? "checkmark" : action.symbol) {
          desk.setTicketAction(action, for: key)
        }
      }
    }
  }

  func statusBadge(_ item: Ticket, runs: [CodingRun]) -> some View {
    let key = item.triageKey(in: project)
    let manual = desk.ticketAction(key)
    let action = manual ?? automaticStatus(item, key: key, runs: runs)
    let title = action == .new ? (item.board == .pulls ? "New · Review" : "New · Triage") : action.rawValue
    return Label(title, systemImage: manual == nil ? action.symbol : "person.fill")
      .font(.caption.weight(.semibold))
      .foregroundStyle(action.color)
      .padding(.horizontal, 7).padding(.vertical, 3)
      .background(action.color.opacity(0.13), in: Capsule())
      .accessibilityLabel((manual == nil ? "" : "Private status: ") + title)
  }

  func automaticStatus(_ item: Ticket, key: String, runs: [CodingRun]) -> TicketAction {
    if desk.hasReviewDraft(key) { return .unsent }
    if item.draft == true { return .draft }
    let status = item.nodeID.flatMap { statuses[$0] }
    if let head = status?.head, head != item.revision { return .again }
    let fallback: TicketAction = item.board == .pulls ? .review : .triage
    let action = status?.action ?? fallback
    // A planning chat isn't a review. Only count a finished review of this exact patch.
    if [.new, .review, .again].contains(action), let head = item.revision, !head.isEmpty,
      runs.contains(where: {
        $0.record.state == .done && !$0.record.result.isEmpty &&
          $0.record.prompt.hasPrefix(Shortcut.review.prompt) && $0.record.prompt.prefix(2048).contains(head)
      }) { return .unsent }
    return action
  }
}

private extension TicketAction {
  var symbol: String {
    switch self {
    case .new: "sparkle"
    case .review, .triage: "eye"
    case .again: "arrow.clockwise"
    case .reply: "arrowshape.turn.up.left"
    case .waiting, .waitingReply, .waitingReview: "hourglass"
    case .reviewed: "checkmark.circle"
    case .unsent: "paperplane"
    case .merge: "arrow.triangle.merge"
    case .changes: "wrench"
    case .draft: "pencil"
    }
  }

  var color: Color {
    switch self {
    case .merge: .green
    case .reply, .unsent, .changes: .orange
    case .waiting, .waitingReply, .waitingReview, .draft: .secondary
    case .reviewed: .purple
    default: .blue
    }
  }
}
