import MaiCoding
import MaiForge
import SwiftUI
import UIKit

extension CodingTask {
  var noticeDate: Date? {
    guard !prompt.isEmpty, [.done, .failed, .stopped, .interrupted].contains(state) else { return nil }
    return updated
  }
}

struct Notice: Identifiable {
  enum Category: String, CaseIterable {
    case chats = "Chats", issues = "Issues", pulls = "PRs", releases = "Releases"
  }

  let id: UUID
  let project: Project
  let date: Date
  let message: String
  let read: Bool
  var run: CodingRun?
  var ticket: Ticket?
  var release: ReleaseActivity?

  var markKey: String { "alert/" + id.uuidString }

  var category: Category {
    if run != nil { return .chats }
    if release != nil { return .releases }
    return ticket?.board == .pulls ? .pulls : .issues
  }

  var usesIcon: Bool { ticket == nil && release?.author == nil }

  var icon: String {
    switch category {
    case .chats: "bubble.left.and.bubble.right"
    case .issues: "circle.dotted"
    case .pulls: "arrow.triangle.pull"
    case .releases: "tag"
    }
  }
}

extension Desk {
  private func repositoryNotices(_ project: Project) -> [Notice] {
    guard let activity = self.activity[project.id] else { return [] }
    let tickets = activity.notices.map {
      Notice(id: $0.id, project: project, date: $0.date, message: $0.message, read: $0.read, ticket: $0.ticket)
    }
    return tickets + (activity.releases ?? []).map { release in
      Notice(id: release.id, project: project, date: release.date,
        message: (release.prerelease ? "Pre-release · " : "Release · ") + release.tag,
        read: release.read, release: release)
    }
  }

  func markRead(in project: Project, matching matches: (Notice) -> Bool) {
    let entries = repositoryNotices(project).filter { !$0.read && matches($0) }
    if !entries.isEmpty { markRead(entries) }
  }

  var allNotices: [Notice] {
    var entries = projects.flatMap { repositoryNotices($0) }
    for run in runs {
      let task = run.record
      guard let date = task.noticeDate,
        let project = projects.first(where: { $0.id == task.project }) else { continue }
      let agent = task.agent ?? (project.hostName.isEmpty ? "Agent" : project.hostName)
      entries.append(Notice(id: task.id, project: project, date: date,
        message: "\(agent) · \(task.state.rawValue)", read: seenRuns[task.id] == date, run: run))
    }
    return entries.sorted { $0.date > $1.date }
  }
}

private extension View {
  @MainActor func confirmClearAlerts(_ pending: Binding<[Notice]?>, desk: Desk) -> some View {
    confirmationDialog("Clear all notifications across all projects?",
      isPresented: Binding(get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }),
      titleVisibility: .visible, presenting: pending.wrappedValue) { entries in
        Button("Clear \(entries.count) notifications", role: .destructive) { desk.clearAlerts(entries) }
        Button("Cancel", role: .cancel) {}
      } message: { _ in
        Text("This clears alerts on this device only. Chats and repository activity are not deleted.")
      }
  }
}

struct NotificationsView: View {
  @State private var markPicker: PrivateMarkPicker?
  @Environment(Desk.self) private var desk
  @State private var category = Notice.Category.chats
  @State private var releaseFailures: [UUID: String] = [:]
  @State private var unread = false
  @State private var pending: [Notice] = []
  @State private var confirming = false
  @State private var clearing: [Notice]?
  @State private var loading = false
  @State private var offlineProjects: Set<UUID> = []
  @State private var failures: [UUID: String] = [:]
  @State private var query = ""

  private var projectID: UUID? { desk.alertsProjectID }
  private var projectSelection: Binding<UUID?> {
    Binding(get: { projectID }, set: { desk.selectAlerts(project: $0) })
  }
  private var projects: [Project] { desk.projects.filter { projectID == nil || $0.id == projectID } }

  var body: some View {
    let all = desk.notices
    let matches = all.filter { entry in
      (projectID == nil || projectID == entry.project.id) && (!unread || !entry.read) &&
        (query.isEmpty || entry.project.matches(query) || entry.message.localizedCaseInsensitiveContains(query)
          || title(entry).localizedCaseInsensitiveContains(query)
          || desk.marks(for: entry.project)[entry.markKey]?.emoji == query)
    }
    let groups = Dictionary(grouping: matches, by: \.category)
    let entries = groups[category] ?? []
    let counts = groups.mapValues { $0.count { !$0.read } }
    PagedLists(title: "Notifications", pages: Notice.Category.allCases, selection: $category,
      label: { $0.rawValue }, badges: counts) { tab in
      alerts(tab, entries: groups[tab] ?? [])
    }
    .sheet(item: $markPicker) { $0 }
    .confirmClearAlerts($clearing, desk: desk)
    .navigationDestination(for: UUID.self) { id in
      if let entry = all.first(where: { $0.id == id }) {
        if let release = entry.release {
          ReleaseFromAlert(project: entry.project, tag: release.tag, url: release.url)
        } else if let run = entry.run {
          RunDetail(project: entry.project, run: run)
        } else if let ticket = entry.ticket {
          TicketDetail(project: entry.project, ticket: ticket) {}
        }
      }
    }
    .navigationTitle(projects.first(where: { $0.id == projectID })?.shortTitle ?? "All projects")
    .navigationBarTitleDisplayMode(.inline).syncing(loading && offlineProjects.isEmpty && entries.isEmpty)
    .offlineIndicator(projects.contains { offlineProjects.contains($0.id) }) { await refresh(onlyOffline: true) }
    .toolbarTitleMenu {
      Picker("Project", selection: projectSelection) {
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
        .disabled(counts[category, default: 0] == 0)
        if let project = projects.first(where: { $0.id == projectID }) {
          TerminalLink(project: project)
        }
        clearButton.disabled(all.isEmpty)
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
      if let projectID, !desk.projects.contains(where: { $0.id == projectID }) {
        desk.alertFilterProjectID = nil
        desk.alertFilterAll = false
      }
    }
    .task { await refresh() }
  }

  private func alerts(_ category: Notice.Category, entries: [Notice]) -> some View {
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
      DayRows(items: entries, date: { $0.date }) { entry in
        NavigationLink(value: entry.id) {
          HStack(alignment: .center, spacing: 9) {
            Group {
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
            }
            .overlay(alignment: .bottom) {
              if !entry.read {
                Circle().fill(.tint).frame(width: 7, height: 7).offset(y: 12).accessibilityLabel("Unread")
              }
            }
            VStack(alignment: .leading, spacing: 5) {
              HStack {
                desk.marks(for: entry.project)[entry.markKey]?.badge
                if projectID == nil {
                  Image(systemName: entry.project.systemImage).accessibilityHidden(true)
                  Text(entry.project.title).lineLimit(1)
                } else { Text(entry.message).lineLimit(1) }
                Spacer()
                Text(entry.date, style: .time)
              }.font(.caption).foregroundStyle(.secondary)
              Text(title(entry)).font(.headline).lineLimit(2)
              if let milestone = entry.ticket?.milestone { MilestoneBadge(milestone: milestone) }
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
          ItemMarkMenu(project: entry.project, key: entry.markKey, markPicker: $markPicker, allowsPin: false)
          Button(entry.read ? "Mark as unread" : "Mark as read", systemImage: entry.read ? "envelope" : "envelope.open") {
            desk.markRead([entry], read: !entry.read)
          }
          Divider()
          clearButton
        }
      }
    }
    .listStyle(.plain)
    .refreshable { await refresh() }
  }

  private var clearButton: some View {
    Button("Clear all notifications", systemImage: "trash", role: .destructive) { clearing = desk.notices }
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


struct AlertProjectsView: View {
  @State private var clearing: [Notice]?
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    let all = desk.notices
    let unread = Dictionary(grouping: all.filter { !$0.read }, by: { $0.project.id })
      .mapValues(\.count)
    let total = unread.values.reduce(0, +)
    NavigationStack {
      List {
        Button {
          desk.selectAlerts(project: nil)
          dismiss()
        } label: {
          row(title: "All projects", icon: "square.stack.3d.up", count: total,
            selected: desk.alertFilterAll || desk.current == nil)
        }
        Section("Projects") {
          ForEach(desk.projects) { project in
            Button {
              desk.selectAlerts(project: project.id)
              dismiss()
            } label: {
              row(title: project.title, subtitle: project.hostName, icon: project.systemImage,
                count: unread[project.id, default: 0], selected: desk.alertsProjectID == project.id)
            }
          }
        }
        Section {
          Button("Clear all notifications", systemImage: "trash", role: .destructive) { clearing = desk.notices }
            .disabled(all.isEmpty)
        }
      }
      .confirmClearAlerts($clearing, desk: desk)
      .navigationTitle("Alerts by project")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }
    .presentationDetents([.medium, .large])
  }

  private func row(title: String, subtitle: String = "", icon: String, count: Int, selected: Bool) -> some View {
    HStack(spacing: 12) {
      Image(systemName: icon).font(.title3).foregroundStyle(.tint)
        .frame(width: 24).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).foregroundStyle(.primary).lineLimit(1)
        if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
      }
      Spacer()
      Text("\(count)").font(.subheadline.monospacedDigit())
        .foregroundStyle(count > 0 ? .primary : .secondary)
      if selected { Image(systemName: "checkmark").font(.subheadline.bold()).foregroundStyle(.tint) }
    }
    .contentShape(Rectangle())
  }
}

struct TabBarBridge: UIViewControllerRepresentable {
  let keyboardVisible: Bool
  let action: () -> Void

  func makeUIViewController(context: Context) -> Controller {
    let controller = Controller()
    controller.action = action
    return controller
  }

  func updateUIViewController(_ controller: Controller, context: Context) {
    controller.action = action
    controller.keyboardVisible = keyboardVisible
  }

  final class Controller: UIViewController, UIGestureRecognizerDelegate {
    var action: (() -> Void)?
    var keyboardVisible = false {
      didSet { if oldValue != keyboardVisible { install() } }
    }
    private weak var hiddenForKeyboard: UITabBarController?
    private weak var tabBar: UITabBar?
    private var recognizers: [UIGestureRecognizer] = []

    override func loadView() {
      let view = UIView()
      view.isUserInteractionEnabled = false
      self.view = view
    }

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      install()
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      install()
    }

    private func install() {
      guard let tabs = findTabs() else { return }
      // A sheet can move the presenting tab bar above its keyboard even when
      // the navigation stack underneath requests a hidden toolbar.
      if keyboardVisible {
        if !tabs.isTabBarHidden {
          hiddenForKeyboard = tabs
          tabs.setTabBarHidden(true, animated: false)
        }
      } else if hiddenForKeyboard === tabs {
        hiddenForKeyboard = nil
        tabs.setTabBarHidden(false, animated: false)
      }
      let current = tabs.tabBar
      guard current !== tabBar else { return }
      for gesture in recognizers { tabBar?.removeGestureRecognizer(gesture) }
      let hold = UILongPressGestureRecognizer(target: self, action: #selector(longPress(_:)))
      hold.minimumPressDuration = 0.45
      let twice = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
      twice.numberOfTapsRequired = 2
      twice.delaysTouchesEnded = false
      recognizers = [hold, twice]
      for gesture in recognizers {
        gesture.cancelsTouchesInView = false
        gesture.delegate = self
        current.addGestureRecognizer(gesture)
      }
      tabBar = current
    }

    @objc private func doubleTap(_ gesture: UITapGestureRecognizer) {
      guard let bar = tabBar, let hit = bar.hitTest(gesture.location(in: bar), with: nil), hit !== bar,
        let root = findTabs()?.selectedViewController?.viewIfLoaded else { return }
      // The pager keeps adjacent panels mounted. Only consider
      // vertical scrollers under the center of the selected panel.
      let center = CGPoint(x: root.bounds.midX, y: root.bounds.midY)
      var current = root.hitTest(center, with: nil)
      while let view = current, view !== root {
        if let scroll = view as? UIScrollView, scroll.isScrollEnabled {
          let inset = scroll.adjustedContentInset
          if scroll.contentSize.height + inset.top + inset.bottom > scroll.bounds.height + 1 {
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -inset.top),
              animated: !UIAccessibility.isReduceMotionEnabled)
            return
          }
        }
        current = view.superview
      }
    }

    private func findTabs() -> UITabBarController? {
      if let tabBarController { return tabBarController }
      guard let root = view.window?.rootViewController else { return nil }
      return findTabs(from: root)
    }

    private func findTabs(from controller: UIViewController) -> UITabBarController? {
      if let tabs = controller as? UITabBarController, tabs.view.window != nil { return tabs }
      for child in controller.children {
        if let found = findTabs(from: child) { return found }
      }
      if let presented = controller.presentedViewController { return findTabs(from: presented) }
      return nil
    }

    @objc private func longPress(_ gesture: UILongPressGestureRecognizer) {
      guard gesture.state == .began, let tabBar = gesture.view as? UITabBar else { return }
      let point = gesture.location(in: tabBar)
      guard let hit = tabBar.hitTest(point, with: nil) else { return }
      var current: UIView? = hit
      while let view = current, view !== tabBar {
        if isAlertsTab(view) {
          action?()
          return
        }
        current = view.superview
      }
    }

    private func isAlertsTab(_ view: UIView) -> Bool {
      if let label = view.accessibilityLabel, label.localizedCaseInsensitiveContains("Alerts") { return true }
      if let label = view as? UILabel, label.text?.localizedCaseInsensitiveContains("Alerts") == true { return true }
      return view.subviews.contains { isAlertsTab($0) }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
  }
}
