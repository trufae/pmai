import MaiCoding
import SwiftUI

struct DockedChat: Identifiable {
  let project: Project
  let run: CodingRun
  let onResult: DraftAction?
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

extension CodingTask.State {
  var chatStatus: (label: String, color: Color) {
    switch self {
    case .running: ("Running", .green)
    case .waiting: ("Needs input", .orange)
    case .failed: ("Failed", .red)
    case .stopped: ("Stopped", .gray)
    case .interrupted: ("Interrupted", .gray)
    case .done, .draft: ("Inactive", .secondary)
    }
  }
}

private enum DockRequest {
  case open(DockedChat)
  case retry(DockedChat)
}

struct ChatDock: View {
  @Environment(Desk.self) private var desk
  @State private var listing = false
  @State private var request: DockRequest?

  var body: some View {
    if let chat = desk.docked.first {
      HStack(spacing: 0) {
        Button { stack(chat) } label: {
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
        }.buttonStyle(.plain)
          .accessibilityHint(desk.docked.count > 1 ? "Show all conversations" : "Resume conversation")
        if desk.docked.count > 1 {
          Button { listing = true } label: {
            Text("\(desk.docked.count)").font(.caption.bold())
              .frame(width: 44, height: 44).contentShape(Rectangle())
          }.buttonStyle(.plain).accessibilityLabel("All conversations")
        }
        Button("Remove from dock", systemImage: "xmark") { desk.undock(chat.id) }
          .labelStyle(.iconOnly).font(.caption.bold()).foregroundStyle(.secondary)
          .frame(width: 44, height: 44).contentShape(Rectangle())
      }
      .frame(maxWidth: 640)
      .floatingSurface()
      .padding(.horizontal, 12).padding(.bottom, 4)
      .sheet(isPresented: $listing, onDismiss: perform) {
        ChatList {
          request = .open($0)
          listing = false
        } retry: {
          request = .retry($0)
          listing = false
        } done: { listing = false }
      }
    }
  }

  private func stack(_ chat: DockedChat) {
    if desk.docked.count > 1 { listing = true } else { open(chat) }
  }

  private func perform() {
    guard let request else { return }
    self.request = nil
    switch request {
    case .open(let chat): open(chat)
    case .retry(let chat): desk.retryChat = chat
    }
  }

  private func open(_ chat: DockedChat) {
    desk.undock(chat.id)
    desk.reopened = chat
  }
}

private struct ChatList: View {
  @Environment(Desk.self) private var desk
  let open: (DockedChat) -> Void
  let retry: (DockedChat) -> Void
  let done: () -> Void

  var body: some View {
    NavigationStack {
      List {
        ForEach(desk.docked) { chat in
          let status = desk.conversationStatus(chat.run).chatStatus
          Button { open(chat) } label: {
            HStack(spacing: 10) {
              Circle().fill(status.color).frame(width: 10, height: 10)
                .accessibilityHidden(true)
              VStack(alignment: .leading, spacing: 2) {
                Text(chat.run.record.title).font(.subheadline.weight(.medium)).lineLimit(2)
                Text(chat.project.shortTitle).font(.caption).foregroundStyle(.secondary)
              }
              Spacer(minLength: 8)
              Text(status.label).font(.caption.weight(.medium)).foregroundStyle(status.color)
            }
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityValue(status.label)
          .accessibilityHint("Opens conversation. Touch and hold to close or retry.")
          .contextMenu {
            Button("Retry with preview", systemImage: "arrow.clockwise") { retry(chat) }
            Button("Close chat", systemImage: "xmark", role: .destructive) { close(chat) }
          }
        }
      }
      .navigationTitle("Conversations")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { done() } }
      }
    }
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
  }

  private func close(_ chat: DockedChat) {
    if chat.run.busy { chat.run.stop() }
    desk.undock(chat.id)
    if desk.docked.isEmpty { done() }
  }
}
