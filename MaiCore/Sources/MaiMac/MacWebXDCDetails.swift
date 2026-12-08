import AppKit
import MaiDocuments
import SwiftUI
import UniformTypeIdentifiers

struct MacWebXDCAppDetails: View {
  let app: WebXDCAppInfo
  let start: () -> Void
  @State private var editedFile: SourceFile?
  @State private var pendingDeletion: Deletion?
  @State private var error: String?
  private var library: MacWebXDCApps { .shared }
  private var store: WebXDCStore { library.store }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text(app.name).font(.headline)
        Spacer()
        Button("Start", action: start).buttonStyle(.borderedProminent)
      }
      if !app.appDescription.isEmpty { Text(app.appDescription).foregroundStyle(.secondary) }
      HStack {
        Picker("Revision", selection: Binding(get: { app.currentRevision }, set: selectRevision)) {
          ForEach(app.revisions.sorted { $0.number > $1.number }) { revision in
            Text("r\(revision.number) · \(revision.note) · \(revision.date.formatted())").tag(revision.number)
          }
        }
        Menu {
          Button("Restore as New Revision") {
            change { _ = try store.rollback($0, to: $0.currentRevision) }
          }
          Button("Delete Revision…", role: .destructive) { pendingDeletion = .revision }
            .disabled(app.revisions.count < 2)
        } label: { Image(systemName: "ellipsis.circle") }
        .fixedSize().accessibilityLabel("Revision actions")
      }
      HStack {
        Text("Files").font(.headline)
        Spacer()
        Button("New File…") {
          editedFile = SourceFile(path: "", text: "", revision: app.currentRevisionInfo, isNew: true)
        }
      }
      List(store.listFiles(app), id: \.self) { path in
        HStack {
          Text(path).lineLimit(1).truncationMode(.middle)
          Spacer()
          Button("Edit") { openFile(path) }
          if path != "index.html" {
            Button(role: .destructive) { pendingDeletion = .file(path) } label: {
              Image(systemName: "trash")
            }.accessibilityLabel("Delete \(path)")
          }
        }
      }
      HStack {
        Button("Export .xdc…", action: export)
        Spacer()
        Button("Delete App…", role: .destructive) { pendingDeletion = .app }
      }
      if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
    }
    .padding(.leading, 14)
    .frame(minWidth: 450)
    .sheet(item: $editedFile) { file in
      MacWebXDCSourceEditor(file: file) { path, text in
        try store.withLibraryLock {
          let current = try currentApp()
          guard current.currentRevisionInfo == file.revision else {
            throw WebXDCError.message("The app changed while this file was open. Reopen the file to edit the current revision.")
          }
          let relative = try store.validatedRelativePath(path)
          guard relative != "webxdc.js" else {
            throw WebXDCError.message("PocketMai provides webxdc.js.")
          }
          if file.isNew, store.listFiles(current).contains(relative) {
            throw WebXDCError.message("A file already exists at that path.")
          }
          if file.isNew || text != file.text {
            try store.writeFile(current, path: relative, data: Data(text.utf8))
          }
        }
        library.reload()
      }
    }
    .confirmationDialog("Delete \(pendingDeletion?.title ?? "")?",
      isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
      presenting: pendingDeletion
    ) { deletion in
      Button("Delete", role: .destructive) { delete(deletion) }
    }
  }

  private func currentApp() throws -> WebXDCAppInfo {
    guard let current = store.app(id: app.id) else {
      throw WebXDCError.message("This app was removed.")
    }
    return current
  }

  private func change(_ update: (WebXDCAppInfo) throws -> Void) {
    do {
      try store.withLibraryLock {
        let current = try currentApp()
        guard current == app else {
          throw WebXDCError.message("The app changed. Review the refreshed revisions and try again.")
        }
        try update(current)
      }
      error = nil
    } catch { self.error = error.localizedDescription }
    library.reload()
  }

  private func selectRevision(_ revision: Int) {
    change { _ = try store.selectRevision($0, revision: revision) }
  }

  private func openFile(_ path: String) {
    do {
      let data = try store.readFile(app, path: path)
      guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
        throw WebXDCError.message("This file is not UTF-8 text.")
      }
      editedFile = SourceFile(path: path, text: text, revision: app.currentRevisionInfo, isNew: false)
      error = nil
    } catch { self.error = error.localizedDescription }
  }

  private func export() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [UTType(filenameExtension: "xdc") ?? .data]
    panel.nameFieldStringValue = store.exportFilename(app)
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      change { try store.exportXDC($0, to: url) }
    }
  }

  private func delete(_ selection: Deletion) {
    change { current in
      switch selection {
      case .app:
        try library.deleteApp(current)
      case .revision:
        guard !library.isRunning(current) else {
          throw WebXDCError.message("Stop this app in all chats before deleting a revision.")
        }
        try store.deleteRevision(current, revision: current.currentRevision)
      case .file(let path):
        try store.deleteFile(current, path: path)
      }
    }
  }

  private enum Deletion {
    case app, revision, file(String)

    var title: String {
      switch self {
      case .app: "this app and its revisions"
      case .revision: "this revision"
      case .file(let path): path
      }
    }
  }

  struct SourceFile: Identifiable {
    let id = UUID()
    let path: String
    let text: String
    let revision: WebXDCRevision?
    let isNew: Bool
  }
}

private struct MacWebXDCSourceEditor: View {
  let file: MacWebXDCAppDetails.SourceFile
  let save: (String, String) throws -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var path = ""
  @State private var text = ""
  @State private var error: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if file.isNew { TextField("File path", text: $path) }
      else { Text(file.path).font(.headline) }
      TextEditor(text: $text).font(.system(.body, design: .monospaced))
        .border(.secondary.opacity(0.3))
      if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
      HStack {
        Text("Saving creates a new revision.").foregroundStyle(.secondary)
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Save") {
          do { try save(path, text); dismiss() }
          catch { self.error = error.localizedDescription }
        }.keyboardShortcut(.defaultAction)
          .disabled(path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(20).frame(minWidth: 600, minHeight: 420)
    .onAppear { path = file.path; text = file.text }
  }
}
