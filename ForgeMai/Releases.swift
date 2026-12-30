import MaiForge
import MaiUI
import SwiftUI

struct Releases: View {
  let project: Project
  @Environment(Desk.self) private var desk
  @State private var items: [GitHubRelease] = []
  @State private var next: Int?
  @State private var loading = false
  @State private var failure = ""
  @State private var query = ""

  var body: some View {
    List {
      if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      if items.isEmpty && !loading && failure.isEmpty { Text("No releases") }
      ForEach(items.filter { query.isEmpty || $0.tag_name.localizedCaseInsensitiveContains(query)
        || $0.name?.localizedCaseInsensitiveContains(query) == true }) { release in
        NavigationLink {
          ReleaseDetail(project: project, release: release) { updated in
            if let i = items.firstIndex(where: { $0.id == updated.id }) { items[i] = updated }
          }
        } label: {
          VStack(alignment: .leading) {
            Label(release.name ?? release.tag_name, systemImage: "tag")
            Text([release.tag_name, release.draft ? "Draft" : release.prerelease ? "Pre-release" : nil,
              "\(release.assets.count) assets"].compactMap { $0 }.joined(separator: " · "))
              .font(.caption).foregroundStyle(.secondary)
          }
        }
      }
      if let next { Button("Load more") { Task { await load(next) } } }
    }
    .navigationTitle("Releases").navigationBarTitleDisplayMode(.inline).syncing(loading)
    .modifier(FloatingSearch(text: $query, prompt: "Find releases"))
    .task { if items.isEmpty { await load(1) } }
    .refreshable { await load(1) }
  }

  private func load(_ page: Int) async {
    guard !loading else { return }
    loading = true
    defer { loading = false }
    do {
      let result = try await desk.forge(project).githubReleases(page: page)
      try Task.checkCancellation()
      if page == 1 { items = [] }
      let ids = Set(items.map(\.id))
      items += result.items.filter { !ids.contains($0.id) }
      next = result.hasMore ? page + 1 : nil
      failure = ""
    } catch { if !Task.isCancelled { failure = error.localizedDescription } }
  }
}

private struct ReleaseDetail: View {
  let project: Project
  @State var release: GitHubRelease
  let saved: (GitHubRelease) -> Void
  @Environment(Desk.self) private var desk
  @State private var editing = false
  @State private var text = ""
  @State private var previous = ""
  @State private var busy = false
  @State private var failure = ""
  private var zoom = TextZoom(16)

  var body: some View {
    List {
      if let name = release.name { Text(name).font(.title2.bold()) }
      if !release.assets.isEmpty {
        Section("Assets") {
          ForEach(release.assets) { asset in
            AssetDownload(project: project, asset: asset)
          }
        }
      }
      Section("Release notes") {
        MarkdownBody(text: release.body ?? "", size: zoom.size).simultaneousGesture(zoom.gesture)
      }
    }
    .navigationTitle(release.tag_name).navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if let url = release.html_url { ShareLink(item: url) }
      Button("Edit release notes", systemImage: "pencil") {
        text = release.body ?? ""
        failure = ""
        editing = true
      }
    }
    .sheet(isPresented: $editing) {
      NavigationStack {
        Form {
          Section {
            MarkdownEditor(project: project, title: "Release notes", text: $text, minimum: 260)
          }
          Section("Changelog") {
            TextField("Previous tag (optional)", text: $previous)
              .autocorrectionDisabled().textInputAutocapitalization(.never)
            Button("Append generated notes", systemImage: "text.append") { update(generate: true) }
          }
          if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
        }
        .disabled(busy).syncing(busy)
        .navigationTitle(release.tag_name).navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(busy || text != (release.body ?? ""))
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editing = false }.disabled(busy) }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save") { update(generate: false) }.disabled(busy || text == (release.body ?? ""))
          }
        }
      }
    }
  }

  private func update(generate: Bool) {
    guard !busy else { return }
    busy = true
    failure = ""
    Task {
      defer { busy = false }
      do {
        let forge = try await desk.forge(project)
        if generate {
          let notes = try await forge.generateNotes(tag: release.tag_name, previous: previous)
          text += (text.isEmpty ? "" : "\n\n") + notes
        } else {
          release = try await forge.updateNotes(release, text: text)
          saved(release)
          editing = false
        }
      } catch { failure = error.localizedDescription }
    }
  }
}

private struct AssetDownload: View {
  let project: Project
  let asset: GitHubRelease.Asset
  @Environment(Desk.self) private var desk
  @State private var downloading = false
  @State private var failure = ""

  var body: some View {
    VStack(alignment: .leading) {
      Button {
        downloading.toggle()
      } label: {
        HStack {
          Label(asset.name, systemImage: downloading ? "stop.circle" : "arrow.down.circle")
          Spacer()
          Text(ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .file)).font(.caption)
        }
      }
      if !failure.isEmpty { Text(failure).font(.caption).foregroundStyle(.red) }
    }
    .task(id: downloading) {
      guard downloading else { return }
      failure = ""
      do {
        let file = try await desk.forge(project).assetDownload(asset)
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        let picker = try ExportedAsset(file: file, name: asset.name)
        destination = picker
      } catch {
        if !Task.isCancelled { failure = error.localizedDescription }
      }
      if !Task.isCancelled { downloading = false }
    }
    .sheet(item: $destination) { item in
      AssetPicker(asset: item)
    }
  }

  @State private var destination: ExportedAsset?
}

private final class ExportedAsset: Identifiable {
  let url: URL

  init(file: URL, name: String) throws {
    guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else {
      throw ForgeError.invalidResponse
    }
    let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    url = folder.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    do { try FileManager.default.moveItem(at: file, to: url) }
    catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
  }

  deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

private struct AssetPicker: UIViewControllerRepresentable {
  let asset: ExportedAsset
  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    UIDocumentPickerViewController(forExporting: [asset.url], asCopy: true)
  }
  func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
