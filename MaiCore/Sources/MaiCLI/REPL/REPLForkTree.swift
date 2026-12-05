import Foundation
import MaiCore

struct REPLForkTree {
  struct Entry: Sendable {
    let id: UUID
    let fork: AgentChatFork?
    let title: String
    let cwd: String
    let createdAt: Date
  }

  static func savedEntries(home: AgentHome, rootID: UUID, excluding projectID: UUID) throws -> [Entry] {
    try home.loadProjectIndex().projects.filter { $0.id != projectID }.flatMap { project in
      try home.chatStore(for: project).loadSummaries().compactMap { chat in
        guard chat.id == rootID || chat.fork?.rootID == rootID else { return nil }
        return Entry(id: chat.id, fork: chat.fork, title: chat.displayTitle,
          cwd: project.workingDirectory, createdAt: chat.createdAt)
      }
    }
  }

  static func render(_ entries: [Entry], selected: UUID, root: UUID, cwd: String) -> String {
    let entries = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    guard entries.count > 1 || selected != root else { return "No conversation forks yet. Use /fork." }
    let children = Dictionary(grouping: entries.values.compactMap { entry in
      entry.fork.map { (parent: $0.parentID, entry: entry) }
    }, by: \.parent)
    var lines: [String] = []
    var visited = Set<UUID>()
    func plain(_ text: String) -> String {
      text.components(separatedBy: .controlCharacters).joined(separator: " ")
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    func append(_ id: UUID, indent: String, edge: String) {
      guard visited.insert(id).inserted else { return }
      let label: String
      if let entry = entries[id] {
        let location = entry.cwd == cwd ? "" : " · " + plain(entry.cwd)
        label = plain(entry.title) + location
      } else {
        label = "Unavailable parent"
      }
      lines.append(indent + edge + (id == selected ? "› " : "") + label)
      let nested = (children[id] ?? []).map(\.entry).sorted {
        ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString)
      }
      let childIndent = indent + (edge == "├─ " ? "│  " : edge.isEmpty ? "" : "   ")
      for (index, child) in nested.enumerated() {
        append(child.id, indent: childIndent, edge: index == nested.count - 1 ? "└─ " : "├─ ")
      }
    }
    append(root, indent: "", edge: "")
    for parent in children.keys.sorted(by: { $0.uuidString < $1.uuidString }) where entries[parent] == nil {
      append(parent, indent: "", edge: "")
    }
    return lines.joined(separator: "\n")
  }
}
