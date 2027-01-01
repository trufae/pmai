import MaiACP
import MaiStandardTools
import SwiftUI
import UniformTypeIdentifiers

struct Files: View {
  @Environment(Desk.self) private var desk
  let connection: WorkspaceConnection
  let project: Project
  let path: String
  var repository: WorkspaceGitRepository? = nil
  var active = true
  @State private var files: [WorkspaceFileEntry] = []
  @State var filter: FileFilter = .all
  @State private var changes: [String: Set<WorkspaceFileChange>]?
  @State private var offset: Int?
  @State private var query = ""
  @State private var hidden = false
  @State private var failure = ""
  @State private var writable = false
  @State private var loading = false
  @State private var offline = false
  @State private var failedOffset = 0
  @State private var listedHidden: Bool?

  @State private var management = false
  @State private var action: FileAction?
  @State private var input = ""
  @State private var deleting: WorkspaceFileEntry?
  @State private var selecting = false
  @State private var selection = Set<String>()
  @State private var confirmingBatch = false
  @State private var batch: FileBatch?
  @State private var terminal = false
  @State private var importing = false
  @State private var export: TransferDocument?
  @State private var exporting = false
  @State private var exportName = ""
  @State private var created: String?
  @State private var busy = false

  private enum FileAction {
    case file, folder, move(WorkspaceFileEntry)
    var title: String {
      switch self {
      case .file: "New file"
      case .folder: "New folder"
      case .move: "Rename or move"
      }
    }
  }

  var body: some View {
    List {
      if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      let matches = files.filter {
        (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) && filter.matches(changes?[$0.name])
      }
      if matches.isEmpty && !loading && !offline && failure.isEmpty {
        if filter != .all {
          Button("Clear filter · " + filter.title) { filter = .all }
        } else if !query.isEmpty {
          ContentUnavailableView.search(text: query).listRowSeparator(.hidden)
        } else if offset == nil && listedHidden != nil {
          ContentUnavailableView {
            Label("Empty folder", systemImage: "folder")
          } actions: {
            if !hidden { Button("Show hidden files") { hidden = true } }
          }.listRowSeparator(.hidden)
        }
      }
      ForEach(matches) { entry in
        let status = WorkspaceFileChange.ordered.filter { changes?[entry.name]?.contains($0) == true }
        let link = status.contains(.untracked) ? nil : project.fileURL(entry.path, in: repository, folder: entry.isDirectory)
        let label =
          HStack(spacing: 6) {
            Label {
              Text(verbatim: entry.name)
                .font(.system(.subheadline, design: .monospaced, weight: entry.isDirectory ? .semibold : .regular))
                .foregroundStyle(entry.isDirectory ? Color.blue : status.first?.color ?? .primary)
            } icon: {
              Image(systemName: entry.symbol)
                .foregroundStyle(entry.isDirectory ? Color.blue : status.first?.color ?? .secondary)
            }
            Spacer(minLength: 0)
            ForEach(status, id: \.self) { change in
              Image(systemName: change.icon).font(.caption.bold()).foregroundStyle(change.color)
                .accessibilityLabel(change.title)
            }
          }
        if selecting {
          Button {
            if !selection.insert(entry.path).inserted { selection.remove(entry.path) }
          } label: {
            HStack {
              Image(systemName: selection.contains(entry.path) ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selection.contains(entry.path) ? Color.accentColor : .secondary)
              label
            }.contentShape(Rectangle())
          }
          .disabled(entry.isDirectory)
          .accessibilityValue(selection.contains(entry.path) ? "Selected" : "")
        } else {
          NavigationLink {
            if entry.isDirectory {
              Files(connection: connection, project: project, path: entry.path, repository: repository, filter: filter).navigationTitle(entry.name)
            } else {
              Editor(connection: connection, project: project, path: entry.path, writable: writable, shareURL: link)
            }
          } label: {
            label
          }
          .contextMenu {
            if let link { ShareLink(item: link) }
            if !status.isEmpty {
              Section(entry.isDirectory ? "Changes inside this folder" : "Git status") {
                ForEach(status, id: \.self) { change in
                  Label(change.explanation, systemImage: change.icon)
                }
              }
            }
            if !entry.isDirectory {
              Button("Select files", systemImage: "checkmark.circle") {
                selection = [entry.path]
                selecting = true
              }
              Button("Save to Files", systemImage: "square.and.arrow.down") { download(entry) }
            }
            if management {
              Button("Rename or move", systemImage: "pencil") {
                input = entry.name
                action = .move(entry)
              }
              Button("Delete", systemImage: "trash", role: .destructive) { deleting = entry }
            }
          }
        }
      }
      if let offset, !loading { Button("Load more") { Task { await load(offset) } } }
    }
    .listStyle(.plain)
    .loadAtBottom { if let offset, !loading && !busy && !offline { await load(offset) } }
    .syncing(((loading && files.isEmpty) || busy) && !offline)
    .offlineIndicator(offline) { if !loading && !busy { await load(failedOffset) } }
    .disabled(busy)
    .bottomSearch(text: $query, prompt: filter == .all ? "Filter files" : filter.title,
      hiddenFiles: $hidden, filter: changes == nil ? nil : $filter)
    .safeAreaInset(edge: .bottom) {
      if selecting { selectionBar }
    }
    .sheet(item: $batch) { batch in
      BatchPicker(batch: batch) { success in
        if success { finishSelection() }
        self.batch = nil
      }
    }
    .toolbar {
      if active {
        Menu("File actions", systemImage: "ellipsis.circle") {
          if !selecting {
            Button("Select files", systemImage: "checkmark.circle") { selecting = true }
          }
          if writable && !selecting {
            Button("New file", systemImage: "doc.badge.plus") { input = ""; action = .file }
            if management {
              Button("New folder", systemImage: "folder.badge.plus") { input = ""; action = .folder }
            }
            Button("Upload from Files", systemImage: "square.and.arrow.up") { importing = true }
          }
          if case .remote = connection {
            Button("Terminal", systemImage: "terminal") { terminal = true }
          }
        }.disabled(busy)
      }
    }
    .fullScreenCover(isPresented: $terminal) { TerminalHost(project: project) }
    .navigationDestination(item: $created) { file in
      Editor(connection: connection, project: project, path: file, writable: writable)
    }
    .alert(action?.title ?? "", isPresented: Binding(get: { action != nil },
      set: { if !$0 { action = nil } }), presenting: action) { operation in
      TextField("Name", text: $input).autocorrectionDisabled().textInputAutocapitalization(.never)
      Button("Cancel", role: .cancel) {}
      Button("Save") { apply(operation, name: input) }.disabled(input.isEmpty)
    } message: { operation in
      if case .move = operation { Text("Enter a new name or a path relative to this folder, including the name.") }
    }
    .confirmationDialog("Delete from the remote machine?", isPresented: Binding(get: { deleting != nil },
      set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { entry in
      Button("Delete \(entry.name)", role: .destructive) {
        perform { _ = try await connection.request(.init(.remove, path: entry.path, recursive: entry.isDirectory)) }
      }
    } message: { entry in
      Text(entry.isDirectory && !entry.isSymbolicLink ? "This permanently deletes the folder and everything in it." :
        "This permanently deletes the remote file.")
    }
    .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
      do { upload(try result.get()) } catch { failure = error.localizedDescription }
    }
    .fileExporter(isPresented: $exporting, document: export, contentType: .data, defaultFilename: exportName) { result in
      export = nil
      if case .failure(let error) = result { failure = error.localizedDescription }
    }
    .task(id: hidden) {
      if listedHidden == hidden && files.count > 200 { return }
      await load(0, refresh: false)
    }
    .refreshable { await load(0) }
  }

  private var selectedFiles: [WorkspaceFileEntry] {
    files.filter { !$0.isDirectory && selection.contains($0.path) }
  }

  private var selectionBar: some View {
    let chosen = selectedFiles
    return HStack {
      Button("Cancel") { finishSelection() }
      Spacer()
      Text("\(chosen.count) selected").font(.subheadline.monospacedDigit())
      Spacer()
      Button("Save to Files", systemImage: "square.and.arrow.down") {
        download(chosen)
      }.labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44).disabled(chosen.isEmpty)
      if management {
        Button("Delete files", systemImage: "trash", role: .destructive) {
          confirmingBatch = true
        }
        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44).disabled(chosen.isEmpty)
        .confirmationDialog("Permanently delete \(chosen.count) files from \(project.hostName)?",
          isPresented: $confirmingBatch, titleVisibility: .visible, presenting: chosen) { entries in
          Button("Delete \(entries.count) files", role: .destructive) { delete(entries) }
        } message: { entries in
          Text(entries.prefix(8).map(\.name).joined(separator: "\n") +
            (entries.count > 8 ? "\n…and \(entries.count - 8) more" : ""))
        }
      }
    }.padding(.horizontal, 16).background(.bar).disabled(busy)
  }

  private func finishSelection() {
    selection.removeAll()
    selecting = false
  }

  private func delete(_ entries: [WorkspaceFileEntry]) {
    guard management, !entries.isEmpty else { return }
    perform(reload: false) {
      var removed = Set<String>()
      for entry in entries {
        do {
          _ = try await connection.request(.init(.remove, path: entry.path, recursive: false))
          removed.insert(entry.path)
        } catch {
          failure = "Deleted \(removed.count) of \(entries.count). \(entry.name): \(error.localizedDescription)"
          break
        }
      }
      desk.recent.invalidate(project)
      selection.subtract(removed)
      files.removeAll { removed.contains($0.path) }
      if let offset { self.offset = max(0, offset - removed.count) }
      if selection.isEmpty { finishSelection() }
    }
  }

  private func download(_ entries: [WorkspaceFileEntry]) {
    perform(reload: false) {
      let staged = try FileBatch()
      for entry in entries {
        let data = try await connection.read(entry.path, maximumSize: TransferDocument.limit)
        try await staged.add(data, name: entry.name)
      }
      batch = staged
    }
  }

  private func perform(reload: Bool = true, _ operation: @escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    busy = true
    failure = ""
    Task {
      defer { busy = false }
      do {
        try await operation()
        if reload {
          desk.recent.invalidate(project)
          await load(0)
        }
      } catch { failure = error.localizedDescription }
    }
  }

  private func destination(_ name: String, moving: Bool = false) throws -> String {
    guard !name.isEmpty, name != ".", name != "..", !RemoteWorkspacePath.isAbsolute(name),
      moving || (!name.contains("/") && !name.contains("\\")),
      let resolved = RemoteWorkspacePath.resolve(name, relativeTo: path) else {
      throw WorkspaceFileError("Choose a valid name in this folder.")
    }
    return resolved
  }

  private func apply(_ operation: FileAction, name: String) {
    perform {
      switch operation {
      case .file:
        let file = try destination(name)
        try await connection.write(file, data: Data(), overwrite: false)
        created = file
      case .folder:
        _ = try await connection.request(.init(.mkdir, path: destination(name)))
      case .move(let entry):
        _ = try await connection.request(.init(.move, path: entry.path, destination: destination(name, moving: true)))
      }
    }
  }

  private func upload(_ url: URL) {
    perform {
      let file = try destination(url.lastPathComponent)
      let data = try await Task.detached {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard try handle.seekToEnd() <= TransferDocument.limit else {
          throw WorkspaceFileError("Choose a file up to 16 MiB.")
        }
        try handle.seek(toOffset: 0)
        return try handle.readToEnd() ?? Data()
      }.value
      try await connection.write(file, data: data, overwrite: false)
    }
  }

  private func download(_ entry: WorkspaceFileEntry) {
    perform(reload: false) {
      let data = try await connection.read(entry.path, maximumSize: TransferDocument.limit)
      exportName = entry.name
      export = TransferDocument(data: data)
      exporting = true
    }
  }

  private func load(_ start: Int, refresh: Bool = true) async {
    loading = true
    defer { loading = false }
    do {
      var request = WorkspaceFileRequest(.list, path: path, offset: start, limit: 200, showHidden: hidden)
      request.includeGitChanges = true
      let response = try await desk.recent.read(.folder(path, hidden, start), in: project,
        for: .seconds(10), refresh: refresh) {
          guard let listing = try await connection.request(request).listing else {
            throw WorkspaceFileError("No directory listing.")
          }
          return listing
        }
      try Task.checkCancellation()
      if start == 0 { changes = response.gitChanges }
      else if let page = response.gitChanges { changes?.merge(page) { _, latest in latest } }
      #if DEBUG && targetEnvironment(simulator)
      if SimulatorPreview.screen == "files" && path == SimulatorPreview.project.cwd {
        changes = ["Sources": [.unstaged, .staged], "Tests": [.conflict], "README.md": [.unstaged],
          "LICENSE": [.untracked], "Package.swift": [.staged]]
      }
      #endif
      if changes == nil { filter = .all }
      offline = false
      writable = response.writeEnabled
      management = writable && response.supportsFileManagement == true
      listedHidden = hidden
      if start != 0 { files += response.entries }
      else if files != response.entries { files = response.entries }
      if start == 0 { selection.formIntersection(files.map(\.path)) }
      offset = response.nextOffset
      failure = ""
    } catch {
      guard !Task.isCancelled else { return }
      failedOffset = start
      offline = connectionLost(error)
      failure = offline ? "" : error.localizedDescription
    }
  }
}

private struct TransferDocument: FileDocument {
  static let limit = 16 * 1024 * 1024
  static let readableContentTypes: [UTType] = [.data]
  let data: Data
  init(data: Data) { self.data = data }
  init(configuration: ReadConfiguration) throws {
    guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
    self.data = data
  }
  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

extension WorkspaceFileChange {
  static let ordered: [Self] = [.conflict, .unstaged, .staged, .untracked]

  var title: String {
    switch self {
    case .conflict: "Conflicts"
    case .unstaged: "Unstaged"
    case .staged: "Staged"
    case .untracked: "Untracked"
    }
  }

  var explanation: String {
    switch self {
    case .conflict: "Conflict · Resolve before committing"
    case .unstaged: "Unstaged · Edits outside the next commit"
    case .staged: "Staged · Ready for the next commit"
    case .untracked: "Untracked · Not yet added to Git"
    }
  }

  var color: Color {
    switch self {
    case .conflict: .red
    case .unstaged: .orange
    case .staged: .green
    case .untracked: .purple
    }
  }

  var icon: String {
    switch self {
    case .conflict: "exclamationmark.triangle.fill"
    case .unstaged: "pencil.circle"
    case .staged: "checkmark.circle.fill"
    case .untracked: "questionmark.circle"
    }
  }
}

private extension WorkspaceFileEntry {
  var symbol: String {
    if isDirectory { return isSymbolicLink ? "link" : "folder.fill" }
    if isSymbolicLink { return "link" }
    switch name.lowercased() {
    case "license", "license.md", "copying": return "scroll"
    case "readme", "readme.md", "readme.markdown": return "book.closed"
    case "makefile", "dockerfile", "package.swift", "package.json", "cargo.toml": return "shippingbox"
    case ".gitignore", ".gitattributes", ".editorconfig": return "slider.horizontal.3"
    default: break
    }
    let ext = (name as NSString).pathExtension.lowercased()
    if let type = UTType(filenameExtension: ext) {
      if type.conforms(to: .image) { return "photo" }
      if type.conforms(to: .movie) { return "film" }
      if type.conforms(to: .audio) { return "waveform" }
      if type.conforms(to: .archive) { return "doc.zipper" }
    }
    switch ext {
    case "swift": return "swift"
    case "md", "mdx", "markdown", "rst": return "doc.richtext"
    case "sh", "zsh", "fish", "bash", "ps1": return "terminal"
    case "yaml", "yml", "toml", "ini", "cfg", "plist", "conf": return "slider.horizontal.3"
    case "json", "jsonl": return "curlybraces"
    case "db", "sqlite", "sql": return "cylinder"
    case "csv", "tsv", "xlsx": return "tablecells"
    case "c", "h", "cpp", "cc", "rs", "m", "mm", "py", "go", "ts", "tsx", "js", "jsx", "rb", "java", "kt", "html", "css", "xml", "vue", "php": return "chevron.left.forwardslash.chevron.right"
    case "txt", "log", "pdf": return "doc.text"
    default: return "doc"
    }
  }
}
