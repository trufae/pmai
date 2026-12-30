import MaiACP
import MaiStandardTools
import SwiftUI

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
          if management {
            Menu {
              Button("Rename or move", systemImage: "pencil") {
                input = entry.name
                action = .move(entry)
              }
              Button("Delete", systemImage: "trash", role: .destructive) { deleting = entry }
            } label: { Label("Actions for \(entry.name)", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
          }
        }
      }
      if let offset, !loading { Button("Load more") { Task { await load(offset) } } }
      if loading { ProgressView() }
      Toggle("Show hidden files", isOn: $hidden)
    }
    .disabled(busy)
    .toolbar {
      if writable {
        Menu {
          Button("New file", systemImage: "doc.badge.plus") { input = ""; action = .file }
          if management {
            Button("New folder", systemImage: "folder.badge.plus") { input = ""; action = .folder }
          }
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
    .searchable(text: $query, prompt: "Filter files")
    .task(id: hidden) { await load(0) }
    .refreshable { await load(0) }
  }

  private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    busy = true
    failure = ""
    Task {
      defer { busy = false }
      do {
        try await operation()
        await load(0)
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
