import MaiACP
import MaiCoding
import MaiForge
import MaiUI
import MaiWorkspaceUI
import SwiftUI

struct Review: View {
  let project: Project
  let item: Ticket
  let counts: LineCounts?
  @Binding var part: Int
  let reload: () -> Void
  @Environment(Desk.self) private var desk

  private struct Draft: Codable, Equatable {
    var text = ""
    var notes: [Annotation] = []
    var decision: String?
  }
  @State private var draft = Draft()
  @State private var edited: Annotation?
  private var verdict: Verdict {
    draft.decision.flatMap(Verdict.init(rawValue:)) ?? .comment
  }
  @State private var patch: WorkspaceChanges?
  @State private var action: Shortcut?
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
      if !failure.isEmpty {
        Text(failure).font(.footnote).foregroundStyle(.red).padding(10).textSelection(.enabled)
        Button("Reload PR", action: reload)
      }
      if part == 1 {
        if let patch {
          if patch.files.isEmpty { ContentUnavailableView("No diff", systemImage: "doc") }
          else {
            CodeDiff(patch, note: note, select: select)
              .diffTitle { PullTitle(number: item.id, counts: counts) }
          }
        } else if loading { Color.clear.syncing(true) }
      } else { form }
    }
    .toolbar {
      if part == 1 && patch?.files.isEmpty != false {
        ToolbarItem(placement: .principal) { PullTitle(number: item.id, counts: counts) }
      }
      ToolbarItem(placement: .topBarTrailing) {
        Button("Ask pmai about this diff", systemImage: "sparkles") { action = .review }
          .disabled(patch == nil || sending)
      }
    }
    .task { if patch == nil { await load() } }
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
    .sheet(item: $action) { action in
      TaskComposer(project: project, title: item.title, context: item.conversationKey(in: project),
        source: [item.url?.absoluteString, item.title, item.revision, item.body, patch?.patch]
          .compactMap { $0 }.joined(separator: "\n\n"), initial: action) { append($0) }
    }
    .confirmationDialog("\(verdict.rawValue) on \(project.repo) #\(item.id)?", isPresented: $confirming,
      titleVisibility: .visible) {
      Button(verdict.rawValue) { submit() }
    }
  }

  private var guidance: String {
    if project.kind == .gitlab { return "Submit one line comment, one summary or a standalone approval at a time." }
    switch verdict {
    case .approve: return "Approve these changes. A summary is optional."
    case .changes: return "Explain what needs to change before this can be merged."
    case .comment: return "Write a summary or add a line comment in Diff."
    }
  }

  private var form: some View {
    Form {
      Section {
        Picker("Decision", selection: Binding(get: { verdict }, set: {
          draft.decision = $0.rawValue
          sent = false
        })) {
          ForEach(Verdict.allCases.filter { project.kind != .gitlab || $0 != .changes }, id: \.self) {
            Text($0.rawValue).tag($0)
          }
        }
        MarkdownEditor(project: project, title: "Review summary", text: $draft.text, minimum: 92)
          .onChange(of: draft.text) { if !draft.text.isEmpty { sent = false } }
      } header: {
        Text("Review summary")
      } footer: {
        Text(guidance)
      }
      Section {
        ForEach(draft.notes) { note in
          Button { edited = note } label: {
            VStack(alignment: .leading) {
              Text("\(note.path):\(note.newLine ?? note.oldLine ?? 0)").font(.caption.monospaced())
              MarkdownBody(text: note.body).foregroundStyle(.primary)
            }
          }
        }.onDelete { draft.notes.remove(atOffsets: $0) }
        Button("Add a comment in Diff", systemImage: "text.bubble") { part = 1 }
      } header: {
        Text("Line comments (\(draft.notes.count))")
      } footer: {
        Text("Tap a line in Diff to comment. Drafts stay on this device until you submit.")
      }
      Section {
        Button { confirming = true } label: {
          Label(sent ? "Submitted" : "Submit review", systemImage: sent ? "checkmark.circle" : "paperplane")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canSend)
        .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
      }
      TicketConversations(project: project, item: item, use: append)
      Section("Review tools") {
        Button("Draft a review with pmai", systemImage: "sparkles") { action = .review }.disabled(patch == nil)
        if !project.hostName.isEmpty { Button("Import from gsadv", systemImage: "square.and.arrow.down") { importDraft() } }
        Button("View published comments", systemImage: "bubble.left.and.bubble.right") { part = 3 }
      }
    }
    .contentMargins(.top, 0, for: .scrollContent)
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
    sent = false
  }

  private func storeDraft() {
    do { try JSONEncoder().encode(draft).write(to: file, options: [.atomic, .completeFileProtection]) }
    catch { failure = error.localizedDescription }
  }

  private func load() async {
    loading = true
    defer { loading = false }
    do {
      guard let revision = item.revision, revision.allSatisfy(\.isHexDigit), !revision.isEmpty else {
        throw ForgeError.changed
      }
      if FileManager.default.fileExists(atPath: file.path) {
        draft = try JSONDecoder().decode(Draft.self, from: Data(contentsOf: file))
      }
      patch = try await desk.recent.read(.patch(item.id, revision, item.updatedAt), in: project,
        cost: RecentReads.patchCost) {
          let diff = try await desk.forge(project).diff(item)
          return await Task.detached { WorkspaceChanges.parsePatch(diff) }.value
        }
    } catch { failure = error.localizedDescription }
  }

  private func importDraft() {
    Task {
      do {
        let connection = try await desk.host(project).workspace()
        defer { Task { await connection.close() } }
        let drafts = try await WorkspaceReviewDraft.onHost(connection)
        guard let entry = drafts.first(where: { $0.target.url == item.url }) else {
          failure = "No matching gsadv draft on this host."
          return
        }
        append(entry.text)
        failure = ""
      } catch { failure = error.localizedDescription }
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
        draft = Draft()
        storeDraft()
        sent = true
        failure = ""
      } catch { failure = error.localizedDescription }
    }
  }
}

private struct EditNote: View {
  let project: Project
  @State private var initialized = false
  let note: Annotation
  let save: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var text = ""
  var body: some View {
    NavigationStack {
      Form {
        Text("\(note.path):\(note.newLine ?? note.oldLine ?? 0)").font(.footnote.monospaced())
        MarkdownEditor(project: project, title: "Inline comment", text: $text)
        if !note.body.isEmpty { Button("Remove", role: .destructive) { save(""); dismiss() } }
      }
      .navigationTitle("Inline comment").navigationBarTitleDisplayMode(.inline)
      .interactiveDismissDisabled(text != note.body)
      .onAppear { if !initialized { text = note.body; initialized = true } }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) { Button("Save") { save(text); dismiss() }.disabled(text.isEmpty) }
      }
    }.presentationDetents([.medium, .large])
  }
}

struct ReviewHistory: View {
  let project: Project
  let item: Ticket
  let inline: Bool
  @Environment(Desk.self) private var desk
  @State private var values: [Reply] = []
  @State private var next: Int? = 1
  @State private var loading = false
  @State private var failure = ""

  var body: some View {
    Section(inline ? "Inline comments" : "Reviews") {
      ForEach(values) { reply in
        ReplyRow(project: project, ticket: item, note: reply) { updated in
          desk.recent.invalidate(project)
          if let index = values.firstIndex(where: { $0.id == updated.id }) { values[index] = updated }
        }
      }
      if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      if next != nil && !loading && (next != 1 || !failure.isEmpty) {
        Button(failure.isEmpty ? "Load more" : "Retry") { Task { await load() } }
      } else if next == nil && values.isEmpty {
        Text(inline ? "No inline comments" : "No reviews").foregroundStyle(.secondary)
      }
    }
    .task { if next == 1 { await load() } }
    .syncing(loading)
  }

  private func load() async {
    guard !loading, let page = next else { return }
    loading = true
    defer { loading = false }
    do {
      let result = try await desk.recent.read(.reviews(item, inline, page), in: project) {
        try await desk.forge(project).reviewHistory(item, inline: inline, page: page)
      }
      try Task.checkCancellation()
      values += result.items
      next = result.hasMore ? page + 1 : nil
      failure = ""
    } catch { if !Task.isCancelled { failure = error.localizedDescription } }
  }
}
