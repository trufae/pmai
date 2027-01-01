import MaiForge
import MaiUI
import SwiftUI

struct MilestoneBadge: View {
  let milestone: Milestone

  var body: some View {
    Label(milestone.title, systemImage: "flag.fill")
      .font(.caption.weight(.medium)).foregroundStyle(.tint)
      .lineLimit(2).fixedSize(horizontal: false, vertical: true)
      .accessibilityLabel("Milestone: \(milestone.title)")
  }
}

struct Milestones: View {
  let project: Project
  var ticket: Ticket? = nil
  let changed: () -> Void
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var milestones: [Milestone] = []
  private enum Scope: String, CaseIterable { case open = "Open", closed = "Closed", all = "All" }
  private enum Order: String, CaseIterable { case newest = "Newest first", due = "Due soonest", title = "Name" }
  @State private var scope = Scope.open
  @AppStorage("milestoneOrder") private var order = Order.newest
  @State private var query = ""
  @State private var loading = false
  @State private var offline = false
  @State private var loaded = false
  @State private var busy = false
  @State private var failure = ""
  @State private var editing: Milestone?
  @State private var creating = false
  @State private var deleting: Milestone?
  @State private var deleted = Set<Int>()

  private var matches: [Milestone] {
    milestones.filter { value in
      (scope == .all || value.closed == (scope == .closed)) &&
        (query.isEmpty || value.title.localizedCaseInsensitiveContains(query) ||
          value.description.localizedCaseInsensitiveContains(query) || value.dueDay?.contains(query) == true)
    }.sorted { a, b in
      switch order {
      case .due where a.dueDay != b.dueDay: return (a.dueDay ?? "~") < (b.dueDay ?? "~")
      case .title where a.title != b.title: return a.title.localizedStandardCompare(b.title) == .orderedAscending
      default: return a.id > b.id
      }
    }
  }

  var body: some View {
    NavigationStack {
      VStack {
        Picker("Milestones", selection: $scope) {
          ForEach(Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented).padding(.horizontal)
        List {
          if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
          if let ticket, let current = ticket.milestone, !deleted.contains(current.id) {
            Section("Current milestone") {
              HStack {
                row(milestones.first { $0.id == current.id } ?? current)
                Spacer()
                Button("Remove", role: .destructive) { assign(nil, to: ticket) }.buttonStyle(.borderless)
              }
              .contextMenu { actions(milestones.first { $0.id == current.id } ?? current) }
            }
          }
          let visible = matches
          ForEach(visible.filter { $0.id != ticket?.milestone?.id }) { milestone in
            let label = HStack {
              row(milestone)
              Spacer()
              if scope == .all && milestone.closed { Text("Closed").font(.caption).foregroundStyle(.secondary) }
            }.contentShape(Rectangle())
            Group {
              if let ticket {
                Button { assign(milestone, to: ticket) } label: { label }.buttonStyle(.plain)
              } else {
                NavigationLink {
                  MilestoneTickets(project: project, milestone: milestone, saved: saved, changed: changed)
                } label: { label }
              }
            }
            .contextMenu { actions(milestone) }
          }
          if visible.isEmpty && !loading && failure.isEmpty && !offline {
            if query.isEmpty { Text(scope == .all ? "No milestones" : "No " + scope.rawValue.lowercased() + " milestones").foregroundStyle(.secondary) }
            else { ContentUnavailableView.search(text: query) }
          }
        }
        .listStyle(.plain)
        .contentMargins(.top, 0, for: .scrollContent)
        .bottomSearch(text: $query, prompt: "Search milestones")
        .disabled(busy)
      }
      .subtabSwipes($scope, in: Scope.allCases)
      .navigationTitle("Milestones").navigationBarTitleDisplayMode(.inline).syncing(busy || (loading && !offline))
      .offlineIndicator(offline) { await load() }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
        ToolbarItemGroup(placement: .topBarTrailing) {
          Menu("Sort milestones", systemImage: "arrow.up.arrow.down") {
            Picker("Sort", selection: $order) {
              ForEach(Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
          }
          Button("Create milestone", systemImage: "plus") { creating = true }.disabled(busy)
        }
      }
      .confirmationDialog("Delete “\(deleting?.title ?? "")” from \(project.repo)?",
        isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
        titleVisibility: .visible, presenting: deleting) { value in
          Button("Delete milestone", role: .destructive) { change(value, delete: true) }
        } message: { _ in
          Text("This permanently removes the milestone from the repository and its issues and pull requests.")
        }
      .sheet(isPresented: $creating) { MilestoneEditor(project: project, item: nil, saved: saved) }
      .sheet(item: $editing) { MilestoneEditor(project: project, item: $0, saved: saved) }
      .task { if !loaded { await load() } }
    }
  }

  @ViewBuilder private func actions(_ value: Milestone) -> some View {
    Button("Edit milestone", systemImage: "pencil") { editing = value }
    Button(value.closed ? "Reopen milestone" : "Close milestone", systemImage: value.closed ? "arrow.uturn.backward" : "checkmark.circle") {
      change(value, delete: false)
    }
    Button("Delete milestone", systemImage: "trash", role: .destructive) { deleting = value }
  }

  private func change(_ value: Milestone, delete: Bool) {
    guard !busy else { return }
    busy = true
    Task {
      defer { busy = false }
      do {
        let forge = try await desk.forge(project)
        if delete {
          try await forge.deleteMilestone(value)
          deleted.insert(value.id)
          milestones.removeAll { $0.id == value.id }
          changed()
        } else {
          saved(try await forge.setClosed(!value.closed, for: value))
        }
        failure = ""
      } catch { failure = error.localizedDescription }
    }
  }

  private func row(_ value: Milestone) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(value.title).font(.headline).foregroundStyle(.primary)
      if let day = value.dueDay {
        let today = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        if !value.closed && day < today {
          Label("Overdue · " + day, systemImage: "calendar").font(.caption).foregroundStyle(.orange)
        } else {
          Label(!value.closed && day == today ? "Due today" : day, systemImage: "calendar")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
    }
  }

  private func assign(_ value: Milestone?, to ticket: Ticket) {
    guard !busy else { return }
    busy = true
    Task {
      defer { busy = false }
      do {
        try await desk.forge(project).setMilestone(value, on: ticket)
        changed()
        dismiss()
      } catch { failure = error.localizedDescription }
    }
  }

  private func saved(_ value: Milestone) {
    milestones.removeAll { $0.id == value.id }
    milestones.insert(value, at: 0)
    if creating { scope = .open; query = "" }
    changed()
  }

  private func load() async {
    guard !loading else { return }
    loading = true
    defer { loading = false }
    do {
      let forge = try await desk.forge(project)
      var page = 1
      var seen = Set<Int>()
      while true {
        let result = try await forge.milestones(page: page)
        try Task.checkCancellation()
        let batch = result.items.filter { seen.insert($0.id).inserted }
        let existing = Set(milestones.map(\.id))
        milestones += batch.filter { !existing.contains($0.id) && !deleted.contains($0.id) }
        guard result.hasMore, !batch.isEmpty else { break }
        page += 1
      }
      loaded = true
      offline = false
    } catch {
      guard !Task.isCancelled else { return }
      offline = connectionLost(error)
      failure = offline ? "" : error.localizedDescription
    }
  }
}

private struct MilestoneTickets: View {
  @State private var markPicker: PrivateMarkPicker?
  let project: Project
  @State var milestone: Milestone
  let saved: (Milestone) -> Void
  let changed: () -> Void
  @Environment(Desk.self) private var desk
  @State private var tickets: [Ticket] = []
  @State private var editing = false
  @State private var query = ""
  @State private var loading = false
  @State private var offline = false
  @State private var failure = ""
  @State private var needsRefresh = true

  var body: some View {
    List {
      if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      let marks = desk.marks(for: project)
      let visible = tickets.filter { item in
        query.isEmpty || item.title.localizedCaseInsensitiveContains(query)
          || item.author.localizedCaseInsensitiveContains(query) || ("#" + item.id).contains(query)
          || marks[project.markKey(item)]?.emoji == query
      }
      ForEach([Board.issues, .pulls], id: \.self) { board in
        let items = visible.filter { $0.board == board }
        if !items.isEmpty {
          Section("\(board.rawValue) (\(items.count))") {
            ForEach(items.pinnedFirst { marks[project.markKey($0)]?.pinned == true }) { item in
              let key = project.markKey(item)
              NavigationLink {
                TicketDetail(project: project, ticket: item) {
                  needsRefresh = true
                  changed()
                }
              } label: {
                VStack(alignment: .leading, spacing: 5) {
                  Text(item.title).font(.headline)
                  HStack {
                    marks[key]?.badge
                    Text("#" + item.id)
                    if !item.author.isEmpty { Text(item.author).lineLimit(1) }
                    Spacer()
                    TicketStatus(item: item)
                  }.font(.caption).foregroundStyle(.secondary)
                }
              }
              .markedRow(marks[key])
              .contextMenu { ItemMarkMenu(project: project, key: key, markPicker: $markPicker) }
            }
          }
        }
      }
      if visible.isEmpty && !loading && !needsRefresh && failure.isEmpty && !offline {
        if query.isEmpty {
          ContentUnavailableView("No issues or pull requests", systemImage: "flag")
        } else { ContentUnavailableView.search(text: query) }
      }
    }
    .listStyle(.plain)
    .sheet(item: $markPicker) { $0 }
    .navigationTitle(milestone.title).navigationBarTitleDisplayMode(.inline)
    .bottomSearch(text: $query, prompt: "Search milestone")
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button("Edit milestone", systemImage: "pencil") { editing = true }
      }
    }
    .sheet(isPresented: $editing) {
      MilestoneEditor(project: project, item: milestone) { value in
        milestone = value
        saved(value)
      }
    }
    .syncing(loading && !offline)
    .offlineIndicator(offline) { await load() }
    .task { if needsRefresh { await load() } }
    .refreshable { await load() }
  }

  private func load() async {
    guard !loading else { return }
    loading = true
    defer { loading = false }
    do {
      let result = try await desk.forge(project).tickets(in: milestone)
      try Task.checkCancellation()
      tickets = result
      needsRefresh = false
      offline = false
      failure = ""
    } catch {
      guard !Task.isCancelled else { return }
      offline = connectionLost(error)
      failure = offline ? "" : error.localizedDescription
    }
  }
}

private struct MilestoneEditor: View {
  let project: Project
  let item: Milestone?
  let saved: (Milestone) -> Void
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var title: String
  @State private var description: String
  @State private var preview = false
  @State private var due: Date
  @State private var dated: Bool
  @State private var closed: Bool
  @State private var saving = false
  @State private var failure = ""
  private static let day = Date.ISO8601FormatStyle().year().month().day()

  init(project: Project, item: Milestone?, saved: @escaping (Milestone) -> Void) {
    self.project = project
    self.item = item
    self.saved = saved
    _title = State(initialValue: item?.title ?? "")
    _description = State(initialValue: item?.description ?? "")
    _due = State(initialValue: item?.dueDay.flatMap { try? Self.day.parse($0) } ?? Date())
    _dated = State(initialValue: item?.dueDay != nil)
    _closed = State(initialValue: item?.closed ?? false)
  }

  var body: some View {
    NavigationStack {
      Form {
        TextField("Title", text: $title)
        HStack(alignment: .top, spacing: 14) {
          if preview && !description.isEmpty {
            MarkdownBody(text: description.visibleMarkdown, size: 16).frame(maxWidth: .infinity, alignment: .leading)
          } else {
            TextField("Description", text: $description, axis: .vertical)
              .lineLimit(1...8)
          }
          if !description.isEmpty {
            Button(preview ? "Edit description" : "Preview description", systemImage: preview ? "pencil" : "eye") {
              preview.toggle()
            }.buttonStyle(.borderless)
          }
          EditorAI(project: project, field: "Description", text: $description)
        }
        .labelStyle(.iconOnly)
        Toggle("Due date", isOn: $dated)
        if dated {
          DatePicker("Due", selection: $due, displayedComponents: .date)
            .environment(\.timeZone, TimeZone.gmt)
        }
        if item != nil { Toggle("Closed", isOn: $closed) }
        if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      }
      .navigationTitle(item == nil ? "New milestone" : "Edit milestone")
      .navigationBarTitleDisplayMode(.inline).syncing(saving)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { Task { await save() } }
            .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      .disabled(saving).interactiveDismissDisabled(saving)
    }
  }

  private func save() async {
    guard !saving else { return }
    saving = true
    defer { saving = false }
    do {
      let result = try await desk.forge(project).saveMilestone(item, title: title, description: description,
        dueDay: dated ? due.formatted(Self.day) : nil, closed: closed)
      saved(result)
      dismiss()
    } catch { failure = error.localizedDescription }
  }
}
