import MaiACP
import SwiftUI
import UIKit

struct WorkspaceGitView: View {
  let location: FileBrowserLocation
  let isOffline: Bool
  let onBrowseWorktree: (String) -> Void
  let onOpenWorktree: (String) -> Void
  let onForkWorktree: ((String) -> Void)?
  let onOpenConversation: (ACPSessionInfo) -> Void
  let onSwitchBranch: () -> Void

  @State private var section = SectionChoice.branches
  @State private var repository: WorkspaceGitRepository?
  @State private var context: WorkspaceGitContext?
  @State private var isLoading = true
  @State private var error: String?
  @State private var switchError: String?
  @State private var pendingBranch: WorkspaceGitRepository.Branch?
  @State private var refreshID = 0
  @State private var newWorktree = false
  @State private var worktreeName = ""
  @State private var base = ""
  @State private var creation: (name: String, base: String, fork: Bool)?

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
        if section == .worktrees, context?.repository?.root != nil {
          Button("New Worktree", systemImage: "plus") {
            worktreeName = ""
            base = ""
            newWorktree = true
          }
          .labelStyle(.iconOnly)
          .disabled(isOffline || isLoading)
        }
        Button("Refresh Git", systemImage: "arrow.clockwise") { reload() }
          .labelStyle(.iconOnly)
          .disabled(isOffline || isLoading)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      if let current = repository?.currentWorktree {
        let box = context?.boxID.map { " · Box \($0.prefix(8).lowercased())" } ?? ""
        Label(current.branchLabel + box, systemImage: "arrow.triangle.branch")
          .font(.caption).foregroundStyle(.secondary).lineLimit(1).padding(.bottom, 8)
      }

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
    .alert("New Worktree", isPresented: $newWorktree) {
      TextField("Name (optional)", text: $worktreeName)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
      TextField("Base branch or commit (HEAD)", text: $base)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
      Button("Start New Chat") { create(fork: false) }
      if onForkWorktree != nil { Button("Fork Current Chat") { create(fork: true) } }
      Button("Cancel", role: .cancel) {}
    }
    .alert("Git Operation Failed", isPresented: Binding(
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

  @ViewBuilder private func worktreeList(_ repository: WorkspaceGitRepository) -> some View {
    ForEach(repository.worktrees) { worktree in
      Section {
        worktreeRow(worktree, isCurrent: repository.currentWorktree?.id == worktree.id)
        ForEach(context?.agents(in: worktree) ?? []) { activity in
          Label("Running · \(activity.agent) · \(activity.title)", systemImage: "bolt.circle")
            .font(.caption).foregroundStyle(.secondary)
        }
        ForEach(context?.conversations(in: worktree).filter { $0.isArchived != true } ?? []) { chat in
          Button { onOpenConversation(chat) } label: {
            Label(chat.title, systemImage: chat.fork == nil ? "bubble.left" : "arrow.branch")
              .font(.subheadline)
          }
        }
      }
    }
  }

  private func worktreeRow(_ worktree: WorkspaceGitRepository.Worktree, isCurrent: Bool) -> some View {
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
          Menu {
            Button("New Chat Here", systemImage: "square.and.pencil") { onOpenWorktree(worktree.path) }
            if let onForkWorktree, context != nil || isCurrent {
              Button("Fork Current Chat Here", systemImage: "arrow.branch") { onForkWorktree(worktree.path) }
            }
            Button("Browse Files", systemImage: "folder") { onBrowseWorktree(worktree.path) }
          } label: {
            Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("Worktree Actions")
        }
      }
      .contextMenu {
        Button("Copy Worktree Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = worktree.path }
      }
  }

  private func create(fork: Bool) {
    creation = (worktreeName.trimmingCharacters(in: .whitespacesAndNewlines),
      base.trimmingCharacters(in: .whitespacesAndNewlines), fork)
    reload()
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
    let request = creation
    creation = nil
    guard !isOffline else { return }
    isLoading = true
    error = nil
    defer { if !Task.isCancelled { isLoading = false } }
    var connection: FileBrowserConnection?
    do {
      let opened = try await location.connection()
      connection = opened
      if let request {
        do {
          let path = try await opened.createWorktree(name: request.name, base: request.base.isEmpty ? "HEAD" : request.base)
          try Task.checkCancellation()
          if request.fork { onForkWorktree?(path) }
          else { onOpenWorktree(path) }
        } catch {
          if !Task.isCancelled { switchError = error.localizedDescription }
        }
      }
      if let branch {
        do {
          try await WorkspaceGitRepository.switchBranch(branch, on: opened)
          try Task.checkCancellation()
          onSwitchBranch()
        } catch {
          if !Task.isCancelled { switchError = error.localizedDescription }
        }
      }
      let currentContext = try await opened.gitContext(includeConversations: true)
      let updated = if let currentContext { currentContext.repository } else { try await WorkspaceGitRepository.load(on: opened) }
      try Task.checkCancellation()
      repository = updated
      context = currentContext
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
    await connection?.close()
  }
}
