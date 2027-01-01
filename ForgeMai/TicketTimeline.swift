import MaiForge
import SwiftUI

struct TicketTimeline: View {
  @State private var markPicker: PrivateMarkPicker?
  let project: Project
  let item: Ticket
  @Binding var replies: [Reply]
  let moreActivity: UUID
  let reload: () -> Void
  let delete: (Reply) -> Void
  let reply: (Reply) -> Void
  @Environment(Desk.self) private var desk

  private enum Source: String, CaseIterable {
    case commits, reviews, inline = "inline comments"
  }

  private enum Event: Identifiable {
    case note(Reply), commit(PullCommit)

    var id: String {
      switch self {
      case .note(let note): "\(note.kind)-\(note.id)"
      case .commit(let commit): "commit-\(commit.id)"
      }
    }

    var sortDate: Date {
      if let date { return date }
      if case .commit = self { return .distantPast }
      return .distantFuture
    }

    var date: Date? {
      switch self {
      case .note(let note): note.date
      case .commit(let commit): commit.date
      }
    }
  }

  @State private var login: String?
  @State private var counts: [String: LineCounts] = [:]
  @State private var extra: [Source: [Event]] = [:]
  @State private var next: [Source: Int] = [:]
  @State private var failures: [Source: String] = [:]
  @State private var loading: Set<Source> = []

  private var sources: [Source] {
    guard item.board == .pulls else { return [] }
    switch project.kind {
    case .github: return Source.allCases
    case .gitea: return [.commits, .reviews]
    case .gitlab: return [.commits]
    }
  }

  private var events: [Event] {
    let all = replies.map(Event.note) + sources.flatMap { extra[$0] ?? [] }
    return all.sorted { $0.sortDate < $1.sortDate }
  }

  var body: some View {
    LazyVStack(alignment: .leading, spacing: 14) {
      DayRows(items: events, date: { $0.date }) { event in
        switch event {
        case .commit(let commit):
          commitRow(commit)
        case .note(let note):
          ReplyRow(project: project, ticket: item, note: note, reload: reload,
            reply: { reply(note) }, delete: { delete(note) }) { updated in
            desk.recent.invalidate(project)
            if let index = replies.firstIndex(where: { Event.note($0).id == event.id }) {
              replies[index] = updated
            } else {
              for source in sources {
                if let index = extra[source]?.firstIndex(where: { $0.id == event.id }) {
                  extra[source]?[index] = .note(updated)
                }
              }
            }
          }
          .padding(12)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background {
            let mine = login?.caseInsensitiveCompare(note.author) == .orderedSame
            RoundedRectangle(cornerRadius: 16).fill(mine ? Color.blue.opacity(0.19) : Color.secondary.opacity(0.09))
          }
        }
      }
      ForEach(sources, id: \.self) { source in
        VStack(alignment: .leading) {
          if let message = failures[source] {
            Text(message).font(.footnote).foregroundStyle(.secondary)
          }
          if next[source] != nil || failures[source] != nil {
            Button((failures[source] == nil ? "More " : "Retry ") + source.rawValue) {
              Task { await load(source) }
            }.disabled(loading.contains(source))
          }
        }
      }
    }
    .sheet(item: $markPicker) { $0 }
    .task {
      guard project.kind == .github else { return }
      login = try? await desk.recent.read(.githubLogin, in: project, for: .seconds(600), cost: { _ in 256 }) {
        try await desk.forge(project).githubLogin()
      }
    }
    .onChange(of: moreActivity) {
      for source in sources where next[source] != nil && failures[source] == nil {
        Task { await load(source) }
      }
    }
    .task { if sources.contains(.commits), extra[.commits] == nil { await load(.commits) } }
    .task { if sources.contains(.reviews), extra[.reviews] == nil { await load(.reviews) } }
    .task { if sources.contains(.inline), extra[.inline] == nil { await load(.inline) } }
  }

  private func commitRow(_ commit: PullCommit) -> some View {
    let mark = desk.marks(for: project)[commit.id]
    let row = HStack(spacing: 9) {
      ContributorAvatar(project: project, name: commit.author, avatar: commit.avatar, size: 22)
      VStack(alignment: .leading, spacing: 3) {
        Text(verbatim: commit.subject).font(.subheadline.weight(.medium))
        HStack {
          mark?.badge
          Text(commit.author).lineLimit(1)
          if let date = commit.date { Text(date, style: .time) }
          if let stats = counts[commit.id] { stats.badge.fixedSize() }
        }.font(.caption).foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      Text(commit.id.prefix(7)).font(.caption.monospaced()).foregroundStyle(.tint)
      Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
    }
    .padding(.horizontal, 12).frame(minHeight: 44).contentShape(Rectangle())
    return Group {
      if project.kind == .github {
        NavigationLink {
          Changes(project: project, source: .pullCommit(commit), pullContext: item.conversationKey(in: project))
            .navigationTitle(commit.subject)
        } label: { row }
      } else if let url = commit.url {
        Link(destination: url) { row }
      } else { row }
    }
    .buttonStyle(.plain)
    .background {
      ItemMarkBackground(tint: mark?.tint)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(.vertical, -5)
    }
    .accessibilityValue(mark?.tint?.rawValue.capitalized ?? "")
    .task(id: commit.id) {
      guard counts[commit.id] == nil else { return }
      counts[commit.id] = try? await desk.recent.read(.commitStats(commit.id), in: project, for: .seconds(600), cost: { _ in 160 }) {
        let stats = try await desk.forge(project).commitStats(commit.id)
        return LineCounts(added: stats.added, removed: stats.removed)
      }
    }
    .contentShape(Rectangle())
    .contextMenu {
      ItemMarkMenu(project: project, key: commit.id, markPicker: $markPicker)
      if let url = commit.url ?? project.commitURL(commit.id) {
        Link("Open in browser", destination: url)
        ShareLink(item: url)
      }
    }
  }

  private func load(_ source: Source) async {
    guard loading.insert(source).inserted else { return }
    defer { loading.remove(source) }
    let page = next[source] ?? 1
    do {
      let entries: [Event]
      let more: Bool
      if source == .commits {
        let result = try await desk.pullCommits(item, project: project, page: page)
        entries = result.items.map(Event.commit)
        more = result.hasMore
      } else {
        let inline = source == .inline
        let result = try await desk.recent.read(.reviews(item, inline, page), in: project) {
          try await desk.forge(project).reviewHistory(item, inline: inline, page: page)
        }
        entries = result.items.map(Event.note)
        more = result.hasMore
      }
      try Task.checkCancellation()
      let ids = Set((extra[source] ?? []).map(\.id))
      extra[source, default: []] += entries.filter { !ids.contains($0.id) }
      next[source] = more ? page + 1 : nil
      failures[source] = nil
    } catch { if !Task.isCancelled { failures[source] = error.localizedDescription } }
  }
}
