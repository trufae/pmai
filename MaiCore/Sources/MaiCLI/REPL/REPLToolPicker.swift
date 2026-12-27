import MaiCore

enum REPLToolPicker {
  case skills([AgentSkill])
  case groups
  case servers
  case members(ToolGroupDefinition)

  struct Row {
    let label: String
    let edit: String?
    var group: ToolGroupDefinition? = nil
  }

  var toggle: TerminalListPicker.Toggle {
    switch self {
    case .servers: .server
    case .groups: .group
    case .skills, .members: .item
    }
  }

  func title(agent: String) -> String {
    switch self {
    case .servers: "MCP servers · global"
    case .groups: "Tool groups for \(agent)"
    case .skills: "Skills for \(agent)"
    case .members(let group): "\(group.catalogID) · \(agent)"
    }
  }

  func rows(
    agent: AgentDefinition, groups: [ToolGroupDefinition], usage: AgentToolUsage,
    tools: [ToolDefinition], servers: [ConfiguredMCPServer]
  ) -> [Row] {
    let modes = agent.toolModes(in: groups, usage: usage)
    func member(_ tool: String, _ name: String, _ description: String) -> Row {
      let mode = modes[tool] ?? .disabled
      let mark = mode == .disabled ? "[ ]" : "[x]"
      let action = mode == .disabled ? "enable" : "disable"
      return Row(label: "\(mark) \(name) · \(mode.rawValue) · \(description)", edit: "\(action) tool:\(tool)")
    }

    switch self {
    case .skills(let skills):
      return skills.map { member($0.toolName, $0.name, $0.description) }
    case .members(let group):
      let descriptions = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0.description) })
      return group.toolNames.sorted().map { member($0, $0, descriptions[$0] ?? "") }
    case .groups:
      return groups.filter { !$0.toolNames.isEmpty }.map { group in
        let summary = AgentToolModeSummary(names: group.toolNames, modes: modes)
        let policy = agent.toolPolicy.groupMode(for: group)
          ?? (group.sourceID == "mcp" ? agent.toolPolicy.groups["mcp"] : nil)
        let enabled = policy.map { $0 != .disabled } ?? (group.sourceID == "mcp"
          || agent.toolGroupNames.contains(group.id) || agent.toolGroupNames.contains(group.catalogID))
        let status = enabled ? "on" : "off"
        let action = enabled ? "disable" : "enable"
        let label = "\(group.catalogID) · default \(status) · \(summary.enabled)/\(summary.total) enabled · \(group.displayName)"
        return Row(label: label, edit: "\(action) group:\(group.catalogID)", group: group)
      }
    case .servers:
      // Disconnected servers have no runtime group. Keep them selectable so
      // the user can reconnect without leaving the dialog.
      let connected = groups.filter { $0.sourceID == "mcp" }
      let configured = Set(servers.map(\.id))
      let ids = servers.map(\.id) + connected.map(\.id).filter { !configured.contains($0) }
      return ids.map { id in
        let server = servers.first { $0.id == id }
        let group = connected.first { $0.id == id }
        let state: String
        if let group {
          let summary = AgentToolModeSummary(names: group.toolNames, modes: modes)
          state = "connected · \(summary.enabled)/\(summary.total) tools enabled"
        } else {
          state = server?.enabled == true ? "not connected" : "disabled"
        }
        let edit = server.map { ($0.enabled ? "disable " : "enable ") + id }
        return Row(label: "\(id) · \(state)", edit: edit, group: group)
      }
    }
  }
}
