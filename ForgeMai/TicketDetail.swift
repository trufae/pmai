import MaiACP
import MaiCoding
import MaiForge
import MaiUI
import SwiftUI

struct TicketDetail: View {
  let project: Project
  let ticket: Ticket
  let changed: () -> Void
  @Environment(Desk.self) private var desk
  enum Opening: Int { case overview = 0, diff = 1, review = 2, comments = 3 }
  @State private var part: Int
  @State private var counts: LineCounts?
  @State private var loading = false
  @State private var revision = UUID()

  init(project: Project, ticket: Ticket, counts: LineCounts? = nil, opening: Opening = .overview,
    changed: @escaping () -> Void) {
    self.project = project
    self.ticket = ticket
    self.changed = changed
    _counts = State(initialValue: LineCounts(ticket) ?? counts)
    _part = State(initialValue: ticket.board == .pulls ? opening.rawValue : 0)
  }

  @State private var detail: Ticket?
  @State private var replies: [Reply] = []
  @State private var next: Int?
  @State private var editing = false
  @State private var assigning = false
  @State private var confirming = false
  @State private var sending = false
  @State private var failure = ""
  @State private var comment = ""
  @State private var action: Shortcut?

  private var item: Ticket { detail ?? ticket }
  private var isGHSA: Bool { item.board == .advisories && project.kind == .github }
  private var closed: Bool { item.state == "closed" }
  private var toggleTitle: String { closed ? "Reopen issue" : "Close issue" }
  private var context: String {
    ([item.url?.absoluteString ?? project.repo, item.title, item.body] +
      replies.map { "\($0.author): \($0.body)" }).joined(separator: "\n\n")
  }

  var body: some View {
    VStack(spacing: 0) {
      if item.board == .pulls {
        Picker("Pull request", selection: $part) {
          Text("Overview").tag(0)
          Text("Comments").tag(3)
          Text("Diff").tag(1)
          Text("Review").tag(2)
        }.pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 6)
      }
      if part == 0 { overview.workspaceSwipes(.inbox) }
      else if part == 3 {
        List {
          if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
          discussion
          if project.kind != .gitlab {
            ReviewHistory(project: project, item: item, inline: false).id("reviews-\(revision)")
            if project.kind == .github {
              ReviewHistory(project: project, item: item, inline: true).id("inline-\(revision)")
            }
          }
        }
        .listStyle(.plain)
        .refreshable { desk.recent.invalidate(project); revision = UUID(); await load() }
      } else {
        Review(project: project, item: item, counts: counts, part: $part) {
          part = 0
          Task { await load() }
        }.id(item.revision)
      }
    }
    .syncing(loading || sending)
    .navigationTitle(item.id).navigationBarTitleDisplayMode(.inline)
    .task(id: detail?.revision) {
      guard let detail, detail.board == .pulls, counts == nil else { return }
      // Some forges only expose line totals through the patch.
      if let stats = try? await LineCounts.fromPatch(detail, forge: desk.forge(project)), !Task.isCancelled {
        counts = stats
      }
    }
    .toolbar(part == 1 ? .hidden : .automatic, for: .tabBar)
    .toolbar {
      if item.board == .pulls && part != 1 {
        ToolbarItem(placement: .principal) {
          PullTitle(number: item.id, counts: counts)
        }
      }
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          if let url = item.url ?? ticket.url {
            ShareLink(item: url)
            Link("Open in browser", destination: url)
          }
          if item.board == .issues || (item.board == .advisories && !isGHSA) {
            Button(toggleTitle) { confirming = true }
          }
        } label: { Image(systemName: "ellipsis.circle") }
      }
    }
    .sheet(isPresented: $assigning) {
      Milestones(project: project, ticket: item) { changed(); Task { await load() } }
    }
    .sheet(isPresented: $editing) {
      TicketForm(project: project, board: item.board, item: item) { _ in changed(); Task { await load() } }
    }
    .confirmationDialog(toggleTitle, isPresented: $confirming) {
      Button(toggleTitle) { updateState() }
    }
    .sheet(item: $action) { action in
      TaskComposer(project: project, title: item.title, context: item.conversationKey(in: project),
        source: context, initial: action) { comment = $0; if item.board == .pulls { part = 3 } }
    }
    .task { if detail == nil || !failure.isEmpty { await load(refresh: false) } }
  }

  private var overview: some View {
    List {
      Section {
        Text(item.title).font(.title3.bold())
        HStack {
          ContributorAvatar(project: project, name: item.author, avatar: item.avatar, size: 22)
          Text(item.author + " · " + item.state).foregroundStyle(.secondary)
          Spacer()
          if !isGHSA || item.state == "draft" {
            Button("Edit", systemImage: "pencil") { editing = true }
              .buttonStyle(.borderless).disabled(detail == nil)
          }
        }
        if let severity = item.severity { LabeledContent("Severity", value: severity) }
        if item.board != .advisories {
          Button { assigning = true } label: {
            LabeledContent("Milestone", value: item.milestone?.title ?? "None")
          }
          NavigationLink {
            TicketLabels(project: project, ticket: item) { _ in
              changed()
              Task { await load() }
            }
          } label: {
            LabeledContent("Labels", value: item.labels?.isEmpty == false ? (item.labels ?? []).joined(separator: ", ") : "Add labels")
          }
        }
        MarkdownBody(text: item.body)
      }
      if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      if item.board != .advisories {
        Section("Ask pmai") {
          HStack {
            ForEach([Shortcut.review, .explain, .fix]) { action in
              Button(action.rawValue) { self.action = action }
            }
          }.buttonStyle(.bordered)
        }
        TicketConversations(project: project, item: item) {
          comment = $0
          if item.board == .pulls { part = 3 }
        }
      }
      if item.board == .pulls {
        Button("View conversation", systemImage: "bubble.left.and.bubble.right") { part = 3 }
      } else if !isGHSA { discussion }
    }.listStyle(.plain).refreshable { await load() }
  }

  private var discussion: some View {
    Section("Discussion") {
      ForEach(replies) { note in
        ReplyRow(project: project, ticket: item, note: note) { updated in
          desk.recent.invalidate(project)
          if let index = replies.firstIndex(where: { $0.id == updated.id }) { replies[index] = updated }
        }
      }
      if let next { Button("More comments") { Task { await load(next) } } }
      HStack {
        TextField("Write a comment", text: $comment, axis: .vertical).lineLimit(2...12).disabled(sending)
        EditorAI(project: project, field: "Comment", text: $comment)
      }.disabled(sending)
      Button("Post comment") { post() }.disabled(comment.isEmpty || sending)
    }
  }

  private func load(_ page: Int = 1, refresh: Bool = true) async {
    guard !loading else { return }
    loading = true
    defer { loading = false }
    do {
      if page == 1 {
        let latest = try await desk.recent.read(.detail(ticket), in: project, refresh: refresh) {
          try await desk.forge(project).detail(ticket)
        }
        if latest.revision != item.revision { counts = nil }
        if let stats = LineCounts(latest) { counts = stats }
        detail = latest
      }
      if !isGHSA {
        let result = try await desk.recent.read(.replies(item, page), in: project, refresh: refresh) {
          try await desk.forge(project).replies(item, page: page)
        }
        replies = page == 1 ? result.items : replies + result.items
        next = result.hasMore ? page + 1 : nil
      }
      failure = ""
    } catch { failure = error.localizedDescription }
  }

  private func post() {
    sending = true
    Task {
      defer { sending = false }
      do {
        let forge = try await desk.forge(project)
        try await forge.comment(item, body: comment)
        desk.recent.invalidate(project)
        comment = ""
        await load()
      } catch { failure = error.localizedDescription }
    }
  }

  private func updateState() {
    Task {
      do {
        let forge = try await desk.forge(project)
        try await forge.setClosed(!closed, for: item)
        await load()
        changed()
      } catch { failure = error.localizedDescription }
    }
  }
}

struct TicketLabels: View {
  let project: Project
  let ticket: Ticket
  let changed: ([String]) -> Void
  @Environment(Desk.self) private var desk
  @State private var labels: [RepositoryLabel] = []
  @State private var selected = Set<String>()
  @State private var query = ""
  @State private var busy = false
  @State private var failure = ""

  var body: some View {
    List {
      if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      ForEach(labels.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { label in
        Button {
          update(label)
        } label: {
          HStack {
            Text(label.name)
            Spacer()
            if selected.contains(label.name) { Image(systemName: "checkmark") }
          }
        }
      }
      let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
      if !name.isEmpty && !labels.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
        Button("Create repository label “\(name)”") {
          Task { await load(create: name) }
        }
      }
    }
    .listStyle(.plain)
    .disabled(busy)
    .navigationTitle("Labels").syncing(busy)
    .bottomSearch(text: $query, prompt: "Find or create a label")
    .task { selected = Set(ticket.labels ?? []); await load() }
    .refreshable { await load() }
  }

  private func load(create name: String? = nil) async {
    busy = true
    defer { busy = false }
    do {
      let forge = try await desk.forge(project)
      if let name { try await forge.createLabel(name) }
      var result: [RepositoryLabel] = []
      var page = 1
      while true {
        let batch = try await forge.labels(page: page)
        result += batch.items
        guard batch.hasMore else { break }
        page += 1
      }
      labels = result
      failure = ""
    } catch { failure = error.localizedDescription }
  }

  private func update(_ label: RepositoryLabel) {
    busy = true
    Task {
      defer { busy = false }
      do {
        let add = !selected.contains(label.name)
        try await desk.forge(project).setLabel(label, on: ticket, enabled: add)
        if add { selected.insert(label.name) } else { selected.remove(label.name) }
        failure = ""
        changed(selected.sorted())
      } catch { failure = error.localizedDescription }
    }
  }
}

struct PullTitle: View {
  let number: String
  let counts: LineCounts?

  var body: some View {
    HStack(spacing: 10) {
      Text("#" + number).font(.headline)
      if let counts { counts.badge }
    }.lineLimit(1).minimumScaleFactor(0.75)
  }
}
