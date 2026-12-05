import MaiACP
import MaiStandardTools
import MaiUI
import SwiftUI
import UIKit

struct WorkspaceChangesView: View {
  let location: FileBrowserLocation
  let isOffline: Bool
  var onInsertPath: ((String) -> Void)? = nil
  var onShowInFiles: ((FileBrowserNavigation) -> Void)? = nil
  var commit: WorkspaceGitCommit? = nil
  @State private var changes: WorkspaceChanges?
  @State private var error: String?
  @State private var selection: SourceSelection?
  @State private var refreshID = 0
  @State private var canManageFiles = false

  private struct Refresh: Equatable {
    let id: Int
    let offline: Bool
  }

  private struct SourceSelection: Identifiable {
    let file: WorkspaceChanges.File
    let old: Bool
    var line: Int?
    var id: Int { file.id }
    var path: String { (old ? file.oldPath : file.newPath) ?? file.path ?? "Source" }
    var lines: [WorkspaceChanges.Line] { file.lines.filter { old ? $0.oldNumber != nil : $0.newNumber != nil } }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        if let changes, !changes.patch.isEmpty {
          Button("Copy Diff", systemImage: "doc.on.doc") { UIPasteboard.general.string = changes.patch }
            .labelStyle(.iconOnly)
        }
        Spacer()
        Button("Refresh Changes", systemImage: "arrow.clockwise") { refreshID += 1 }
          .labelStyle(.iconOnly)
          .disabled(isOffline)
      }
      .padding(.horizontal, 16).padding(.vertical, 8)
      Group {
        if isOffline {
          ContentUnavailableView("Host Offline", systemImage: "wifi.slash",
            description: Text("Turn off Airplane Mode to load changes."))
        } else if let error {
          ContentUnavailableView("Could Not Load Changes", systemImage: "arrow.triangle.branch",
            description: Text(error))
        } else if let changes {
          if changes.patch.isEmpty {
            ContentUnavailableView(commit == nil ? "No Unstaged Changes" : "No File Changes",
              systemImage: "checkmark.circle")
          } else {
            patchView(changes)
          }
        } else {
          ProgressView("Loading changes…")
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .task(id: Refresh(id: refreshID, offline: isOffline)) { await load() }
    .sheet(item: $selection) { source in
      sourceView(source)
    }
  }

  private func patchView(_ changes: WorkspaceChanges) -> some View {
    ScrollView([.vertical, .horizontal]) {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(changes.files) { file in
          ForEach(file.lines) { line in
            patchRow(line, file: file, root: changes.root)
          }
        }
      }
      .frame(minWidth: 320, alignment: .leading)
      .font(.system(.footnote, design: .monospaced))
      .padding(.vertical, 6)
    }
    .defaultScrollAnchor(.topLeading)
  }

  @ViewBuilder private func patchRow(
    _ line: WorkspaceChanges.Line, file: WorkspaceChanges.File, root: String
  ) -> some View {
    let opensSource = line.kind == .fileHeader || line.code != nil
      || line.raw.hasPrefix("+++ ") || line.raw.hasPrefix("--- ")
    let selection = SourceSelection(file: file,
      old: line.kind == .deletion || line.raw.hasPrefix("--- ") || file.newPath == nil,
      line: line.newNumber ?? line.oldNumber)
    let language = (file.path as NSString?)?.pathExtension ?? ""
    let content = HStack(spacing: 0) {
      if let code = line.code {
        Text(String(line.raw.prefix(line.raw.count - code.count))).foregroundStyle(.secondary)
        Text(SyntaxHighlighter.highlight(code, language: language))
      } else {
        Text(line.raw).foregroundStyle(line.kind == .fileHeader ? Color.accentColor : .secondary)
      }
    }
    .fixedSize(horizontal: true, vertical: false)
    .padding(.horizontal, 8)
    .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
    .background(tint(for: line.kind))
    .contentShape(Rectangle())
    if opensSource, file.path != nil {
      Button { openSource(selection, root: root) } label: { content }
        .buttonStyle(.plain)
        .contextMenu { lineActions(line, source: selection, root: root) }
    } else {
      content.contextMenu {
        Button("Copy Diff Line", systemImage: "doc.on.doc") { UIPasteboard.general.string = line.raw }
      }
    }
  }

  @ViewBuilder private func lineActions(
    _ line: WorkspaceChanges.Line, source: SourceSelection, root: String
  ) -> some View {
    if let code = line.code {
      Button("Copy Line", systemImage: "doc.on.doc") { UIPasteboard.general.string = code }
      Button("Copy Diff Line", systemImage: "plus.forwardslash.minus") { UIPasteboard.general.string = line.raw }
    }
    if commit == nil, let path = RemoteWorkspacePath.resolve(source.path, relativeTo: root) {
      let reference = source.line.map { "\(path):\($0)" } ?? path
      Button(source.line == nil ? "Copy Path" : "Copy Line Reference", systemImage: "link") {
        UIPasteboard.general.string = reference
      }
      if let onInsertPath {
        Button("Insert in Chat", systemImage: "text.append") { onInsertPath(reference) }
      }
      if let navigation = fileNavigation(for: source, root: root), let onShowInFiles {
        Button("Show in Files", systemImage: "folder") { onShowInFiles(navigation) }
        if line.code == nil {
          Button("Preview", systemImage: "eye") { openSource(source, root: root) }
          if canManageFiles {
            Divider()
            Button("Cut", systemImage: "scissors") { showInFiles(navigation, action: .cut) }
            Button("Move To…", systemImage: "folder.badge.arrow.forward") { showInFiles(navigation, action: .move) }
            Button("Remove…", systemImage: "trash", role: .destructive) {
              showInFiles(navigation, action: .remove)
            }
          }
        }
      }
    }
  }

  private func openSource(_ source: SourceSelection, root: String) {
    if !source.old, source.lines.isEmpty, let navigation = fileNavigation(for: source, root: root) {
      showInFiles(navigation, action: .preview)
    } else {
      selection = source
    }
  }

  private func showInFiles(_ destination: FileBrowserNavigation, action: FileBrowserNavigation.Action) {
    var navigation = destination
    navigation.action = action
    onShowInFiles?(navigation)
  }

  private func fileNavigation(for source: SourceSelection, root: String)
    -> FileBrowserNavigation?
  {
    guard commit == nil, let name = source.file.newPath,
      let path = RemoteWorkspacePath.resolve(name, relativeTo: root),
      let parent = RemoteWorkspacePath.parent(of: path), isInWorkspace(parent) else { return nil }
    return FileBrowserNavigation(directory: parent, filePath: path)
  }

  private func isInWorkspace(_ path: String) -> Bool {
    guard let root = RemoteWorkspacePath.resolve(location.root, relativeTo: location.root)
    else { return false }
    let prefix = root.hasSuffix("/") ? root : root + "/"
    return path == root || path.hasPrefix(prefix)
  }

  private func sourceView(_ source: SourceSelection) -> some View {
    WorkspaceDiffSourceView(path: source.path, old: source.old, line: source.line, lines: source.lines)
  }

  private func tint(for kind: WorkspaceChanges.Line.Kind) -> Color {
    switch kind {
    case .fileHeader: .accentColor.opacity(0.10)
    case .hunk: .blue.opacity(0.12)
    case .addition: .green.opacity(0.16)
    case .deletion: .red.opacity(0.16)
    default: .clear
    }
  }

  private func load() async {
    guard !isOffline else { return }
    error = nil
    do {
      let connection = try await location.connection()
      do {
        let updated = try await WorkspaceChanges.load(on: connection, commit: commit)
        try Task.checkCancellation()
        changes = updated
        if commit == nil, case .remote = connection {
          let listing = try? await connection.request(.init(.list, limit: 1)).listing
          if !Task.isCancelled {
            canManageFiles = listing?.writeEnabled == true && listing?.supportsFileManagement == true
          }
        }
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
      await connection.close()
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
  }
}

private struct WorkspaceDiffSourceView: View {
  let path: String
  let old: Bool
  let line: Int?
  let lines: [WorkspaceChanges.Line]
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Group {
        if lines.isEmpty {
          ContentUnavailableView("No Source in Diff", systemImage: "doc.text")
        } else {
          ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
              LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(lines) { row in
                  if let number = old ? row.oldNumber : row.newNumber, let code = row.code {
                    HStack(spacing: 12) {
                      Text("\(number)").foregroundStyle(.secondary)
                        .frame(minWidth: 30, alignment: .trailing)
                      Text(SyntaxHighlighter.highlight(code, language: (path as NSString).pathExtension))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
                    .background(number == line ? Color.accentColor.opacity(0.18) : .clear)
                    .contentShape(Rectangle())
                    .contextMenu {
                      Button("Copy Line", systemImage: "doc.on.doc") { UIPasteboard.general.string = code }
                    }
                    .id(number)
                  }
                }
              }
              .frame(minWidth: 320, alignment: .leading)
              .font(.system(.footnote, design: .monospaced))
              .padding(.vertical, 6)
            }
            .defaultScrollAnchor(.topLeading)
            .task(id: line) { if let line { proxy.scrollTo(line, anchor: .center) } }
          }
        }
      }
      .navigationTitle(old ? "\(path) (Before)" : path)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
      }
    }
  }
}
