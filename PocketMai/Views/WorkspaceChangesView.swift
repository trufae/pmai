import MaiACP
import SwiftUI
import UIKit

struct WorkspaceChangesView: View {
  let location: FileBrowserLocation
  let isOffline: Bool
  let onInsertPath: (String) -> Void
  @State private var changes: WorkspaceChanges?
  @State private var error: String?
  @State private var selection: WorkspaceChange?
  @State private var refreshID = 0

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        if let changes {
          VStack(alignment: .leading, spacing: 4) {
            if let branch = changes.branch {
              Text(branch).font(.subheadline.monospaced()).lineLimit(1).truncationMode(.middle)
            }
            Text("\(changes.files.count) changed files").font(.caption).foregroundStyle(.secondary)
          }
        }
        Spacer()
        Button("Refresh Changes", systemImage: "arrow.clockwise") { refreshID += 1 }
          .labelStyle(.iconOnly)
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
          if changes.files.isEmpty && !changes.isPartial {
            ContentUnavailableView("No Uncommitted Changes", systemImage: "checkmark.circle",
              description: Text("Refresh after changing a file to see its diff."))
          } else {
            List {
              ForEach(changes.files) { file in
                Button {
                  selection = file
                } label: {
                  HStack(spacing: 12) {
                    Image(systemName: "doc.text").foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 4) {
                      Text(file.path).font(.subheadline.monospaced()).foregroundStyle(.primary)
                      Text(detail(file)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                  }
                  .padding(.vertical, 4)
                }
                .contextMenu { pathActions(file.path) }
              }
              if changes.isPartial {
                Text("The host shortened the change list. Some files are missing.")
                  .font(.footnote).foregroundStyle(.secondary)
              }
            }
            .listStyle(.plain)
          }
        } else {
          ProgressView("Loading changes…")
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .refreshable { await load() }
    .task(id: Refresh(id: refreshID, offline: isOffline)) { await load() }
    .sheet(item: $selection) { file in
      WorkspacePatchView(file: file, location: location, isOffline: isOffline,
        onInsertPath: {
          selection = nil
          onInsertPath($0)
        })
    }
  }

  private struct Refresh: Equatable {
    let id: Int
    let offline: Bool
  }

  private func detail(_ file: WorkspaceChange) -> String {
    guard !file.isUntracked else { return file.status }
    return ([file.status] + file.versions.map(\.rawValue)).joined(separator: " · ")
  }

  @ViewBuilder private func pathActions(_ path: String) -> some View {
    if let resolved = RemoteWorkspacePath.resolve(path, relativeTo: location.root) {
      Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = resolved }
      Button("Insert Path in Chat", systemImage: "text.append") { onInsertPath(resolved) }
    }
  }

  private func load() async {
    guard !isOffline else { return }
    do {
      let connection = try await location.connection()
      do {
        let updated = try await WorkspaceChanges.list(on: connection)
        try Task.checkCancellation()
        changes = updated
        error = nil
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
      await connection.close()
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
  }
}

private struct WorkspacePatchView: View {
  let file: WorkspaceChange
  let location: FileBrowserLocation
  let isOffline: Bool
  let onInsertPath: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var version: WorkspaceChange.Version
  @State private var patch: String?
  @State private var error: String?

  init(file: WorkspaceChange, location: FileBrowserLocation, isOffline: Bool,
    onInsertPath: @escaping (String) -> Void)
  {
    self.file = file
    self.location = location
    self.isOffline = isOffline
    self.onInsertPath = onInsertPath
    _version = State(initialValue: file.versions.first ?? .workingTree)
  }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        if file.versions.count > 1 {
          Picker("Diff Version", selection: $version) {
            ForEach(file.versions) { version in Text(version.rawValue).tag(version) }
          }
          .pickerStyle(.segmented)
          .padding()
        }
        Group {
          if let error {
            ContentUnavailableView("Could Not Load Diff", systemImage: "doc.text", description: Text(error))
          } else if let patch {
            if patch.isEmpty {
              ContentUnavailableView("No Diff", systemImage: "doc.text",
                description: Text("The file may have changed since the list was loaded."))
            } else {
              diff(patch)
            }
          } else {
            ProgressView("Loading diff…")
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .navigationTitle(file.path)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
        ToolbarItem(placement: .primaryAction) {
          Menu("Diff Actions", systemImage: "ellipsis.circle") {
            if let patch, !patch.isEmpty {
              Button("Copy Diff", systemImage: "doc.on.doc") { UIPasteboard.general.string = patch }
            }
            if let path = RemoteWorkspacePath.resolve(file.path, relativeTo: location.root) {
              Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = path }
              Button("Insert Path in Chat", systemImage: "text.append") { onInsertPath(path) }
            }
          }
        }
      }
      .task(id: version) { await load(version) }
    }
  }

  private func diff(_ patch: String) -> some View {
    let lines = patch.split(separator: "\n", maxSplits: 4_000, omittingEmptySubsequences: false)
    return ScrollView([.vertical, .horizontal]) {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(0..<min(lines.count, 4_000), id: \.self) { index in
          let line = lines[index]
          Text(line.isEmpty ? " " : String(line))
            .textSelection(.enabled)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint(for: line))
        }
        if lines.count > 4_000 {
          Text("Showing the first 4,000 lines. Use Copy Diff to get the full response.")
            .font(.footnote).foregroundStyle(.secondary).padding(8)
        }
      }
      .font(.system(.footnote, design: .monospaced))
      .padding(.vertical, 6)
    }
    .defaultScrollAnchor(.topLeading)
  }

  private func tint(for line: Substring) -> Color {
    if line.hasPrefix("@@") { return .blue.opacity(0.13) }
    if line.first == "+", !line.hasPrefix("+++") { return .green.opacity(0.15) }
    if line.first == "-", !line.hasPrefix("---") { return .red.opacity(0.15) }
    return .clear
  }

  private func load(_ version: WorkspaceChange.Version) async {
    patch = nil
    error = nil
    guard !isOffline else { error = "Turn off Airplane Mode to load the diff."; return }
    do {
      let connection = try await location.connection()
      do {
        let text = try await WorkspaceChanges.patch(file, version: version, root: location.root, on: connection)
        try Task.checkCancellation()
        patch = text
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
      await connection.close()
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
  }
}
