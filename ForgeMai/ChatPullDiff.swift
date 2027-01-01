import MaiForge
import SwiftUI

extension Project {
  func pullNumber(for context: String?) -> String? {
    guard !repo.isEmpty, let context, let url = URL(string: context),
      let origin = URL(string: server), url.host?.lowercased() == origin.host?.lowercased(),
      url.port == origin.port, url.scheme == origin.scheme else { return nil }
    let path = url.path.split(separator: "/").map(String.init)
    let owner = repo.split(separator: "/").map(String.init)
    guard path.count > owner.count, path.prefix(owner.count).map({ $0.lowercased() }) == owner.map({ $0.lowercased() }) else {
      return nil
    }
    var parts = path.dropFirst(owner.count)
    if parts.first == "-" { parts = parts.dropFirst() }
    guard let marker = parts.first, ["pull", "pulls", "merge_requests", Board.pulls.rawValue].contains(marker),
      let value = parts.dropFirst().first, let number = Int(value), number > 0 else { return nil }
    return String(number)
  }
}

struct ChatPull: View {
  let project: Project
  let number: String
  let opening: TicketDetail.Opening
  @Environment(Desk.self) private var desk
  @State private var ticket: Ticket?
  @State private var failure = ""

  var body: some View {
    if let ticket {
      TicketDetail(project: project, ticket: ticket, opening: opening, resolved: true) {
        desk.recent.invalidate(project)
      }
    } else if !failure.isEmpty {
      ContentUnavailableView {
        Label("Couldn’t load PR #\(number)", systemImage: "doc")
      } description: { Text(failure) } actions: {
        Button("Retry") { failure = "" }
      }
    } else {
      Color.clear.syncing(true).task {
        do {
          ticket = try await desk.recent.read(.pinnedTicket(.pulls, number), in: project) {
            try await desk.forge(project).pinnedTicket(.pulls, id: number)
          }
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
      }
    }
  }
}
