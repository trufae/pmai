import Foundation
import MaiCore

struct REPLCommandPicker {
  typealias Item = (value: String, label: String)

  let title: String
  let action: String
  let items: [Item]
  var current: String? = nil

  func argument(for value: String) -> String {
    action.isEmpty ? value : "\(action) \(value)"
  }
}

extension MaiCLI {
  static func messagePicker(
    _ argument: String, messages: [AgentMessage], editingChat: Bool = false
  ) -> REPLCommandPicker? {
    guard !argument.contains(where: \.isWhitespace) else { return nil }
    let action = argument.lowercased()
    let title: String
    switch action {
    case "edit": title = "Select a message to edit"
    case "del", "delete", "rm": title = "Select a message to delete"
    case "trim": title = "Select the last message to keep"
    case "unpin": title = "Select a message to unpin"
    default: return nil
    }
    let items = messages.enumerated().reversed().compactMap { index, message -> REPLCommandPicker.Item? in
      guard action != "unpin" || message.isPinned else { return nil }
      let number = String(index + 1)
      let pin = message.isPinned ? "📌 " : ""
      let preview = messagePreview(message)
      return (number, "[\(number)] \(pin)\(message.role.rawValue.capitalized) · \(preview)")
    }
    return REPLCommandPicker(title: title, action: editingChat ? "chat" : action, items: items)
  }

  static func commandArgumentPicker(
    _ name: String, argument: String, session: REPLSession, workspace: AgentChatWorkspace,
    configuration: MaiConfiguration?, runtime: AgentRuntime, services: REPLServices
  ) async -> REPLCommandPicker? {
    guard !argument.contains(where: \.isWhitespace) else { return nil }
    let action = argument.lowercased()
    switch (name, action) {
    case ("/chat", ""), ("/chat", "use"), ("/chat", "del"), ("/chat", "delete"), ("/chat", "rm"):
      let selecting = action.isEmpty || action == "use"
      let items = workspace.orderedChats.map { chat in
        let marker = chat.isArchived ? " · archived" : (chat.isPinned ? " · pinned" : "")
        let title = chat.id == session.id ? session.chat.displayTitle : chat.displayTitle
        return (chat.id.uuidString, "\(title) · \(chat.primaryAgent.id)\(marker)")
      }
      return REPLCommandPicker(title: selecting ? "Select a chat" : "Permanently delete a chat",
        action: selecting ? "use" : action, items: items,
        current: selecting ? session.id.uuidString : nil)

    case ("/provider", ""), ("/provider", "use"):
      let items = await runtime.availableProviders().map { provider in
        let id = provider.id.rawValue
        return (shellQuote(id), provider.displayName == id ? id : "\(id) · \(provider.displayName)")
      }
      return REPLCommandPicker(title: "Select a provider", action: "use", items: items,
        current: shellQuote(session.profile.provider.rawValue))

    case ("/provider", "del"), ("/provider", "delete"), ("/provider", "remove"):
      let items = (configuration?.providers ?? []).filter { $0.id != session.profile.provider.rawValue }
        .map { (shellQuote($0.id), $0.id) }
      return REPLCommandPicker(title: "Select a provider to remove", action: action, items: items)

    case ("/agent", ""), ("/agent", "use"), ("/agents", "use"),
      ("/agent", "default"), ("/agents", "default"), ("/agent", "describe"), ("/agents", "describe"),
      ("/agent", "enable"), ("/agents", "enable"), ("/agent", "disable"), ("/agents", "disable"),
      ("/agent", "del"), ("/agents", "del"):
      let selecting = action.isEmpty || action == "use"
      let agents = (configuration?.agents ?? []).filter { agent in
        switch action {
        case "", "use", "default", "disable": agent.isEnabled
        case "enable": !agent.isEnabled
        case "del": agent.id != session.profile.agentID
        default: true
        }
      }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
      let title = selecting ? "Select a primary agent · switching can clear this chat"
        : action == "del" ? "Select an agent to remove" : "Select an agent to \(action)"
      let items = agents.map { ($0.id, "\($0.id) · \($0.provider)::\($0.model)") }
      return REPLCommandPicker(title: title, action: selecting ? "use" : action, items: items,
        current: selecting ? session.profile.agentID : nil)

    case ("/prompt", "use"), ("/prompt", "select"), ("/prompt", "del"):
      let config = configuration ?? .init()
      let names = config.systemPrompts.map(\.name).filter { name in
        action != "del" || (config.prompts?.system[name] != nil && config.agentsUsingSystemPrompt(name).isEmpty)
      }
      let title = action == "del" ? "Select a system prompt to remove" : "Select a system prompt"
      return REPLCommandPicker(title: title, action: action, items: names.map { ($0, $0) },
        current: action == "del" ? nil : session.profile.systemPrompt)

    case ("/prompts", "show"):
      let config = configuration ?? .init()
      let catalog = config.promptCatalog(skills: services.skills.catalog.skills)
      var seen: Set<String> = []
      let items = catalog.entries.compactMap { entry -> REPLCommandPicker.Item? in
        guard seen.insert(PromptSlashCommand.normalized(entry.commandName)).inserted else { return nil }
        return (entry.commandName, "\(entry.name) · \(entry.kind.label)")
      }
      return REPLCommandPicker(title: "Select a prompt to show", action: action, items: items)

    case ("/prompts", "edit"), ("/prompts", "del"), ("/edit", "user"), ("/edit", "userprompt"):
      let config = configuration ?? .init()
      let names = action == "del" ? config.userPrompts.map(\.name) : editableUserPromptNames(config)
      let title = action == "del" ? "Select a user prompt to remove" : "Select a user prompt to edit"
      return REPLCommandPicker(title: title, action: action, items: names.map { ($0, $0) })

    case ("/skills", "show"), ("/skills", "cat"), ("/skills", "edit"), ("/skills", "del"),
      ("/skills", "enable"), ("/skills", "disable"), ("/skills", "prompt"),
      ("/edit", "skill"), ("/edit", "skills"):
      let title = switch action {
      case "del": "Select a skill to delete"
      case "cat": "Select a skill to show"
      case "prompt": "Select a skill to run"
      case "skill", "skills": "Select a skill to edit"
      default: "Select a skill to \(action)"
      }
      let items = services.skills.catalog.skills.compactMap { skill -> REPLCommandPicker.Item? in
        if ["enable", "disable"].contains(action), !skill.isModelInvocable { return nil }
        if action == "prompt", !isSkillEnabled(skill, profile: session.profile) { return nil }
        let mutation = name == "/edit" || ["edit", "del"].contains(action)
        return (mutation ? shellQuote(skill.name) : skill.name, "\(skill.name) · \(skill.description)")
      }
      return REPLCommandPicker(title: title, action: action, items: items)

    case ("/mcp", "enable"), ("/mcp", "disable"), ("/mcp", "del"):
      let servers = (configuration?.mcpServers ?? []).filter { action != "disable" || $0.enabled }
      let title = "Select an MCP server to \(action == "del" ? "remove" : action)"
      let items = servers.map { ($0.id, "\($0.id)\($0.enabled ? "" : " · disabled")") }
      return REPLCommandPicker(title: title, action: action, items: items)

    case ("/theme", "use"):
      let names = TerminalTheme.names(directory: services.themesDirectory, color: configuration?.ui.color ?? .dark)
      return REPLCommandPicker(title: "Select a theme", action: action, items: names.map { ($0, $0) })

    case ("/jobs", "log"), ("/job", "log"), ("/agent", "log"), ("/agents", "log"):
      let items = await runtime.supervisor.processes().filter { !$0.isArchived }.map { job in
        (String(job.pid.rawValue), "#\(job.pid.rawValue) \(job.displayName) · \(job.state.shortLabel)")
      }
      return REPLCommandPicker(title: "Select a job transcript", action: action, items: items)

    default: return nil
    }
  }
}
