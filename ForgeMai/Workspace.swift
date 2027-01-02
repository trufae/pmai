import MaiACP
import MaiCoding
import MaiForge
import MaiMarkdown
import MaiStandardTools
import MaiUI
import MaiTerminalUI
import MaiWorkspaceUI
import SwiftUI

struct Workspace: View {
  let project: Project
  var checkout: String? = nil
  @Environment(Desk.self) private var desk
  @State private var connection: WorkspaceConnection?
  @State private var failure = ""
  @State private var opened: String?
  @State private var inspected: String?
  private var workspaceKey: String {
    "\(cwd)-\(project.machineID?.uuidString ?? project.hostName)"
  }
  private enum Page: String, CaseIterable { case commits = "Commits", files = "Files", changes = "Changes" }
  @State private var page = Page.commits
  @State private var taskTree: String?
  private var tree: String? {
    get { checkout == nil ? desk.worktree : taskTree }
    nonmutating set {
      if checkout == nil { desk.worktree = newValue == project.cwd ? nil : newValue }
      else { taskTree = newValue }
    }
  }
  @State private var repo: WorkspaceGitRepository?
  @State private var terminal = false
  @State private var newBranch = ""
  @State private var creating = false
  @State private var choosingTree = false
  @State private var pendingCreation = false

  private var cwd: String { tree ?? checkout ?? project.cwd }

  private var scoped: Project {
    var copy = project
    copy.cwd = cwd
    return copy
  }

  var body: some View {
    VStack {
      if project.hostName.isEmpty && connection == nil {
        ContentUnavailableView {
          Label("Open a checkout", systemImage: "folder")
        } description: {
          Text("Link a project folder to browse files, changes and commits.")
        } actions: {
          LinkMachine(project: project)
        }
      } else if let connection {
        if case .remote(let client, _) = connection {
          HStack {
            Text(project.hostName).font(.caption)
            HostBatteryBadge(project.hostName, client: client)
          }
        }
        PagedLists(title: "Workspace", pages: Page.allCases, selection: $page, label: { $0.rawValue }) { tab in
          switch tab {
          case .commits:
            if inspected == nil && repo == nil { Color.clear.syncing(page == .commits) }
            else { Commits(connection: connection, project: scoped, head: repo?.currentWorktree?.commit) }
          case .files:
            Files(connection: connection, project: scoped, path: cwd, repository: repo, active: page == .files)
          case .changes:
            Changes(project: scoped, source: .workspace(connection, nil), repository: repo,
              more: workspaceActions(connection), active: page == .changes)
          }
        }
        .id(cwd)
      } else if !failure.isEmpty {
        ContentUnavailableView {
          Label("Host unavailable", systemImage: "wifi.exclamationmark")
        } description: { Text(failure) }
      } else { Color.clear.syncing(true) }
    }
    .navigationTitle(project.shortTitle).navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if let connection {
        if page == .files {
          Button("Worktrees", systemImage: "arrow.triangle.branch") { choosingTree = true }
        } else if page == .commits {
          Menu("Workspace actions", systemImage: "ellipsis.circle") {
            workspaceActions(connection)
          }
        }
      }
    }
    .fullScreenCover(isPresented: $terminal) { TerminalHost(project: scoped) }
    .sheet(isPresented: $choosingTree, onDismiss: {
      if pendingCreation { pendingCreation = false; creating = true }
    }) {
      if let connection {
        WorktreeList(connection: connection, project: project, repository: $repo, cwd: cwd,
          select: { tree = $0 }, create: { pendingCreation = true })
      }
    }
    .alert("New worktree from HEAD", isPresented: $creating) {
      TextField("Branch name", text: $newBranch).textInputAutocapitalization(.never).autocorrectionDisabled()
      Button("Create") {
        guard let connection else { return }
        Task {
          do { tree = try await connection.createWorktree(name: newBranch); newBranch = "" }
          catch { desk.failure = error.localizedDescription }
        }
      }
      Button("Cancel", role: .cancel) {}
    }
    .task(id: workspaceKey) {
      let key = workspaceKey
      guard inspected != key || connection == nil else { return }
      #if DEBUG && targetEnvironment(simulator)
      if SimulatorPreview.screen == "files" || SimulatorPreview.screen == "changes" {
        page = SimulatorPreview.screen == "changes" ? .changes : .files
        inspected = key
        connection = SimulatorPreview.files()
        desk.bindOrigin(SimulatorPreview.project.repo, to: project)
        return
      }
      #endif
      do {
        if opened != key || connection == nil {
          let previous = connection
          connection = nil
          repo = nil
          inspected = nil
          failure = ""
          await previous?.close()
          guard !project.hostName.isEmpty, !Task.isCancelled else { return }
          let host = try await desk.host(project)
          try Task.checkCancellation()
          connection = try host.workspace(cwd: cwd)
          opened = key
        }
        guard let next = connection else { return }
        var delay = 2
        while !Task.isCancelled {
          do {
            let git = try await desk.recent.read(.repository, in: scoped, for: .seconds(10)) {
              try await WorkspaceGitRepository.load(on: next)
            }
            try Task.checkCancellation()
            if git?.currentWorktree?.commit == nil && page == .commits { page = .files }
            repo = git
            inspected = key
            if let git, project.detectsOrigin, checkout == nil, tree == nil {
              if let origin = git.origin {
                desk.bindOrigin(origin.github, to: project)
              } else if let name = await legacyOrigin(on: next), !Task.isCancelled {
                desk.bindOrigin(name, to: project)
              }
            }
            return
          } catch {
            guard connectionLost(error) else {
              if page == .commits { page = .files }
              inspected = key
              return
            }
            if page == .commits { page = .files }
            try await Task.sleep(for: .seconds(delay))
            delay = min(30, delay * 2)
          }
        }
      } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
  }

  private func workspaceActions(_ connection: WorkspaceConnection) -> WorkspaceActions {
    WorkspaceActions(connection: connection, choosingTree: $choosingTree, terminal: $terminal)
  }

  // Older pmai versions lack origin metadata. Return only owner/name from the host.
  private func legacyOrigin(on connection: WorkspaceConnection) async -> String? {
    let command = #"""
      git remote get-url origin 2>/dev/null | sed -nE 's#^(https://([^/@]*@)?github[.]com/|git@github[.]com:|ssh://git@(ssh[.])?github[.]com(:[0-9]+)?/)([a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+)/?$#\5#p'
      """#
    guard let result = try? await connection.run(command), !result.isError else { return nil }
    return MaiGitHubTool.repoPath(result.text)
  }
}

struct Editor: View {
  @Environment(Desk.self) private var desk
  let connection: WorkspaceConnection
  let project: Project
  let path: String
  let writable: Bool
  var line: Int? = nil
  var shareURL: URL? = nil
  @State var book = BookIndex()
  var initialAnchor: String? = nil
  @State private var jump: SectionJump?
  @State private var linkedPage: BookLocation?
  @State private var pendingPage: BookLocation?
  @State private var browsing = false
  @State private var inserting = false
  @State private var browserTab = BookBrowser.Tab.pages
  @Environment(\.dismiss) private var dismiss
  @State private var offline = false
  @State private var original = ""
  @State private var text = ""
  @State private var version: String?
  @State private var editing = false
  @State private var preview = false
  @State private var selection = MarkdownSelection()
  private var markdown: Bool { MarkdownPage.isPage(path) }
  @State private var saving = false
  @State private var failure = ""
  @State private var discard = false
  @State private var asking = false
  @State private var writing = false
  private var zoom = TextZoom(14)
  @AppStorage("files.wrapLines") private var wrapFiles = true
  private var dirty: Bool { !text.utf8.elementsEqual(original.utf8) }

  var body: some View {
    VStack(spacing: 0) {
      if !failure.isEmpty { Text(failure).foregroundStyle(.red).padding().textSelection(.enabled) }
      if version != nil || dirty {
        ZStack {
          SourceText(text: $text, path: path, size: zoom.size, editing: editing && !saving && !preview,
            line: line, wraps: markdown || wrapFiles, selection: markdown ? selection : nil)
            .ignoresSafeArea(.container, edges: .vertical)
            .opacity(preview ? 0 : 1).allowsHitTesting(!preview).accessibilityHidden(preview)
          if preview { rendered }
        }
        .textZoom(zoom)
        if preview { chapterBar }
        if markdown && editing && !preview {
          MarkdownTools(selection: selection, pickPage: { browse(.pages, insert: true) }).disabled(saving)
        }
      } else if failure.isEmpty { Color.clear.syncing(!offline) }
    }
    .navigationTitle((path as NSString).lastPathComponent).navigationBarTitleDisplayMode(.inline)
    .toolbarBackground(.ultraThinMaterial, for: .navigationBar, .tabBar)
    .toolbarBackground(.visible, for: .navigationBar, .tabBar)
    .toolbar(markdown ? .hidden : .automatic, for: .tabBar)
    .workspaceSwipes(.code, enabled: wrapFiles && !editing && !preview)
    .navigationBarBackButtonHidden(dirty || saving)
    .toolbar {
      if version != nil || dirty {
        if markdown {
          ToolbarItemGroup(placement: .topBarTrailing) {
            Button("Pages, sections and links", systemImage: "list.bullet.indent") { browse(.pages) }
              .disabled(saving)
            if dirty {
              Button("Save", systemImage: "checkmark") { save() }.disabled(saving || version == nil)
            }
            Button(preview ? (writable ? "Write" : "Source") : "Preview",
              systemImage: preview ? (writable ? "pencil" : "chevron.left.forwardslash.chevron.right") : "eye") {
              if !preview { rememberSection() }
              preview.toggle()
              editing = !preview && writable && version != nil
            }.disabled(saving)
          }
        }
        ToolbarItem(placement: .topBarTrailing) {
          Menu {
            if writable && version != nil && !markdown {
              if dirty { Button("Save", systemImage: "checkmark") { save() } }
              if !dirty || !editing {
                Button(editing ? "Done" : "Edit", systemImage: editing ? "checkmark" : "pencil") {
                  preview = false
                  editing.toggle()
                }
              }
            }
            if markdown {
              Button("Sections", systemImage: "text.alignleft") { browse(.outline) }
              Button("Links and backlinks", systemImage: "link") { browse(.links) }
            }
            if markdown && !preview {
              if writable && !editing && version != nil {
                Button("Write", systemImage: "pencil") { editing = true }
              }
              Button("Find", systemImage: "magnifyingglass") {
                selection.view?.findInteraction?.presentFindNavigator(showingReplace: editing)
              }
            }
            if case .remote = connection { TerminalLink(project: project, checkout: project.cwd) }
            if let shareURL { ShareLink(item: shareURL) }
            Section {
              Button("AI assistance", systemImage: "sparkles") { writing = true }
              Button("Ask pmai", systemImage: "bubble.left") { asking = true }
            }
            if dirty {
              Section {
                Button("Discard changes", systemImage: "trash", role: .destructive) { discard = true }
              }
            }
          } label: {
            Label("File actions", systemImage: "ellipsis.circle")
          }
          .menuOrder(.fixed)
          .disabled(saving)
        }
      }
    }
    .sheet(isPresented: $browsing, onDismiss: finishBrowsing) { navigator }
    .navigationDestination(item: $linkedPage) { target in
      if let file = RemoteWorkspacePath.resolve(target.path, relativeTo: project.cwd) {
        Editor(connection: connection, project: project, path: file, writable: writable,
          line: target.line, book: book, initialAnchor: target.anchor)
      }
    }
    .sheet(isPresented: $writing) {
      WritingSheet(project: project, field: path, text: $text, readOnly: !writable || version == nil)
    }
    .confirmationDialog("Discard edits?", isPresented: $discard) {
      Button("Discard changes", role: .destructive) { dismiss() }
    }
    .sheet(isPresented: $asking) { TaskComposer(project: project, title: path, source: path + "\n" + text) }
    .offlineIndicator(offline) { await openFile() }
    .task { if !offline { await openFile() } }
  }

  private var pagePath: String {
    let root = project.cwd.hasSuffix("/") ? project.cwd : project.cwd + "/"
    return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : (path as NSString).lastPathComponent
  }

  private var rendered: some View {
    ScrollViewReader { reader in
      MarkdownFilePreview(text: text.visibleMarkdown, size: zoom.size, navigable: true)
        .onChange(of: jump, initial: true) {
          if let anchor = jump?.anchor {
            reader.scrollTo(anchor, anchor: .top)
          } else if jump == nil, let initialAnchor {
            reader.scrollTo(initialAnchor, anchor: .top)
            selectSection(BookLocation(path: pagePath, anchor: initialAnchor))
          }
        }
        .environment(\.openURL, OpenURLAction { url in
          if url.scheme != nil { return .systemAction }
          guard let target = MarkdownPage.Target(url.relativeString, from: pagePath) else { return .discarded }
          follow(BookLocation(path: target.path, anchor: target.anchor))
          return .handled
        })
    }
  }

  @ViewBuilder private var chapterBar: some View {
    let chapters = book.chapters
    if let index = chapters.firstIndex(where: { $0.target.path == pagePath }) {
      HStack {
        chapterButton(chapters, index - 1, previous: true)
        Button { browse(.pages) } label: {
          VStack(spacing: 2) {
            Text(verbatim: chapters[index].title).font(.subheadline.bold()).lineLimit(1)
            Text("\(index + 1) of \(chapters.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
          }.frame(maxWidth: .infinity, minHeight: 44)
        }
        chapterButton(chapters, index + 1, previous: false)
      }.padding(.horizontal, 8).background(.bar).disabled(saving)
    }
  }

  private func chapterButton(_ list: [MarkdownPage.Link], _ index: Int, previous: Bool) -> some View {
    Button {
      let target = list[index].target
      follow(BookLocation(path: target.path, anchor: target.anchor))
    } label: {
      Label(previous ? "Previous chapter" : "Next chapter", systemImage: previous ? "chevron.left" : "chevron.right")
        .labelStyle(.iconOnly).frame(width: 44, height: 44).contentShape(Rectangle())
    }.disabled(!list.indices.contains(index))
  }

  private func browse(_ tab: BookBrowser.Tab, insert: Bool = false) {
    inserting = insert
    browserTab = tab
    browsing = true
  }

  private var navigator: some View {
    NavigationStack {
      BookBrowser(connection: connection, root: project.cwd, book: book, current: pagePath,
        page: MarkdownPage(path: pagePath, text: text), inserting: inserting, tab: browserTab) { target in
        pendingPage = target
        browsing = false
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close") { browsing = false } }
      }
    }
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
  }

  private func finishBrowsing() {
    guard let target = pendingPage else { return }
    pendingPage = nil
    if inserting {
      let url = MarkdownPage.destination(to: target.path, from: pagePath)
      let label = (target.title ?? target.path).replacingOccurrences(of: "]", with: "\\]")
      selection.replace("[", "](\(url))", placeholder: label)
    } else { follow(target) }
  }

  private func follow(_ target: BookLocation) {
    guard !saving else { return }
    if target.path != pagePath {
      linkedPage = target
    } else {
      selectSection(target)
      if preview { jump = SectionJump(anchor: target.anchor) }
    }
  }

  // The source stays mounted behind the preview. Keep its caret at explicit section jumps.
  private func selectSection(_ target: BookLocation) {
    guard let view = selection.view, let line = target.line ?? MarkdownPage(path: pagePath, text: text)
      .headings.first(where: { $0.anchor == target.anchor })?.line else { return }
    let range = view.sourceLine(line)
    view.selectedRange = NSRange(location: range.location, length: 0)
    view.scrollRangeToVisible(range)
  }

  private func rememberSection() {
    guard let view = selection.view, view.selectedRange.location <= view.textStorage.length else { return }
    let prefix = (view.text as NSString).substring(to: view.selectedRange.location)
    let line = 1 + prefix.lazy.filter(\.isNewline).count
    let heading = MarkdownPage(path: pagePath, text: text).headings.last { $0.line <= line }
    jump = SectionJump(anchor: heading?.anchor)
  }

  private struct SectionJump: Equatable {
    let id = UUID()
    let anchor: String?
  }

  private func openFile() async {
    guard version == nil && !dirty else { return }
    do {
      let loaded = try await desk.recent.read(.text(path), in: project, for: .seconds(10),
        cost: { $0.0.utf8.count }) {
          try await CodingWorkspace.open(path, on: connection)
        }
      try Task.checkCancellation()
      guard version == nil && !dirty else { return }
      offline = false
      failure = ""
      preview = markdown && line == nil
      original = loaded.0
      text = loaded.0
      version = loaded.1
    } catch {
      guard !Task.isCancelled else { return }
      offline = connectionLost(error)
      failure = offline ? "" : error.localizedDescription
    }
  }

  private func save() {
    guard let version, !saving else { return }
    saving = true
    let snapshot = text
    Task {
      defer { saving = false }
      do {
        self.version = try await connection.write(path, data: Data(snapshot.utf8), expectedVersion: version)
        desk.recent.invalidate(project)
        original = snapshot
        failure = self.version == nil ? "Saved. Reopen to edit again." : ""
        editing = false
        if markdown {
          book.saved(pagePath, text: snapshot)
          if !preview { rememberSection() }
          preview = true
        }
      } catch {
        // A version conflict must reopen the host copy even inside the file cache window.
        desk.recent.invalidate(project)
        failure = error.localizedDescription
      }
    }
  }
}

struct WorkspaceActions: View {
  let connection: WorkspaceConnection
  @Binding var choosingTree: Bool
  @Binding var terminal: Bool

  var body: some View {
    Button("Worktrees", systemImage: "arrow.triangle.branch") { choosingTree = true }
    if case .remote = connection {
      Button("Terminal", systemImage: "terminal") { terminal = true }
    }
  }
}

struct Changes: View {
  enum Source {
    case workspace(WorkspaceConnection, WorkspaceGitCommit?)
    case pullCommit(PullCommit)
  }

  @Environment(Desk.self) private var desk
  let project: Project
  let source: Source
  var pullContext: String? = nil
  @State private var question = ReviewPrompt()
  @State private var searchingDiff = false
  private var commit: (id: String, subject: String, author: String, message: String)? {
    switch source {
    case .workspace(_, let entry): entry.map { ($0.id, $0.subject, $0.author, $0.subject) }
    case .pullCommit(let entry): (entry.id, entry.subject, entry.author, entry.message)
    }
  }
  var repository: WorkspaceGitRepository? = nil
  var more: WorkspaceActions? = nil
  var active = true
  @State private var changes: WorkspaceChanges?
  @State private var query = ""
  @State private var offline = false
  @State private var failure = ""
  @State private var task: Shortcut?
  @State private var opened: CodingRun?
  @State private var selected: String?
  @State private var line: Int?

  var body: some View {
    VStack {
      if let changes {
        if changes.files.isEmpty { ScrollView { ContentUnavailableView(commit == nil ? "No unstaged changes" : "Empty commit", systemImage: "checkmark.circle") } }
        else if let results = changes.matching(query) {
          if let commit {
            CodeDiff(results).reviewReferences(question)
              .diffTitle { Text(verbatim: commit.subject).font(.headline).lineLimit(1) }
          } else {
            CodeDiff(results, select: { file, row in
              guard let path = file.newPath, let number = row.newNumber else { return }
              line = number
              selected = RemoteWorkspacePath.resolve(path, relativeTo: changes.root)
            })
          }
        } else {
          ContentUnavailableView.search(text: query)
        }
      } else if failure.isEmpty { Color.clear.syncing(!offline) }
      if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
    }
    .bottomSearch(text: $query, prompt: "Search files and diff text", presented: commit == nil ? nil : $searchingDiff)
    .onChange(of: searchingDiff) { if !searchingDiff { query = "" } }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if let commit, let changes, !changes.files.isEmpty {
        ReviewChatBar(project: project, title: commit.subject, context: "commit/" + commit.id,
          pullContext: pullContext, prompt: question) {
            [project.repo, commit.id, commit.author, commit.message, changes.patch].joined(separator: "\n\n")
          }
      }
    }
    .toolbar(commit != nil ? .hidden : .automatic, for: .tabBar)
    .toolbar {
      if active {
        ToolbarItemGroup(placement: .topBarTrailing) {
          if let commit {
            Button("Search diff", systemImage: "magnifyingglass") { searchingDiff.toggle() }
            if let url = project.commitURL(commit.id) { ShareLink(item: url) }
          }
          Menu("Workspace actions", systemImage: "ellipsis.circle") {
            if let commit {
              Button("Ask AI about this commit", systemImage: "bubble.left") { task = .ask }
                .disabled(changes == nil)
              let runs = desk.runs.filter { $0.record.project == project.id && $0.record.context == "commit/" + commit.id }
              if !runs.isEmpty {
                Menu("Conversations", systemImage: "bubble.left.and.bubble.right") {
                  ForEach(runs) { run in
                    Button(String(run.record.prompt.prefix(80))) { opened = run }
                  }
                }
              }
            }
            Button("Review with pmai", systemImage: "sparkles") { task = .review }
              .disabled(changes?.files.isEmpty != false)
            if let more { more }
            else {
              switch source {
              case .workspace(.remote, _): TerminalLink(project: project, checkout: project.cwd)
              case .pullCommit: TerminalLink(project: project)
              default: EmptyView()
              }
            }
          }
        }
      }
    }
    .refreshable { await load() }
    .navigationDestination(item: $selected) { path in
      if case .workspace(let connection, nil) = source {
        Editor(connection: connection, project: project, path: path, writable: true, line: line,
          shareURL: project.fileURL(path, in: repository))
      }
    }
    .sheet(item: $opened) { run in
      TaskComposer(project: project, title: run.record.title, resumed: run)
    }
    .sheet(item: $task) { action in
      let patch = changes?.patch ?? ""
      if let commit {
        let reference = [project.repo, commit.id, commit.author, commit.message, patch].joined(separator: "\n\n")
        TaskComposer(project: project, title: commit.subject, context: "commit/" + commit.id,
          pullContext: pullContext, source: reference, initial: action)
      } else {
        TaskComposer(project: project, title: "Review changes", source: patch, initial: action)
      }
    }
    .task { if !offline && changes == nil { await load(refresh: false) } }
    .offlineIndicator(offline) { await load() }
  }

  private func githubChanges(_ id: String) async throws -> WorkspaceChanges {
    let patch = try await desk.forge(project).githubCommitDiff(id)
    try Task.checkCancellation()
    return await Task.detached { WorkspaceChanges.parsePatch(patch) }.value
  }

  private func fetch() async throws -> WorkspaceChanges {
    let connection: WorkspaceConnection
    let commit: WorkspaceGitCommit?
    switch source {
    case .pullCommit(let entry): return try await githubChanges(entry.id)
    case .workspace(let host, let entry): (connection, commit) = (host, entry)
    }
    guard let commit, project.kind == .github, !project.repo.isEmpty else {
      return try await WorkspaceChanges.load(on: connection, commit: commit, contextLines: 5)
    }
    // A slow host RPC can outlive cancellation. Return the winning read without joining it.
    let (results, output) = AsyncStream<Result<WorkspaceChanges, Error>>.makeStream()
    let (startHost, gate) = AsyncStream<Void>.makeStream()
    let delay = Task {
      try await Task.sleep(for: .milliseconds(350))
      gate.finish()
    }
    let github = Task {
      do {
        output.yield(.success(try await githubChanges(commit.id)))
      } catch {
        gate.finish()
        output.yield(.failure(error))
      }
    }
    let host = Task {
      for await _ in startHost {}
      do {
        try Task.checkCancellation()
        output.yield(.success(try await WorkspaceChanges.load(on: connection, commit: commit, contextLines: 5)))
      } catch { output.yield(.failure(error)) }
    }
    defer {
      github.cancel()
      host.cancel()
      delay.cancel()
      gate.finish()
      output.finish()
    }
    var failed = false
    for await result in results {
      if failed { return try result.get() }
      if case .success(let changes) = result { return changes }
      failed = true
    }
    throw CancellationError()
  }

  private func load(refresh: Bool = true) async {
    do {
      #if DEBUG && targetEnvironment(simulator)
      if SimulatorPreview.screen == "changes" {
        changes = WorkspaceChanges.parsePatch(SimulatorPreview.diff)
        return
      }
      #endif
      let result = try await desk.recent.read(commit.map { .commit($0.id) } ?? .changes, in: project,
        for: .seconds(commit == nil ? 8 : 600), refresh: refresh, cost: RecentReads.patchCost) {
          try await fetch()
        }
      try Task.checkCancellation()
      if changes?.patch != result.patch || changes?.root != result.root { changes = result }
      offline = false
      failure = ""
    } catch {
      guard !Task.isCancelled else { return }
      offline = connectionLost(error)
      failure = offline ? "" : error.localizedDescription
    }
  }
}

private struct Commits: View {
  @State private var markPicker: PrivateMarkPicker?
  @Environment(Desk.self) private var desk
  let connection: WorkspaceConnection
  let project: Project
  let head: String?
  @State private var counts: [String: LineCounts] = [:]
  @State private var authors: [String: ForgeContributor] = [:]
  @State private var commits: [WorkspaceGitCommit] = []
  @State private var query = ""
  @State private var saved: [WorkspaceGitCommit] = []
  private var history: [WorkspaceGitCommit] {
    guard !saved.isEmpty else { return commits }
    let loaded = Set(commits.map(\.id))
    let marks = desk.marks(for: project)
    return commits + saved.filter { !loaded.contains($0.id) && marks[$0.id]?.pinned == true }
  }
  @State private var loadedHead: String?
  @State private var offline = false
  @State private var more = false
  @State private var syncing = false
  @State private var errorText = ""
  var body: some View {
    List {
      let marks = desk.marks(for: project)
      let matches = history.filter { commit in
        query.isEmpty || marks[commit.id]?.emoji == query
          || commit.subject.localizedCaseInsensitiveContains(query)
          || commit.author.localizedCaseInsensitiveContains(query)
          || commit.tags.contains { $0.localizedCaseInsensitiveContains(query) }
          || commit.id.localizedCaseInsensitiveContains(query)
      }
      if matches.isEmpty && !query.isEmpty && !syncing {
        ContentUnavailableView.search(text: query).listRowSeparator(.hidden)
      }
      let ordered = matches.pinnedFirst { marks[$0.id]?.pinned == true }
      DayRows(items: ordered, date: { marks[$0.id]?.pinned == true ? nil : $0.date }) { commit in
        NavigationLink {
          Changes(project: project, source: .workspace(connection, commit)).navigationTitle(commit.subject)
        } label: {
          HStack(alignment: .center, spacing: 9) {
            ContributorAvatar(project: project, name: commit.author, avatar: authors[commit.id]?.avatar_url)
            VStack(alignment: .leading) {
              Text(commit.subject)
              if !commit.tags.isEmpty {
                Label(commit.tags.joined(separator: " · "), systemImage: "tag")
                  .font(.caption.weight(.semibold)).foregroundStyle(.tint)
              }
              HStack(spacing: 5) {
                marks[commit.id]?.badge
                Text("\(commit.id.prefix(8)) · \(commit.author)").font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                if let stats = counts[commit.id] { stats.badge.fixedSize() }
              }
            }
          }
        }
        .markedRow(marks[commit.id])
        .contextMenu {
          ItemMarkMenu(project: project, key: commit.id, markPicker: $markPicker)
          if let url = project.commitURL(commit.id) { ShareLink(item: url) }
        }
      }
      if more { Button("Load more") { Task { await load() } } }
      if !errorText.isEmpty { Text(errorText) }
    }
    .listStyle(.plain)
    .sheet(item: $markPicker) { $0 }
    .bottomSearch(text: $query, prompt: "Search loaded commits")
    .loadAtBottom { if query.isEmpty && more && !syncing && !offline { await load() } }
    .syncing(syncing && commits.isEmpty && !offline)
    .task(id: commits.last?.id) { await loadAuthors() }
    .task(id: commits.last?.id) { await loadPins() }
    .task(id: history.map(\.id)) { await loadCounts() }
    .task(id: head) { if !offline && (commits.isEmpty || loadedHead != head) { await load() } }
    .offlineIndicator(offline) { await load() }
    .refreshable { await load(refresh: true) }
  }

  private func loadPins() async {
    guard !commits.isEmpty else { return }
    let loaded = Set((commits + saved).map(\.id))
    let missing = desk.marks(for: project).compactMap { key, mark in
      mark.pinned && !key.contains("/") && !loaded.contains(key) ? key : nil
    }.sorted()
    for start in stride(from: 0, to: missing.count, by: 50) {
      let ids = Array(missing[start..<min(start + 50, missing.count)])
      guard !Task.isCancelled else { return }
      if let batch = try? await desk.recent.read(.pinnedCommits(ids), in: project, for: .seconds(600), fetch: {
        try await WorkspaceGitCommit.lookup(ids, on: connection)
      }), !Task.isCancelled { saved += batch }
    }
  }

  private func loadCounts() async {
    let history = self.history
    for start in stride(from: 0, to: history.count, by: 25) {
      let batch = Array(history[start..<min(start + 25, history.count)])
      guard !Task.isCancelled else { return }
      if batch.allSatisfy({ counts[$0.id] != nil }) { continue }
      if let stats = try? await desk.recent.read(.historyStats(batch.map(\.id)), in: project, for: .seconds(600), cost: { $0.count * 160 }, fetch: {
        try await LineCounts.history(batch, on: connection)
      }), !Task.isCancelled {
        counts.merge(stats) { _, latest in latest }
      }
    }
  }

  private func loadAuthors() async {
    guard project.kind == .github, !project.repo.isEmpty else { return }
    // Git log can order merges differently from GitHub. Only attach exact SHA matches.
    for offset in stride(from: 0, to: commits.count, by: 50) {
      let sha = commits[offset].id
      guard !Task.isCancelled else { return }
      if let batch = try? await desk.recent.read(.authors(sha), in: project, for: .seconds(600), fetch: {
        try await desk.forge(project).githubCommitAuthors(from: sha)
      }), !Task.isCancelled {
        authors.merge(batch) { _, latest in latest }
      }
    }
  }

  private func load(refresh: Bool = false) async {
    guard !syncing else { return }
    syncing = true
    defer { syncing = false }
    guard let head else { errorText = "No checked-out commit."; return }
    do {
      let reset = refresh || loadedHead != head
      let offset = reset ? 0 : commits.count
      let result = try await desk.recent.read(.history(head, offset), in: project, for: .seconds(600), refresh: refresh) {
        try await WorkspaceGitCommit.loadPage(head: head, offset: offset, on: connection)
      }
      try Task.checkCancellation()
      if reset { commits = []; saved = []; authors = [:]; counts = [:]; loadedHead = head }
      offline = false
      commits += result.commits
      more = result.hasMore
      errorText = ""
    } catch {
      guard !Task.isCancelled else { return }
      offline = connectionLost(error)
      errorText = offline ? "" : error.localizedDescription
    }
  }
}

/// A push keeps the presenting screen (including any draft) on its own navigation stack.
struct TerminalLink: View {
  let project: Project
  var checkout: String? = nil
  @Environment(Desk.self) private var desk

  private var folder: Project {
    var copy = project
    let selected = desk.current?.id == project.id ? desk.worktree : nil
    copy.cwd = checkout ?? selected ?? project.cwd
    return copy
  }

  var body: some View {
    if !project.hostName.isEmpty {
      NavigationLink {
        TerminalHost(project: folder).toolbar(.hidden, for: .navigationBar, .tabBar)
      } label: { Label("Open terminal", systemImage: "terminal") }
    }
  }
}

struct TerminalHost: View {
  let project: Project
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var host: RemoteHostConnection?
  @State private var failure = ""

  var body: some View {
    Group {
      if let host {
        WorkspaceTerminal(hostID: project.id, endpoint: host.url, name: host.name, cwd: project.cwd) { id in
          try host.workspace(cwd: project.cwd, resumeID: id)
        }
      } else if !failure.isEmpty {
        Text(failure)
        Button("Done") { dismiss() }
      } else { ProgressView() }
    }.task {
      do { host = try await desk.host(project) }
      catch { failure = error.localizedDescription }
    }
  }
}
