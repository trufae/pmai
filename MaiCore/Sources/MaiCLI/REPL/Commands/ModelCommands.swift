import Foundation
import MaiCore
import MaiStandardTools

extension MaiCLI {
  static func handleModelCommand(
    _ argument: String, session: inout REPLSession, runtime: AgentRuntime,
    configuration: inout MaiConfiguration?, configurationPath: String?, terminal: TerminalWriter
  ) async {
    var words = argument.split(whereSeparator: \Character.isWhitespace).map(String.init)
    let chatOnly = words.first == "-chat"
    if chatOnly { words.removeFirst() }
    let selector = chatOnly ? argument.dropFirst("-chat".count).trimmingCharacters(in: .whitespaces) : argument
    if selector.hasPrefix("'") || selector.hasPrefix("\"") {
      do { words = try shellWords(selector) }
      catch {
        await terminal.line("error: \(error.localizedDescription)", to: .standardError)
        return
      }
    }
    guard let first = words.first else {
      let fixed = session.profile.provider.rawValue.isEmpty
        ? "no model selected" : "\(session.profile.provider)::\(session.profile.model)"
      let automatic = (session.profile.autoModelMode ?? .off) != .off
      let selection = automatic ? "auto (fallback: \(fixed))" : fixed
      var plain = ["Chat: \(selection)"]
      var rows = [["Chat", selection, session.profile.agentDefinition.id,
                   session.profile.options.reasoningEffort ?? "default"]]
      for task in AgentTask.allCases {
        let id = configuration?.taskAgents[task]
        let agent = configuration?.agents.first { $0.id == id }
        let options = task.inferenceOptions(configured: agent?.options, caller: session.profile.options)
        let inherited = task == .tool && agent != nil && agent?.options.reasoningEffort == nil
        let effort = (options.reasoningEffort ?? "default") + (inherited ? " (inherited)" : "")
        let detail = agent.map {
          "\($0.id) — \($0.provider)::\($0.model), effort \(effort)"
        }
        plain.append("\(task.rawValue): \(detail ?? "current agent")")
        let title = switch task {
        case .compact: "Compaction"
        case .tool: "Tool decisions"
        case .approval: "Smart approval"
        case .btw: "Side questions"
        case .voiceover: "Voiceover"
        case .voice: "Voice conversation"
        }
        rows.append([
          title,
          agent.map { "\($0.provider)::\($0.model)" } ?? fixed,
          agent?.id ?? "current agent",
          effort,
        ])
      }
      let table = (["| Task | Model | Agent | Effort |", "| --- | --- | --- | --- |"]
        + rows.map { "| " + $0.map(markdownTableCell).joined(separator: " | ") + " |" })
        .joined(separator: "\n")
      await terminal.markdown(
        "## Current models\n\n" + table,
        plainText: plain.joined(separator: "\n"))
      await terminal.markdown(modelHelp)
      return
    }
    guard var draft = configuration, let configurationPath else { return }
    do {
      var chatDefinition: AgentDefinition?
      let message: String
      if !chatOnly, ["-compact", "-tool", "-approval", "-aproval", "-btw", "-voice"].contains(first) {
        guard words.count <= 2 else {
          await terminal.line("Usage: /model \(first) [AGENT|PROVIDER::MODEL|MODEL]")
          return
        }
        let task: AgentTask = switch first {
        case "-compact": .compact
        case "-tool": .tool
        case "-btw": .btw
        case "-voice": .voice
        default: .approval
        }
        try draft.assignTask(
          task, selector: words.count == 2 ? words[1] : nil,
          current: session.profile.agentDefinition)
        message = "\(task.rawValue): \(draft.taskAgents[task] ?? "current agent") (saved)"
      } else {
        guard words.count == 1, !first.hasPrefix("-") else {
          await terminal.markdown(modelHelp)
          return
        }
        var definition = session.profile.agentDefinition
        let automatic = first == AutoModelMode.modelID
        if automatic {
          definition.autoModelMode = .automatic
        } else {
          let selection = try draft.modelSelection(first, currentProvider: definition.provider)
          if selection.provider != definition.provider {
            draft.rememberModel(definition.model, for: definition.provider)
          }
          draft.rememberModel(selection.model, for: selection.provider)
          definition.provider = selection.provider
          definition.model = selection.model
          definition.autoModelMode = nil
        }
        draft.upsertAgent(definition)
        draft.defaultAgent = definition.id
        let model = "\(definition.provider)::\(definition.model)"
        if automatic {
          message = "Model: auto (fallback: \(model)) · /edit auto"
        } else {
          MaiAgentPresets.install(in: &draft, using: definition)
          if !chatOnly {
            for task in AgentTask.allCases {
              try draft.assignTask(
                task, selector: model, current: definition)
            }
          }
          let scope = chatOnly ? "agent \(definition.id)" : "chat and all tasks"
          message = "Model: \(model) (saved for \(scope)) · default for new chats"
        }
        chatDefinition = definition
      }
      try draft.save(to: URL(fileURLWithPath: configurationPath))
      for agent in draft.agents
      where configuration?.agents.first(where: { $0.id == agent.id }) != agent {
        try await runtime.register(agent: agent, replacingExisting: true)
      }
      await runtime.configureTaskAgents(draft.taskAgents)
      configuration = draft
      if let chatDefinition {
        try applyDefinition(chatDefinition, to: &session)
      }
      await terminal.line(message)
    } catch { await terminal.line("error: \(error.localizedDescription)", to: .standardError) }
  }

  // MARK: Effort

  /// `/set effort` shows the reasoning level and guidance of the current
  /// agent. Explicit automatic effort persists like a fixed level. Only
  /// default/clear restores the provider policy (or inheritance on a tool agent).
  static func handleEffortCommand(
    _ argument: String,
    session: inout REPLSession,
    runtime: AgentRuntime,
    configuration: inout MaiConfiguration?,
    configurationPath: String?,
    terminal: TerminalWriter
  ) async {
    let fields = argument.split(maxSplits: 1, whereSeparator: \Character.isWhitespace).map(
      String.init)
    guard let first = fields.first?.lowercased() else {
      await terminal.line(effortDescription(session.profile.options))
      if let detail = toolEffortDescription(profile: session.profile, configuration: configuration) {
        await terminal.line(detail)
      }
      return
    }
    let guidance = fields.count > 1 ? fields[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
    if ["default", "clear"].contains(first) {
      session.profile.options.reasoningEffort = nil
      session.profile.options.reasoningGuidance = nil
    } else if let effort = ReasoningEffort(name: first) {
      session.profile.options.reasoningEffort = effort.rawValue
      session.profile.options.reasoningGuidance = guidance.isEmpty ? nil : guidance
    } else {
      await terminal.line(effortHelp)
      return
    }
    session.touch()
    let summary = effortDescription(session.profile.options)
    let endpoint = configuration?.providers.first { $0.id == session.profile.provider.rawValue }
    let effort =
      session.profile.options.reasoningEffort.flatMap(ReasoningEffort.init(name:))
      ?? .automatic
    if effort == .automatic, session.profile.options.reasoningEffort != nil {
      let provider = await runtime.registeredProvider(session.profile.provider)
      if provider?.descriptor.capabilities.contains(.managedToolLoop) == true
        || session.profile.options.effortModel == "local"
      {
        await terminal.line("Auto effort uses a local estimate without extra model calls.")
      } else {
        let selector = session.profile.options.effortModel ?? "the chat model"
        await terminal.line("Auto effort reuses matching decisions and asks \(selector) when needed. Use /set effort_model local to skip extra calls.")
      }
    } else if let note = effort.limitation(
      model: session.profile.model,
      provider: session.profile.provider.rawValue,
      baseURL: endpoint?.baseURL?.absoluteString ?? "")
    {
      await terminal.line(note)
    }
    guard configuration != nil, configurationPath != nil else {
      await terminal.settingConfirmation("Set \(summary) for this chat.")
      return
    }
    if await persistAgentProfile(
      session: session,
      configuration: &configuration,
      configurationPath: configurationPath,
      runtime: runtime,
      terminal: terminal)
    {
      await terminal.settingConfirmation("Set \(summary) for agent '\(session.profile.agentID)'.")
      if let detail = toolEffortDescription(profile: session.profile, configuration: configuration) {
        await terminal.line(detail)
      }
    }
  }

  private static func toolEffortDescription(profile: SessionProfile, configuration: MaiConfiguration?)
    -> String?
  {
    guard let id = configuration?.taskAgents.tool,
      let agent = configuration?.agents.first(where: { $0.id == id }) else { return nil }
    let options = AgentTask.tool.inferenceOptions(configured: agent.options, caller: profile.options)
    let source = agent.options.reasoningEffort == nil ? "inherited from chat" : "independent"
    return "Tool agent '\(id)': \(effortDescription(options)) (\(source)). /agent effort \(id) LEVEL sets it independently."
  }

  /// `effort = high — Check every edge case.`, or `effort = off`.
  static func effortDescription(_ options: GenerationOptions) -> String {
    let level = options.reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let guidance = options.reasoningGuidance?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    var text = "effort = \(level.isEmpty ? "default" : level)"
    if !guidance.isEmpty { text += " — \(guidance)" }
    return text
  }
}
