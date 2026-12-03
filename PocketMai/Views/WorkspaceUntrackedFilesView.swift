import MaiACP
import SwiftUI

struct WorkspaceUntrackedFilesView: View {
  let location: FileBrowserLocation
  let isOffline: Bool
  let onShowInFiles: (FileBrowserNavigation) -> Void
  @State private var paths: [String]?
  @State private var error: String?
  @State private var refreshID = 0

  private struct Refresh: Equatable {
    let id: Int
    let offline: Bool
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Spacer()
        Button("Refresh Untracked Files", systemImage: "arrow.clockwise") { refreshID += 1 }
          .labelStyle(.iconOnly)
          .disabled(isOffline)
      }
      .padding(.horizontal, 16).padding(.vertical, 8)
      Group {
        if isOffline {
          ContentUnavailableView("Host Offline", systemImage: "wifi.slash",
            description: Text("Turn off Airplane Mode to load untracked files."))
        } else if let error {
          ContentUnavailableView("Could Not Load Untracked Files", systemImage: "doc.badge.plus",
            description: Text(error))
        } else if let paths {
          if paths.isEmpty {
            ContentUnavailableView("No Untracked Files", systemImage: "checkmark.circle")
          } else {
            fileList(paths)
          }
        } else {
          ProgressView("Loading untracked files…")
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .task(id: Refresh(id: refreshID, offline: isOffline)) { await load() }
  }

  private func fileList(_ paths: [String]) -> some View {
    List(paths.indices, id: \.self) { index in
      let path = paths[index]
      let isDirectory = path.hasSuffix("/")
      let destination = navigation(for: path, isDirectory: isDirectory)
      Button {
        if let destination { onShowInFiles(destination) }
      } label: {
        Label {
          Text(verbatim: path).lineLimit(3).truncationMode(.middle)
        } icon: {
          Image(systemName: isDirectory ? "folder" : "doc")
        }
      }
      .disabled(destination == nil)
    }
    .listStyle(.plain)
  }

  private func navigation(for relativePath: String, isDirectory: Bool) -> FileBrowserNavigation? {
    guard let root = RemoteWorkspacePath.resolve(location.root, relativeTo: location.root),
      let path = RemoteWorkspacePath.resolve(relativePath, relativeTo: root), path != root,
      path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return nil }
    if isDirectory { return FileBrowserNavigation(directory: path) }
    guard let parent = RemoteWorkspacePath.parent(of: path) else { return nil }
    return FileBrowserNavigation(directory: parent, filePath: path, action: .preview)
  }

  private func load() async {
    guard !isOffline, !Task.isCancelled else { return }
    error = nil
    var connection: FileBrowserConnection?
    do {
      let opened = try await location.connection()
      connection = opened
      let updated = try await WorkspaceUntrackedFiles.load(on: opened)
      try Task.checkCancellation()
      paths = updated
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
    await connection?.close()
  }
}
