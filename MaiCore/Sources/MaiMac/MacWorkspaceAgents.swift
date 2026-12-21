import MaiCore
import SwiftUI

struct MacWorkspaceAgents: View {
  @Bindable var conversation: MacConversation
  @State private var draft = ""

  var body: some View {
    if conversation.canManageAgents {
      VStack(spacing: 0) {
        VStack(alignment: .leading, spacing: 8) {
          TextField("Describe a task…", text: $draft, axis: .vertical)
            .textFieldStyle(.roundedBorder).lineLimit(2...5)
          Button("Launch Subagent", systemImage: "person.badge.plus") {
            conversation.launchAgent(draft)
            draft = ""
          }
          .disabled(conversation.busy || !conversation.connected
            || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(12)
        Divider()
        if conversation.agents.isEmpty {
          ContentUnavailableView("No Subagents", systemImage: "person.2",
            description: Text("Subagents launched for this chat appear here."))
        } else {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
              ForEach(conversation.agents) { agent in
                DisclosureGroup {
                  ForEach(Array(agent.messages.enumerated()), id: \.offset) { _, message in
                    VStack(alignment: .leading, spacing: 4) {
                      Text(message.role.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
                      MacMarkdown(text: message.text, role: message.role.rawValue)
                    }
                    .padding(.vertical, 5)
                  }
                  if let failure = agent.failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
                  if !agent.state.isTerminal {
                    Button("Stop Subagent", role: .destructive) { conversation.stopAgent(agent.pid) }
                      .disabled(!conversation.connected)
                  }
                } label: {
                  VStack(alignment: .leading, spacing: 3) {
                    Text(agent.task.isEmpty ? agent.displayName : agent.task).lineLimit(2)
                    Text(agent.state.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
                  }
                }
                Divider()
              }
            }
            .padding(12)
          }
        }
      }
      .frame(maxHeight: .infinity, alignment: .top)
      .task(id: conversation.connected) {
        guard conversation.connected else { return }
        while !Task.isCancelled {
          await conversation.refreshAgents()
          do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
      }
    } else {
      ContentUnavailableView(conversation.busy ? "Connecting to Chat…" : "Subagents Unavailable",
        systemImage: "person.2",
        description: Text("Subagent controls require a connected chat on a compatible pmai host."))
    }
  }
}
