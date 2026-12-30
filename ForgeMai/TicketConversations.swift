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
    return runs.filter { $0.record.project == project.id && $0.record.context == key }
  }

  func conversationStatus(_ run: CodingRun) -> CodingTask.State {
    if run.permission != nil || pending(run).waiting { return .waiting }
    if run.busy || (run.following && run.remoteActive) { return .running }
    return run.record.state
  }
}

struct TicketActivityBadge: View {
  let runs: [CodingRun]
  @Environment(Desk.self) private var desk

  var body: some View {
    let states = runs.map { desk.conversationStatus($0) }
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
  let use: (String) -> Void
  @Environment(Desk.self) private var desk

  var body: some View {
    let runs = desk.conversations(for: item, in: project).sorted {
      let a = priority($0), b = priority($1)
      return a == b ? $0.record.updated > $1.record.updated : a < b
    }
    if !runs.isEmpty {
      Section("pmai conversations") {
        ForEach(runs) { run in
          NavigationLink {
            RunDetail(project: project, run: run, onResult: use)
          } label: {
            VStack(alignment: .leading, spacing: 5) {
              Text(verbatim: String(run.record.prompt.prefix(140))).lineLimit(2)
              HStack {
                if priority(run) < 2 { TicketActivityBadge(runs: [run]) }
                else { Text(desk.conversationStatus(run).rawValue) }
                if let agent = run.record.agent { Text(agent).lineLimit(1) }
                Spacer()
                RelativeTime(date: run.record.updated)
              }.font(.caption).foregroundStyle(.secondary)
            }
          }
        }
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
