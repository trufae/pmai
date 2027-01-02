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
      DayRows(items: matches, date: { ReleaseContent($0).published }) { release in
        NavigationLink {
          ReleaseDetail(project: project, release: ReleaseContent(release)) { updated in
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
    .loadAtBottom { if let next, !loading { await load(next) } }
    .toolbar { TerminalLink(project: project) }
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

struct ReleaseFromAlert: View {
  let project: Project
  let tag: String
  let url: URL?
  @Environment(Desk.self) private var desk
  @State private var content: ReleaseContent?
  @State private var failure = ""

  var body: some View {
    if let content {
      ReleaseDetail(project: project, release: content, fallbackURL: url)
    } else {
      Group {
        if failure.isEmpty { Color.clear.syncing(true) }
        else {
          ContentUnavailableView {
            Label("Release unavailable", systemImage: "tag")
          } description: {
            Text(failure)
          } actions: {
            Button("Retry") { Task { await load() } }
          }
        }
      }
      .navigationTitle(tag).navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          if let url { ShareLink(item: url) }
        }
      }
      .task { await load() }
    }
  }

  private func load() async {
    failure = ""
    do {
      content = try await desk.forge(project).release(tag: tag)
    } catch { if !Task.isCancelled { failure = error.localizedDescription } }
  }
}

private struct ReleaseDetail: View {
  let project: Project
  @State var release: ReleaseContent
  var fallbackURL: URL? = nil
  var saved: (GitHubRelease) -> Void = { _ in }
  @Environment(Desk.self) private var desk
  @State private var editing = false
  @State private var text = ""
  @State private var previous = ""
  @State private var changelog = false
  @State private var busy = false
  @State private var failure = ""
  private var zoom = TextZoom(16)

  var body: some View {
    List {
      if let name = release.name, !name.isEmpty, name != release.tag {
        Text(name).font(.title2.bold())
      }
      if let date = release.published {
        LabeledContent("Published", value: date.formatted(date: .abbreviated, time: .omitted))
          .font(.subheadline).foregroundStyle(.secondary)
      }
      Section("Release notes") {
        if let body = release.body, !body.isEmpty {
          MarkdownBody(text: body.visibleMarkdown, size: zoom.size)
        } else {
          Button("Write release notes", systemImage: "pencil", action: edit)
        }
      }
      let assets = release.github?.assets ?? []
      if !assets.isEmpty || !release.downloads.isEmpty {
        Section("Downloads") {
          ForEach(assets) { asset in
            AssetDownload(project: project, name: asset.name, size: asset.size) { try await $0.assetDownload(asset) }
          }
          ForEach(release.downloads.indices, id: \.self) { i in
            let download = release.downloads[i]
            Link(destination: download.url) { Label(download.name, systemImage: "arrow.down.circle") }
          }
        }
      }
    }
    .listStyle(.plain)
    .onAppear {
      desk.markRead(in: project) { $0.release?.tag == release.tag && $0.date == release.published }
    }
    .textZoom(zoom)
    .navigationTitle(release.tag).navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        TerminalLink(project: project)
        Button("Edit release notes", systemImage: "pencil", action: edit)
        if let url = release.url ?? fallbackURL { ShareLink(item: url) }
      }
    }
    .sheet(isPresented: $editing) {
      NavigationStack {
        MarkdownEditor(project: project, title: "Release notes", text: $text)
          .editorError($failure)
          .alert("Append generated notes", isPresented: $changelog) {
            TextField("Previous tag (optional)", text: $previous)
              .autocorrectionDisabled().textInputAutocapitalization(.never)
            Button("Append") { update(generate: true) }
            Button("Cancel", role: .cancel) {}
          }
          .disabled(busy).syncing(busy)
          .navigationTitle(release.tag).navigationBarTitleDisplayMode(.inline)
          .interactiveDismissDisabled(busy || text != (release.body ?? ""))
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              CancelEdit(changed: text != (release.body ?? "")) { editing = false }.disabled(busy)
            }
            if release.github != nil {
              ToolbarItem(placement: .topBarTrailing) {
                Button("Append generated notes", systemImage: "text.append") { changelog = true }.disabled(busy)
              }
            }
            ToolbarItem(placement: .confirmationAction) {
              Button("Save") { update(generate: false) }.disabled(busy || text == (release.body ?? ""))
            }
          }
      }
    }
  }

  private func edit() {
    text = release.body ?? ""
    failure = ""
    editing = true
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
          let notes = try await forge.generateNotes(tag: release.tag, previous: previous)
          text += (text.isEmpty ? "" : "\n\n") + notes
        } else {
          release = try await forge.updateNotes(release, text: text)
          if let updated = release.github { saved(updated) }
          editing = false
        }
      } catch { failure = error.localizedDescription }
    }
  }
}
