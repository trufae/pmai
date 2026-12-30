import MaiACP
import MaiStandardTools
import SwiftUI
import UniformTypeIdentifiers

struct Files: View {
  let connection: WorkspaceConnection
  let project: Project
  let path: String
  @State private var files: [WorkspaceFileEntry] = []
  @State private var offset: Int?
  @State private var query = ""
  @State private var hidden = false
  @State private var failure = ""
  @State private var writable = false
  @State private var loading = false

  @State private var management = false
  @State private var action: FileAction?
  @State private var input = ""
  @State private var deleting: WorkspaceFileEntry?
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
      if busy { ProgressView("Updating files…") }
      if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      ForEach(files.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { entry in
        HStack {
          NavigationLink {
            if entry.isDirectory {
              Files(connection: connection, project: project, path: entry.path).navigationTitle(entry.name)
            } else {
              Editor(connection: connection, project: project, path: entry.path, writable: writable)
            }
          } label: {
            Label(entry.name, systemImage: entry.isDirectory ? "folder.fill" : "doc.text")
              .font(.system(.subheadline, design: .monospaced))
          }
          if management || !entry.isDirectory {
            Menu {
              if !entry.isDirectory {
                Button("Save to Files", systemImage: "square.and.arrow.down") { download(entry) }
              }
              if management {
                Button("Rename or move", systemImage: "pencil") {
                  input = entry.name
                  action = .move(entry)
                }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = entry }
              }
            } label: { Label("Actions for \(entry.name)", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
          }
        }
      }
      if let offset, !loading { Button("Load more") { Task { await load(offset) } } }
      if loading { ProgressView() }
    }
    .workspaceSwipes(.code)
    .disabled(busy)
    .toolbar {
      if writable {
        Menu {
          Button("New file", systemImage: "doc.badge.plus") { input = ""; action = .file }
          if management {
            Button("New folder", systemImage: "folder.badge.plus") { input = ""; action = .folder }
          }
          Button("Upload from Files", systemImage: "square.and.arrow.up") { importing = true }
        } label: { Label("Add file or folder", systemImage: "plus") }.disabled(busy)
      }
    }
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
    .bottomSearch(text: $query, prompt: "Filter files", hiddenFiles: $hidden)
    .task(id: hidden) { await load(0) }
    .refreshable { await load(0) }
  }

  private func perform(reload: Bool = true, _ operation: @escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    busy = true
    failure = ""
    Task {
      defer { busy = false }
      do {
        try await operation()
        if reload { await load(0) }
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

  private func load(_ start: Int) async {
    loading = true
    defer { loading = false }
    do {
      guard let response = try await connection.request(.init(.list, path: path, offset: start,
        limit: 200, showHidden: hidden)).listing else { throw WorkspaceFileError("No directory listing.") }
      try Task.checkCancellation()
      writable = response.writeEnabled
      management = writable && response.supportsFileManagement == true
      files = start == 0 ? response.entries : files + response.entries
      offset = response.nextOffset
      failure = ""
    } catch { if !Task.isCancelled { failure = error.localizedDescription } }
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
