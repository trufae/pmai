import MaiACP
import MaiForge
import MaiWorkspaceUI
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

struct ChatPullDiff: View {
  let project: Project
  let number: String
  @Environment(Desk.self) private var desk
  @State private var changes: WorkspaceChanges?
  @State private var ticket: Ticket?
  @State private var question = ReviewPrompt()
  @State private var counts: LineCounts?
  @State private var failure = ""

  var body: some View {
    Group {
      if let changes {
        if changes.files.isEmpty { ContentUnavailableView("No changes", systemImage: "doc") }
        else {
          CodeDiff(changes).reviewReferences(question)
            .diffTitle { PullTitle(number: number, counts: counts) }
        }
      } else if !failure.isEmpty {
        ContentUnavailableView {
          Label("Couldn’t load diff", systemImage: "doc")
        } description: { Text(failure) } actions: {
          Button("Retry") { Task { await load() } }
        }
      } else { Color.clear.syncing(true) }
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if let ticket, let changes, !changes.files.isEmpty {
        let key = ticket.conversationKey(in: project)
        ReviewChatBar(project: project, title: ticket.title, context: key, prompt: question) {
          ticket.reviewReference(url: key, patch: changes.patch)
        }
      }
    }
    .navigationTitle("#\(number)").navigationBarTitleDisplayMode(.inline)
    .task { if changes == nil { await load() } }
  }

  private func load() async {
    failure = ""
    do {
      let item = try await desk.recent.read(.pinnedTicket(.pulls, number), in: project) {
        try await desk.forge(project).pinnedTicket(.pulls, id: number)
      }
      ticket = item
      counts = LineCounts(item)
      changes = try await desk.reviewPatch(item, project: project)
    } catch { if !Task.isCancelled { failure = error.localizedDescription } }
  }
}
