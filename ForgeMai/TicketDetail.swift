import MaiACP
import MaiCoding
import MaiForge
import MaiUI
import SwiftUI

struct TicketDetail: View {
  let project: Project
  let ticket: Ticket
  private let resolved: Bool
  let changed: () -> Void
  @Environment(Desk.self) private var desk
  enum Opening: Int { case overview = 0, diff = 1, review = 2 }
  @State private var part: Int
  @State private var counts: LineCounts?
  @State private var loading = false
  @State private var revision = UUID()
  @State private var moreActivity = UUID()

  init(project: Project, ticket: Ticket, counts: LineCounts? = nil, opening: Opening = .overview, resolved: Bool = false,
    changed: @escaping () -> Void) {
    self.project = project
    self.ticket = ticket
    self.resolved = resolved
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
  @State private var converting = false
  @State private var sending = false
  @State private var failure = ""
  @State private var comment = ""
  @State private var replying: Reply?
  @State private var deleting: Reply?
  @FocusState private var writing: Bool
  @FocusState private var editingMergeMessage: Bool
  @State private var launch: AgentLaunch?
  @State private var conversation: DockedChat?
  @State private var action: Shortcut?

  private var item: Ticket { detail ?? ticket }
  private var isGHSA: Bool { item.board == .advisories && project.kind == .github }
  private var closed: Bool { item.state == "closed" }
  private var toggleTitle: String { closed ? "Reopen issue" : "Close issue" }
  private var context: String {
    ([item.conversationKey(in: project), item.title, item.author, item.body] +
      replies.map { "\($0.author): \($0.body)" }).joined(separator: "\n\n")
  }

  var body: some View {
    VStack(spacing: 0) {
      if item.board == .pulls {
        Picker("Pull request", selection: $part) {
          Text("Overview").tag(0)
          Text("Diff").tag(1)
          Text("Review").tag(2)
        }.pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 6)
        Review(project: project, item: item, counts: $counts, refresh: revision, part: $part,
          editingMergeMessage: $editingMergeMessage, conversation: $conversation,
          overview: overview, more: ticketActions,
          reload: reloadPull, submitted: changed).id(item.revision)
      } else { overview(nil).workspaceSwipes(.inbox) }
    }
    .syncing(loading || sending)
    .navigationTitle(item.id).navigationBarTitleDisplayMode(.inline)
    .onAppear {
      desk.markRead(in: project) { $0.ticket?.board == ticket.board && $0.ticket?.id == ticket.id }
    }
    .onChange(of: part) { if part != 0 { editingMergeMessage = false } }
    .toolbar(part == 0 ? .automatic : .hidden, for: .tabBar)
    .toolbar {
      if item.board != .advisories && part != 1 {
        ToolbarItem(placement: .principal) {
          PullTitle(number: item.id, counts: counts, item: item)
        }
      }
      if item.board != .pulls {
        ToolbarItem(placement: .topBarTrailing) {
          Menu {
            ticketActions
          } label: { Label("More actions", systemImage: "ellipsis.circle") }
        }
      }
    }
    .sheet(isPresented: $assigning) {
      Milestones(project: project, ticket: item) { changed(); Task { await load() } }
    }
    .sheet(isPresented: $editing) {
      TicketForm(project: project, board: item.board, item: item) { _ in changed(); Task { await load() } }
    }
    .confirmationDialog("Delete this GitHub comment from #\(item.id)?", isPresented: Binding(
      get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
      titleVisibility: .visible, presenting: deleting) { note in
        Button("Delete comment", role: .destructive) { deleteComment(note) }
        Button("Cancel", role: .cancel) {}
      } message: { note in
        Text(verbatim: "@\(note.author): \(note.body.prefix(180))")
      }
    .confirmationDialog(toggleTitle, isPresented: $confirming) {
      Button(toggleTitle) { updateState() }
    }
    .confirmationDialog("Convert #\(item.id) to draft?", isPresented: $converting, titleVisibility: .visible) {
      Button("Convert to draft") {
        Task {
          do {
            try await desk.forge(project).setPullDraft(item, draft: true)
            desk.recent.invalidate(project)
            changed()
            await load()
          } catch { desk.failure = error.localizedDescription }
        }
      }
    }
    // Keep the presenter alive when loading a transcript reorders the conversation rows.
    .sheet(item: $conversation) { chat in
      TaskComposer(project: chat.project, title: chat.run.record.title, resumed: chat.run, onResult: chat.onResult)
    }
    .sheet(item: $launch) { AgentLauncher(project: project, request: $0) }
    .sheet(item: $action) { action in
      TaskComposer(project: project, title: item.title, context: item.conversationKey(in: project),
        source: item.board == .pulls ? "" : context, pull: item.board == .pulls ? item : nil, initial: action,
        onResult: commentDraft)
    }
    .task { if detail == nil || !failure.isEmpty { await load(refresh: false) } }
  }

  private var commentDraft: DraftAction {
    DraftAction(title: "Use as comment") { comment = $0; part = 0 }
  }

  @ViewBuilder private var ticketActions: some View {
    if item.board != .advisories {
      Button("Run agents…", systemImage: "person.2") { launch = AgentLaunch(ticket: item) }
    }
    if item.board == .issues {
      Button("Ask AI about this issue", systemImage: "bubble.left") { action = .ask }
    } else if item.board == .pulls && part == 0 {
      Button("Ask AI about this PR", systemImage: "bubble.left") { action = .ask }
    }
    TerminalLink(project: project)
    if let url = item.url ?? ticket.url {
      ShareLink(item: url)
      Link("Open in browser", destination: url)
    }
    if item.board == .pulls && item.state == "open" && item.draft == false && item.nodeID != nil && project.kind == .github {
      Button("Convert to draft", systemImage: "pencil") { converting = true }
    }
    if item.board == .issues || (item.board == .advisories && !isGHSA) {
      Button(toggleTitle) { confirming = true }
    }
  }

  private func reloadPull() {
    part = 0
    desk.recent.invalidate(project)
    revision = UUID()
    changed()
    Task { await load() }
  }

  private func overview(_ pullActions: PullActions?) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        Text(item.title).font(.title2.bold()).textSelection(.enabled)
        HStack(spacing: 7) {
          ContributorAvatar(project: project, name: item.author, avatar: item.avatar)
          VStack(alignment: .leading, spacing: 2) {
            HStack {
              if !item.author.isEmpty { Text(item.author).font(.subheadline.weight(.semibold)).lineLimit(1) }
              if item.board == .advisories { Text(item.state.capitalized).font(.caption.bold()) }
            }
            TicketTime(ticket: item.postedAt == nil ? ticket : item)
          }
          Spacer(minLength: 0)
          if let count = item.comments, count > 0 { CommentCount(count: count) }
          if !isGHSA || item.state == "draft" {
            Button("Edit", systemImage: "pencil") { editing = true }
              .font(.subheadline).disabled(detail == nil)
          }
        }
        if let severity = item.severity { Label(severity.capitalized, systemImage: "shield") }
        if item.board != .advisories { metadata }
        pullActions
        if !item.body.isEmpty { DiscussionBody(text: item.body) }
        if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
        if !isGHSA {
          Divider()
          TicketTimeline(project: project, item: item, replies: $replies, moreActivity: moreActivity,
            reload: reloadPull, delete: { if !sending { deleting = $0 } }) { note in
            guard !sending else { return }
            replying = note
            writing = true
          }.id(revision)
          if let next { Button("More comments") { Task { await load(next) } } }
        }
        if item.board == .issues {
          TicketConversations(project: project, item: item, use: commentDraft, conversation: $conversation)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 14).padding(.vertical, 10)
    }
    .markdownZoom()
    .loadAtBottom {
      guard !loading, !sending else { return }
      moreActivity = UUID()
      if let next { await load(next) }
    }
    .scrollDismissesKeyboard(.interactively)
    .refreshable {
      desk.recent.invalidate(project)
      revision = UUID()
      await load()
    }
    .safeAreaInset(edge: .bottom) {
      if !isGHSA {
        VStack(spacing: 0) {
          if let replying {
            ReplyPreview(author: replying.author, text: replying.body) { self.replying = nil }
          }
          HStack(alignment: .bottom, spacing: 8) {
            ExpandDraft(project: project, title: "Comment", text: $comment, discussion: true)
            TextField("Write a comment", text: $comment, axis: .vertical)
              .focused($writing).textFieldStyle(.plain).lineLimit(1...8).padding(.vertical, 11)
            Button("Post comment", systemImage: "arrow.up.circle.fill") { post() }
              .font(.title).labelStyle(.iconOnly).frame(width: 44, height: 44)
              .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          }
          .disabled(sending)
          .padding(.horizontal, 4).padding(.vertical, 2)
          .floatingSurface().padding(.horizontal, 12).padding(.vertical, 6)
        }
      }
    }
  }

  private var metadata: some View {
    HStack(spacing: 8) {
      Button { assigning = true } label: {
        Label(item.milestone?.title ?? "Milestone", systemImage: "flag")
      }
      NavigationLink {
        TicketLabels(project: project, ticket: item) { _ in
          changed()
          Task { await load() }
        }
      } label: {
        Label(item.labels?.isEmpty == false ? (item.labels ?? []).joined(separator: " · ") : "Labels", systemImage: "tag")
      }
    }
    .font(.caption.weight(.medium)).buttonStyle(.bordered).buttonBorderShape(.capsule)
  }

  private func load(_ page: Int = 1, refresh: Bool = true) async {
    guard !loading else { return }
    loading = true
    defer { loading = false }
    do {
      // Replies are addressed by issue number and do not depend on the detail response.
      let requested = item
      async let discussion: Void = loadReplies(requested, page: page, refresh: refresh)
      if page == 1 {
        let latest: Ticket
        if resolved && !refresh && detail == nil {
          latest = ticket
        } else {
          latest = try await desk.recent.read(.detail(ticket), in: project, refresh: refresh) {
            try await desk.forge(project).detail(ticket)
          }
        }
        try Task.checkCancellation()
        if latest.revision != item.revision { counts = nil }
        if let stats = LineCounts(latest) { counts = stats }
        detail = latest
      }
      try await discussion
      failure = ""
    } catch { if !Task.isCancelled { failure = error.localizedDescription } }
  }

  private func loadReplies(_ requested: Ticket, page: Int, refresh: Bool) async throws {
    guard !isGHSA else { return }
    let result = try await desk.recent.read(.replies(requested, page), in: project, refresh: refresh) {
      try await desk.forge(project).replies(requested, page: page)
    }
    try Task.checkCancellation()
    replies = page == 1 ? result.items : replies + result.items
    next = result.hasMore ? page + 1 : nil
  }

  private func deleteComment(_ note: Reply) {
    guard !sending else { return }
    sending = true
    Task {
      defer { sending = false }
      do {
        try await desk.forge(project).deleteReply(note, on: item)
        replies.removeAll { $0.kind == note.kind && $0.id == note.id }
        if replying?.kind == note.kind && replying?.id == note.id { replying = nil }
        reloadPull()
      } catch ForgeError.edited {
        desk.failure = "This comment changed on GitHub. Reload it before deleting."
      } catch { desk.failure = error.localizedDescription }
    }
  }

  private func post() {
    sending = true
    Task {
      defer { sending = false }
      do {
        let forge = try await desk.forge(project)
        if let replying, replying.kind == .inline && project.kind == .github {
          try await forge.replyInline(replying, on: item, body: comment)
          revision = UUID()
        } else {
          try await forge.comment(item, body: replying.map { quoted($0.body, reply: comment) } ?? comment)
        }
        desk.recent.invalidate(project)
        replying = nil
        comment = ""
        changed()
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
    .refreshable { await load(refresh: true) }
  }

  private func load(create name: String? = nil, refresh: Bool = false) async {
    guard !busy else { return }
    busy = true
    defer { busy = false }
    do {
      if let name {
        try await desk.forge(project).createLabel(name)
        desk.recent.invalidateLabels(project)
      }
      labels = try await desk.recent.read(.labels, in: project, for: .seconds(600), refresh: refresh) {
        let forge = try await desk.forge(project)
        var result: [RepositoryLabel] = []
        var page = 1
        while true {
          try Task.checkCancellation()
          let batch = try await forge.labels(page: page)
          result += batch.items
          guard batch.hasMore else { return result }
          page += 1
        }
      }
      failure = ""
    } catch { if !Task.isCancelled { failure = error.localizedDescription } }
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

struct CommentCount: View {
  let count: Int

  var body: some View {
    HStack(spacing: 3) {
      Image(systemName: "bubble.left")
      Text(String(count)).monospacedDigit()
    }
    .font(.caption).foregroundStyle(.secondary).fixedSize()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(count == 1 ? "1 comment" : "\(count) comments")
  }
}

struct TicketStatus: View {
  let item: Ticket
  @Environment(\.colorScheme) private var scheme

  private var state: (title: String, icon: String, color: Color) {
    switch item.state.lowercased() {
    case "merged": ("Merged", "arrow.triangle.merge", .purple)
    case "closed": ("Closed", "checkmark.circle.fill", .red)
    case "open", "opened":
      item.draft == true ? ("Draft", "circle.dashed", .secondary) :
        ("Open", "circle.circle.fill", scheme == .dark ? .green : Color(red: 0.02, green: 0.43, blue: 0.21))
    default: (item.state.capitalized, "circle", .secondary)
    }
  }

  var body: some View {
    if !item.state.isEmpty {
      HStack(spacing: 4) {
        Image(systemName: state.icon).accessibilityHidden(true)
        Text(state.title)
      }
      .font(.caption.bold()).foregroundStyle(state.color)
      .padding(.horizontal, 8).padding(.vertical, 4)
      .background(state.color.opacity(0.13), in: Capsule())
      .fixedSize()
    }
  }
}

struct PullTitle: View {
  let number: String
  let counts: LineCounts?
  var item: Ticket? = nil

  var body: some View {
    HStack(spacing: 10) {
      VStack(spacing: 0) {
        Text("#" + number).font(.headline)
        if let count = item?.commitCount {
          Text(count == 1 ? "1 commit" : "\(count) commits")
            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
      }
      if let item { TicketStatus(item: item) }
      if let counts { counts.badge }
    }.lineLimit(1).minimumScaleFactor(0.75)
  }
}
