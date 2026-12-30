import MaiForge
import SwiftUI

struct PullActions: View {
  let project: Project
  let item: Ticket
  let reload: () -> Void
  @Environment(Desk.self) private var desk
  @State private var changing = false
  @State private var confirming = false
  @State private var merging = false
  @State private var failure = ""

  var body: some View {
    Section("Pull request") {
      if let draft = item.draft, item.nodeID != nil {
        let action = draft ? "Mark ready for review" : "Convert to draft"
        Button(action, systemImage: draft ? "checkmark.circle" : "pencil") { confirming = true }
          .confirmationDialog("\(action) · \(project.repo) #\(item.id)?", isPresented: $confirming,
            titleVisibility: .visible) {
            Button(action) {
              changing = true
              Task {
                defer { changing = false }
                do {
                  try await desk.forge(project).setPullDraft(item, draft: !draft)
                  reload()
                } catch { failure = error.localizedDescription }
              }
            }
          }
      }
      if item.draft == false, let base = item.baseBranch, item.revision != nil {
        Button("Merge into \(base)…", systemImage: "arrow.triangle.merge") { merging = true }
      }
      if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
    }
    .disabled(changing)
    .sheet(isPresented: $merging) {
      MergePull(project: project, item: item, title: "\(item.title) (#\(item.id))", reload: reload)
    }
  }
}

private struct MergePull: View {
  let project: Project
  let item: Ticket
  @State var title: String
  let reload: () -> Void
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var method = PullMergeMethod.squash
  @State private var message = ""
  @State private var confirming = false
  @State private var merging = false
  @State private var failure = ""

  private var action: String {
    switch method {
    case .squash: "Squash and merge"
    case .rebase: "Rebase and merge"
    case .merge: "Create merge commit"
    }
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Text(item.title).font(.headline)
          LabeledContent("Target", value: "\(project.repo) · \(item.baseBranch ?? "")")
          LabeledContent("Head", value: String((item.revision ?? "").prefix(8)))
          Picker("Method", selection: $method) {
            Text("Squash").tag(PullMergeMethod.squash)
            Text("Rebase").tag(PullMergeMethod.rebase)
            Text("Merge commit").tag(PullMergeMethod.merge)
          }
        }
        if method == .rebase {
          Text("Rebase keeps the individual commit messages. Choose Squash to write one message.")
        } else {
          Section("Commit title") {
            TextField("Title", text: $title, axis: .vertical)
          }
          Section {
            MarkdownEditor(project: project, title: "Commit message", text: $message)
          } header: { Text("Commit message") }
        }
        if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
        Button(action) { confirming = true }
          .disabled(method != .rebase && (title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            title.contains(where: \.isNewline)))
          .confirmationDialog("\(action) #\(item.id) into \(project.repo) · \(item.baseBranch ?? "")?",
            isPresented: $confirming, titleVisibility: .visible) {
            Button(action) { merge() }
          }
      }
      .disabled(merging).interactiveDismissDisabled(merging)
      .navigationTitle("Merge #\(item.id)").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(merging) }
      }
    }
  }

  private func merge() {
    guard !merging else { return }
    merging = true
    failure = ""
    Task {
      defer { merging = false }
      do {
        try await desk.forge(project).mergePull(item, method: method, title: title, message: message)
        dismiss()
        reload()
      } catch { failure = error.localizedDescription }
    }
  }
}
