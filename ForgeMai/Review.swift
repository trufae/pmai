import MaiACP
import MaiCoding
import MaiForge
import MaiUI
import MaiWorkspaceUI
import SwiftUI

extension Desk {
  func pullCommits(_ item: Ticket, project: Project, page: Int) async throws -> Page<PullCommit> {
    try await recent.sharedRead(.pullCommits(item.id, item.revision, page), in: project) {
      try await self.forge(project).pullCommits(item, page: page)
    }
  }

  func reviewPatch(_ item: Ticket, project: Project) async throws -> WorkspaceChanges {
    guard let revision = item.revision, !revision.isEmpty else { throw ForgeError.changed }
    return try await recent.sharedRead(.patch(item.id, revision, item.updatedAt), in: project,
      cost: RecentReads.patchCost) {
        let diff = try await self.forge(project).diff(item)
        return await Task.detached { WorkspaceChanges.parsePatch(diff) }.value
      }
  }
}

struct Review<Overview: View, More: View>: View {
  let project: Project
  let item: Ticket
  @Binding var counts: LineCounts?
  let refresh: UUID
  @Binding var part: Int
  @FocusState.Binding var editingMergeMessage: Bool
  @Binding var conversation: DockedChat?
  let overview: (PullActions?) -> Overview
  let more: More
  let reload: () -> Void
  let submitted: () -> Void
  @Environment(Desk.self) private var desk

  private struct Draft: Codable, Equatable {
    var text = ""
    var notes: [Annotation] = []
    var decision: String?
    var mergeMessage: String?
  }
  @State private var draft = Draft()
  @State private var writing = false
  @State private var restored = false
  @State private var edited: Annotation?
  @State private var importing = false
  @State private var importError = ""
  private var verdict: Verdict {
    draft.decision.flatMap(Verdict.init(rawValue:)) ?? .comment
  }
  @State private var patch: WorkspaceChanges?
  @State private var patchFailure = ""
  @State private var loadedRefresh: UUID?
  @State private var commits: [PullCommit]?
  @State private var commitFailure = ""
  private var preparesMerge: Bool {
    project.kind == .github && item.state == "open" && item.draft == false && item.revision != nil
  }
  @State private var reviewing: Shortcut?
  @State private var question = ReviewPrompt()
  @State private var failure = ""
  @State private var sending = false
  @State private var confirming = false
  @State private var sent = false
  @State private var loading = false

  private var file: URL {
    URL.applicationSupportDirectory.appending(path: "\(project.id)-\(item.id)-\(item.revision ?? "").json")
  }
  private var canSend: Bool {
    guard !sending, patch != nil, !sent else { return false }
    if project.kind == .gitlab {
      if verdict == .approve { return draft.notes.isEmpty && draft.text.isEmpty }
      return draft.notes.count == 1 ? draft.text.isEmpty : draft.notes.isEmpty && !draft.text.isEmpty
    }
    return verdict == .approve || !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (verdict == .comment && !draft.notes.isEmpty)
  }

  var body: some View {
    VStack(spacing: 0) {
      let problem = failure.isEmpty && part != 0 ? patchFailure : failure
      if !problem.isEmpty {
        Text(problem).font(.footnote).foregroundStyle(.red).padding(10).textSelection(.enabled)
        Button("Reload PR", action: reload)
      }
      SlidingPages(pages: [0, 1, 2], selection: $part) { page in
        switch page {
        case 0: overview(pullActions).disabled(sending)
        case 1:
          if let patch {
            if patch.files.isEmpty { ContentUnavailableView("No diff", systemImage: "doc") }
            else {
              CodeDiff(patch, note: note, select: select)
                .reviewReferences(question)
                .diffTitle(active: part == 1) { PullTitle(number: item.id, counts: counts, item: item) }
            }
          } else { Color.clear.syncing(loading && part == 1) }
        default: form
        }
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if part != 0, let patch {
          let key = item.conversationKey(in: project)
          ReviewChatBar(project: project, title: item.title, context: key, prompt: question,
            onResult: reviewDraft) { item.reviewReference(url: key, patch: patch.patch) }
            .disabled(sending)
        }
      }
    }
    .toolbar {
      if part == 1 && patch?.files.isEmpty != false {
        ToolbarItem(placement: .principal) { PullTitle(number: item.id, counts: counts, item: item) }
      }
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          if part != 0 {
            Button("Ask AI about this PR", systemImage: "bubble.left") { openComposer(.ask) }
              .disabled(sending)
          }
          reviewWithAI
          more
        } label: { Label("More actions", systemImage: "ellipsis.circle") }
      }
    }
    .task(id: refresh) {
      guard item.revision != nil, loadedRefresh != refresh else { return }
      await load()
    }
    .task(id: preparesMerge ? refresh : nil) {
      if preparesMerge && commits == nil { await loadCommits() }
    }
    .onChange(of: draft) { storeDraft() }
    .sheet(item: $edited) { note in
      EditNote(project: project, note: note) { text in
        draft.notes.removeAll { $0.id == note.id }
        if !text.isEmpty {
          draft.notes.append(Annotation(oldPath: note.oldPath, path: note.path,
            oldLine: note.oldLine, newLine: note.newLine, body: text))
        }
        sent = false
      }
    }
    .sheet(item: $reviewing) { action in
      TaskComposer(project: project, title: item.title,
        context: item.conversationKey(in: project), source: patch?.patch ?? "", pull: item,
        initial: action, onResult: reviewDraft)
    }
  }

  private var reviewDraft: DraftAction { DraftAction(title: "Add to review", apply: append) }

  private var reviewWithAI: some View {
    Button("Draft review with AI", systemImage: "sparkles") {
      openComposer(.review)
    }.disabled(sending)
  }

  private func openComposer(_ action: Shortcut) {
    do {
      try restoreDraft()
      reviewing = action
    } catch { failure = error.localizedDescription }
  }

  private var hasReview: Bool { !draft.text.isEmpty || !draft.notes.isEmpty }

  private var reviewEditor: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Picker("Decision", selection: Binding(get: { verdict }, set: {
          draft.decision = $0.rawValue
          sent = false
        })) {
          ForEach(Verdict.allCases.filter { project.kind != .gitlab || $0 != .changes }, id: \.self) {
            Text($0.rawValue).tag($0)
          }
        }.pickerStyle(.menu).labelsHidden()
        Spacer()
        ExpandDraft(project: project, title: "Review", text: $draft.text, discussion: true)
          .disabled(importing)
        Button("Collapse review", systemImage: "chevron.up") { writing = false }
          .labelStyle(.iconOnly).foregroundStyle(.secondary)
      }
      TextField(verdict == .approve ? "Optional comment" : "Write a review…", text: $draft.text, axis: .vertical)
        .lineLimit(3...10).textFieldStyle(.plain)
      HStack {
        if !project.hostName.isEmpty {
          Button(importing ? "Importing…" : "Import from gsadv", systemImage: "square.and.arrow.down") { importDraft() }
            .font(.subheadline).disabled(importing)
        }
        Spacer(minLength: 4)
        Button("Submit review") { confirming = true }
          .buttonStyle(.borderedProminent)
          .disabled(!canSend || importing)
          .confirmationDialog("\(verdict.rawValue) on \(project.repo) #\(item.id)?", isPresented: $confirming,
            titleVisibility: .visible) {
            Button(verdict.rawValue) { submit() }
          }
      }
      if !importError.isEmpty { Text(importError).font(.footnote).foregroundStyle(.secondary) }
      if project.kind == .gitlab {
        Text("Submit one line comment, one summary or a standalone approval at a time.")
          .font(.footnote).foregroundStyle(.secondary)
      }
    }
    .buttonStyle(.borderless)
    .padding(.vertical, 4)
  }

  private var pullActions: PullActions? {
    guard project.kind == .github, item.state == "open", let isDraft = item.draft,
      isDraft ? item.nodeID != nil : item.baseBranch != nil && item.revision != nil else { return nil }
    return PullActions(project: project, item: item, draft: $draft.mergeMessage,
      editingMergeMessage: $editingMergeMessage, commits: commits ?? [],
      commitFailure: commitFailure, patch: patch?.patch, reload: reload)
  }

  private var form: some View {
    Form {
      Section {
        if writing {
          reviewEditor
        } else {
          Button {
            sent = false
            writing = true
          } label: {
            HStack {
              Label(hasReview ? "Continue review" : sent ? "Review submitted" : "Write a review",
                systemImage: sent ? "checkmark.circle" : "square.and.pencil")
              Spacer()
              if !draft.notes.isEmpty {
                Label("\(draft.notes.count)", systemImage: "text.bubble").font(.caption)
              }
              Image(systemName: "chevron.down").font(.caption.bold())
            }
          }
        }
        ForEach(draft.notes) { note in
          Button { edited = note } label: {
            VStack(alignment: .leading) {
              Text("\(note.path):\(note.newLine ?? note.oldLine ?? 0)").font(.caption.monospaced())
              DiscussionBody(text: note.body).foregroundStyle(.primary)
            }
          }
        }.onDelete { draft.notes.remove(atOffsets: $0) }
      }
      TicketConversations(project: project, item: item, use: reviewDraft, conversation: $conversation)
    }
    .markdownZoom()
    .listSectionSpacing(12)
    .contentMargins(.horizontal, 16, for: .scrollContent)
    .contentMargins(.top, 8, for: .scrollContent)
    .scrollDismissesKeyboard(.interactively)
    .disabled(sending)
  }

  private func existing(_ file: CodeDiff.File, _ line: CodeDiff.Line) -> Annotation? {
    draft.notes.first { $0.path == file.path && $0.newLine == line.newNumber && $0.oldLine == line.oldNumber }
  }

  private func note(_ file: CodeDiff.File, _ line: CodeDiff.Line) -> String? {
    existing(file, line)?.body
  }

  private func select(_ file: CodeDiff.File, _ line: CodeDiff.Line) {
    guard let path = file.path, !sending else { return }
    edited = existing(file, line) ?? Annotation(oldPath: file.oldPath ?? path, path: path,
      oldLine: line.oldNumber, newLine: line.newNumber, body: "")
  }

  private func append(_ text: String) {
    draft.text += (draft.text.isEmpty ? "" : "\n\n") + text
    part = 2
    writing = true
    sent = false
  }

  private func storeDraft() {
    do {
      try JSONEncoder().encode(draft).write(to: file, options: [.atomic, .completeFileProtection])
      desk.setReviewDraft(hasReview, for: item.triageKey(in: project))
    }
    catch { failure = error.localizedDescription }
  }

  private func restoreDraft() throws {
    if !restored && FileManager.default.fileExists(atPath: file.path) {
      draft = try JSONDecoder().decode(Draft.self, from: Data(contentsOf: file))
    }
    desk.setReviewDraft(hasReview, for: item.triageKey(in: project))
    restored = true
  }

  private func loadCommits() async {
    var result: [PullCommit] = []
    var page = 1
    do {
      while true {
        try Task.checkCancellation()
        let batch = try await desk.pullCommits(item, project: project, page: page)
        result += batch.items
        if !batch.hasMore || result.count >= 250 { break }
        page += 1
      }
      try Task.checkCancellation()
      guard result.last?.id == item.revision else { throw ForgeError.changed }
      commits = result
      commitFailure = ""
    } catch {
      if !Task.isCancelled { commitFailure = "Couldn’t combine commit messages. \(error.localizedDescription)" }
    }
  }

  private func load() async {
    patchFailure = ""
    loading = true
    defer { loading = false }
    do {
      guard let revision = item.revision, revision.allSatisfy(\.isHexDigit), !revision.isEmpty else {
        throw ForgeError.changed
      }
      try restoreDraft()
      let changes = try await desk.reviewPatch(item, project: project)
      loadedRefresh = refresh
      patch = changes
      if counts == nil {
        let totals = await Task.detached { LineCounts(changes) }.value
        if !Task.isCancelled && counts == nil { counts = totals }
      }
    } catch { if !Task.isCancelled { patchFailure = error.localizedDescription } }
  }

  private func importDraft() {
    guard !importing else { return }
    importing = true
    importError = ""
    Task {
      defer { importing = false }
      do {
        let connection = try await desk.host(project).workspace()
        defer { Task { await connection.close() } }
        let drafts = try await WorkspaceReviewDraft.onHost(connection, required: true)
        let path = project.kind == .gitlab ? "-/merge_requests" : "pull"
        let target = WorkspaceReviewTarget("\(project.server)/\(project.repo)/\(path)/\(item.id)")
          ?? item.url.flatMap { WorkspaceReviewTarget($0.absoluteString) }
        guard let target, let entry = drafts.filter({ $0.target == target && !$0.isPosted })
          .max(by: { $0.date < $1.date }) else {
          importError = "No unposted gsadv review for \(project.repo) #\(item.id) on \(project.hostName)."
          return
        }
        if !draft.text.contains(entry.text) { append(entry.text) }
        else { importError = "This review is already in your draft." }
      } catch { importError = error.localizedDescription }
    }
  }

  private func submit() {
    sending = true
    Task {
      defer { sending = false }
      do {
        let forge = try await desk.forge(project)
        try await forge.review(item, verdict: verdict, body: draft.text, notes: draft.notes)
        desk.recent.invalidate(project)
        draft = Draft(mergeMessage: draft.mergeMessage)
        storeDraft()
        writing = false
        importError = ""
        sent = true
        submitted()
        failure = ""
      } catch { failure = error.localizedDescription }
    }
  }
}

private struct EditNote: View {
  let project: Project
  @State private var removing = false
  let note: Annotation
  let save: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var text: String

  init(project: Project, note: Annotation, save: @escaping (String) -> Void) {
    self.project = project
    self.note = note
    self.save = save
    _text = State(initialValue: note.body)
  }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        HStack {
          Text("\(note.path):\(note.newLine ?? note.oldLine ?? 0)")
            .font(.footnote.monospaced()).lineLimit(1).truncationMode(.middle)
            .foregroundStyle(.secondary)
          Spacer()
          if !note.body.isEmpty {
            Button("Remove", systemImage: "trash", role: .destructive) { removing = true }
              .labelStyle(.iconOnly).frame(width: 44, height: 44)
              .confirmationDialog("Remove inline comment?", isPresented: $removing) {
                Button("Remove", role: .destructive) { save(""); dismiss() }
              }
          }
        }.padding(.horizontal, 16)
        MarkdownEditor(project: project, title: "Inline comment", text: $text, discussion: true)
      }
      .navigationTitle("Inline comment").navigationBarTitleDisplayMode(.inline)
      .interactiveDismissDisabled(text != note.body)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { CancelEdit(changed: text != note.body) { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { save(text); dismiss() }
            .disabled(text == note.body || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }
  }
}
