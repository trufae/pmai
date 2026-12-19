import MaiACP
import MaiStandardTools
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct FileBrowserNavigation: Equatable {
  enum Action: Equatable { case preview, cut, move, remove }

  let id = UUID()
  let directory: String
  var filePath: String?
  var action: Action?
}

struct FileBrowserView: View {
  @EnvironmentObject private var appStore: AppStore
  @State var location: FileBrowserLocation
  var navigation: FileBrowserNavigation? = nil
  var onSelectRemoteFolder: ((String) -> Void)? = nil
  var onInsertPath: ((String) -> Void)? = nil

  var body: some View {
    NavigationStack {
      FileBrowserDirectoryView(
        location: location, navigation: navigation, store: appStore,
        onSelectRemoteFolder: onSelectRemoteFolder,
        onInsertPath: onInsertPath
      ) { url in
        location = .local(.custom(rootURL: url, displayName: url.lastPathComponent))
      }
      .id(location.id)
    }
  }
}

private struct FileBrowserDirectoryView: View {
  @EnvironmentObject private var appStore: AppStore
  @Environment(\.dismiss) private var dismiss
  @StateObject private var browser: WorkspaceFileBrowser
  private let navigation: FileBrowserNavigation?
  private let onSelectRemoteFolder: ((String) -> Void)?
  private let onInsertPath: ((String) -> Void)?
  private let onChooseFolder: (URL) -> Void
  @State private var search = ""
  @State private var showingFolderPicker = false
  @State private var showingUploadPicker = false
  @State private var showingNewFolder = false
  @State private var showingRemotePath = false
  @State private var showingReplace = false
  @State private var folderName = ""
  @State private var remotePath = ""
  @State private var pendingUploads: [URL] = []
  @State private var pendingDownload: WorkspaceFileEntry?
  @State private var pendingMove: WorkspaceFileEntry?
  @State private var pendingRemoval: WorkspaceFileEntry?

  init(location: FileBrowserLocation, navigation: FileBrowserNavigation?, store: AppStore,
    onSelectRemoteFolder: ((String) -> Void)?,
    onInsertPath: ((String) -> Void)?,
    onChooseFolder: @escaping (URL) -> Void
  ) {
    _browser = StateObject(
      wrappedValue: WorkspaceFileBrowser(
        location: location, browsingFolders: onSelectRemoteFolder != nil,
        isOffline: { store.settings.isOffline }))
    self.navigation = navigation
    self.onSelectRemoteFolder = onSelectRemoteFolder
    self.onInsertPath = onInsertPath
    self.onChooseFolder = onChooseFolder
  }

  var body: some View {
    presentations
      .task(id: navigation) {
        await browser.operation?.value
        guard !Task.isCancelled else { return }
        let action = navigation?.action
        browser.browse(navigation?.directory, previewPath: action == .preview ? navigation?.filePath : nil)
        if let action, action != .preview, let path = navigation?.filePath {
          await browser.operation?.value
          guard !Task.isCancelled, browser.error == nil else { return }
          browser.locate(path) { entry in
            switch action {
            case .preview: break
            case .cut: browser.cutEntry = entry
            case .move: pendingMove = entry
            case .remove: pendingRemoval = entry
            }
          }
        }
      }
      .onDisappear { browser.close() }
      .onChange(of: browser.showHidden) { _, _ in browser.browse() }
      .onChange(of: browser.path) { _, _ in search = "" }
      .onChange(of: appStore.settings.isOffline) { _, offline in
        if offline && browser.location.isRemote { browser.cancel() }
      }
  }

  private var screen: some View {
    VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 4) {
        if onInsertPath == nil {
          HStack {
            Text(browser.location.title).font(.subheadline.weight(.semibold))
            readOnlyStatus
          }
          HStack(spacing: 12) {
            parentFolderButton
            Text(browser.path).font(.caption.monospaced()).foregroundStyle(.secondary)
              .textSelection(.enabled).lineLimit(3)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        } else {
          if browser.path != browser.root {
            HStack(spacing: 10) {
              parentFolderButton
              Text(folderTrail).font(.subheadline.monospaced()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
            }
          }
          HStack(spacing: 10) {
            HStack(spacing: 8) {
              Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
              TextField("Filter this folder", text: $search)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
              if !search.isEmpty {
                Button("Clear Filter", systemImage: "xmark.circle.fill") { search = "" }
                  .labelStyle(.iconOnly)
              }
            }
            .padding(9)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
            fileActions.labelStyle(.iconOnly)
              .frame(minWidth: 44, minHeight: 44)
          }
          readOnlyStatus
        }
        if let entry = browser.cutEntry {
          HStack {
            Label(entry.name, systemImage: "scissors").lineLimit(1)
            Spacer()
            pasteButton(entry, into: browser.path)
            Button("Cancel Cut", systemImage: "xmark.circle") { browser.cutEntry = nil }
              .labelStyle(.iconOnly)
          }
          .font(.subheadline)
        }
        if let status = browser.status {
          HStack {
            if let progress = browser.progress {
              ProgressView(value: progress)
            } else {
              ProgressView().controlSize(.small)
            }
            Text(status).font(.caption)
            Button("Cancel", action: browser.cancel)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading).padding()
      List {
        ForEach(
          browser.entries.filter {
            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)
          }
        ) { entry in
          Button {
            browser.open(entry)
          } label: {
            HStack(spacing: 12) {
              Image(systemName: icon(entry)).frame(width: 24).foregroundStyle(Color.accentColor)
              VStack(alignment: .leading, spacing: 4) {
                Text(entry.name).foregroundStyle(.primary).lineLimit(2)
                Text(
                  entry.isDirectory
                    ? "Folder"
                    : entry.size < 0 ? "File"
                    : ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file)
                )
                .font(.caption).foregroundStyle(.secondary)
              }
              Spacer()
              if entry.isSymbolicLink { Image(systemName: "link").foregroundStyle(.secondary) }
              if entry.isDirectory {
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
              }
            }
          }
          .disabled(browser.isBusy)
          .contextMenu {
            Button("Copy Path", systemImage: "doc.on.doc") {
              UIPasteboard.general.string = entry.path
            }
            if let onInsertPath {
              Button("Insert Path in Chat", systemImage: "text.append") { onInsertPath(entry.path) }
            }
            Button(
              entry.isDirectory ? "Open Folder" : "Preview",
              systemImage: entry.isDirectory ? "folder" : "eye"
            ) {
              browser.open(entry)
            }.disabled(browser.isBusy)
            if !entry.isDirectory {
              Button("Download…", systemImage: "arrow.down.doc") { browser.save(entry) }
                .disabled(browser.isBusy)
            }
            if browser.canManageFiles {
              Divider()
              Button("Cut", systemImage: "scissors") { browser.cutEntry = entry }
                .disabled(browser.isBusy)
              if entry.isDirectory, let source = browser.cutEntry {
                pasteButton(source, into: entry.path)
              }
              Button("Move To…", systemImage: "folder.badge.arrow.forward") { pendingMove = entry }
                .disabled(browser.isBusy)
              Button("Remove…", systemImage: "trash", role: .destructive) { pendingRemoval = entry }
                .disabled(browser.isBusy)
            }
          }
        }
        if browser.nextOffset != nil {
          Button(browser.browsingFolders ? "Load More Folders" : "Load More Files") {
            browser.browse(append: true)
          }.disabled(browser.isBusy)
        } else if !search.isEmpty && !browser.entries.contains(where: {
          $0.name.localizedCaseInsensitiveContains(search)
        }) {
          ContentUnavailableView.search(text: search)
        } else if browser.entries.isEmpty && !browser.isBusy && browser.error == nil {
          ContentUnavailableView(browser.browsingFolders ? "No Subfolders" : "Empty Folder",
            systemImage: "folder")
        }
      }
      .listStyle(.plain)
      .refreshable {
        browser.browse()
        await browser.operation?.value
      }
      // In the drawer, a right swipe returns to chat. Use the up button to change folders.
      .gesture(FileBrowserParentSwipe(isEnabled: onInsertPath == nil && browser.canGoUp, onSwipe: browser.goUp))
    }
    .navigationTitle(browser.browsingFolders ? "Choose Remote Folder" : "Files")
    .navigationBarTitleDisplayMode(.inline)
    .modifier(FileBrowserSearchBar(
      isEmbedded: onInsertPath != nil, search: $search, browsingFolders: browser.browsingFolders))
    .toolbar {
      if onInsertPath == nil {
        ToolbarItem(placement: .cancellationAction) {
          Button(browser.browsingFolders ? "Cancel" : "Done") { dismiss() }
        }
        ToolbarItem(placement: .topBarTrailing) { fileActions }
        ToolbarItem(placement: .bottomBar) { Spacer() }
      }
      if let onSelectRemoteFolder {
        ToolbarItem(placement: .bottomBar) {
          Button("Start Chat") {
            onSelectRemoteFolder(browser.path)
            dismiss()
          }
          .disabled(!browser.hasLoaded || browser.isBusy || appStore.settings.isOffline)
        }
      } else if onInsertPath == nil {
        ToolbarItem(placement: .bottomBar) {
          newFolderButton
        }
        ToolbarItem(placement: .bottomBar) {
          uploadButton
        }
      }
    }
  }

  private var folderTrail: String {
    let prefix = browser.root.hasSuffix("/") ? browser.root : browser.root + "/"
    return browser.path.hasPrefix(prefix) ? String(browser.path.dropFirst(prefix.count)) : browser.path
  }

  private var parentFolderButton: some View {
    Button(action: browser.goUp) {
      if onInsertPath == nil {
        Label("Up", systemImage: "arrow.up")
      } else {
        Image(systemName: "arrow.up")
      }
    }
    .buttonStyle(.bordered)
    .accessibilityLabel("Parent Folder")
    .disabled(!browser.canGoUp)
  }

  @ViewBuilder private var readOnlyStatus: some View {
    if !browser.browsingFolders && !browser.writeEnabled {
      Text("Read Only").font(.caption).foregroundStyle(.secondary)
    }
  }

  private var fileActions: some View {
    Menu(browser.browsingFolders ? "Folder Actions" : "File Actions", systemImage: "ellipsis.circle") {
      Button("Copy Folder Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = browser.path }
      if let onInsertPath {
        Button("Insert Folder Path in Chat", systemImage: "text.append") { onInsertPath(browser.path) }
      }
      Button("Refresh", systemImage: "arrow.clockwise") { browser.browse() }
      Toggle(browser.browsingFolders ? "Show Hidden Folders" : "Show Hidden Files",
        isOn: $browser.showHidden)
      Divider()
      if browser.browsingFolders {
        Button("Go to Folder…", systemImage: "folder") {
          remotePath = browser.path
          showingRemotePath = true
        }
      } else {
        if onInsertPath != nil {
          newFolderButton
          uploadButton
        }
        if !browser.location.isRemote {
          Button("Choose Local Folder…", systemImage: "folder.badge.gearshape") {
            showingFolderPicker = true
          }
        }
      }
    }
    .disabled(browser.isBusy)
  }

  private func pasteButton(_ entry: WorkspaceFileEntry, into directory: String) -> some View {
    Button("Paste", systemImage: "doc.on.clipboard") { browser.move(entry, to: directory) }
      .disabled(browser.isBusy || !browser.canManageFiles || !browser.canMove(entry, to: directory))
  }

  private var newFolderButton: some View {
    Button("New Folder", systemImage: "folder.badge.plus") {
      folderName = ""
      showingNewFolder = true
    }
    .disabled(browser.isBusy || !browser.writeEnabled)
  }

  private var uploadButton: some View {
    Button("Upload Files", systemImage: "arrow.up.doc") { showingUploadPicker = true }
      .disabled(browser.isBusy || !browser.writeEnabled)
  }

  private var presentations: some View {
    screen
      .fileImporter(isPresented: $showingFolderPicker, allowedContentTypes: [.folder]) { result in
        do { onChooseFolder(try result.get()) } catch { browser.error = error.localizedDescription }
      }
      .fileImporter(
        isPresented: $showingUploadPicker, allowedContentTypes: [.data],
        allowsMultipleSelection: true
      ) { result in
        do {
          let urls = try result.get()
          if urls.contains(where: { url in
            browser.entries.contains { $0.name == url.lastPathComponent }
          }) {
            pendingUploads = urls
            showingReplace = true
          } else {
            browser.upload(urls)
          }
        } catch { browser.error = error.localizedDescription }
      }
      .alert("New Folder", isPresented: $showingNewFolder) {
        TextField("Folder name", text: $folderName)
        Button("Cancel", role: .cancel) {}
        Button("Create") { browser.createDirectory(folderName) }.disabled(folderName.isEmpty)
      }
      .alert("Go to Folder", isPresented: $showingRemotePath) {
        TextField("Absolute path on the host", text: $remotePath)
          .textInputAutocapitalization(.never).autocorrectionDisabled()
        Button("Cancel", role: .cancel) {}
        Button("Go") { browser.browse(remotePath) }
          .disabled(!RemoteWorkspacePath.isAbsolute(remotePath))
      }
      .alert("Replace existing files?", isPresented: $showingReplace) {
        Button("Cancel", role: .cancel) { pendingUploads = [] }
        Button("Replace and Upload", role: .destructive) {
          browser.upload(pendingUploads, overwrite: true)
          pendingUploads = []
        }
      } message: {
        Text(
          "Files with matching names in this folder will be replaced after the upload completes.")
      }
      .alert(
        "Remove File or Folder?",
        isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
        presenting: pendingRemoval
      ) { entry in
        Button("Cancel", role: .cancel) {}
        Button("Remove", role: .destructive) { browser.remove(entry) }
      } message: { entry in
        if entry.isDirectory && !entry.isSymbolicLink {
          Text("“\(entry.name)” and all of its contents will be removed.")
        } else {
          Text("“\(entry.name)” will be removed.")
        }
      }
      .sheet(item: $pendingMove) { entry in
        FileMoveDestinationView(
          location: browser.location, start: browser.path, entry: entry,
          showHidden: browser.showHidden, offline: { appStore.settings.isOffline }
        ) { browser.move(entry, to: $0) }
      }
      .errorAlert("File Operation Failed", message: $browser.error)
      .sheet(
        item: Binding(get: { browser.preview }, set: { if $0 == nil { browser.clearPreview() } }),
        onDismiss: {
          if let entry = pendingDownload {
            pendingDownload = nil
            browser.save(entry)
          }
        }
      ) { file in
        FileBrowserPreview(
          file: file,
          browser: browser,
          appearance: appStore.settings.appearance,
          onDownload: {
            pendingDownload = browser.entries.first { $0.path == file.originalPath }
            browser.clearPreview()
          })
      }
      .sheet(
        item: Binding(get: { browser.download }, set: { if $0 == nil { browser.clearDownload() } })
      ) { file in
        FileBrowserExport(url: file.url, onFinish: browser.clearDownload)
      }
  }

  private func icon(_ entry: WorkspaceFileEntry) -> String {
    if entry.isDirectory { return "folder.fill" }
    let type = UTType(filenameExtension: URL(fileURLWithPath: entry.name).pathExtension)
    if type?.conforms(to: .image) == true { return "photo" }
    if type?.conforms(to: .audio) == true { return "waveform" }
    if type?.conforms(to: .movie) == true { return "film" }
    return "doc"
  }
}

private struct FileMoveDestinationView: View {
  let start: String
  let entry: WorkspaceFileEntry
  let onMove: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @StateObject private var browser: WorkspaceFileBrowser

  init(location: FileBrowserLocation, start: String, entry: WorkspaceFileEntry, showHidden: Bool,
    offline: @escaping () -> Bool, onMove: @escaping (String) -> Void
  ) {
    self.start = start
    self.entry = entry
    self.onMove = onMove
    let browser = WorkspaceFileBrowser(location: location, isOffline: offline)
    browser.showHidden = showHidden
    _browser = StateObject(wrappedValue: browser)
  }

  var body: some View {
    NavigationStack {
      List {
        if browser.canGoUp {
          Button("Parent Folder", systemImage: "arrow.up", action: browser.goUp)
        }
        ForEach(browser.entries.filter { $0.isDirectory && $0.path != entry.path }) { folder in
          Button(folder.name, systemImage: "folder") { browser.browse(folder.path) }
            .disabled(browser.isBusy)
        }
        if browser.nextOffset != nil {
          Button("Load More Folders") { browser.browse(append: true) }.disabled(browser.isBusy)
        }
      }
      .safeAreaInset(edge: .top) {
        Text(browser.path).font(.caption.monospaced())
          .frame(maxWidth: .infinity, alignment: .leading).padding().background(.bar)
      }
      .overlay { if browser.isBusy { ProgressView() } }
      .navigationTitle("Move “\(entry.name)”")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Move Here") {
            onMove(browser.path)
            dismiss()
          }
          .disabled(browser.isBusy || !browser.canManageFiles || !browser.canMove(entry, to: browser.path))
        }
      }
      .errorAlert("Could Not Browse Folders", message: $browser.error)
    }
    .task { browser.browse(start) }
    .onDisappear { browser.close() }
  }
}

private struct FileBrowserSearchBar: ViewModifier {
  let isEmbedded: Bool
  @Binding var search: String
  let browsingFolders: Bool

  func body(content: Content) -> some View {
    if isEmbedded {
      content.toolbar(.hidden, for: .navigationBar)
    } else {
      content.searchable(text: $search, prompt: browsingFolders ? "Filter folders" : "Filter files")
    }
  }
}

private struct FileBrowserParentSwipe: UIGestureRecognizerRepresentable {
  let isEnabled: Bool
  let onSwipe: @MainActor () -> Void

  func makeUIGestureRecognizer(context: Context) -> UISwipeGestureRecognizer {
    let recognizer = UISwipeGestureRecognizer()
    recognizer.direction = .right
    recognizer.isEnabled = isEnabled
    recognizer.delegate = context.coordinator
    return recognizer
  }

  func updateUIGestureRecognizer(_ recognizer: UISwipeGestureRecognizer, context: Context) {
    recognizer.isEnabled = isEnabled
  }

  func handleUIGestureRecognizerAction(_ recognizer: UISwipeGestureRecognizer, context: Context) {
    if recognizer.state == .recognized { onSwipe() }
  }

  func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      gestureRecognizer.view?.window?.textSelectionBlocksPanelSwipe != true
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
      (other.view as? UIScrollView)?.panGestureRecognizer === other
    }
  }
}

private struct FileBrowserPreview: View {
  let file: BrowserFile
  @ObservedObject var browser: WorkspaceFileBrowser
  let appearance: AppearanceSettings
  let onDownload: () -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var content: Content?
  @State private var loadError: String?
  @State private var editing = false

  private enum Content: Sendable {
    case text(String)
    case image(UIImage, Data)
    case quickLook
    case binary(String)
  }

  var body: some View {
    Group {
      switch content {
      case .text(let text):
        MessageTextSelectionSheet(
          title: file.url.lastPathComponent,
          text: text,
          appearance: appearance,
          initialFontSize: appearance.fontSize,
          initialLineSpacing: appearance.lineSpacing,
          fontFamily: .monospaced,
          isEditable: editing,
          initiallyShowingPreview: !editing && ["md", "markdown", "mdown"].contains(
            file.url.pathExtension.lowercased()),
          onSave: { text in try await browser.update(file, text: text) })
          .id(editing)
      case .image(let image, let data):
        MessageImageFullscreenView(image: image, imageData: data)
      default:
        NavigationStack {
          Group {
            switch content {
            case .quickLook:
              FileQuickLook(url: file.url)
            case .binary(let text):
              ScrollView {
                Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                  .frame(maxWidth: .infinity, alignment: .leading).padding()
              }
            default:
              if let loadError {
                ContentUnavailableView(
                  "Could Not Preview File", systemImage: "doc", description: Text(loadError))
              } else {
                ProgressView("Loading preview…")
              }
            }
          }
          .navigationTitle(file.url.lastPathComponent).navigationBarTitleDisplayMode(.inline)
          .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
          }
        }
      }
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if !editing {
        VStack(alignment: .leading, spacing: 12) {
          if file.isPartial {
            Text(
              "Showing the beginning of this \(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)) file. Download it for the full contents."
            )
            .font(.callout).foregroundStyle(.secondary)
          }
          HStack {
            Button("Copy Path", systemImage: "doc.on.doc") {
              UIPasteboard.general.string = file.originalPath
            }
            Spacer()
            Button("Download", systemImage: "arrow.down.doc", action: onDownload)
            if case .text = content, browser.writeEnabled, !file.isPartial {
              Button("Edit", systemImage: "square.and.pencil") { editing = true }
                .buttonStyle(.borderedProminent)
            }
          }
        }
        .disabled(browser.isBusy)
        .padding().background(.bar)
      }
    }
    .task(id: file.id) { await loadContent() }
  }

  private func loadContent() async {
    do {
      let url = file.url
      let data = try await Task.detached(priority: .userInitiated) {
        try Data(contentsOf: url)
      }.value
      try Task.checkCancellation()
      let type = UTType(filenameExtension: url.pathExtension)
      let prefersQuickLook = [UTType.image, .audiovisualContent, .pdf, .rtf].contains { format in
        type?.conforms(to: format) == true
      }
      let canQuickLook = !file.isPartial && QLPreviewController.canPreview(url as NSURL)
      let next: Content
      if !file.isPartial,
        let image = await AttachmentImageLoader.decodeImageData(data, maxPixelDimension: 4_096)
      {
        next = .image(image, data)
      } else if prefersQuickLook && canQuickLook {
        next = .quickLook
      } else {
        let isPartial = file.isPartial
        next = await Task.detached(priority: .userInitiated) {
          if let text = BrowserFile.textContent(data, isPartial: isPartial) { return Content.text(text) }
          if canQuickLook { return .quickLook }
          return .binary(
            data.prefix(4096).enumerated().map { index, byte in
              (index % 16 == 0 ? String(format: "\n%08x  ", index) : "")
                + String(format: "%02x ", byte)
            }.joined())
        }.value
      }
      try Task.checkCancellation()
      content = next
    } catch is CancellationError {
    } catch {
      loadError = error.localizedDescription
    }
  }
}

private struct FileQuickLook: UIViewControllerRepresentable {
  let url: URL
  final class Coordinator: NSObject, QLPreviewControllerDataSource {
    let url: URL
    init(_ url: URL) { self.url = url }
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int)
      -> any QLPreviewItem
    { url as NSURL }
  }
  func makeCoordinator() -> Coordinator { Coordinator(url) }
  func makeUIViewController(context: Context) -> QLPreviewController {
    let controller = QLPreviewController()
    controller.dataSource = context.coordinator
    return controller
  }
  func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
}

private struct FileBrowserExport: UIViewControllerRepresentable {
  let url: URL
  let onFinish: () -> Void
  final class Coordinator: NSObject, UIDocumentPickerDelegate {
    let onFinish: () -> Void
    init(_ onFinish: @escaping () -> Void) { self.onFinish = onFinish }
    func documentPicker(
      _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
    ) { onFinish() }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onFinish() }
  }
  func makeCoordinator() -> Coordinator { Coordinator(onFinish) }
  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    picker.delegate = context.coordinator
    return picker
  }
  func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
