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
  let onLoadWorktree: (WorkspaceGitRepository.Worktree?) -> Void

  @State private var section = SectionChoice.branches
  @State private var search = ""
  @FocusState private var searchFocused: Bool
  @State private var repository: WorkspaceGitRepository?
  @State private var context: WorkspaceGitContext?
  @State private var isLoading = true
  @State private var error: String?
  @State private var operationError: String?
  @State private var refreshID = 0
  @State private var completedRefreshID = 0
  @State private var newWorktree = false
  @State private var worktreeName = ""
  @State private var base = ""
  @State private var selectedWorktree: WorkspaceGitRepository.Worktree?
  @State private var deletion: Deletion?
  @State private var operation: Operation?

  private typealias Branch = WorkspaceGitRepository.Branch
  private typealias Worktree = WorkspaceGitRepository.Worktree

  private enum SectionChoice: String, CaseIterable {
    case branches = "Branches", worktrees = "Worktrees", commits = "Commits"

    var searchPlaceholder: String {
      switch self {
      case .branches: "Filter branches"
      case .worktrees: "Filter worktrees"
      case .commits: "Search commit messages"
      }
    }
  }

  private enum Deletion {
    case branch(Branch), worktree(Worktree)

    var title: String {
      switch self {
      case .branch: "Delete Branch?"
      case .worktree: "Remove Worktree?"
      }
    }

    var actionTitle: String {
      switch self {
      case .branch: "Delete Branch"
      case .worktree: "Remove Worktree"
      }
    }

    var message: String {
      switch self {
      case .branch(let branch):
        "Git will delete the local branch “\(branch.name)” if it is fully merged."
      case .worktree(let worktree):
        "Remove the checkout at \(worktree.path)? Its branch and saved chats will be kept."
      }
    }
  }

  private enum Operation {
    case switchBranch(Branch)
    case createWorktree(name: String, base: String, fork: Bool)
    case delete(Deletion)
  }

  private struct Refresh: Equatable {
    let id: Int
    let offline: Bool
  }

  private struct History: Hashable {
    let head: String?
    let words: [String]
    let revision: Int
  }

  private var searchWords: [String] {
    search.split(whereSeparator: \.isWhitespace).map(String.init)
  }

  private var boxLabel: String {
    context?.boxID.map { " · Box \($0.prefix(8).lowercased())" } ?? ""
  }

  var body: some View {
    VStack(spacing: 0) {
      sectionTabs
      sectionActions
      Divider()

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

      if repository != nil, !isOffline {
        Divider()
        FloatingSearchField(text: $search, isFocused: $searchFocused, placeholder: section.searchPlaceholder) {
          search = ""
          searchFocused = false
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
      }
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
    .alert(deletion?.title ?? "", isPresented: Binding(
      get: { deletion != nil }, set: { if !$0 { deletion = nil } }
    ), presenting: deletion) { target in
      Button(target.actionTitle, role: .destructive) { reload(.delete(target)) }
      Button("Cancel", role: .cancel) {}
    } message: { target in
      Text(target.message)
    }
    .alert("Git Operation Failed", isPresented: Binding(
      get: { operationError != nil }, set: { if !$0 { operationError = nil } }
    )) {
      Button("OK") { operationError = nil }
    } message: {
      Text(operationError ?? "")
    }
  }

  private var sectionTabs: some View {
    HStack(spacing: 0) {
      ForEach(SectionChoice.allCases, id: \.self) { choice in
        let selected = section == choice
        Button {
          section = choice
        } label: {
          Text(choice.rawValue)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .lineLimit(1).minimumScaleFactor(0.7)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background {
              if selected { Capsule().fill(Color(uiColor: .systemBackground)).padding(3) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
      }
    }
    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Git View")
    .animation(nil, value: section)
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
  }

  private var sectionActions: some View {
    HStack(spacing: 8) {
      if section == .worktrees, context?.repository?.root != nil {
        Button("New Worktree", systemImage: "plus") {
          searchFocused = false
          worktreeName = ""
          base = ""
          newWorktree = true
        }
        .font(.subheadline.weight(.semibold))
        .disabled(isOffline || isLoading)
      } else if let current = repository?.currentWorktree {
        Label(current.branchLabel + boxLabel, systemImage: "arrow.triangle.branch")
          .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
          .accessibilityLabel("Current branch, \(current.branchLabel + boxLabel)")
      }
      Spacer(minLength: 0)
      Button { reload() } label: {
        Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
      }
      .accessibilityLabel("Refresh Git")
      .disabled(isOffline || isLoading)
    }
    .padding(.leading, 16)
    .padding(.trailing, 8)
  }

  @ViewBuilder private func repositoryView(_ repository: WorkspaceGitRepository) -> some View {
    let words = searchWords
    Group {
      if section == .commits {
        WorkspaceGitHistoryView(location: location, head: repository.head, searchWords: words, isOffline: isOffline)
          .id(History(head: repository.head, words: words, revision: completedRefreshID))
      } else {
        List {
          if section == .branches { branchList(repository, words: words) } else { worktreeList(repository, words: words) }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.interactively)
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

  @ViewBuilder private func branchList(_ repository: WorkspaceGitRepository, words: [String]) -> some View {
    let branches = repository.branches.filter { matches(words, in: [$0.name, $0.ref]) }
    let local = branches.filter { !$0.isRemote }
    let remote = branches.filter(\.isRemote)
    let current = repository.currentWorktree
    if branches.isEmpty, !words.isEmpty {
      ContentUnavailableView.search(text: search)
    } else {
      if !local.isEmpty || words.isEmpty {
        Section("Local Branches") {
          if words.isEmpty, let current, current.branch == nil, let commit = current.commit {
            Label("Detached HEAD · \(commit.prefix(7))", systemImage: "arrow.triangle.branch")
              .foregroundStyle(.secondary)
          }
          if local.isEmpty { Text("No local branches").foregroundStyle(.secondary) }
          ForEach(local) { branch in
            branchRow(branch, in: repository)
          }
        }
      }
      if !remote.isEmpty || words.isEmpty {
        Section("Remote-Tracking Branches") {
          if remote.isEmpty { Text("No remote-tracking branches").foregroundStyle(.secondary) }
          ForEach(remote) { branch in
            branchRow(branch, in: repository)
          }
        }
      }
    }
  }

  private func branchRow(_ branch: Branch, in repository: WorkspaceGitRepository) -> some View {
    let isCurrent = repository.currentWorktree?.branch?.id == branch.id
    let checkout = repository.worktrees.first { $0.branch?.id == branch.id && !$0.isPrunable }
    return VStack(alignment: .leading, spacing: 3) {
      Text(verbatim: branch.name)
      if isCurrent {
        Label("Current branch", systemImage: "checkmark.circle.fill")
          .font(.caption).foregroundStyle(Color.accentColor)
      } else if let checkout {
        Text(verbatim: checkout.path)
          .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
      }
    }
    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    .contentShape(Rectangle())
    .accessibilityElement(children: .combine)
    .accessibilityHint("Touch and hold for branch actions")
    .contextMenu {
      if !isCurrent, let checkout, checkout.canBrowse {
        Button("Browse Worktree", systemImage: "folder") { onBrowseWorktree(checkout.path) }
      } else if !isCurrent, checkout == nil, repository.root != nil, branch.canSwitch {
        Button("Switch to Branch", systemImage: "arrow.triangle.branch") { reload(.switchBranch(branch)) }
      }
      Button("Copy Branch Name", systemImage: "doc.on.doc") { UIPasteboard.general.string = branch.name }
      if context?.deletableBranchRefs?.contains(branch.ref) == true {
        Button("Delete Branch", systemImage: "trash", role: .destructive) {
          searchFocused = false
          deletion = .branch(branch)
        }
      }
    }
  }

  @ViewBuilder private func worktreeList(_ repository: WorkspaceGitRepository, words: [String]) -> some View {
    let current = repository.currentWorktree?.id
    let matching = repository.worktrees.filter {
      matches(words, in: [$0.path, $0.branchLabel, $0.commit ?? ""])
    }
    let worktrees = matching.filter { $0.id == current } + matching.filter { $0.id != current }
    if worktrees.isEmpty {
      if words.isEmpty {
        ContentUnavailableView("No Worktrees", systemImage: "folder")
      } else {
        ContentUnavailableView.search(text: search)
      }
    }
    ForEach(worktrees) { worktree in
      Section {
        worktreeRow(worktree, isCurrent: current == worktree.id)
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

  private func worktreeRow(_ worktree: Worktree, isCurrent: Bool) -> some View {
    Button {
      searchFocused = false
      selectedWorktree = worktree
    } label: {
      HStack(spacing: 12) {
        Image(systemName: isCurrent ? "checkmark.circle.fill" : "folder")
          .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 4) {
          Text(verbatim: worktree.isBare ? "Bare repository" : worktree.branchLabel)
            .font(.body.weight(.medium)).lineLimit(2)
          Text(verbatim: worktree.path)
            .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
          if isCurrent {
            Text("Current worktree\(boxLabel)").font(.caption.weight(.medium)).foregroundStyle(Color.accentColor)
          } else if worktree.isPrunable || worktree.isLocked {
            Text(worktree.isPrunable ? "Unavailable" : "Locked").font(.caption).foregroundStyle(.secondary)
          }
        }
        Spacer(minLength: 0)
        HStack(spacing: 4) {
          Text("Actions")
          Image(systemName: "chevron.down")
        }
        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        .accessibilityHidden(true)
      }
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    .accessibilityHint("Opens worktree actions")
    .contextMenu { worktreeActions(worktree, isCurrent: isCurrent) }
    .confirmationDialog(worktree.branchLabel, isPresented: Binding(
      get: { selectedWorktree?.id == worktree.id },
      set: { if !$0, selectedWorktree?.id == worktree.id { selectedWorktree = nil } }
    ), titleVisibility: .visible) {
      worktreeActions(worktree, isCurrent: isCurrent)
      Button("Cancel", role: .cancel) {}
    }
  }

  @ViewBuilder private func worktreeActions(_ worktree: Worktree, isCurrent: Bool) -> some View {
    if worktree.canBrowse {
      Button("New Chat Here", systemImage: "square.and.pencil") { onOpenWorktree(worktree.path) }
      if let onForkWorktree, context != nil || isCurrent {
        Button("Fork Current Chat Here", systemImage: "arrow.branch") { onForkWorktree(worktree.path) }
      }
      Button("Browse Files", systemImage: "folder") { onBrowseWorktree(worktree.path) }
    }
    Button("Copy Worktree Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = worktree.path }
    if context?.removableWorktreePaths?.contains(worktree.path) == true {
      Button("Remove Worktree", systemImage: "trash", role: .destructive) {
        searchFocused = false
        deletion = .worktree(worktree)
      }
    }
  }

  private func matches(_ words: [String], in texts: [String]) -> Bool {
    words.allSatisfy { SidebarSearch.matches($0, in: texts) }
  }

  private func create(fork: Bool) {
    let name = worktreeName.trimmingCharacters(in: .whitespacesAndNewlines)
    let start = base.trimmingCharacters(in: .whitespacesAndNewlines)
    reload(.createWorktree(name: name, base: start.isEmpty ? "HEAD" : start, fork: fork))
  }

  private func reload(_ action: Operation? = nil) {
    guard !isLoading, !isOffline else { return }
    operation = action
    isLoading = true
    refreshID += 1
  }

  private func perform(_ action: Operation, on connection: FileBrowserConnection) async throws {
    switch action {
    case .createWorktree(let name, let base, let fork):
      let path = try await connection.createWorktree(name: name, base: base)
      try Task.checkCancellation()
      if fork { onForkWorktree?(path) } else { onOpenWorktree(path) }
    case .switchBranch(let branch):
      try await WorkspaceGitRepository.switchBranch(branch, on: connection)
      try Task.checkCancellation()
      onSwitchBranch()
    case .delete(.branch(let branch)):
      try await connection.deleteBranch(branch)
    case .delete(.worktree(let worktree)):
      try await connection.removeWorktree(at: worktree.path)
    }
  }

  private func load() async {
    guard !Task.isCancelled else { return }
    let action = operation
    operation = nil
    guard !isOffline else { return }
    isLoading = true
    error = nil
    defer { if !Task.isCancelled { isLoading = false } }
    var connection: FileBrowserConnection?
    do {
      let opened = try await location.connection()
      connection = opened
      if let action {
        do { try await perform(action, on: opened) } catch {
          if !Task.isCancelled { operationError = error.localizedDescription }
        }
      }
      try Task.checkCancellation()
      let currentContext = try await opened.gitContext(includeConversations: true)
      let updated = if let currentContext { currentContext.repository } else { try await WorkspaceGitRepository.load(on: opened) }
      try Task.checkCancellation()
      repository = updated
      context = currentContext
      completedRefreshID = refreshID
      onLoadWorktree(updated?.currentWorktree)
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
    await connection?.close()
  }
}
