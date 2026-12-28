import Foundation
import MaiCore

#if canImport(Android)
  import Android
#elseif canImport(Musl)
  import Musl
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

extension MaiCLI {
  static func messagePrompts(_ configuration: MaiConfiguration) -> [UserPrompt] {
    let saved = configuration.userPrompts
    let commands = Set(saved.map { PromptSlashCommand.normalized($0.commandName) })
    return saved + UserPrompt.builtins.filter {
      !commands.contains(PromptSlashCommand.normalized($0.commandName))
    }
  }

  private static func messagePrompt(named name: String, in configuration: MaiConfiguration) -> UserPrompt? {
    let prompts = messagePrompts(configuration)
    if let resolved = PromptCatalog.resolvedName(name, among: prompts.map(\.name)) {
      return prompts.first { $0.name == resolved }
    }
    let command = PromptSlashCommand.normalized(name)
    let matches = prompts.filter { PromptSlashCommand.normalized($0.commandName) == command }
    return matches.count == 1 ? matches.first : nil
  }

  static func resolvedSystemPromptName(
    _ requested: String,
    configuration: MaiConfiguration?
  ) -> String? {
    (configuration ?? .init()).systemPrompt(named: requested)?.name
  }

  /// The catalog used by the legacy `$NAME` shortcut.
  private static func showPromptShortcuts(
    session: REPLSession,
    configuration: MaiConfiguration?,
    skills: AgentSkillCatalog,
    terminal: TerminalWriter
  ) async {
    let catalog =
      configuration?.promptCatalog(skills: skills.skills) ?? PromptCatalog(skills: skills.skills)
    let width = max(10, catalog.entries.map { $0.commandName.count }.max() ?? 0)
    func row(_ marker: String, _ name: String, _ detail: String, color: TerminalThemeStyle) async
      -> String
    {
      let label = "\(marker) \(name.padding(toLength: width, withPad: " ", startingAt: 0))"
      return await terminal.paint(label, role: color) + "  \(detail)"
    }
    var lines = [
      await terminal.paint(
        "System prompts — an agent's instructions (/prompt manages them; $NAME switches this agent to one):",
        role: .infoForeground, bold: true)
    ]
    let system = catalog.entries(of: .system)
    for entry in system {
      let selected = session.profile.systemPrompt == entry.name ? "*" : " "
      let agents = configuration?.agentsUsingSystemPrompt(entry.name) ?? []
      lines.append(
        await row(
          selected, entry.commandName,
          agents.isEmpty ? "unused" : "agents: \(agents.joined(separator: ", "))",
          color: .infoForeground))
    }
    if system.isEmpty { lines.append("  None; /prompt add NAME TEXT creates one.") }
    lines.append("")
    lines.append(
      await terminal.paint(
        "Skills — /skills; $NAME sends one when its tool is enabled for this agent:",
        role: .toolCallForeground, bold: true))
    let skillEntries = catalog.entries(of: .skill)
    for entry in skillEntries {
      lines.append(await row(" ", entry.commandName, entry.summary, color: .toolCallForeground))
    }
    if skillEntries.isEmpty { lines.append("  None found; /skills path lists the folders read.") }
    let templates: [(String, String?)] = [
      ("compact", configuration?.prompts?.compact),
      ("smart", configuration?.prompts?.smart),
      ("effort", configuration?.prompts?.effort),
      ("recap", configuration?.prompts?.recap),
      ("delegation", configuration?.prompts?.delegation),
      ("worker", configuration?.prompts?.worker),
      ("memory", configuration?.prompts?.memory),
    ]
    lines.append("")
    lines.append(
      await terminal.paint(
        "Templates — not sent by name; /edit compact, /edit smart, /edit effortprompt, /edit prompt recap, /edit delegation, /edit worker, /edit memory-prompt:",
        role: .thinkingForeground, bold: true))
    for (name, text) in templates {
      let custom = text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
      lines.append(await row(" ", name, custom ? "custom" : "built-in", color: .thinkingForeground))
    }
    let user = catalog.entries(of: .user)
    let userCommands = Set(user.map { PromptSlashCommand.normalized($0.commandName) })
    lines.append("")
    lines.append(
      await terminal.paint(
        "Builtin prompts — MaiCore's; a user prompt of the same name replaces one:",
        role: .successForeground, bold: true))
    for entry in catalog.entries(of: .builtin) {
      let replaced = userCommands.contains(PromptSlashCommand.normalized(entry.commandName))
      lines.append(
        await row(
          " ", entry.commandName, replaced ? "replaced by the user prompt below" : entry.summary,
          color: .successForeground))
    }
    lines.append("")
    lines.append(
      await terminal.paint(
        "User prompts — messages sent by name (prompts.user; /prompt user add NAME TEXT, /edit user NAME):",
        role: .promptForeground, bold: true))
    for entry in user {
      lines.append(await row(" ", entry.commandName, entry.summary, color: .promptForeground))
    }
    if user.isEmpty { lines.append("  None yet.") }
    lines.append("")
    lines.append(
      "$NAME [TEXT] runs a shortcut. Use /prompt user send NAME [TEXT] for a user prompt, /prompt use NAME for a system prompt, or /skills prompt NAME [TEXT] for a skill."
    )
    await terminal.line(lines.joined(separator: "\n"))
  }

  /// What the REPL loop does after `/prompt user`: nothing more, send a
  /// message, or switch the agent to a system prompt and then send one.
  enum PromptsCommandOutcome {
    case handled
    case send(String, title: String)
    case selectSystemPrompt(String, then: String?)
  }

  static func handlePromptsCommand(
    _ argument: String,
    session: REPLSession,
    configuration: inout MaiConfiguration?,
    configurationPath: String?,
    skills: AgentSkillCatalog,
    terminal: TerminalWriter,
    shortcut: Bool = false
  ) async -> PromptsCommandOutcome {
    let fields = argument.split(maxSplits: 1, whereSeparator: \Character.isWhitespace).map(
      String.init)
    let action = fields.first ?? ""
    let rest = fields.count > 1 ? fields[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
    let catalog =
      configuration?.promptCatalog(skills: skills.skills) ?? PromptCatalog(skills: skills.skills)
    if shortcut, !action.isEmpty {
      return await runPromptShortcut(action, arguments: rest, catalog: catalog, session: session, terminal: terminal)
    }

    switch action.lowercased() {
    case "", "list":
      let config = configuration ?? .init()
      var lines = ["User prompts"]
      for prompt in messagePrompts(config) {
        let source = config.prompts?.user[prompt.name] == nil ? "built-in" : "saved"
        lines.append("  \(prompt.name) · \(source) · \(PromptCatalog.summary(of: prompt.text))")
      }
      lines.append("Use /prompt user send NAME [TEXT], /prompt user show NAME, or /prompt user edit NAME.")
      await terminal.line(lines.joined(separator: "\n"))

    case "catalog":
      await showPromptShortcuts(
        session: session, configuration: configuration, skills: skills, terminal: terminal)

    case "help":
      await terminal.line(promptHelp)

    case "show":
      guard !rest.isEmpty else {
        await terminal.line("Usage: /prompt user show NAME")
        return .handled
      }
      guard let prompt = messagePrompt(named: rest, in: configuration ?? .init()) else {
        await terminal.line("Unknown or ambiguous user prompt '\(rest)'. See /prompt user list.")
        return .handled
      }
      await terminal.line("User prompt '\(prompt.name)'")
      await terminal.line(prompt.text.isEmpty ? "(empty)" : prompt.text)

    case "send":
      let fields: [String]
      do {
        fields = try shellWords(rest, remainderAfter: 1)
      } catch {
        await terminal.line("error: \(error.localizedDescription)", to: .standardError)
        return .handled
      }
      guard let name = fields.first else {
        await terminal.line("Usage: /prompt user send NAME [TEXT]")
        return .handled
      }
      guard let prompt = messagePrompt(named: name, in: configuration ?? .init()) else {
        await terminal.line("Unknown or ambiguous user prompt '\(name)'. See /prompt user list.")
        return .handled
      }
      let arguments = fields.count == 2 ? fields[1] : ""
      return .send(prompt.message(arguments: arguments), title: "\(prompt.name) \(arguments)")

    case "add", "set", "new", "create":
      let parts = rest.split(maxSplits: 1, whereSeparator: \Character.isWhitespace).map(String.init)
      guard parts.count == 2 else {
        await terminal.line("Usage: /prompt user \(action) NAME TEXT")
        return .handled
      }
      await storeUserPrompt(
        named: parts[0],
        text: parts[1].trimmingCharacters(in: .whitespacesAndNewlines),
        configuration: &configuration,
        configurationPath: configurationPath,
        terminal: terminal)

    case "edit":
      guard !rest.isEmpty else {
        await terminal.line("Usage: /prompt user edit NAME   (/edit user NAME is the same)")
        return .handled
      }
      await editUserPrompt(
        named: rest,
        configuration: &configuration,
        configurationPath: configurationPath,
        terminal: terminal)

    case "del":
      guard !rest.isEmpty else {
        await terminal.line("Usage: /prompt user del NAME")
        return .handled
      }
      guard var draft = configuration, let configurationPath else {
        await terminal.line("error: No writable configuration is active.", to: .standardError)
        return .handled
      }
      guard let name = draft.userPromptName(matching: rest) else {
        let hint =
          catalog.entry(named: rest).map {
            switch $0.kind {
            case .system: " '\(rest)' is a system prompt: /prompt del drops one."
            case .builtin:
              " '\(rest)' is a builtin prompt, which stays; a user prompt of that name replaces it."
            case .skill: " '\(rest)' is a skill: /skills del NAME deletes it."
            case .user: ""
            }
          } ?? ""
        await terminal.line("Unknown user prompt '\(rest)'. /prompt user lists them.\(hint)")
        return .handled
      }
      draft.removeUserPrompt(name)
      do {
        try draft.save(to: URL(fileURLWithPath: configurationPath))
        configuration = draft
        let command = PromptSlashCommand.commandName(for: name)
        let uncovered = UserPrompt.builtins.contains {
          PromptSlashCommand.normalized($0.commandName) == PromptSlashCommand.normalized(command)
        }
        await terminal.line(
          "Removed user prompt '\(name)'."
            + (uncovered ? " The builtin prompt of that name is back." : ""))
      } catch {
        await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      }

    default:
      return await runPromptShortcut(action, arguments: rest, catalog: catalog, session: session, terminal: terminal)
    }
    return .handled
  }

  private static func runPromptShortcut(
    _ name: String, arguments: String, catalog: PromptCatalog, session: REPLSession, terminal: TerminalWriter
  ) async -> PromptsCommandOutcome {
    guard let entry = catalog.entry(named: name) else {
      await terminal.line(
        "Unknown shortcut '\(name)'. See /prompt user catalog. To send a literal leading $, use <<EOF.")
      return .handled
    }
    switch entry.kind {
    case .system:
      return .selectSystemPrompt(entry.name, then: arguments.isEmpty ? nil : arguments)
    case .skill:
      guard let skill = entry.skill, isSkillEnabled(skill, profile: session.profile) else {
        await terminal.line(
          "Skill '\(entry.name)' has no enabled tool for this agent. /skills lists availability.")
        return .handled
      }
      return .send(skill.prompt(arguments: arguments), title: "\(entry.name) \(arguments)")
    case .user, .builtin:
      return .send(entry.message(arguments: arguments) ?? arguments, title: "\(entry.name) \(arguments)")
    }
  }

  @discardableResult

  private static func storeUserPrompt(
    named name: String,
    text: String,
    configuration: inout MaiConfiguration?,
    configurationPath: String?,
    terminal: TerminalWriter
  ) async -> Bool {
    guard var draft = configuration, let configurationPath else {
      await terminal.line("error: No writable configuration is active.", to: .standardError)
      return false
    }
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else {
      await terminal.line("A user prompt needs a name.")
      return false
    }
    let created = draft.setUserPrompt(trimmedName, text: text)
    do {
      try draft.save(to: URL(fileURLWithPath: configurationPath))
      configuration = draft
      let command = PromptSlashCommand.commandName(for: trimmedName)
      let replaces = UserPrompt.builtins.contains {
        PromptSlashCommand.normalized($0.commandName) == PromptSlashCommand.normalized(command)
      }
      await terminal.line(
        "\(created ? "Created" : "Saved") user prompt '\(trimmedName)': $\(command) [TEXT] sends it"
          + (replaces ? " instead of the builtin prompt of that name." : "."))
      return true
    } catch {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      return false
    }
  }

  /// Opens a user prompt in the editor; a new one named like a builtin
  /// prompt starts from the builtin's text, which is how one is adjusted.
  static func editUserPrompt(
    named requested: String,
    configuration: inout MaiConfiguration?,
    configurationPath: String?,
    terminal: TerminalWriter
  ) async {
    guard configuration != nil, configurationPath != nil else {
      await terminal.line("error: No writable configuration is active.", to: .standardError)
      return
    }
    let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      await terminal.line("Usage: /edit user NAME")
      return
    }
    let name = configuration?.userPromptName(matching: trimmed) ?? trimmed
    let command = PromptSlashCommand.normalized(PromptSlashCommand.commandName(for: name))
    let previous =
      configuration?.prompts?.user[name]
      ?? UserPrompt.builtins.first { PromptSlashCommand.normalized($0.commandName) == command }?
      .text ?? ""
    guard
      let edited = await editTemporaryText(previous, suffix: "user-prompt.md", terminal: terminal)
    else { return }
    await storeUserPrompt(
      named: name,
      text: edited.trimmingCharacters(in: .whitespacesAndNewlines),
      configuration: &configuration,
      configurationPath: configurationPath,
      terminal: terminal)
  }

  /// `/prompt` in full: named system prompts are created, edited, dropped,
  /// and pointed at from one line each; the bare name still selects one for
  /// the current agent.
  static func handlePromptCommand(
    _ argument: String,
    session: inout REPLSession,
    runtime: AgentRuntime,
    configuration: inout MaiConfiguration?,
    configurationPath: String?,
    terminal: TerminalWriter
  ) async {
    let fields = argument.split(maxSplits: 1, whereSeparator: \Character.isWhitespace).map(
      String.init)
    let action = fields.first?.lowercased() ?? ""
    let rest = fields.count > 1 ? fields[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""

    switch action {
    case "" where rest.isEmpty, "show" where rest.isEmpty:
      let name = session.profile.systemPrompt ?? "inline"
      await terminal.line("System prompt for agent '\(session.profile.agentID)': \(name)")
      await terminal.line(
        session.profile.instructions.isEmpty ? "(empty)" : session.profile.instructions)

    case "list":
      let config = configuration ?? .init()
      var lines = ["System prompts for agent '\(session.profile.agentID)'"]
      for prompt in config.systemPrompts {
        let current = prompt.name == session.profile.systemPrompt ? " · current" : ""
        lines.append("  \(prompt.name)\(current) · \(systemPromptUsage(prompt.name, configuration: config))")
      }
      await terminal.line(lines.joined(separator: "\n"))

    case "show":
      let config = configuration ?? .init()
      guard let prompt = config.systemPrompt(named: rest)
      else {
        await terminal.line("Unknown system prompt '\(rest)'. See /prompt list.")
        return
      }
      await terminal.line("System prompt '\(prompt.name)' · \(systemPromptUsage(prompt.name, configuration: config))")
      await terminal.line(prompt.text.isEmpty ? "(empty)" : prompt.text)

    case "add", "set", "new", "create":
      let parts = rest.split(maxSplits: 1, whereSeparator: \Character.isWhitespace).map(String.init)
      guard parts.count == 2 else {
        await terminal.line("Usage: /prompt \(action) NAME TEXT")
        return
      }
      await storeSystemPrompt(
        named: parts[0],
        text: parts[1].trimmingCharacters(in: .whitespacesAndNewlines),
        session: &session,
        runtime: runtime,
        configuration: &configuration,
        configurationPath: configurationPath,
        terminal: terminal)

    case "edit":
      if rest.isEmpty {
        await editCurrentSystemPrompt(
          session: &session, runtime: runtime, configuration: &configuration,
          configurationPath: configurationPath, terminal: terminal)
      } else {
        await editSystemPrompt(
          named: rest, session: &session, runtime: runtime, configuration: &configuration,
          configurationPath: configurationPath, terminal: terminal)
      }

    case "del":
      guard !rest.isEmpty else {
        await terminal.line("Usage: /prompt del NAME")
        return
      }
      guard var draft = configuration, let configurationPath else {
        await terminal.line("error: No writable configuration is active.", to: .standardError)
        return
      }
      guard let name = resolvedSystemPromptName(rest, configuration: draft) else {
        await terminal.line("Unknown system prompt '\(rest)'. See /prompt list.")
        return
      }
      var users = draft.agentsUsingSystemPrompt(name)
      if session.profile.systemPrompt == name, !users.contains(session.profile.agentID) {
        users.append(session.profile.agentID)
      }
      guard users.isEmpty else {
        await terminal.line(
          "System prompt '\(name)' is used by \(users.joined(separator: ", ")). Point them elsewhere first: /agent prompt ID OTHER."
        )
        return
      }
      guard draft.removeSystemPrompt(name) else {
        await terminal.line("System prompt '\(name)' is already using its built-in text.")
        return
      }
      do {
        try draft.save(to: URL(fileURLWithPath: configurationPath))
        configuration = draft
        await terminal.line(
          draft.systemPrompt(named: name) == nil
            ? "Removed system prompt '\(name)'." : "Restored built-in system prompt '\(name)'.")
      } catch {
        await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      }

    case "use", "select":
      guard !rest.isEmpty else {
        await terminal.line("Usage: /prompt use NAME")
        return
      }
      await selectSystemPrompt(
        rest,
        session: &session,
        runtime: runtime,
        configuration: &configuration,
        configurationPath: configurationPath,
        terminal: terminal)

    case "help":
      await terminal.line(promptHelp)

    default:
      // `/prompt NAME` keeps selecting a prompt for the current agent.
      await selectSystemPrompt(
        argument.trimmingCharacters(in: .whitespacesAndNewlines),
        session: &session,
        runtime: runtime,
        configuration: &configuration,
        configurationPath: configurationPath,
        terminal: terminal)
    }
  }

  /// Points the current agent at a named prompt and saves the association.
  @discardableResult
  static func selectSystemPrompt(
    _ requested: String,
    session: inout REPLSession,
    runtime: AgentRuntime,
    configuration: inout MaiConfiguration?,
    configurationPath: String?,
    terminal: TerminalWriter
  ) async -> Bool {
    guard
      let name = resolvedSystemPromptName(requested, configuration: configuration),
      let instructions = (configuration ?? .init()).systemPrompt(named: name)?.text
    else {
      await terminal.line(
        "Unknown system prompt '\(requested)'. See /prompt list or create one with /prompt add NAME TEXT."
      )
      return false
    }
    return await saveSystemPromptAssignment(
      name, instructions: instructions, session: &session, runtime: runtime,
      configuration: &configuration, configurationPath: configurationPath, terminal: terminal)
  }

  private static func saveSystemPromptAssignment(
    _ name: String,
    instructions: String,
    session: inout REPLSession,
    runtime: AgentRuntime,
    configuration: inout MaiConfiguration?,
    configurationPath: String?,
    terminal: TerminalWriter
  ) async -> Bool {
    var updated = session
    do {
      try applySystemInstructions(instructions, replacing: session.profile.instructions, session: &updated)
    } catch {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      return false
    }
    updated.profile.systemPrompt = name
    guard await persistAgentProfile(
      session: updated,
      configuration: &configuration,
      configurationPath: configurationPath,
      runtime: runtime,
      terminal: terminal)
    else { return false }
    session = updated
    await terminal.line("Agent '\(session.profile.agentID)' now uses system prompt '\(name)'.")
    return true
  }

  static func systemPromptUsage(_ name: String, configuration: MaiConfiguration) -> String {
    let agents = configuration.agentsUsingSystemPrompt(name)
    if !agents.isEmpty { return "used by \(agents.joined(separator: ", "))" }
    switch PromptSlashCommand.normalized(name) {
    case "voice": return "used by /voice"
    case "voiceover": return "used for voiceover"
    default: return "unassigned"
    }
  }

  /// Writes one named system prompt and refreshes every agent that uses it,
  /// in the file, in the live runtime, and in this chat when it is one of
  /// them. Answers false, having said why, when nothing was saved.
  @discardableResult

  private static func storeSystemPrompt(
    named name: String,
    text: String,
    session: inout REPLSession,
    runtime: AgentRuntime,
    configuration: inout MaiConfiguration?,
    configurationPath: String?,
    terminal: TerminalWriter
  ) async -> Bool {
    guard var draft = configuration, let configurationPath else {
      await terminal.line("error: No writable configuration is active.", to: .standardError)
      return false
    }
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      await terminal.line("A system prompt needs a name.")
      return false
    }
    let created = draft.prompts?.system[name] == nil
    let refreshed = draft.setSystemPrompt(name, text: text)
    do {
      try draft.save(to: URL(fileURLWithPath: configurationPath))
      configuration = draft
      for agent in draft.agents where refreshed.contains(agent.id) {
        try await runtime.register(agent: agent, replacingExisting: true)
      }
      if session.profile.systemPrompt == name {
        try applySystemInstructions(
          text, replacing: session.profile.instructions, session: &session)
      }
      let usage: String
      if !refreshed.isEmpty {
        usage = "used by \(refreshed.joined(separator: ", "))"
      } else if name.lowercased() == "voice" {
        usage = "used by /voice"
      } else if name.lowercased() == "voiceover" {
        usage = "used for voiceover"
      } else {
        usage = "no agent uses it yet; /agent prompt ID \(name) or /agent add picks it"
      }
      await terminal.line("\(created ? "Created" : "Saved") system prompt '\(name)' (\(usage)).")
      return true
    } catch {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      return false
    }
  }

  static func applySystemInstructions(
    _ instructions: String,
    replacing previous: String,
    session: inout REPLSession
  ) throws {
    session.profile.instructions = instructions
    if let index = session.history.messages.firstIndex(where: {
      $0.role == .system && $0.text == previous
    }) {
      if instructions.isEmpty {
        _ = try session.history.removeMessage(at: index)
      } else {
        try session.history.editMessage(at: index, text: instructions)
      }
    } else if !instructions.isEmpty {
      session.history.replaceAll(with: [.system(instructions)] + session.history.messages)
    }
    session.touch()
  }

  static func editSystemPrompt(
    named requested: String,
    session: inout REPLSession,
    runtime: AgentRuntime,
    configuration: inout MaiConfiguration?,
    configurationPath: String?,
    terminal: TerminalWriter
  ) async {
    guard configuration != nil, configurationPath != nil else {
      await terminal.line("error: No writable configuration is active.", to: .standardError)
      return
    }
    let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      await terminal.line("Usage: /prompt edit [NAME]")
      return
    }
    let name = resolvedSystemPromptName(trimmed, configuration: configuration) ?? trimmed
    let previous = (configuration ?? .init()).systemPrompt(named: name)?.text ?? ""
    let agents = configuration?.agentsUsingSystemPrompt(name) ?? []
    if agents.count > 1 {
      await terminal.note("Saving '\(name)' updates its instructions for \(agents.joined(separator: ", ")).")
    }
    guard
      let edited = await editTemporaryText(
        previous, suffix: "system-prompt.md", terminal: terminal)
    else { return }
    await storeSystemPrompt(
      named: name,
      text: edited.trimmingCharacters(in: .whitespacesAndNewlines),
      session: &session,
      runtime: runtime,
      configuration: &configuration,
      configurationPath: configurationPath,
      terminal: terminal)
  }

  static func editCurrentSystemPrompt(
    session: inout REPLSession,
    runtime: AgentRuntime,
    configuration: inout MaiConfiguration?,
    configurationPath: String?,
    terminal: TerminalWriter
  ) async {
    if let name = session.profile.systemPrompt {
      await editSystemPrompt(
        named: name, session: &session, runtime: runtime, configuration: &configuration,
        configurationPath: configurationPath, terminal: terminal)
      return
    }
    guard let config = configuration, configurationPath != nil else {
      await terminal.line("error: No writable configuration is active.", to: .standardError)
      return
    }
    let agent = session.profile.agentID
    let existing = Set(config.systemPrompts.map { $0.name.lowercased() })
    var name = agent
    var suffix = 2
    while existing.contains(name.lowercased()) {
      name = "\(agent)-\(suffix)"
      suffix += 1
    }
    guard let edited = await editTemporaryText(
      session.profile.instructions, suffix: "system-prompt.md", terminal: terminal)
    else { return }
    _ = await saveSystemPromptAssignment(
      name, instructions: edited.trimmingCharacters(in: .whitespacesAndNewlines),
      session: &session, runtime: runtime, configuration: &configuration,
      configurationPath: configurationPath, terminal: terminal)
  }
}
