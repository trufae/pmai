import MaiACP
import MaiCoding
import MaiForge
import SwiftUI

extension Ticket {
  func conversationKey(in project: Project) -> String {
    url?.absoluteString ?? "\(project.server)/\(project.repo)/\(board.rawValue)/\(id)"
  }
}

extension Desk {
  func conversations(for item: Ticket, in project: Project) -> [CodingRun] {
    let key = item.conversationKey(in: project)
    return runs.filter {
      $0.record.project == project.id && ($0.record.context == key || $0.record.pullContext == key)
    }
  }

  func conversationStatus(_ run: CodingRun) -> CodingTask.State {
    if run.permission != nil || pending(run).waiting { return .waiting }
    if run.busy || (run.following && run.remoteActive) { return .running }
    if !run.following && activeTicketRuns[run.id] == run.record.updated { return .running }
    return run.record.state
  }
}

struct TicketActivityBadge: View {
  // Context menu previews have a separate host without the app's Desk environment.
  let states: [CodingTask.State]

  var body: some View {
    let waiting = states.count { $0 == .waiting }
    let running = states.count { $0 == .running }
    if waiting > 0 {
      Label(waiting == 1 ? "Needs input" : "\(waiting) need input", systemImage: "hand.raised.fill").foregroundStyle(.orange)
    }
    if running > 0 {
      Label("\(running) active", systemImage: "bubble.left.and.bubble.right.fill").foregroundStyle(.green)
    }
  }
}

struct TicketConversations: View {
  let project: Project
  let item: Ticket
  let use: DraftAction
  @State private var opened: CodingRun?
  @Environment(Desk.self) private var desk

  var body: some View {
    let runs = desk.conversations(for: item, in: project).sorted {
      let a = priority($0), b = priority($1)
      return a == b ? $0.record.updated > $1.record.updated : a < b
    }
    if !runs.isEmpty {
      Section("Conversations (\(runs.count))") {
        DayRows(items: runs, date: { $0.record.updated }) { run in
          Button { opened = run } label: {
            VStack(alignment: .leading, spacing: 5) {
              let preview = String(run.record.prompt.prefix(180))
              Text(verbatim: preview.components(separatedBy: referenceSeparator)[0]).lineLimit(2)
              if run.record.pullContext != nil, let context = run.record.context, context.hasPrefix("commit/") {
                Text(String(context.dropFirst(7).prefix(8))).font(.caption.monospaced()).foregroundStyle(.secondary)
              }
              HStack {
                if priority(run) < 2 { TicketActivityBadge(states: [desk.conversationStatus(run)]) }
                else { Text(desk.conversationStatus(run).rawValue) }
                if let agent = run.record.agent { Text(agent).lineLimit(1) }
                Spacer()
                Text(run.record.updated, style: .time)
              }.font(.caption).foregroundStyle(.secondary)
            }
          }.buttonStyle(.plain)
        }
      }
      .sheet(item: $opened) { run in
        TaskComposer(project: project, title: run.record.title, resumed: run, onResult: use)
      }
    }
  }

  private func priority(_ run: CodingRun) -> Int {
    switch desk.conversationStatus(run) {
    case .waiting: 0
    case .running: 1
    default: 2
    }
  }
}

/// One activity snapshot per visible Inbox, independent of the number of PRs.
struct TicketActivityMonitor: ViewModifier {
  let project: Project
  @Environment(Desk.self) private var desk
  @Environment(\.scenePhase) private var phase

  private var linked: [CodingRun] {
    desk.runs.filter { $0.record.project == project.id && $0.record.context != nil && $0.record.sessionID != nil }
  }

  func body(content: Content) -> some View {
    let watching = phase == .active && desk.tab == .inbox && !project.hostName.isEmpty && !linked.isEmpty
    content.task(id: watching) {
      guard watching else { return }
      while !Task.isCancelled {
        await refresh()
        do { try await Task.sleep(for: .seconds(60)) } catch { return }
      }
    }
  }

  private func refresh() async {
    let candidates = linked.filter { !$0.busy && !$0.following }.map(\.record)
    guard !candidates.isEmpty else { return }
    do {
      let connection = try await desk.host(project).workspace()
      defer { Task { await connection.close() } }
      let context = try await connection.gitContext(includeConversations: true)
      try Task.checkCancellation()
      let sessions = Set((context?.activeAgents ?? []).map { $0.conversationID.lowercased() })
      var active: [UUID: Date] = [:]
      for task in candidates {
        if let id = task.sessionID, sessions.contains(id.lowercased()) { active[task.id] = task.updated }
      }
      if desk.activeTicketRuns != active { desk.activeTicketRuns = active }
    } catch {
      if !Task.isCancelled && !desk.activeTicketRuns.isEmpty { desk.activeTicketRuns = [:] }
    }
  }
}
