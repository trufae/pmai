import MaiACP
import MaiCoding
import MaiForge
import MaiUI
import MaiWorkspaceUI
import SwiftUI

struct Review: View {
  let project: Project
  let item: Ticket
  @Binding var part: Int
  let reload: () -> Void
  @Environment(Desk.self) private var desk

  private struct Draft: Codable, Equatable {
    var text = ""
    var notes: [Annotation] = []
  }
  @State private var draft = Draft()
  @State private var edited: Annotation?
  @State private var verdict = Verdict.comment
  @State private var patch: WorkspaceChanges?
  @State private var history: [Reply] = []
  @State private var inline: [Reply] = []
  @State private var action: Shortcut?
  @State private var failure = ""
  @State private var sending = false
  @State private var confirming = false
  @State private var sent = false
  @State private var loading = false
  @State private var page: Int? = 1
  @State private var inlinePage: Int? = 1

  private var file: URL {
    URL.applicationSupportDirectory.appending(path: "\(project.id)-\(item.id)-\(item.revision ?? "").json")
  }
  private var canSend: Bool {
    guard !sending, patch != nil, !sent else { return false }
    if project.kind == .gitlab {
      if verdict == .approve { return draft.notes.isEmpty && draft.text.isEmpty }
      return draft.notes.count == 1 ? draft.text.isEmpty : draft.notes.isEmpty && !draft.text.isEmpty
    }
    return verdict == .approve || !draft.text.isEmpty || (verdict == .comment && !draft.notes.isEmpty)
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
          else { CodeDiff(patch, note: note, select: select) }
        } else if loading { ProgressView("Loading diff…") }
      } else { form }
    }
    .safeAreaInset(edge: .bottom) {
      HStack {
        Button("Ask pmai", systemImage: "sparkles") { action = .review }.disabled(patch == nil)
        Spacer()
        if part == 1 {
          Button("Review (\(draft.notes.count))") { part = 2 }.buttonStyle(.borderedProminent)
        } else {
          Button(sent ? "Submitted" : "Submit review") { confirming = true }
            .buttonStyle(.borderedProminent).disabled(!canSend)
        }
      }.padding().background(.bar)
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
      TaskComposer(project: project, title: item.title, context: item.url?.absoluteString,
        source: [item.url?.absoluteString, item.title, item.revision, item.body, patch?.patch]
          .compactMap { $0 }.joined(separator: "\n\n"), initial: action) { append($0) }
    }
    .confirmationDialog("\(verdict.rawValue) on \(project.repo) #\(item.id)?", isPresented: $confirming,
      titleVisibility: .visible) {
      Button(verdict.rawValue) { submit() }
    }
  }

  private var form: some View {
    Form {
      Section("Review · \(String((item.revision ?? "").prefix(8)))") {
        Picker("Decision", selection: $verdict) {
          ForEach(Verdict.allCases.filter { project.kind != .gitlab || $0 != .changes }, id: \.self) {
            Text($0.rawValue).tag($0)
          }
        }
        HStack {
          TextField("Review summary", text: $draft.text, axis: .vertical).lineLimit(4...16)
          EditorAI(project: project, field: "Review summary", text: $draft.text)
        }
          .onChange(of: draft.text) { if !draft.text.isEmpty { sent = false } }
        if project.kind == .gitlab {
          Text("Submit one line discussion, one general comment or a standalone approval at a time.")
            .font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(draft.notes) { note in
          Button { edited = note } label: {
            VStack(alignment: .leading) {
              Text("\(note.path):\(note.newLine ?? note.oldLine ?? 0)").font(.caption.monospaced())
              MarkdownBody(text: note.body).foregroundStyle(.primary)
            }
          }
        }.onDelete { draft.notes.remove(atOffsets: $0) }
      }
      Section("Drafts") {
        if !project.hostName.isEmpty { Button("Import from gsadv") { importDraft() } }
        ForEach(desk.runs.filter { $0.record.project == project.id && item.url != nil &&
          $0.record.context == item.url?.absoluteString && !$0.record.result.isEmpty }) { run in
          Button { append(run.record.result) } label: {
            Text(run.record.result).lineLimit(3)
          }
        }
      }
      if project.kind != .gitlab {
        Section("Reviews") {
          replies($history)
          if page != nil { Button("Load reviews") { Task { await more(false) } } }
        }
        if project.kind == .github {
          Section("Inline comments") {
            replies($inline)
            if inlinePage != nil { Button("Load comments") { Task { await more(true) } } }
          }
        }
      }
    }.disabled(sending)
  }

  private func replies(_ values: Binding<[Reply]>) -> some View {
    ForEach(values.wrappedValue) { reply in
      ReplyRow(project: project, ticket: item, note: reply) { updated in
        if let index = values.wrappedValue.firstIndex(where: { $0.id == updated.id }) {
          values.wrappedValue[index] = updated
        }
      }
    }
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
      let forge = try await desk.forge(project)
      let diff = try await forge.diff(item)
      patch = await Task.detached { WorkspaceChanges.parsePatch(diff) }.value
      if project.kind != .gitlab { await more(false) }
      if project.kind == .github { await more(true) }
    } catch { failure = error.localizedDescription }
  }

  private func more(_ isInline: Bool) async {
    guard let number = isInline ? inlinePage : page else { return }
    do {
      let forge = try await desk.forge(project)
      let result = try await forge.reviewHistory(item, inline: isInline, page: number)
      let next = result.hasMore ? number + 1 : nil
      if isInline { inline += result.items; inlinePage = next }
      else { history += result.items; page = next }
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
        draft = Draft()
        storeDraft()
        sent = true
        verdict = .comment
        history = []
        inline = []
        page = 1
        inlinePage = 1
        failure = ""
        if project.kind != .gitlab { await more(false) }
        if project.kind == .github { await more(true) }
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
