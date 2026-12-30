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
      let matches = items.filter { query.isEmpty || $0.tag_name.localizedCaseInsensitiveContains(query)
        || $0.name?.localizedCaseInsensitiveContains(query) == true }
      if matches.isEmpty && !loading && failure.isEmpty {
        if query.isEmpty { Text("No releases").foregroundStyle(.secondary) }
        else { ContentUnavailableView.search(text: query).listRowSeparator(.hidden) }
      }
      ForEach(matches) { release in
        NavigationLink {
          ReleaseDetail(project: project, release: release) { updated in
            if let i = items.firstIndex(where: { $0.id == updated.id }) { items[i] = updated }
          }
        } label: {
          HStack(alignment: .center, spacing: 9) {
            if let author = release.author {
              ContributorAvatar(project: project, name: author.name, avatar: author.avatar_url)
            }
            VStack(alignment: .leading) {
              let title = release.name ?? ""
              Text(title.isEmpty ? release.tag_name : title).font(.headline)
              HStack(spacing: 10) {
                if !title.isEmpty, title != release.tag_name {
                  Label(release.tag_name, systemImage: "tag")
                }
                if release.draft { Text("Draft") }
                else if release.prerelease { Text("Pre-release") }
                if !release.assets.isEmpty {
                  Label(release.assets.count == 1 ? "1 asset" : "\(release.assets.count) assets", systemImage: "arrow.down.circle")
                }
              }.font(.caption).foregroundStyle(.secondary)
            }
          }
        }
      }
      if let next { Button("Load more") { Task { await load(next) } } }
    }
    .listStyle(.plain)
    .navigationTitle("Releases").navigationBarTitleDisplayMode(.inline).syncing(loading)
    .bottomSearch(text: $query, prompt: "Find releases")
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
            AssetDownload(project: project, name: asset.name, size: asset.size) { try await $0.assetDownload(asset) }
          }
        }
      }
      Section("Release notes") {
        MarkdownBody(text: release.body ?? "", size: zoom.size).simultaneousGesture(zoom.gesture)
      }
    }
    .listStyle(.plain)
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
