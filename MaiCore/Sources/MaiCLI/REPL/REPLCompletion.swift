import MaiMeters
import Foundation
import MaiACP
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

/// Build the prompt's static candidates on its first Tab, then reuse them.
final class REPLCompletionCache: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [String]?

  func values(_ build: () -> [String]) -> [String] {
    lock.withLock {
      if let stored { return stored }
      let values = build()
      stored = values
      return values
    }
  }
}

extension MaiCLI {
  static let commandCandidates = [
      "/alias", "/unalias ", "/help alias",
      "/recover", "/recover clear", "/help", "/help set", "/help reset", "/reset", "/exit", "/quit", "/set tool.approval yolo", "/set tool.approval ask",
      "/help shell", "/shell", "/shell local", "/help keys", "/help model",
      "/help history", "/history", "/history list", "/history search ", "/history del ",
      "/history clear", "/history path", "/history help",
      "/help theme", "/theme", "/theme list", "/theme show", "/theme use ", "/theme save ", "/theme color",
      "/set tool.approval smart", "/set tool.approval yolo session", "/set tool.approval ask session",
      "/set debug true", "/set debug false",
      "/set debugfile ", "/set debugfile default",
      "/set ui.", "/set effort", "/set effort off", "/set effort auto", "/nothink",
      "/set effort_model", "/set effort_model local", "/set effort_model default",
      "/set effort default", "/set thinking_budget", "/set thinking_budget default", "/set thinking_budget 0",
      "/set export.", "/set export.tools on", "/set export.tools off",
      "/set export.thinking on", "/set export.thinking off",
      "/fork", "/fork --worktree", "/fork --reuse ", "/thread", "/sessions", "/sessions list", "/sessions pick", "/sessions off", "/sessions main",
      "/git", "/git help", "/git status", "/git cleanup", "/git locdiff", "/git pull", "/git commit", "/git squash", "/git split", "/git branch",
      "/git pr create", "/git worktree", "/git worktree list", "/git worktree new ", "/help git",
      "/subagents", "/subagents fork", "/subagents fork --empty", "/subagents main", "/subagents parent",
      "/goal ", "/goal status", "/goal resume", "/goal clear", "/goal --iterations ", "/help goal",
      "/voice", "/voice on", "/voice off", "/voice realtime", "/voice walkie-talkie",
      "/set voice", "/set voice.", "/voice voices", "/voice languages",
      "/voice record", "/voice send", "/voice discard", "/voice cancel", "/voice pause", "/voice resume",
      "/voice mute", "/voice unmute", "/voice status", "/voice help",
      "/model -voice ", "/help voice",
      "/subagents next", "/subagents prev", "/btw ", "/hey", "/hey ", "/help hey", "/then ", "/unthen",
      "/help memory", "/help agent", "/help job", "/help ps", "/help chat", "/help edit", "/help tools",
      "/agent acp list", "/agent acp add ",
      "/help remote", "/remote", "/remote serve", "/remote stop", "/remote qr",
      "/remote serve --protocol local", "/remote serve --protocol opentunnel", "/remote serve --protocol forwiroh", "/remote serve --protocol openai",
      "/remote list", "/remote battery", "/remote pair ", "/remote connect ", "/remote disconnect",
      "/remote ls ", "/remote get ", "/remote put ", "/remote run ",
      "/remote shell ", "/remote shell off",
      "/remote pending", "/remote accept", "/remote reject", "/remote clients", "/remote del ",
      "/box", "/box create", "/box status", "/box on", "/box off", "/box start",
      "/box stop", "/box diff", "/box apply", "/box shell", "/box destroy", "/box rebuild",
      "/box share-home", "/box create --share-home",
      "/app run --allow-exec --chat ", "/project open ",
      "/project rename ", "/project info ",
      "/memory", "/memory edit", "/memory learn", "/memory learn --all", "/memory add ",
      "/memory clear", "/memory on", "/memory off", "/memory scope none",
      "/memory scope project", "/memory scope all", "/edit memory", "/edit memory-prompt",
      "/help todo", "/todo", "/todo add ", "/todo done ", "/todo edit", "/todo sweep",
      "/todo del ", "/todo clear", "/todo path",
      "/todo global", "/todo global add ", "/todo global done ", "/todo global edit",
      "/todo global sweep", "/todo global del ", "/todo global clear", "/todo global path",
      "/help reminders", "/reminders", "/reminders add ", "/reminders alarm ", "/reminders at ",
      "/reminders done ", "/reminders reopen ", "/reminders remove ", "/reminders alerts ",
      "/help vdb", "/vdb", "/vdb index ", "/vdb query ", "/vdb status", "/vdb del ", "/vdb clear",
      "/set", "/set list", "/set limits.", "/set limits.maxToolCalls ", "/set limits.maxModelTurns ",
      "/set limits.maxSubagents ", "/set limits.maxSeconds ", "/set limits.maxTotalTokens ",
      "/set limits.runTimeoutSeconds ",
      "/set limits.terminalTimeout ",
      "/set acp.", "/set acp.timeout ", "/set acp.timeout off",
      "/set acp.context", "/set acp.context agent", "/set acp.context replace",
      "/set acp.prompt", "/set acp.prompt agent", "/set acp.prompt replace",
      "/set http.", "/set http.transport", "/set http.transport auto",
      "/set http.transport curl", "/set http.transport winhttp", "/set http.transport urlsession",
      "/set retry.", "/set retry.attempts ", "/set retry.delay ", "/set ctx.", "/set ctx.compact ",
      "/set ctx.compact off",
      "/set ctx.background ", "/set ctx.background on", "/set ctx.background off",
      "/set ctx.recent ", "/set ctx.recent auto",
      "/set ctx.sources ", "/set ctx.sources off", "/set ctx.sources indexed",
      "/set ctx.window ", "/set ctx.window auto", "/set usage.warn ",
      "/set ctx.strategy ", "/set ctx.strategy cache", "/set ctx.strategy size", "/set ctx.strategy smart",
      "/set ctx.strategy tools",
      "/set ctx.strategy adaptive",
      "/set ctx.strategy rolling",
      "/set ctx.strategy inline",
      "/set ctx.strategy tool-loop", "/set ctx.strategy tool-loop-summary",
      "/retry", "/continue", "/stop", "/hurry", "/help hurry",
      "/set tool.", "/set tool.calling off", "/set tool.calling automatic", "/set tool.calling native",
      "/set tool.calling text", "/set tool.calling xml", "/set tool.calling json",
      "/set tool.systemone true", "/set tool.systemone false",
      "/set awake", "/set awake on", "/set awake off",
      "/set airplane on", "/set airplane off", "/set airplane toggle",
      "/set tool.proxy on", "/set tool.proxy off", "/set tool.proxy all",
      "/set tool.proxy hybrid", "/set tool.auto on", "/set tool.auto off",
      "/set ui.editor ", "/set ui.editor none",
      "/theme color bgline rgb:024", "/theme color bgline none",
      "/theme color bgbubble rgb:123", "/theme color bgbubble none",
      "/theme color fgbubble none",
      "/theme color fgprompt yellow", "/version", "/about", "/help about", "/last", "/good", "/bad", "/skills",
      "/theme color fgcolor none", "/theme color bgcolor none", "/theme color bgprompt none",
      "/theme color fgtoolresult yellow", "/set use.", "/set use.agentsmd on",
      "/set use.agentsmd off",
      "/set use.agentsmd ask",
      "/set subagents.strategy parallel", "/set subagents.strategy balanced",
      "/set use.plan on", "/set use.plan off",
      "/theme color bold on", "/theme color bold off",
      "/set ui.markdown on", "/set ui.markdown off",
      "/set ui.fgbold ", "/set ui.fgbold none",
      "/set ui.fgitalic ", "/set ui.fgitalic none",
      "/set ui.meters ", "/set ui.meterstyle ",
      "/set ui.tableborders on", "/set ui.tableborders off",
      "/set ui.color dark", "/set ui.color light",
      "/set ui.mode classic", "/set ui.mode buffer",
      "/set ui.line single", "/set ui.line multi",
      "/set ui.wrap char", "/set ui.wrap word",
      "/set ui.scroll ",
      "/set ui.scrollbar ", "/set ui.highlight ", "/highlight", "/highlight ",
      "/set ui.broadcast on", "/set ui.broadcast off",
      "/set ui.toolgroups on", "/set ui.toolgroups off",
      "/set ui.tools all", "/set ui.tools relevant", "/set ui.tools icons",
      "/set ui.tools live", "/set ui.tools working", "/set ui.tools ",
      "/set ui.toolcalls truncate", "/set ui.toolcalls first", "/set ui.toolcalls 5",
      "/set redact on", "/set redact off", "/set redact warn", "/edit redact",
      "/cwd", "/pwd", "/cd ", "/open ", "/plugins",
      "/path", "/path list", "/path allow ", "/path deny ", "/path ask ",
      "/path del ", "/path outside ask", "/path outside deny", "/help path",
      "/path sensitive ask", "/path sensitive deny", "/path sensitive allow",
      "/path symlinks ask", "/path symlinks deny", "/path symlinks allow",
      "/path hidden ask", "/path hidden deny", "/path hidden allow",
      "/model auto", "/model -chat auto", "/edit auto",
      "/model list ", "/provider ", "/provider list", "/provider use ", "/provider add ", "/provider del ", "/provider rename ",
      "/scan", "/scan --help", "/help scan", "/provider scan ",
      "/provider edit", "/edit provider",
      "/provider add local-apple --kind apple",
      "/provider add local-mlx --kind mlx", "/provider add chatgpt --kind chatgpt",
      "/provider login ", "/provider logout ", "/provider status ",
      "/help provider",
      "/agent default ", "/agent effort ",
      "/prompt user",
      "/prompt",
      "/prompt list", "/prompt show", "/prompt show ", "/prompt add ", "/prompt set ", "/prompt edit ",
      "/prompt del ", "/prompt use ", "/help prompt", "/prompt user list", "/prompt user show ",
      "/prompt user send ", "/prompt user add ", "/prompt user edit ", "/prompt user del ", "/edit user ", "/edit system ",
      "/agent", "/agent list", "/agent describe ", "/agent enable ",
      "/agent disable ", "/agent pause ", "/agent resume ",
      "/agent edit",
      "/ps", "/ps -a", "/ps -p", "/ps -ap", "/ps -k ",
      "/view", "/view toggle", "/view shell", "/view off", "/view current", "/view main", "/view pins", "/view log", "/view todo", "/view jobs", "/view iconlog", "/view thinking", "/view voice", "/view tools",
      "/view todo global",
      "/view tools ", "/view prompt ", "/view history", "/view diffs", "/view forks", "/view agents", "/view agent ", "/view clear", "/help view",
      "/job", "/job tree", "/job stop ", "/job continue ", "/job clear", "/job log ",
      "/job pause ", "/job resume ", "/job kill ", "/job focus ",
      "/job focus main", "/queue", "/queue push ", "/queue force", "/queue pop", "/queue del",
      "/queue edit", "/queue edit last", "/queue clear", "/queue squash",
      "/help queue", "/help export", "/help import", "/export archive ", "/import ",
      "/export txt ", "/export markdown ", "/export html ", "/export json ", "/export debug ",
      "/usage", "/usage -verbose", "/usage -models", "/usage refresh", "/help usage",
      "/stats", "/stats cache", "/stats ranking", "/stats speed", "/stats time", "/stats efficiency",
      "/stats show ",
      "/stats reset", "/stats del ", "/stats path", "/help stats",
      "/export epub ", "/export docx ", "/set ui.subagents all", "/set ui.subagents tools",
      "/set ui.subagents stats", "/set ui.subagents none",
      "/agent use ",
      "/agent show ", "/agent add ", "/agent tools ", "/agent model ", "/agent prompt ",
      "/agent provider ", "/agent del ", "/edit agent", "/tools", "/tools list", "/tools full", "/tools on", "/tools off",
      "/skills", "/skills list", "/skills show ", "/skills enable ", "/skills disable ",
      "/skills enable all", "/skills disable all", "/skills prompt ", "/skills path",
      "/skills reload", "/skills add ", "/skills edit ", "/skills del ",
      "/skills import ", "/edit skill ", "/help skills",
      "/mcp list", "/mcp info",
      "/mcp edit",
      "/mcp add ", "/mcp enable ", "/mcp disable ",
      "/mcp del ",
      "/edit", "/edit prompt", "/edit compact", "/edit config", "/edit mcps",
      "/edit prompt recap", "/edit smart", "/edit prompt smart",
      "/edit effortprompt", "/edit prompt effort",
      "/edit input", "/edit queue", "/edit queue last", "/edit soul", "/edit chat ",
      "/chat compact ", "/chat recap", "/chat context", "/chat context reset",
      "/chat context rebuild", "/chat edit", "/export --context ",
      "/image tiny ", "/image small ", "/image medium ", "/image big ", "/image full ",
      "/image ocr ", "/cat ", "/attach ", "/attach source ", "/attach markdown ", "/attach copy ",
      "/attach clear", "/copy", "/help copy", "/reply", "/help reply",
      "/clear", "/chat list",
      "/chat list active", "/chat list archived", "/chat list all", "/chat new ", "/chat fork",
      "/tab", "/tab new", "/tab fork", "/tab next", "/tab prev", "/tab close", "/tab use ", "/tab list", "/tab title ",
      "/chat use ", "/chat next", "/chat previous", "/chat info", "/chat resume", "/chat session",
      "/chat session new", "/chat title", "/chat title ", "/chat title none", "/chat rename ",
      "/chat pin", "/chat pin ", "/chat unpin", "/chat unpin ",
      "/chat archive", "/chat unarchive ", "/chat del ",
      "/chat files", "/msg", "/msg list", "/msg log", "/msg log quiet", "/msg log verbose", "/msg log short", "/msg pin", "/msg pin ", "/msg pins", "/msg pins short", "/msg pinlist", "/msg unpin ", "/msg last", "/msg edit ", "/msg del ", "/msg undo", "/msg chop", "/msg trim ", "/msg rewind", "/msg retry",
      "/chat rewind", "/chat rewind lastmsg", "/chat rewind lastpin", "/chat rewind firstmsg", "/chat rewind cancel",
      "/chat clear", "/project", "/project info", "/project list", "/project name ",
      "/project tint ", "/project tint none", "/project del ",
    ]

  static func completionCandidates(
    workspace: AgentChatWorkspace,
    configuration: MaiConfiguration?,
    availableProviders: [ProviderDescriptor],
    toolGroups: [ToolGroupDefinition],
    skills: [AgentSkill] = [],
    themesDirectory: URL
  ) -> [String] {
    var values = commandCandidates
    values += commandHelpTopics.map { "/help \($0)" }
    values += HelpIndex.shared.topics.compactMap { topic in
      topic.path.contains(" ") ? "/help " + topic.path : nil
    }
    values += ACPCatalog.agents.flatMap {
      ["/provider add acp \($0.id)", "/agent acp add \($0.id)"]
    }
    values += MeterMode.allCases.map { "/set ui.meters \($0.rawValue)" }
    values += MeterStyle.allCases.map { "/set ui.meterstyle \($0.rawValue)" }
    values += ThinkingDisplay.allCases.map { "/set ui.thinking \($0.rawValue)" }
    values += ConfiguredVoice.settingNames.map { "/set voice.\($0) " }
    for mode in VoiceCaptureMode.allCases { values.append("/set voice.mode \(mode.rawValue)") }
    for key in ["input", "output"] {
      for kind in ["system", "command", "openai"] { values.append("/set voice.\(key) \(kind)") }
    }
    for id in ["null"] + (configuration?.providers.map(\.id) ?? []) {
      values.append("/set voice.provider \(id)")
    }
    for key in ConfiguredVoice.settingNames where key.hasSuffix("Command") {
      values.append("/set voice.\(key) null")
    }
    let resetKeys = Set(values.compactMap { candidate -> String? in
      let words = candidate.split(whereSeparator: \.isWhitespace)
      guard words.first == "/set", words.count > 1, words[1] != "list", !words[1].hasSuffix(".") else { return nil }
      return String(words[1])
    })
    values += resetKeys.sorted().map { "/reset \($0)" }
    values += TerminalTheme.keys.map { "/reset ui.\($0)" }
    values += REPLModelCatalog.commandPrefixes
    for tint in AgentProjectTint.presetNames {
      values.append("/project tint \(tint)")
    }
    values += TerminalTheme.keys.map { "/theme color \($0) " }
    let themeNames = TerminalTheme.names(directory: themesDirectory, color: configuration?.ui.color ?? .dark)
    values += themeNames.map { "/theme use \($0)" }
    values += themeNames.map { "/theme show \($0)" }
    for (index, chat) in chronologicalChats(workspace).enumerated() {
      values.append("/chat use \(index + 1)")
      values.append("/chat use \(chat.id.uuidString.prefix(8))")
      values.append("/chat use \(chat.displayTitle)")
      values.append("/chat info \(index + 1)")
      values.append("/chat \(chat.isPinned ? "unpin" : "pin") \(index + 1)")
      values.append(chat.isArchived ? "/chat unarchive \(index + 1)" : "/chat archive \(index + 1)")
    }
    for agent in configuration?.agents ?? [] {
      values.append("/agent use \(agent.id)")
      values.append("/agent show \(agent.id)")
      values.append("/agent edit \(agent.id)")
      values.append("/edit agent \(agent.id)")
      values.append("/agent default \(agent.id)")
      values += REPLModelCatalog.taskPrefixes.map { $0 + agent.id }
      values.append("/chat new --agent \(agent.id) ")
    }
    for name in (configuration ?? .init()).systemPrompts.map(\.name) {
      values.append("/prompt use \(name)")
      values.append("/prompt show \(name)")
      values.append("/prompt edit \(name)")
      values.append("/edit prompt \(name)")
      values.append("/edit \(name)")
    }
    for provider in configuration?.providers ?? [] {
      values.append("/model list \(provider.id)")
      for prefix in REPLModelCatalog.commandPrefixes {
        values.append("\(prefix)\(provider.id)::")
      }
      values.append("/edit provider \(provider.id)")
      values.append("/provider edit \(provider.id)")
      values.append("/provider rename \(provider.id) ")
      values.append("/provider del \(provider.id)")
    }
    for provider in availableProviders {
      values.append("/provider use \(provider.id.rawValue)")
    }
    for skill in skills {
      values.append("/skills edit \(shellQuote(skill.name))")
      values.append("/skills del \(shellQuote(skill.name))")
      values.append("/edit skill \(shellQuote(skill.name))")
      values.append("/skills show \(skill.name)")
      values.append("/skills prompt \(skill.name) ")
      if skill.isModelInvocable {
        values.append("/skills enable \(skill.name)")
        values.append("/skills disable \(skill.name)")
        for mode in ["direct", "proxy", "hide", "inherit"] { values.append("/skills \(mode) \(skill.name)") }
      }
    }
    let catalog = configuration?.promptCatalog(skills: skills) ?? PromptCatalog(skills: skills)
    for entry in catalog.entries {
      values.append("$\(entry.commandName) ")
      if entry.kind != .skill { values.append("/view prompt $\(entry.commandName)") }
    }
    for prompt in messagePrompts(configuration ?? .init()) {
      values.append("/prompt user send \(shellQuote(prompt.name)) ")
      values.append("/prompt user show \(prompt.name)")
    }
    for name in (configuration?.prompts?.user ?? [:]).keys.sorted() {
      values.append("/prompt user edit \(name)")
      values.append("/prompt user del \(name)")
      values.append("/edit user \(name)")
    }
    var groupNames = Set(workspace.chats.flatMap(\.primaryAgent.toolGroupNames))
    groupNames.formUnion(toolGroups.map { $0.sourceID == "mcp" ? $0.catalogID : $0.id })
    for level in ReasoningEffort.names {
      values.append("/set effort \(level)")
    }
    groupNames.formUnion(["mcp", "skills"])
    for server in configuration?.mcpServers ?? [] {
      groupNames.insert("mcp/" + server.id)
      values.append("/mcp info \(server.id)")
    }
    let toolNames = Set(workspace.chats.flatMap(\.primaryAgent.toolNames))
      .union(toolGroups.flatMap(\.toolNames))
      .union((configuration?.agents ?? []).flatMap(\.toolNames))
      .union(skills.filter(\.isModelInvocable).map(\.toolName))
    for name in toolNames {
      for action in ["show", "enable", "direct", "proxy", "hide", "disable", "inherit"] {
        values.append("/tools \(action) tool:\(name)")
      }
    }
    for group in groupNames {
      values.append("/tools show \(group)")
      values.append("/tools enable \(group)")
      values.append("/tools disable \(group)")
      for mode in ["direct", "proxy", "hide", "inherit"] { values.append("/tools \(mode) \(group)") }
      values.append("/tools set \(group) ")
    }
    return Array(Set(values))
  }
}
