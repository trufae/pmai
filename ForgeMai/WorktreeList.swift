import MaiACP
import SwiftUI

struct WorktreeList: View {
  let connection: WorkspaceConnection
  let project: Project
  @Binding var repository: WorkspaceGitRepository?
  let cwd: String
  let select: (String) -> Void
  let create: () -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var loading = false
  @State private var offline = false
  @State private var failure = ""
  @State private var query = ""

  private var entries: [WorkspaceGitRepository.Worktree] {
    (repository?.worktrees ?? []).filter {
      query.isEmpty || $0.branchLabel.localizedCaseInsensitiveContains(query) ||
        $0.path.localizedCaseInsensitiveContains(query) || $0.commit?.hasPrefix(query) == true
    }
  }

  var body: some View {
    NavigationStack {
      List {
        if cwd != project.cwd && repository?.worktrees.contains(where: { $0.path == project.cwd }) != true {
          Button("Return to project folder", systemImage: "folder") { choose(project.cwd) }
        }
        if !failure.isEmpty { Text(failure).foregroundStyle(.secondary) }
        if !query.isEmpty && entries.isEmpty { ContentUnavailableView.search(text: query) }
        if repository == nil && !loading && !offline && failure.isEmpty {
          Text("No Git checkout found in this folder.").foregroundStyle(.secondary)
        }
        Section {
          ForEach(entries) { entry in
            Button { choose(entry.path) } label: {
              VStack(alignment: .leading, spacing: 5) {
                HStack {
                  Text(entry.isBare ? "Bare repository" : entry.branchLabel).font(.headline)
                  Spacer()
                  if repository?.currentWorktree?.path == entry.path || cwd == entry.path {
                    Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Current")
                  }
                }
                Text(entry.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                HStack {
                  if entry.branch != nil, let commit = entry.commit { Text(String(commit.prefix(8))).monospaced() }
                  if entry.isLocked { Label("Locked", systemImage: "lock") }
                  if entry.isPrunable { Text("Missing checkout") }
                }.font(.caption).foregroundStyle(.secondary)
              }.foregroundStyle(.primary).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!entry.canBrowse)
          }
        } footer: {
          if repository != nil { Text("Only worktrees shared by this host are listed.") }
        }
      }
      .listStyle(.plain)
      .navigationTitle("Worktrees").navigationBarTitleDisplayMode(.inline)
      .syncing(loading && !offline && repository == nil)
      .offlineIndicator(offline) { await load() }
      .bottomSearch(text: $query, prompt: "Branch, path or commit")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
        ToolbarItem(placement: .primaryAction) {
          Button("New worktree", systemImage: "plus") { dismiss(); create() }
        }
      }
      .task { await load() }
      .refreshable { await load() }
    }
  }

  private func choose(_ path: String) {
    dismiss()
    if path != cwd { select(path) }
  }

  private func load() async {
    if case .local = connection { return }
    guard !loading else { return }
    loading = true
    defer { loading = false }
    do {
      let result = try await WorkspaceGitRepository.load(on: connection)
      try Task.checkCancellation()
      repository = result
      offline = false
      failure = ""
    } catch {
      guard !Task.isCancelled else { return }
      offline = connectionLost(error)
      failure = offline ? "" : error.localizedDescription
    }
  }
}
