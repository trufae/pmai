import Foundation
import MaiACP
import MaiCore
import MaiLocalProviders
import MaiOpenAI

extension MaiCLI {
  @MainActor static func runIncognito(
    _ options: CLIOptions, environment: [String: String], startup: CLIStartupTiming
  ) async throws {
    let home = resolvedHome(options: options, environment: environment)
    var configuration = try loadConfiguration(options: options, environment: environment)?.configuration
    let configuredProviders = configuration?.providers ?? []
    if let provider = options.providerOverride, let url = options.baseURLOverride,
      var draft = configuration, !draft.providers.contains(where: { $0.id == provider.rawValue })
    {
      draft.providers.append(ConfiguredProvider(id: provider.rawValue, kind: .openAI, baseURL: url))
      configuration = draft
    }
    var profile = try selectedProfile(configuration: configuration, options: options, environment: environment)
    if options.providerOverride == nil, options.agentOverride == nil, let configuration,
      configuration.providers.contains(where: { $0.id == profile.provider.rawValue && !IncognitoChat.supports($0.kind) }),
      let alternative = configuration.providers.first(where: { IncognitoChat.supports($0.kind) })
    {
      profile.provider = ProviderID(alternative.id)
      profile.model = options.modelOverride ?? alternative.defaultModel
        ?? configuration.agents.first { $0.provider == profile.provider }?.model ?? ""
    }
    guard !profile.provider.rawValue.isEmpty else { throw CLIError.noProvider }
    var agent = IncognitoChat.agent(
      provider: profile.provider, model: profile.model,
      instructions: options.systemOverride ?? IncognitoChat.instructions,
      stream: profile.stream, reasoningEffort: profile.options.reasoningEffort,
      thinkingBudget: profile.options.thinkingBudget)
    agent.options.effortModel = profile.options.effortModel
    options.applyLimitOverrides(to: &agent.limits)
    let runtime = AgentRuntime()
    let plugins = PluginRegistry()
    try await plugins.install(MaiCoreBuiltinsPlugin(), origin: "built-in")
    try await plugins.install(MaiLocalProvidersPlugin(), origin: "built-in")
    try await plugins.install(
      MaiOpenAIPlugin(credentialsDirectory: home.rootURL.appendingPathComponent("chatgpt")),
      origin: "built-in")
    let setup = try await configureRuntime(
      runtime, plugins: plugins, configuration: configuration, options: options,
      selectedProvider: agent.provider, resumingChat: false, environment: environment, startup: startup)
    try await runtime.configureRedaction(
      configuration?.redact ?? .off, file: home.rootURL.appendingPathComponent("redact.txt"))
    if options.serve == .acp {
      let server = ACPServer(runtime: runtime, agent: agent, bridge: ACPPermissionBridge(), incognito: true)
      await server.serve(on: StdioJSONRPCTransport.standardIO())
      return
    }
    let ui = configuration?.ui ?? .init()
    let endpoints = ProviderBaseURLStore(
      setup.providerBaseURLs, configured: configuredProviders,
      overridden: options.baseURLOverride == nil ? nil : profile.provider)
    let terminal = TerminalWriter(
      outputMode: options.outputMode, showsThinking: options.initialPrompt == nil, endpoints: endpoints)
    await terminal.configureColors(ui)
    await terminal.configureThinking(ui.thinking)
    await terminal.configureMarkdown(markdownRenderer(
      enabled: options.markdown ?? ui.markdown, forced: options.markdown == true, environment: environment))
    var attachments = try initialAttachments(options)
    func makeEditor() -> TerminalLineEditor {
      let editor = TerminalLineEditor()
      editor.configure(ui: ui)
      return editor
    }
    var editor = makeEditor()
    let interrupts = TerminalInterruptHandler { _, _ in }
    let oneShot = options.initialPrompt != nil
    if !oneShot {
      await terminal.note("Incognito Chat · This chat stays in memory. /exit closes it.")
    }
    var transcript = AgentChat.initialHistory(for: agent)
    var sessionID = ChatSession.newID()
    while let line = options.initialPrompt ?? editor.readLine(
      prompt: "incognito> ", completions: ["/new", "/exit"]
    ) {
      if !oneShot {
        switch line.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "": continue
        case "/quit", "/exit": return
        case "/new":
          transcript = AgentChat.initialHistory(for: agent)
          sessionID = ChatSession.newID()
          editor = makeEditor()
          await terminal.note("Started a new incognito chat.")
          continue
        default: break
        }
      }
      transcript.append(AgentMessage(role: .user, content: [.text(line)] + attachments))
      attachments.removeAll()
      var request = AgentRequest(
        agentID: agent.id, provider: agent.provider, model: agent.model, messages: transcript,
        systemContext: false, toolChoice: .none, options: agent.options, limits: agent.limits,
        stream: agent.stream, toolCallingStrategy: .off, useToolProxy: false, context: .cache,
        sessionID: sessionID)
      if options.automaticModel {
        request.autoModelMode = .automatic
        request.autoModelSettings = configuration?.autoModel
      }
      let submitted = request
      await terminal.resetResponse()
      let redactor = await runtime.contentRedactor(sessionID: sessionID)
      await terminal.configureRedactor(redactor)
      let turn = Task {
        try await IncognitoChat.$active.withValue(true) {
          try await runtime.run(submitted) { event in
            await terminal.consume(event, oneShotRuntime: oneShot ? runtime : nil)
          }
        }
      }
      let registration = interrupts.activate { turn.cancel() }
      let result = await turn.result
      interrupts.deactivate(registration)
      switch result {
      case .success(let reply):
        transcript = redactor.unredact(reply.transcript)
        if oneShot { return }
      case .failure(let error):
        if error is CancellationError {
          await terminal.recoverAfterCancellation()
        } else {
          await terminal.recoverAfterError(error)
        }
        if oneShot { exit(1) }
        transcript.removeLast()
      }
    }
  }
}
