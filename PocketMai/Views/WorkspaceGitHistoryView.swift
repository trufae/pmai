import MaiACP
import SwiftUI
import UIKit

struct WorkspaceGitHistoryView: View {
  let location: FileBrowserLocation
  let head: String?
  let searchWords: [String]
  let isOffline: Bool

  @State private var commits: [WorkspaceGitCommit] = []
  @State private var selection: WorkspaceGitCommit?
  @State private var pageRequest = 0
  @State private var isLoading = true
  @State private var hasMore = false
  @State private var error: String?

  var body: some View {
    Group {
      if let head {
        List {
          ForEach(commits) { commit in
            Button { selection = commit } label: { commitRow(commit) }
              .buttonStyle(.plain)
              .contextMenu {
                Button("Copy Commit Hash", systemImage: "doc.on.doc") { UIPasteboard.general.string = commit.id }
              }
          }
          if isLoading {
            ProgressView(searchWords.isEmpty ? "Loading commits…" : "Searching commits…")
          } else if let error {
            Text(error).font(.footnote).foregroundStyle(.secondary)
            Button("Retry") { requestNextPage() }
          } else if hasMore {
            Button(searchWords.isEmpty ? "Load More Commits" : "Load More Results") { requestNextPage() }
          } else if commits.isEmpty {
            if searchWords.isEmpty {
              Text("No commits").foregroundStyle(.secondary)
            } else {
              ContentUnavailableView.search(text: searchWords.joined(separator: " "))
            }
          }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.interactively)
        .task(id: pageRequest) { await loadPage(head: head) }
      } else {
        ContentUnavailableView("No Commits", systemImage: "clock")
      }
    }
    .sheet(item: $selection) { commit in
      NavigationStack {
        WorkspaceChangesView(location: location, isOffline: isOffline, commit: commit)
          .navigationTitle("Commit \(commit.id.prefix(7))")
          .navigationBarTitleDisplayMode(.inline)
          .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Done") { selection = nil } }
          }
      }
    }
  }

  private func commitRow(_ commit: WorkspaceGitCommit) -> some View {
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 4) {
        Text(commit.subject.isEmpty ? "Untitled commit" : commit.subject)
          .lineLimit(3)
        Text(verbatim: "\(commit.id.prefix(7)) · \(commit.author)")
          .lineLimit(1)
          .foregroundStyle(.secondary).font(.caption)
        Text(commit.date, format: .dateTime.year().month(.abbreviated).day())
          .foregroundStyle(.secondary).font(.caption)
      }
      Spacer(minLength: 0)
      Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(Rectangle())
  }

  private func requestNextPage() {
    isLoading = true
    pageRequest += 1
  }

  private func loadPage(head: String) async {
    guard !Task.isCancelled else { return }
    isLoading = true
    error = nil
    defer { if !Task.isCancelled { isLoading = false } }
    var connection: FileBrowserConnection?
    do {
      if pageRequest == 0, !searchWords.isEmpty { try await Task.sleep(for: .milliseconds(250)) }
      let opened = try await location.connection()
      connection = opened
      let page = try await WorkspaceGitCommit.loadPage(head: head, offset: commits.count,
        searchWords: searchWords, on: opened)
      try Task.checkCancellation()
      commits.append(contentsOf: page.commits)
      hasMore = page.hasMore
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
    await connection?.close()
  }
}
