import MaiACP
import SwiftUI
import UIKit

struct WorkspaceGitView: View {
  let location: FileBrowserLocation
  let isOffline: Bool
  let onBrowseWorktree: (String) -> Void
  let onSwitchBranch: () -> Void

  @State private var section = SectionChoice.branches
  @State private var repository: WorkspaceGitRepository?
  @State private var isLoading = true
  @State private var error: String?
  @State private var switchError: String?
  @State private var pendingBranch: WorkspaceGitRepository.Branch?
  @State private var refreshID = 0

  private enum SectionChoice: Hashable { case branches, worktrees, commits }

  private struct Refresh: Equatable {
    let id: Int
    let offline: Bool
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Picker("Git View", selection: $section) {
          Text("Branches").tag(SectionChoice.branches)
          Text("Worktrees").tag(SectionChoice.worktrees)
          Text("Commits").tag(SectionChoice.commits)
        }
        .pickerStyle(.segmented)
        Button("Refresh Git", systemImage: "arrow.clockwise") { reload() }
          .labelStyle(.iconOnly)
          .disabled(isOffline || isLoading)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 8)

      Group {
        if isOffline {
          ContentUnavailableView("Host Offline", systemImage: "wifi.slash",
            description: Text("Turn off Airplane Mode to load the repository."))
        } else if let error {
          ContentUnavailableView("Could Not Load Git Repository", systemImage: "arrow.triangle.branch",
            description: Text(error))
        } else if let repository {
          repositoryView(repository)
        } else if isLoading {
          ProgressView("Loading repository…")
        } else {
          ContentUnavailableView("No Git Repository", systemImage: "arrow.triangle.branch",
            description: Text("Choose a remote working folder inside a Git repository."))
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .task(id: Refresh(id: refreshID, offline: isOffline)) { await load() }
    .alert("Could Not Switch Branch", isPresented: Binding(
      get: { switchError != nil }, set: { if !$0 { switchError = nil } }
    )) {
      Button("OK") { switchError = nil }
    } message: {
      Text(switchError ?? "")
    }
  }

  private func repositoryView(_ repository: WorkspaceGitRepository) -> some View {
    Group {
      if section == .commits {
        WorkspaceGitHistoryView(location: location, head: repository.head, isOffline: isOffline)
          .id(repository.head)
      } else {
        List {
          if section == .branches { branchList(repository) } else { worktreeList(repository) }
        }
        .listStyle(.plain)
      }
    }
    .disabled(isLoading)
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if isLoading {
        ProgressView("Updating repository…")
          .frame(maxWidth: .infinity)
          .padding(8)
          .background(.bar)
      }
    }
  }

  @ViewBuilder private func branchList(_ repository: WorkspaceGitRepository) -> some View {
    let local = repository.branches.filter { !$0.isRemote }
    let remote = repository.branches.filter(\.isRemote)
    let current = repository.currentWorktree
    Section("Local Branches") {
      if let current, current.branch == nil, let commit = current.commit {
        Label("Detached HEAD · \(commit.prefix(7))", systemImage: "arrow.triangle.branch")
          .foregroundStyle(.secondary)
      }
      if local.isEmpty { Text("No local branches").foregroundStyle(.secondary) }
      ForEach(local) { branch in
        let isCurrent = current?.branch?.id == branch.id
        let checkout = repository.worktrees.first { $0.branch?.id == branch.id && !$0.isPrunable }
        HStack {
          VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: branch.name)
            if isCurrent {
              Text("Current branch").font(.caption).foregroundStyle(.secondary)
            } else if let checkout {
              Text(verbatim: checkout.path)
                .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            }
          }
          Spacer()
          Menu {
            if !isCurrent, let checkout, checkout.canBrowse {
              Button("Browse Worktree", systemImage: "folder") { onBrowseWorktree(checkout.path) }
            } else if !isCurrent, checkout == nil, repository.root != nil, branch.canSwitch {
              Button("Switch to Branch", systemImage: "arrow.triangle.branch") { reload(switchingTo: branch) }
            }
            Button("Copy Branch Name", systemImage: "doc.on.doc") { UIPasteboard.general.string = branch.name }
          } label: {
            Image(systemName: "ellipsis.circle")
              .frame(minWidth: 44, minHeight: 44)
          }
          .accessibilityLabel("Actions for \(branch.name)")
        }
      }
    }
    Section("Remote-Tracking Branches") {
      if remote.isEmpty { Text("No remote-tracking branches").foregroundStyle(.secondary) }
      ForEach(remote) { branch in
        Text(verbatim: branch.name)
          .contextMenu {
            Button("Copy Branch Name", systemImage: "doc.on.doc") { UIPasteboard.general.string = branch.name }
          }
      }
    }
  }

  private func worktreeList(_ repository: WorkspaceGitRepository) -> some View {
    ForEach(repository.worktrees) { worktree in
      let isCurrent = repository.currentWorktree?.id == worktree.id
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 3) {
          Text(verbatim: worktree.path).lineLimit(3).truncationMode(.middle)
          HStack(spacing: 8) {
            if isCurrent { Text("Current") }
            if let branch = worktree.branch {
              Text(verbatim: branch.name).lineLimit(1)
            } else if worktree.isBare {
              Text("Bare repository")
            } else if let commit = worktree.commit {
              Text("Detached HEAD · \(commit.prefix(7))")
            }
            if worktree.isLocked { Text("Locked") }
            if worktree.isPrunable { Text("Unavailable") }
          }
          .font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        if worktree.canBrowse {
          Button { onBrowseWorktree(worktree.path) } label: {
            Image(systemName: "folder").frame(width: 44, height: 44)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("Browse Files")
        }
      }
      .contextMenu {
        Button("Copy Worktree Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = worktree.path }
      }
    }
  }

  private func reload(switchingTo branch: WorkspaceGitRepository.Branch? = nil) {
    guard !isLoading else { return }
    pendingBranch = branch
    isLoading = true
    refreshID += 1
  }

  private func load() async {
    guard !Task.isCancelled else { return }
    let branch = pendingBranch
    pendingBranch = nil
    guard !isOffline else { return }
    isLoading = true
    error = nil
    defer { if !Task.isCancelled { isLoading = false } }
    var connection: FileBrowserConnection?
    do {
      let opened = try await location.connection()
      connection = opened
      if let branch {
        do {
          try await WorkspaceGitRepository.switchBranch(branch, on: opened)
          try Task.checkCancellation()
          onSwitchBranch()
        } catch {
          if !Task.isCancelled { switchError = error.localizedDescription }
        }
      }
      let updated = try await WorkspaceGitRepository.load(on: opened)
      try Task.checkCancellation()
      repository = updated
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
    await connection?.close()
  }
}
