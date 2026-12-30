import MaiCoding
import SwiftUI

struct DockedChat: Identifiable {
  let project: Project
  let run: CodingRun
  let onResult: ((String) -> Void)?
  var id: UUID { run.id }
}

extension Desk {
  func minimize(_ chat: DockedChat) {
    guard runs.contains(where: { $0.id == chat.id }) else { return }
    docked.removeAll { $0.id == chat.id }
    docked.insert(chat, at: 0)
  }

  func undock(_ id: UUID) {
    docked.removeAll { $0.id == id }
    if reopened?.id == id { reopened = nil }
  }
}

struct ChatDock: View {
  @Environment(Desk.self) private var desk

  var body: some View {
    if let chat = desk.docked.first {
      HStack(spacing: 0) {
        Button { open(chat) } label: {
          HStack(spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right.fill").foregroundStyle(.tint)
            Text(chat.run.record.title).font(.subheadline.weight(.medium)).lineLimit(1)
            Spacer(minLength: 0)
            if desk.pending(chat.run).waiting || chat.run.permission != nil {
              Label("Needs input", systemImage: "hand.raised.fill").foregroundStyle(.orange)
            } else if !desk.input(for: chat.run).text.isEmpty {
              Label("Draft", systemImage: "pencil").foregroundStyle(.secondary)
            } else {
              RunStatus(state: desk.conversationStatus(chat.run), chat: true)
            }
            Image(systemName: "chevron.up").foregroundStyle(.secondary)
          }
          .font(.caption).lineLimit(1)
          .padding(.leading, 14).frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityHint("Resume conversation")
        if desk.docked.count > 1 {
          Menu {
            ForEach(desk.docked) { other in
              Button { open(other) } label: {
                Text(other.run.record.title)
                Text(other.project.shortTitle)
              }
            }
          } label: {
            Text("\(desk.docked.count)").font(.caption.bold()).frame(width: 44, height: 44)
          }.accessibilityLabel("Minimized conversations")
        }
        Button("Remove from dock", systemImage: "xmark") { desk.undock(chat.id) }
          .labelStyle(.iconOnly).font(.caption.bold()).foregroundStyle(.secondary)
          .frame(width: 44, height: 44).contentShape(Rectangle())
      }
      .frame(maxWidth: 640)
      .floatingSurface()
      .padding(.horizontal, 12).padding(.bottom, 4)
    }
  }

  private func open(_ chat: DockedChat) {
    desk.undock(chat.id)
    desk.reopened = chat
  }
}
