import MaiACP
import MaiCore
import SwiftUI

enum RemoteWorkspaceAgent: Identifiable {
  case pmai(AgentProcessRecord)
  case openCode(OpenCodeChildSession)

  var id: String {
    switch self {
    case .pmai(let record): record.id.uuidString
    case .openCode(let info): info.id
    }
  }

  var name: String {
    switch self {
    case .pmai(let record): record.displayName
    case .openCode(let info): info.title
    }
  }

  var detail: String? {
    switch self {
    case .pmai(let record): record.task.isEmpty ? record.pid.description : record.task
    case .openCode(let info): info.agent
    }
  }

  var state: AgentProcessState? {
    switch self {
    case .pmai(let record): record.state
    case .openCode(let info): info.state
    }
  }

  var indentation: CGFloat {
    if case .pmai(let record) = self { return CGFloat(max(0, min(record.depth - 1, 4))) * 12 }
    return 0
  }
}

struct RemoteWorkspaceAgentsView: View {
  let chat: RemoteAgentChat
  let isOffline: Bool
  @State private var agents: [RemoteWorkspaceAgent]?
  @State private var error: String?
  @State private var selectedID: String?
  @State private var refreshID = 0

  var body: some View {
    VStack(spacing: 0) {
      Group {
        if isOffline {
          ContentUnavailableView("Host Offline", systemImage: "wifi.slash")
        } else if let selectedID, let selected = agents?.first(where: { $0.id == selectedID }) {
          RemoteWorkspaceAgentTranscript(chat: chat, agent: selected) { self.selectedID = nil }
        } else if !chat.connected && chat.conversation.sessionID != nil {
          if chat.isConnecting {
            ProgressView("Connecting to host…")
          } else {
            ContentUnavailableView {
              Label("Connect to View Subagents", systemImage: "person.2")
            } description: {
              if let error = chat.error { Text(error) }
            } actions: {
              Button("Connect", action: chat.connect)
            }
          }
        } else if let error {
          ContentUnavailableView {
            Label("Could Not Load Subagents", systemImage: "person.2")
          } description: {
            Text(error)
          } actions: {
            Button("Retry") { refreshID += 1 }
          }
        } else if let agents {
          if agents.isEmpty {
            ContentUnavailableView("No Subagents", systemImage: "person.2",
              description: Text("Child agents from this chat will appear here."))
          } else {
            List(agents) { agent in
              Button {
                selectedID = agent.id
              } label: {
                HStack(spacing: 10) {
                  if let state = agent.state {
                    SubagentStateBadge(state: state, waiting: state.isWaiting)
                  } else {
                    Image(systemName: "person").foregroundStyle(.secondary)
                  }
                  VStack(alignment: .leading, spacing: 4) {
                    Text(agent.name).font(.body.weight(.medium)).foregroundStyle(.primary)
                    if let detail = agent.detail, detail != agent.name {
                      Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                  }
                  Spacer()
                  Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                .padding(.leading, agent.indentation)
                .padding(.vertical, 4)
              }
            }
            .listStyle(.plain)
          }
        } else {
          ProgressView("Loading subagents…")
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .refreshable { _ = await refresh() }
    .task(id: Refresh(id: refreshID, offline: isOffline, connected: chat.connected, responding: chat.responding)) {
      guard !isOffline else { return }
      if !chat.connected, chat.conversation.sessionID != nil { chat.connect(); return }
      while await refresh() && (chat.responding || agents?.contains(where: { $0.state?.isTerminal == false }) == true) {
        do { try await Task.sleep(for: .seconds(4)) } catch { return }
      }
    }
  }

  private struct Refresh: Equatable {
    let id: Int
    let offline: Bool
    let connected: Bool
    let responding: Bool
  }

  private func refresh() async -> Bool {
    do {
      let list = try await chat.workspaceAgents()
      try Task.checkCancellation()
      agents = list
      error = nil
      return true
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
      return false
    }
  }
}

private struct RemoteWorkspaceAgentTranscript: View {
  let chat: RemoteAgentChat
  let agent: RemoteWorkspaceAgent
  let onBack: () -> Void
  @State private var messages: [ACPConversationMessage]?
  @State private var error: String?
  @State private var refreshID = 0

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 10) {
        Button("All Subagents", systemImage: "chevron.left", action: onBack)
          .labelStyle(.iconOnly)
        Text(agent.name).font(.subheadline.weight(.semibold))
        Spacer()
        if let state = agent.state { SubagentStateBadge(state: state, waiting: state.isWaiting) }
        Button("Refresh Transcript", systemImage: "arrow.clockwise") { refreshID += 1 }
          .labelStyle(.iconOnly)
      }
      .padding()
      Divider()
      Group {
        if let error {
          ContentUnavailableView("Could Not Load Transcript", systemImage: "text.bubble",
            description: Text(error))
        } else if let messages {
          if messages.isEmpty {
            ContentUnavailableView("No Messages Yet", systemImage: "text.bubble")
          } else {
            ScrollView {
              LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(messages) { message in
                  VStack(alignment: .leading, spacing: 6) {
                    Text(message.toolName ?? message.role.capitalized)
                      .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(message.text).textSelection(.enabled)
                  }
                }
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding()
            }
            .defaultScrollAnchor(.bottom)
          }
        } else {
          ProgressView("Loading transcript…")
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .task(id: refreshID) { await load() }
    .refreshable { await load() }
  }

  private func load() async {
    do {
      let transcript = try await chat.workspaceAgentTranscript(agent)
      try Task.checkCancellation()
      messages = transcript
      error = nil
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
  }
}
