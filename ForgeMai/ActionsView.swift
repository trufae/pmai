import MaiForge
import SwiftUI

struct ActionsView: View {
  let project: Project
  var run: ActionEntry? = nil
  @Environment(Desk.self) private var desk
  @State private var entries: [ActionEntry] = []
  @State private var loading = false
  @State private var failure = ""
  @State private var next: Int?
  @State private var query = ""
  @State private var retry: ActionEntry?
  @State private var artifacts: [RunArtifact] = []
  @State private var artifactFailure = ""
  @State private var queued = Set<Int>()

  var body: some View {
    List {
      if !artifacts.isEmpty || !artifactFailure.isEmpty {
        DisclosureGroup(artifactFailure.isEmpty ? "Artifacts (\(artifacts.count))" : "Artifacts unavailable") {
          if !artifactFailure.isEmpty { Text(artifactFailure).foregroundStyle(.red) }
          ForEach(artifacts) { artifact in
            if artifact.expired {
              Text(artifact.name + " · Expired").foregroundStyle(.secondary)
            } else {
              AssetDownload(project: project, name: artifact.name + ".zip", size: artifact.size_in_bytes) {
                try await $0.artifactDownload(artifact)
              }
            }
          }
        }
      }
      if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      let matches = entries.filter { query.isEmpty || String($0.id).contains(query) || title($0).localizedCaseInsensitiveContains(query)
        || subtitle($0).localizedCaseInsensitiveContains(query) }
      if matches.isEmpty && !loading && failure.isEmpty {
        if query.isEmpty { Text(run == nil ? "No workflow runs" : "No jobs").foregroundStyle(.secondary) }
        else { ContentUnavailableView.search(text: query).listRowSeparator(.hidden) }
      }
      DayRows(items: matches, date: { $0.timestamp }) { entry in
        HStack {
          NavigationLink {
            if run == nil { ActionsView(project: project, run: entry) }
            else { JobLogView(project: project, job: entry) }
          } label: {
            HStack(alignment: .center, spacing: 9) {
              if let actor = entry.actor ?? run?.actor {
                ContributorAvatar(project: project, name: actor.name, avatar: actor.avatar_url)
              }
              VStack(alignment: .leading, spacing: 5) {
                Text(title(entry)).font(.headline).lineLimit(2)
                if !subtitle(entry).isEmpty { Text(subtitle(entry)).font(.caption).foregroundStyle(.secondary) }
                HStack {
                  status(entry)
                  Spacer()
                  if let date = entry.timestamp { Text(date, style: .time) }
                }.font(.caption)
              }
            }
          }
          .contextMenu {
            Button("Copy ID #\(entry.id)", systemImage: "doc.on.doc") { UIPasteboard.general.string = String(entry.id) }
            if let url = entry.html_url { ShareLink(item: url) }
            if run != nil && entry.status == "completed" && !queued.contains(entry.id) {
              Button("Retry job", systemImage: "arrow.clockwise") { retry = entry }
            }
          }
          if run != nil && entry.status == "completed" && entry.conclusion != "success" && !queued.contains(entry.id) {
            Button("Retry job", systemImage: "arrow.clockwise") { retry = entry }
              .labelStyle(.iconOnly).buttonStyle(.borderless)
          }
        }
      }
      if let next { Button("Load more") { Task { await load(next) } }.disabled(loading) }
    }
    .listStyle(.plain)
    .loadAtBottom { if let next, !loading { await load(next) } }
    .toolbar { TerminalLink(project: project) }
    .navigationTitle(run?.name ?? "CI runs").navigationBarTitleDisplayMode(.inline)
    .syncing(loading).bottomSearch(text: $query, prompt: run == nil ? "Find runs" : "Find jobs")
    .task { if entries.isEmpty { await load(1) } }
    .task { if artifacts.isEmpty { await loadArtifacts() } }
    .refreshable {
      async let files: Void = loadArtifacts()
      await load(1)
      await files
    }
    .alert("Retry job and dependent jobs?", isPresented: Binding(get: { retry != nil },
      set: { if !$0 { retry = nil } }), presenting: retry) { job in
      Button("Retry") {
        queued.insert(job.id)
        Task {
          do {
            try await desk.forge(project).retryJob(job.id)
            failure = ""
          } catch { failure = error.localizedDescription; queued.remove(job.id) }
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: { job in Text(title(job)) }
  }

  @ViewBuilder private func status(_ entry: ActionEntry) -> some View {
    if queued.contains(entry.id) {
      Label("Retry requested", systemImage: "clock").foregroundStyle(.secondary)
    } else {
      switch entry.conclusion ?? entry.status {
      case "success": Label("Passed", systemImage: "checkmark.circle").foregroundStyle(.green)
      case "failure", "timed_out":
        Label(entry.conclusion == "timed_out" ? "Timed out" : "Failed", systemImage: "xmark.circle").foregroundStyle(.red)
      case "in_progress": Label("Running", systemImage: "play.circle").foregroundStyle(.tint)
      default:
        Text((entry.conclusion ?? entry.status).replacingOccurrences(of: "_", with: " ").capitalized)
          .foregroundStyle(.secondary)
      }
    }
  }

  private func title(_ item: ActionEntry) -> String { item.display_title ?? item.name ?? "#\(item.id)" }
  private func subtitle(_ item: ActionEntry) -> String {
    [run == nil && item.name != title(item) ? item.name : nil, item.head_branch].compactMap { $0 }.joined(separator: " · ")
  }

  private func loadArtifacts() async {
    guard let run else { return }
    do {
      let forge = try await desk.forge(project)
      var page = 1
      var files: [RunArtifact] = []
      while true {
        let response = try await forge.artifacts(run: run.id, page: page)
        try Task.checkCancellation()
        files += response.items
        if !response.hasMore { break }
        page += 1
      }
      artifacts = files
      artifactFailure = ""
    } catch { if !Task.isCancelled { artifactFailure = error.localizedDescription } }
  }

  private func load(_ page: Int) async {
    guard !loading else { return }
    loading = true
    defer { loading = false }
    do {
      let result = try await desk.forge(project).actions(run: run?.id, page: page)
      try Task.checkCancellation()
      if page == 1 { entries = [] }
      let ids = Set(entries.map(\.id))
      entries += result.items.filter { !ids.contains($0.id) }
      next = result.hasMore ? page + 1 : nil
      failure = ""
    } catch { if !Task.isCancelled { failure = error.localizedDescription } }
  }
}

private extension ActionEntry {
  var timestamp: Date? { (started_at ?? created_at).flatMap { try? Date($0, strategy: .iso8601) } }
}
