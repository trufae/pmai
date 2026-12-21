import Foundation
import MaiCore

/// Ordered writes per store. A waiting progress snapshot can be replaced
/// while disk I/O is busy. Foreground changes and shutdown are barriers.
actor REPLWorkspaceWriter {
  static let shared = REPLWorkspaceWriter()
  private typealias Write = Task<AgentChatWorkspace, any Error>
  private struct Tail {
    let id: UUID
    let task: Write
    let supervisor: AgentSupervisor?
    var background: Bool
  }
  private var writers: [URL: Tail] = [:]
  private var pending: [UUID: AgentChatWorkspace] = [:]

  func enqueue(_ workspace: AgentChatWorkspace, store: AgentChatStore,
    supervisor: AgentSupervisor? = nil, background: Bool = false
  ) -> Task<AgentChatWorkspace, any Error> {
    let path = store.directoryURL.standardizedFileURL
    let tail = writers[path]
    // Background saves leave the live workspace dirty. Supersede one only
    // when the new snapshot still covers all its edits and deletions.
    if let tail, tail.background, tail.supervisor === supervisor, let old = pending[tail.id],
      !workspace.chats.contains(where: { $0.historyWindow != nil && old.modifiedChatIDs.contains($0.id) }),
      old.modifiedChatIDs.union(old.removedChatIDs).isSubset(
        of: workspace.modifiedChatIDs.union(workspace.removedChatIDs))
    {
      pending[tail.id] = workspace
      writers[path]?.background = background
      return tail.task
    }
    let id = UUID()
    pending[id] = workspace
    let previous = tail?.task
    let task = Task(priority: .utility) {
      if let previous { _ = await previous.result }
      // Taking the snapshot ends the window for replacement.
      let snapshot = pending.removeValue(forKey: id)!
      defer { if writers[path]?.id == id { writers[path] = nil } }
      return try await Self.commit(snapshot, store: store, supervisor: supervisor)
    }
    writers[path] = Tail(id: id, task: task, supervisor: supervisor, background: background)
    return task
  }

  private nonisolated static func commit(_ workspace: AgentChatWorkspace, store: AgentChatStore,
    supervisor: AgentSupervisor?
  ) async throws -> AgentChatWorkspace {
    var snapshot = workspace
    try store.commit(&snapshot)
    if let supervisor {
      for chat in snapshot.chats where workspace.modifiedChatIDs.contains(chat.id) {
        let runs = Set(chat.subagents.compactMap {
          $0.state.isTerminal && $0.historyReference == nil ? $0.runID : nil
        })
        if !runs.isEmpty, let records = try? store.savedTranscripts(id: chat.id, runs: runs) {
          await supervisor.releaseFinishedTranscripts(records)
        }
      }
    }
    return snapshot
  }
}
