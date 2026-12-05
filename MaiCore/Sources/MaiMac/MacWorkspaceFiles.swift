import AppKit
import MaiACP
import MaiCore
import MaiDocuments
import MaiStandardTools
import SwiftUI

struct MacWorkspaceFilesView: View {
  let location: MacWorkspaceLocation
  let initialFile: String?
  let backToWorkspace: (() -> Void)?
  let insertPath: ((String) -> Void)?
  @State private var directory: String?
  @State private var listing: WorkspaceFileListing?
  @State private var entries: [WorkspaceFileEntry] = []
  @State private var filter = ""
  @State private var showHidden = false
  @State private var refresh = 0
  @State private var nextPage = 0
  @State private var error: String?
  @State private var loading = false
  @State private var preview: MacWorkspaceFilePreview?
  @State private var download: Download?
  @State private var openedInitialFile = false

  private struct Request: Equatable {
    let path: String
    let hidden: Bool
    let refresh: Int
    let page: Int
  }

  private struct Download: Identifiable {
    let path: String
    let destination: URL
    let id = UUID()
  }

  private var root: String { RemoteWorkspacePath.resolve(location.cwd, relativeTo: location.cwd) ?? location.cwd }
  private var path: String {
    directory ?? initialFile.flatMap { absolute($0).flatMap(RemoteWorkspacePath.parent(of:)) } ?? root
  }

  var body: some View {
    let request = Request(path: path, hidden: showHidden, refresh: refresh, page: nextPage)
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Button("Parent Folder", systemImage: "chevron.left", action: goUp)
          .labelStyle(.iconOnly).buttonStyle(.borderless)
          .disabled(path == root && backToWorkspace == nil)
          .help(path == root && backToWorkspace != nil ? "Back to Workspace" : "Parent Folder")
        Text(ACPWorkspaceFolder.displayName(for: path))
          .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle).help(path)
        Spacer()
        MacWorkspaceRefresh(title: "Refresh Files") { reload() }
        Menu {
          Toggle("Show Hidden Files", isOn: $showHidden)
          Button("Copy Folder Path") { macCopyWorkspaceText(path) }
          if !location.isRemote {
            Button("Show Folder in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path) }
          }
        } label: {
          Label("File Browser Options", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton).fixedSize()
      }
      .padding(.horizontal, 12).padding(.top, 8)
      TextField("Filter file names in this folder", text: $filter)
        .textFieldStyle(.roundedBorder)
        .padding(.horizontal, 12).padding(.vertical, 8)
      if let error { MacWorkspaceError(message: error) }
      if download != nil {
        HStack {
          ProgressView().controlSize(.small)
          Text("Downloading…").font(.caption)
          Spacer()
          Button("Cancel") { download = nil }
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
      }
      if entries.isEmpty, loading || listing == nil && error == nil {
        ProgressView("Loading files…").frame(maxHeight: .infinity)
      } else {
        fileList
      }
    }
    .onChange(of: showHidden) { _, _ in nextPage = 0 }
    .task(id: request) { await load(request) }
    .task(id: download?.id) {
      guard let download else { return }
      do {
        let data = try await location.use { try await $0.read(download.path, maximumSize: 64 * 1024 * 1024) }
        try Task.checkCancellation()
        try await Self.save(data, to: download.destination)
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
      if !Task.isCancelled { self.download = nil }
    }
    .sheet(item: $preview) { item in
      MacWorkspacePreviewSheet(title: item.name, fileURL: location.isRemote ? nil : URL(fileURLWithPath: item.path)) {
        let data = try await location.use { try await $0.read(item.path, maximumSize: 12 * 1024 * 1024) }
        return await MacWorkspacePreview.file(data, name: item.name)
      }
    }
  }

  private var fileList: some View {
    let visible = filter.isEmpty ? entries : entries.filter { $0.name.localizedStandardContains(filter) }
    return List {
      ForEach(visible) { entry in
        Button {
          if entry.isDirectory {
            directory = entry.path
            filter = ""
            nextPage = 0
            listing = nil
            entries = []
          } else {
            preview = .init(path: entry.path, name: entry.name)
          }
        } label: {
          HStack {
            Label(entry.name, systemImage: entry.isDirectory ? "folder" : "doc")
              .lineLimit(1).truncationMode(.middle)
            Spacer()
            if entry.isDirectory { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(entry.path)
        .contextMenu {
          if let insertPath {
            Button("Insert Path in Chat", systemImage: "text.insert") { insertPath(entry.path) }
          }
          Button("Copy Path", systemImage: "doc.on.doc") { macCopyWorkspaceText(entry.path) }
          if location.isRemote && !entry.isDirectory {
            Button("Download…", systemImage: "arrow.down.doc") { chooseDestination(for: entry) }
              .disabled(download != nil)
          }
          if !location.isRemote {
            Button("Show in Finder", systemImage: "folder") {
              NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
            }
          }
        }
      }
      if let offset = listing?.nextOffset {
        Button("Load More Files") { nextPage = offset }
          .disabled(loading)
      } else if visible.isEmpty, error == nil {
        Text(filter.isEmpty ? "This folder is empty." : "No matching files.")
          .foregroundStyle(.secondary)
      }
    }
    .listStyle(.plain)
  }

  private func reload() {
    nextPage = 0
    refresh += 1
  }

  private func chooseDestination(for entry: WorkspaceFileEntry) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = entry.name
    guard let window = NSApp.keyWindow else { return }
    panel.beginSheetModal(for: window) { response in
      guard response == .OK, let url = panel.url else { return }
      error = nil
      download = Download(path: entry.path, destination: url)
    }
  }

  @concurrent private static func save(_ data: Data, to url: URL) async throws {
    try Task.checkCancellation()
    try data.write(to: url, options: .atomic)
  }

  private func absolute(_ path: String) -> String? {
    guard let path = RemoteWorkspacePath.resolve(path, relativeTo: root),
      path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return nil }
    return path
  }

  private func goUp() {
    if path == root { backToWorkspace?(); return }
    // A symlink can have a different canonical root on the host. Keep navigation scoped
    // to the path the user entered and let the file service validate the next request.
    directory = RemoteWorkspacePath.parent(of: path).flatMap(absolute) ?? root
    filter = ""
    nextPage = 0
    listing = nil
    entries = []
  }

  private func load(_ request: Request) async {
    loading = true
    error = nil
    do {
      let result = try await location.use {
        try await $0.request(.init(.list, path: request.path, offset: request.page,
          limit: 200, showHidden: request.hidden))
      }
      try Task.checkCancellation()
      guard let result = result.listing else { throw WorkspaceFileError("The host returned an invalid folder listing.") }
      listing = result
      if request.page == 0 { entries = result.entries }
      else {
        let known = Set(entries.map(\.id))
        entries += result.entries.filter { !known.contains($0.id) }
      }
      if !openedInitialFile, let initialFile, let file = absolute(initialFile) {
        openedInitialFile = true
        preview = .init(path: file, name: ACPWorkspaceFolder.displayName(for: file))
      }
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
    if !Task.isCancelled { loading = false }
  }
}

private struct MacWorkspaceFilePreview: Identifiable {
  let path: String
  let name: String
  var id: String { path }
}

enum MacWorkspacePreview: Sendable {
  case text(String)
  case image(Data)
  case unavailable

  @concurrent static func file(_ data: Data, name: String) async -> Self {
    if DocumentAttachmentImporter.kind(for: data, filename: name) == .image { return .image(data) }
    if data.isEmpty { return .text("") }
    if !data.contains(0), let text = String(data: data, encoding: .utf8) { return textPreview(text) }
    if let document = try? DocumentAttachmentImporter.attachment(data: data, filename: name),
      let text = document.content.textValue { return textPreview(text) }
    return .unavailable
  }

  private static func textPreview(_ text: String) -> Self {
    let end = text.index(text.startIndex, offsetBy: 200_000, limitedBy: text.endIndex)
    guard let end, end != text.endIndex else { return .text(text) }
    return .text(String(text[..<end]) + "\n\n[Preview truncated]")
  }
}

struct MacWorkspacePreviewSheet: View {
  let title: String
  var fileURL: URL? = nil
  let load: () async throws -> MacWorkspacePreview
  @Environment(\.dismiss) private var dismiss
  @State private var content: MacWorkspacePreview?
  @State private var error: String?

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
        Spacer()
        if let fileURL { Button("Open File") { NSWorkspace.shared.open(fileURL) } }
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      .padding(14)
      Divider()
      Group {
        switch content {
        case .text(let text):
          ScrollView([.horizontal, .vertical]) {
            Text(text).font(.system(.body, design: .monospaced)).textSelection(.enabled).padding(14)
          }
        case .image(let data):
          if let image = NSImage(data: data) {
            Image(nsImage: image).resizable().scaledToFit().padding(14)
          } else {
            unavailable
          }
        case .unavailable: unavailable
        case nil:
          if let error { MacWorkspaceError(message: error) }
          else { ProgressView("Preparing preview…") }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(minWidth: 480, idealWidth: 720, minHeight: 300, idealHeight: 520)
    .task {
      do {
        let preview = try await load()
        try Task.checkCancellation()
        content = preview
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
  }

  private var unavailable: some View {
    ContentUnavailableView("Preview Unavailable", systemImage: "doc")
  }
}
