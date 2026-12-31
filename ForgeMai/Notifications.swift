import MaiCoding
import MaiForge
import SwiftUI

struct Notice: Identifiable {
  let id: UUID
  let project: Project
  let date: Date
  let message: String
  let read: Bool
  var run: CodingRun?
  var ticket: Ticket?
  var release: ReleaseActivity?

  var markKey: String { "alert/" + id.uuidString }

  var usesIcon: Bool { ticket == nil && release?.author == nil }

  var icon: String {
    if release != nil { return "tag" }
    if run != nil { return "bubble.left.and.bubble.right" }
    return ticket?.board == .pulls ? "arrow.triangle.pull" : "circle.dotted"
  }
}

extension Desk {
  var notices: [Notice] {
    var entries = projects.flatMap { project in
      (activity[project.id]?.notices ?? []).map {
        Notice(id: $0.id, project: project, date: $0.date, message: $0.message, read: $0.read, ticket: $0.ticket)
      }
    }
    for project in projects {
      for release in activity[project.id]?.releases ?? [] {
        entries.append(Notice(id: release.id, project: project, date: release.date,
          message: (release.prerelease ? "Pre-release · " : "Release · ") + release.tag,
          read: release.read, release: release))
      }
    }
    for run in runs {
      let task = run.record
      guard !task.prompt.isEmpty, [.done, .failed, .stopped, .interrupted].contains(task.state),
        let project = projects.first(where: { $0.id == task.project }) else { continue }
      let agent = task.agent ?? (project.hostName.isEmpty ? "Agent" : project.hostName)
      entries.append(Notice(id: task.id, project: project, date: task.updated,
        message: "\(agent) · \(task.state.rawValue)", read: seenRuns[task.id] == task.updated, run: run))
    }
    return entries.sorted { $0.date > $1.date }
  }
}

struct NotificationsView: View {
  @Environment(Desk.self) private var desk
  private enum Category: String, CaseIterable {
    case all = "All", chats = "Chats", issues = "Issues", pulls = "PRs", releases = "Releases"

    func includes(_ entry: Notice) -> Bool {
      switch self {
      case .all: true
      case .chats: entry.run != nil
      case .issues: entry.ticket?.board == .issues
      case .pulls: entry.ticket?.board == .pulls
      case .releases: entry.release != nil
      }
    }
  }
  @State private var category = Category.all
  @State private var releaseFailures: [UUID: String] = [:]
  @State private var projectID: UUID?
  @State private var unread = false
  @State private var pending: [Notice] = []
  @State private var confirming = false
  @State private var loading = false
  @State private var offlineProjects: Set<UUID> = []
  @State private var failures: [UUID: String] = [:]
  @State private var query = ""

  private var projects: [Project] { desk.projects.filter { projectID == nil || $0.id == projectID } }

  var body: some View {
    let matches = desk.notices.filter { entry in
      (projectID == nil || projectID == entry.project.id) && (!unread || !entry.read) &&
        (query.isEmpty || entry.project.matches(query) || entry.message.localizedCaseInsensitiveContains(query)
          || title(entry).localizedCaseInsensitiveContains(query)
          || desk.marks(for: entry.project)[entry.markKey]?.emoji == query)
    }
    let entries = matches.filter(category.includes)
    VStack {
      Picker("Notifications", selection: $category) {
        ForEach(Category.allCases, id: \.self) { tab in Text(tab.rawValue).tag(tab) }
      }.pickerStyle(.segmented).padding(.horizontal)
        .subtabSwipes($category, in: Category.allCases)
      TabView(selection: $category) {
        ForEach(Category.allCases, id: \.self) { tab in
          alerts(tab, entries: tab == category ? entries : matches.filter(tab.includes))
            .tag(tab)
        }
      }
      .tabViewStyle(.page(indexDisplayMode: .never))
    }
    .onChange(of: desk.tabReselections[.notifications]) { category = .all }
    .navigationDestination(for: UUID.self) { id in
      if let entry = desk.notices.first(where: { $0.id == id }) {
        Group {
          if let release = entry.release {
            ReleaseFromAlert(project: entry.project, tag: release.tag, url: release.url)
          } else if let run = entry.run {
            RunDetail(project: entry.project, run: run)
          } else if let ticket = entry.ticket {
            TicketDetail(project: entry.project, ticket: ticket) {}
          }
        }
        .onAppear { if !entry.read { desk.markRead([entry]) } }
      }
    }
    .navigationTitle(projects.first(where: { $0.id == projectID })?.shortTitle ?? "All projects")
    .navigationBarTitleDisplayMode(.inline).syncing(loading && offlineProjects.isEmpty && entries.isEmpty)
    .offlineIndicator(projects.contains { offlineProjects.contains($0.id) }) { await refresh(onlyOffline: true) }
    .toolbarTitleMenu {
      Picker("Project", selection: $projectID) {
        Text("All projects").tag(nil as UUID?)
        ForEach(desk.projects) { project in
          Label(project.hostName.isEmpty ? project.title : "\(project.title) · \(project.hostName)",
            systemImage: project.systemImage)
            .tag(Optional(project.id))
        }
      }.pickerStyle(.inline)
    }
    .bottomSearch(text: $query, prompt: "Search notifications")
    .toolbar {
      Menu {
        Toggle("Show unread alerts only", isOn: $unread)
        Button("Mark all matching alerts as read", systemImage: "checkmark.circle") {
          pending = entries.filter { !$0.read }
          confirming = true
        }
        .disabled(!entries.contains(where: { !$0.read }))
      } label: {
        Label("Alert options", systemImage: unread ? "ellipsis.circle.fill" : "ellipsis.circle")
      }
      .confirmationDialog("Mark \(pending.count) notifications as read?", isPresented: $confirming,
        titleVisibility: .visible) {
        Button("Mark as read") { desk.markRead(pending); pending = [] }
        Button("Cancel", role: .cancel) { pending = [] }
      }
    }
    .onChange(of: desk.projects) {
      if let projectID, !desk.projects.contains(where: { $0.id == projectID }) { self.projectID = nil }
    }
    .task { await refresh() }
  }

  private func alerts(_ category: Category, entries: [Notice]) -> some View {
    List {
      ForEach(projects) { project in
        if category == .releases, let message = releaseFailures[project.id] {
          Text("\(project.title) · \(message)").font(.footnote).foregroundStyle(.red)
        } else if category != .chats && category != .releases, let message = failures[project.id] {
          Text("\(project.title) · \(message)").font(.footnote).foregroundStyle(.red)
        }
      }
      if entries.isEmpty && !loading {
        if !query.isEmpty {
          ContentUnavailableView.search(text: query).listRowSeparator(.hidden)
        } else if unread {
          ContentUnavailableView {
            Label("No unread alerts", systemImage: "checkmark.circle")
          } actions: {
            Button("Show all alerts") { unread = false }
          }.listRowSeparator(.hidden)
        } else {
          ContentUnavailableView("No alerts yet", systemImage: "bell").listRowSeparator(.hidden)
        }
      }
      ForEach(entries) { entry in
        NavigationLink(value: entry.id) {
          HStack(alignment: .center, spacing: 9) {
            if entry.usesIcon {
              Image(systemName: entry.icon)
                .font(.subheadline).foregroundStyle(.tint)
                .frame(width: 26, height: 26)
                .background(.tint.opacity(0.12), in: Circle())
                .accessibilityLabel(entry.run == nil ? "Release" : "Chat")
            } else if let ticket = entry.ticket {
              ContributorAvatar(project: entry.project, name: ticket.author, avatar: ticket.avatar)
            } else if let author = entry.release?.author {
              ContributorAvatar(project: entry.project, name: author.name, avatar: author.avatar_url)
            }
            VStack(alignment: .leading, spacing: 5) {
              HStack {
                desk.marks(for: entry.project)[entry.markKey]?.badge
                if !entry.read {
                  Circle().fill(.tint).frame(width: 7, height: 7).accessibilityLabel("Unread")
                }
                if projectID == nil {
                  Image(systemName: entry.project.systemImage).accessibilityHidden(true)
                  Text(entry.project.title).lineLimit(1)
                } else { Text(entry.message).lineLimit(1) }
                Spacer()
                RelativeTime(date: entry.date)
              }.font(.caption).foregroundStyle(.secondary)
              Text(title(entry)).font(.headline).lineLimit(2)
              if projectID == nil {
                Group {
                  if entry.usesIcon {
                    Text(entry.message)
                  } else { Label(entry.message, systemImage: entry.icon) }
                }.font(.caption).foregroundStyle(.secondary)
              }
            }.padding(.vertical, 3)
          }
        }
        .markedRow(desk.marks(for: entry.project)[entry.markKey])
        .contextMenu {
          ItemMarkMenu(project: entry.project, key: entry.markKey, allowsPin: false)
          Button(entry.read ? "Mark as unread" : "Mark as read", systemImage: entry.read ? "envelope" : "envelope.open") {
            desk.markRead([entry], read: !entry.read)
          }
        }
      }
    }
    .listStyle(.plain)
    .refreshable { await refresh() }
  }

  private func title(_ entry: Notice) -> String {
    if let release = entry.release { return release.name.isEmpty ? release.tag : release.name }
    if let ticket = entry.ticket { return "#\(ticket.id) \(ticket.title)" }
    return entry.run?.record.title ?? ""
  }

  private func refresh(onlyOffline: Bool = false) async {
    guard !loading else { return }
    loading = true
    defer { loading = false }
    let selected = projects.filter { !$0.repo.isEmpty && (!onlyOffline || offlineProjects.contains($0.id)) }
    async let releases: Void = refreshReleases(selected)
    for project in selected {
      guard !Task.isCancelled else { return }
      do {
        try await desk.refresh(project)
        failures[project.id] = nil
        offlineProjects.remove(project.id)
      } catch {
        guard !Task.isCancelled else { return }
        if connectionLost(error) {
          offlineProjects.insert(project.id)
          failures[project.id] = nil
        } else {
          offlineProjects.remove(project.id)
          failures[project.id] = error.localizedDescription
        }
      }
    }
    await releases
  }

  private func refreshReleases(_ selected: [Project]) async {
    for project in selected {
      guard !Task.isCancelled else { return }
      do {
        try await desk.refreshReleases(project)
        releaseFailures[project.id] = nil
      } catch {
        guard !Task.isCancelled else { return }
        releaseFailures[project.id] = error.localizedDescription
      }
    }
  }
}
