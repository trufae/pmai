import MaiForge
import MaiUI
import SwiftUI

enum DiscussionFont: String, CaseIterable {
  case system = "System", serif = "Serif", rounded = "Rounded", monospaced = "Monospaced"

  var design: Font.Design {
    switch self {
    case .system: .default
    case .serif: .serif
    case .rounded: .rounded
    case .monospaced: .monospaced
    }
  }
}

struct DiscussionBody: View {
  let text: String
  var size: CGFloat?
  @AppStorage("discussion.font") private var font = DiscussionFont.system

  var body: some View {
    MarkdownBody(text: text.visibleMarkdown, size: size, design: font.design)
  }
}

struct MarkdownEditor: View {
  let project: Project
  let title: String
  @Binding var text: String
  var minimum: CGFloat = 140
  var discussion = false
  @State private var preview = false
  private var zoom = TextZoom(16)

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Picker("Markdown", selection: $preview) {
          Text("Source").tag(false)
          Text("Preview").tag(true)
        }.pickerStyle(.segmented)
        EditorAI(project: project, field: title, text: $text).labelStyle(.iconOnly)
      }
      SlidingPages(pages: [false, true], selection: $preview) { showingPreview in
        if showingPreview {
          ScrollView {
            if text.isEmpty { Text("Nothing to preview").foregroundStyle(.secondary) }
            else if discussion { DiscussionBody(text: text, size: zoom.size) }
            else { MarkdownBody(text: text.visibleMarkdown, size: zoom.size) }
          }
        } else {
          TextEditor(text: $text)
            .font(.system(size: zoom.size, design: .monospaced))
            .autocorrectionDisabled().textInputAutocapitalization(.never)
            .accessibilityLabel(title)
        }
      }
      .frame(height: minimum)
    }
    .textZoom(zoom)
  }
}

struct ReplyRow: View {
  let project: Project
  let ticket: Ticket
  let note: Reply
  let reload: () -> Void
  let reply: () -> Void
  let delete: () -> Void
  let saved: (Reply) -> Void
  @Environment(Desk.self) private var desk
  @State private var editing = false
  @State private var text = ""
  @State private var busy = false
  @State private var errorText = ""
  @State private var selected: ReviewSuggestion?
  @State private var applying = false
  @State private var reacting = false
  private var githubComment: Bool {
    project.kind == .github && ticket.board != .advisories && (note.kind == .discussion || note.kind == .inline)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        ContributorAvatar(project: project, name: note.author, avatar: note.avatar, size: 22)
        Text([note.author, note.location].compactMap { $0 }.joined(separator: " · "))
          .font(.caption.bold()).foregroundStyle(.secondary)
        if let date = note.date { Text(date, style: .time).font(.caption2).foregroundStyle(.secondary) }
        Spacer()
        Button(note.kind == .readOnly ? "Source" : "Edit") {
          text = note.body
          errorText = ""
          editing = true
        }.buttonStyle(.borderless).disabled(applying)
      }
      DiscussionBody(text: note.body)
      if ticket.state == "open", let repo = ticket.headRepository, let branch = ticket.headBranch,
        let revision = ticket.revision, note.suggestions.first?.revision == revision {
        suggestionActions(target: "\(repo):\(branch)")
      }
      if githubComment {
        let reactions = CommentReaction.allCases.filter { (note.reactions[$0.rawValue] ?? 0) > 0 }
        if !reactions.isEmpty {
          ScrollView(.horizontal) {
            HStack {
              ForEach(reactions, id: \.self) { reaction in
                Button(reaction.emoji + " " + String(note.reactions[reaction.rawValue] ?? 0)) { react(reaction) }
                  .font(.caption).buttonStyle(.bordered).disabled(reacting)
              }
            }
          }.scrollIndicators(.hidden)
        }
      }
    }
    .contentShape(Rectangle())
    .contextMenu {
      Button("Reply", systemImage: "arrowshape.turn.up.left", action: reply)
      if githubComment { ReactionMenu(choose: react).disabled(reacting) }
      Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = note.body }
      if githubComment {
        Button("Delete comment…", systemImage: "trash", role: .destructive, action: delete)
          .disabled(busy || applying || reacting)
      }
    }
    .sheet(isPresented: $editing) {
      NavigationStack {
        Form {
          if note.kind == .readOnly {
            Text(verbatim: note.body).font(.body.monospaced()).textSelection(.enabled)
          } else {
            MarkdownEditor(project: project, title: "Comment", text: $text, minimum: 220, discussion: true)
          }
          if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
        }
        .disabled(busy)
        .navigationTitle(note.kind == .readOnly ? "Comment source" : "Edit comment")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(busy || text != note.body)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editing = false }.disabled(busy) }
          if note.kind != .readOnly {
            ToolbarItem(placement: .confirmationAction) {
              Button("Save") { save() }
                .disabled(busy || text == note.body || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
          }
        }
      }
    }
  }

  private func suggestionActions(target: String) -> some View {
    VStack(alignment: .leading) {
      ForEach(note.suggestions.indices, id: \.self) { index in
        let title = note.suggestions.count == 1 ? "Apply suggestion" : "Apply suggestion \(index + 1)"
        Button(title, systemImage: "checkmark.circle") { selected = note.suggestions[index] }
          .buttonStyle(.bordered).disabled(applying)
      }
      if applying { ProgressView("Committing suggestion…") }
    }
    .confirmationDialog("Commit to \(target)?", isPresented: Binding(
      get: { selected != nil }, set: { if !$0 { selected = nil } }),
      titleVisibility: .visible, presenting: selected
    ) { suggestion in
      Button("Commit suggestion") {
        applying = true
        Task {
          defer { applying = false }
          do {
            try await desk.forge(project).applySuggestion(suggestion, from: note, on: ticket)
            reload()
          } catch { desk.failure = error.localizedDescription }
        }
      }
    } message: { suggestion in
      let range = suggestion.lines
      let lines = range.lowerBound == range.upperBound ? String(range.lowerBound) : "\(range.lowerBound)–\(range.upperBound)"
      let preview = suggestion.replacement.isEmpty ? "Delete selected lines" : suggestion.replacement.joined(separator: "\n")
      Text(verbatim: "\(suggestion.path):\(lines)\n\n\(preview)")
    }
  }

  private func react(_ reaction: CommentReaction) {
    guard !reacting else { return }
    reacting = true
    Task {
      defer { reacting = false }
      do {
        let added = try await desk.forge(project).toggleReaction(reaction, on: note)
        var updated = note
        updated.reactions[reaction.rawValue] = max(0, (note.reactions[reaction.rawValue] ?? 0) + (added ? 1 : -1))
        saved(updated)
      } catch { desk.failure = error.localizedDescription }
    }
  }

  private func save() {
    busy = true
    Task {
      defer { busy = false }
      do {
        let updated = try await desk.forge(project).updateReply(note, on: ticket, body: text)
        saved(updated)
        editing = false
      } catch { errorText = error.localizedDescription }
    }
  }
}

extension String {
  // Filter before block parsing or truncating a preview, never in the editor's binding.
  var visibleMarkdown: String {
    guard contains("<!--") else { return self }
    var rest = self[...], start = startIndex
    var result = ""
    var fence: Substring?
    while let ch = rest.first {
      if rest.startIndex == startIndex || self[index(before: rest.startIndex)].isNewline {
        let line = rest.prefix { !$0.isNewline }
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        let marker = trimmed.prefix { $0 == trimmed.first }
        let inFence = fence != nil
        if let open = fence {
          if marker.hasPrefix(open) && line[marker.endIndex...].allSatisfy(\.isWhitespace) { fence = nil }
        } else if marker.count >= 3 && (marker.first == "`" || marker.first == "~") {
          fence = marker
        }
        if inFence || fence != nil || line.hasPrefix("    ") || line.hasPrefix("\t") {
          rest = self[line.endIndex...].dropFirst()
          continue
        }
      }
      if ch == "\\" {
        rest = rest.dropFirst(2)
      } else if ch == "`" {
        let ticks = rest.prefix { $0 == "`" }
        rest = self[ticks.endIndex...]
        var probe = rest
        while let next = probe.first, !next.isNewline {
          if next != "`" { probe = probe.dropFirst(); continue }
          let run = probe.prefix { $0 == "`" }
          probe = self[run.endIndex...]
          if run == ticks { rest = probe; break }
        }
      } else if ch == "<", rest.hasPrefix("<!--") {
        guard let end = rest.dropFirst(4).range(of: "-->") else { break }
        result += self[start..<rest.startIndex]
        start = end.upperBound
        rest = self[start...]
      } else {
        rest = rest.dropFirst()
      }
    }
    return result + self[start...]
  }
}
