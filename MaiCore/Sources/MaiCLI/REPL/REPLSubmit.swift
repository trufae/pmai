import Foundation
import MaiACP
import MaiCore

extension MaiCLI {
  enum OneShotSubmission {
    case finished(AgentResult)
    case notStarted, cancelled, error

    var succeeded: Bool {
      if case .finished = self { return true }
      return false
    }
  }

  @MainActor static func submit(
    _ input: String,
    session: inout REPLSession,
    runtime: AgentRuntime,
    process: inout AgentPID?,
    terminal: TerminalWriter,
    promptFileAccess: PromptFileAccess,
    approvalHandler: TerminalApprovalHandler,
    configuration: MaiConfiguration?,
    environment: [String: String],
    pinPrompt: Bool = false,
    checkpoint: (AgentChat) throws -> Void = { _ in }
  ) async -> OneShotSubmission {
    let routed = AutoModelInvocation.parse(input)
    let text = routed?.1 ?? input
    if routed != nil, text.isEmpty {
      await terminal.line(autoModelHelp, to: .standardError)
      return .notStarted
    }
    guard await preparePromptFileAccess(
      for: text, runtime: runtime, configuration: configuration, environment: environment,
      promptFileAccess: promptFileAccess, approvalHandler: approvalHandler, terminal: terminal)
    else { return .notStarted }
    var content: [ContentPart] = [.text(text)]
    content.append(contentsOf: session.pendingContent)
    session.pendingContent.removeAll()
    session.history.append(AgentMessage(role: .user, content: content, isPinned: pinPrompt))
    session.refreshTitle(from: text)
    await terminal.resetResponse()
    do {
      let git = LocalGitWorkspace(directory: AgentExecutionScope.directory, environment: environment)
      let activity = session.profile.provider.rawValue.hasPrefix("remote.") ? nil : try git.registerRun(
        agent: session.profile.agentID, title: session.chat.displayTitle, conversationID: session.id.uuidString.lowercased())
      defer { withExtendedLifetime(activity) {} }
      session.touch()
      try checkpoint(session.chat)
      let profile = session.profile
      var request = AgentRequest(
        agentID: profile.agentID,
        provider: profile.provider,
        model: profile.model,
        messages: session.history.messages,
        systemContext: profile.provider.rawValue.hasPrefix("remote.") ? false : profile.systemContext,
        toolNames: profile.toolNames,
        toolGroupNames: profile.toolGroupNames,
        subagentNames: profile.subagentNames,
        toolChoice: profile.toolChoice,
        responseFormat: profile.responseFormat,
        options: profile.options,
        limits: profile.limits,
        stream: profile.stream,
        toolCallingStrategy: profile.toolCallingStrategy,
        useToolProxy: profile.useToolProxy,
        useSystemOne: profile.useSystemOne,
        proxyExposedTools: profile.proxyExposedTools,
        toolPolicy: profile.toolPolicy,
        toolDelegation: profile.toolDelegation,
        retry: profile.retry,
        autocompact: profile.autocompact,
        context: profile.context,
        sessionID: session.sessionID)
      request.autoModelMode = profile.autoModelMode
      request.autoModelSettings = configuration?.autoModel
      let submitted = request
      let existingProcess = process
      let result = try await FileAccessLog.$current.withValue(session.fileAccessLog) {
        try await runtime.run(submitted, process: existingProcess, autoModel: routed?.0) { event in
          await terminal.consume(event)
        }
      }
      process = await runtime.supervisor.tree().processes.first { $0.runID == result.runID }?.pid
      session.history.replaceAll(with: session.redactor?.unredact(result.transcript) ?? result.transcript)
      if let interruption = result.interruption {
        await terminal.note(
          "⏸ \(interruption.summary) · send another message to continue, or raise \(interruption.settingKey)",
          tone: .warning)
      }
      return .finished(result)
    } catch {
      if error is CancellationError {
        await terminal.recoverAfterCancellation()
        return .cancelled
      }
      await terminal.recoverAfterError(error)
      return .error
    }
  }
}
