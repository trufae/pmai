import MaiForge
import MaiUI
import SwiftUI

struct MarkdownEditor: View {
  let project: Project
  let title: String
  @Binding var text: String
  var minimum: CGFloat = 140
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
      if preview {
        if text.isEmpty { Text("Nothing to preview").foregroundStyle(.secondary) }
        else { MarkdownBody(text: text, size: zoom.size) }
      } else {
        TextEditor(text: $text)
          .font(.system(size: zoom.size, design: .monospaced)).frame(minHeight: minimum)
          .autocorrectionDisabled().textInputAutocapitalization(.never)
          .accessibilityLabel(title)
      }
    }
    .simultaneousGesture(zoom.gesture)
  }
}

struct ReplyRow: View {
  let project: Project
  let ticket: Ticket
  let note: Reply
  let reply: () -> Void
  let saved: (Reply) -> Void
  @Environment(Desk.self) private var desk
  @State private var editing = false
  @State private var text = ""
  @State private var busy = false
  @State private var errorText = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        ContributorAvatar(project: project, name: note.author, avatar: note.avatar, size: 22)
        Text([note.author, note.location].compactMap { $0 }.joined(separator: " · "))
          .font(.caption.bold()).foregroundStyle(.secondary)
        if let date = note.date { RelativeTime(date: date).font(.caption2).foregroundStyle(.secondary) }
        Spacer()
        Button(note.kind == .readOnly ? "Source" : "Edit") {
          text = note.body
          errorText = ""
          editing = true
        }.buttonStyle(.borderless)
      }
      MarkdownBody(text: note.body)
    }
    .contentShape(Rectangle())
    .contextMenu {
      Button("Reply", systemImage: "arrowshape.turn.up.left", action: reply)
      Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = note.body }
    }
    .sheet(isPresented: $editing) {
      NavigationStack {
        Form {
          if note.kind == .readOnly {
            Text(verbatim: note.body).font(.body.monospaced()).textSelection(.enabled)
          } else {
            MarkdownEditor(project: project, title: "Comment", text: $text, minimum: 220)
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
