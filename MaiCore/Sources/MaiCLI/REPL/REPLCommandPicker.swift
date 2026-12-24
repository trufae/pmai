import Foundation
import MaiCore

struct REPLCommandPicker {
  struct Item {
    let value: String
    let label: String
    let editArgument: String?

    init(_ value: String, _ label: String, edit: String? = nil) {
      self.value = value
      self.label = label
      editArgument = edit
    }
  }

  let title: String
  let action: String
  let items: [Item]
  var current: String? = nil

  func argument(for value: String) -> String {
    action.isEmpty ? value : "\(action) \(value)"
  }
}

extension MaiCLI {
  enum SystemPromptPickerAction: String {
    case show, edit, use, del, showCurrent, editCurrent

    static var menu: [Self] { [.showCurrent, .editCurrent, .use, .show, .edit] }
  }

  static func systemPromptActions(
    session: REPLSession, configuration: MaiConfiguration?
  ) -> [(value: SystemPromptPickerAction, label: String)] {
    let name = session.profile.systemPrompt ?? "inline"
    let usage = session.profile.systemPrompt.map {
      " · " + systemPromptUsage($0, configuration: configuration ?? .init())
    } ?? ""
    return SystemPromptPickerAction.menu.map { action in
      let label = switch action {
      case .showCurrent: "View current instructions · \(name)"
      case .editCurrent: "Edit current instructions · \(name)\(usage)"
      case .use: "Assign a saved system prompt…"
      case .show: "View a saved system prompt…"
      case .edit: "Edit a saved system prompt…"
      case .del: "Remove a saved system prompt…"
      }
      return (action, label)
    }
  }

  static func systemPromptPicker(
    _ action: SystemPromptPickerAction, session: REPLSession, configuration: MaiConfiguration?, writable: Bool
  ) -> REPLCommandPicker {
    let config = configuration ?? .init()
    let title = switch action {
    case .use: "Assign a system prompt to \(session.profile.agentID)"
    case .show, .showCurrent: "Select a saved system prompt to view"
    case .edit, .editCurrent: "Select a saved system prompt to edit"
    case .del: "Select a system prompt to remove"
    }
    let items = config.systemPrompts.compactMap { prompt -> REPLCommandPicker.Item? in
      let current = prompt.name == session.profile.systemPrompt
      if action == .del, current || config.prompts?.system[prompt.name] == nil
        || !config.agentsUsingSystemPrompt(prompt.name).isEmpty { return nil }
      let marker = current ? " · current" : ""
      let usage = systemPromptUsage(prompt.name, configuration: config)
      return .init(prompt.name, "\(prompt.name)\(marker) · \(usage) · \(PromptCatalog.summary(of: prompt.text))",
        edit: writable ? "edit \(prompt.name)" : nil)
    }
    return REPLCommandPicker(title: title, action: action.rawValue, items: items,
      current: action == .del ? nil : session.profile.systemPrompt)
  }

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
      return .init(number, "[\(number)] \(pin)\(message.role.rawValue.capitalized) · \(preview)",
        edit: "\(editingChat ? "chat" : "edit") \(number)")
    }
    return REPLCommandPicker(title: title, action: editingChat ? "chat" : action, items: items)
  }

  static func commandArgumentPicker(
    _ name: String, argument: String, session: REPLSession, workspace: AgentChatWorkspace,
    configuration: MaiConfiguration?, runtime: AgentRuntime, services: REPLServices
  ) async -> REPLCommandPicker? {
    guard !argument.contains(where: \.isWhitespace) else { return nil }
    let action = argument.lowercased()
    let writable = services.configurationPath != nil
    switch (name, action) {
    case ("/chat", ""), ("/chat", "use"), ("/chat", "del"), ("/chat", "delete"), ("/chat", "rm"):
      let selecting = action.isEmpty || action == "use"
      let items = workspace.orderedChats.map { chat -> REPLCommandPicker.Item in
        let marker = chat.isArchived ? " · archived" : (chat.isPinned ? " · pinned" : "")
        let title = chat.id == session.id ? session.chat.displayTitle : chat.displayTitle
        return .init(chat.id.uuidString, "\(title) · \(chat.primaryAgent.id)\(marker)")
      }
      return REPLCommandPicker(title: selecting ? "Select a chat" : "Permanently delete a chat",
        action: selecting ? "use" : action, items: items,
        current: selecting ? session.id.uuidString : nil)

    case ("/provider", ""), ("/provider", "use"):
      let configured = Set((configuration?.providers ?? []).map(\.id))
      let items = await runtime.availableProviders().map { provider -> REPLCommandPicker.Item in
        let id = provider.id.rawValue
        return .init(shellQuote(id), provider.displayName == id ? id : "\(id) · \(provider.displayName)",
          edit: writable && configured.contains(id) ? "edit \(id)" : nil)
      }
      return REPLCommandPicker(title: "Select a provider", action: "use", items: items,
        current: shellQuote(session.profile.provider.rawValue))

    case ("/provider", "del"), ("/provider", "delete"), ("/provider", "remove"):
      let items = (configuration?.providers ?? []).filter { $0.id != session.profile.provider.rawValue }
        .map { REPLCommandPicker.Item(shellQuote($0.id), $0.id, edit: writable ? "edit \($0.id)" : nil) }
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
      let items = agents.map {
        REPLCommandPicker.Item($0.id, "\($0.id) · \($0.provider)::\($0.model)",
          edit: writable ? "edit \($0.id)" : nil)
      }
      return REPLCommandPicker(title: title, action: selecting ? "use" : action, items: items,
        current: selecting ? session.profile.agentID : nil)

    case ("/prompt", "use"), ("/prompt", "select"), ("/prompt", "del"):
      return systemPromptPicker(action == "del" ? .del : .use, session: session,
        configuration: configuration, writable: writable)

    case ("/prompts", ""), ("/prompts", "show"), ("/prompts", "send"):
      let config = configuration ?? .init()
      let items = messagePrompts(config).map { prompt -> REPLCommandPicker.Item in
        let name = action == "show" ? prompt.name : shellQuote(prompt.name)
        let source = config.prompts?.user[prompt.name] == nil ? "built-in" : "saved"
        return .init(name, "\(prompt.name) · \(source) · \(PromptCatalog.summary(of: prompt.text))",
          edit: writable ? "edit \(prompt.name)" : nil)
      }
      return REPLCommandPicker(
        title: action == "show" ? "Select a user prompt to show" : "Select a user prompt to prepare",
        action: action == "show" ? "show" : "send", items: items)

    case ("/prompts", "edit"), ("/prompts", "del"), ("/edit", "user"), ("/edit", "userprompt"):
      let config = configuration ?? .init()
      let names = action == "del" ? config.userPrompts.map(\.name) : editableUserPromptNames(config)
      let title = action == "del" ? "Select a user prompt to remove" : "Select a user prompt to edit"
      let items = names.map { name in
        REPLCommandPicker.Item(name, name, edit: writable
          ? "\(action == "del" ? "edit" : action) \(name)" : nil)
      }
      return REPLCommandPicker(title: title, action: action, items: items)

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
        return .init(mutation ? shellQuote(skill.name) : skill.name, "\(skill.name) · \(skill.description)",
          edit: "\(name == "/edit" ? action : "edit") \(shellQuote(skill.name))")
      }
      return REPLCommandPicker(title: title, action: action, items: items)

    case ("/mcp", "enable"), ("/mcp", "disable"), ("/mcp", "del"):
      let servers = (configuration?.mcpServers ?? []).filter { action != "disable" || $0.enabled }
      let title = "Select an MCP server to \(action == "del" ? "remove" : action)"
      let items = servers.map { REPLCommandPicker.Item($0.id, "\($0.id)\($0.enabled ? "" : " · disabled")") }
      return REPLCommandPicker(title: title, action: action, items: items)

    case ("/jobs", _), ("/job", _), ("/agent", _), ("/agents", _):
      guard ["log", "pause", "resume"].contains(action) else { return nil }
      let control = AgentProcessAction(rawValue: action)
      let items = await runtime.supervisor.processes().filter { job in
        guard let control else { return !job.isArchived }
        return job.depth > 0 && control.isAvailable(for: job)
      }.map { job in
        let label = "\(job.pid) \(job.displayName) · \(job.state.shortLabel)"
        let task = control != nil && !job.task.isEmpty ? " · \(job.task)" : ""
        return REPLCommandPicker.Item(String(job.pid.rawValue), label + task)
      }
      let title = control == nil ? "Select a job transcript" : "Select a subagent to \(action)"
      return REPLCommandPicker(title: title, action: action, items: items)

    default: return nil
    }
  }
}
