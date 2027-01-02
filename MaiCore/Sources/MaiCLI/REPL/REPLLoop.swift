import Foundation
import MaiCore
import MaiACP
import MaiStandardTools
import MaiVoice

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
  /// What outlives one event of the loop: the turn in flight, who typed text
  /// goes to, and the tool calls waiting for an answer.
  private enum REPLTurnKind {
    case chat
    case btw
    case conversation
    case voice
  }

  /// One run in flight. A chat turn also remembers which chat it belongs to
  /// and what that chat held when it was sent, so its reply finds its way
  /// back even after the person edited the chat or moved to another one.
  private struct REPLTurn {
    let task: Task<AgentResult, any Error>
    let interrupt: REPLInterruptID
    let started: ContinuousClock.Instant
    let pid: AgentPID
    let kind: REPLTurnKind
    let chatID: UUID?
    let ownerChatID: UUID
    let sent: [AgentMessage]
    let request: AgentRequest
    let redactor: ContentRedactor?
    /// Side questions collect output separately from the chat's stream.
    let output: TerminalWriter
    let redirection: REPLRedirection?
    /// `/hey` replaces this prompt once cancellation has finished.
    var restartPrompt: AgentMessage?
    var resetVoiceContext = false
    var notifyParent = false
  }

  private struct REPLRestart {
    let turn: REPLTurn
    var request: AgentRequest
  }

  private struct REPLChatChop {
    let chatID: UUID
    var messageID: String
    let interrupt: REPLInterruptID
  }

  private struct REPLChatRewind {
    let id = UUID()
    let chatID: UUID
    let hasPins: Bool
    let interrupt: REPLInterruptID
  }

  private struct REPLSummary {
    let id: UUID
    let task: Task<Void, Never>
    let interrupt: REPLInterruptID
    let chatID: UUID
    let sent: [AgentMessage]
    let pendingContent: [ContentPart]
    let redirection: REPLRedirection?
  }

  private struct REPLLimitDecision {
    let reason: AgentRunInterruption
    let id = UUID()
  }

  private struct REPLAliasLine {
    let text: String
    let focus: REPLMessageTarget
    let target: AgentPID?
    var startsInvocation = false
  }

  private struct REPLLoop {
    typealias Approval = (request: ApprovalRequest, reply: REPLApprovalReply, chatID: UUID?)
    typealias Compaction = (request: AutocompactionRequest, reply: REPLCompactionReply, chatID: UUID?)
    var chatTurns: [AgentPID: REPLTurn] = [:]
    var btwTurns: [AgentPID: REPLTurn] = [:]
    var conversationTurns: [AgentPID: REPLTurn] = [:]
    var restarting: Set<AgentPID> = []
    var cancelledForRestart: Set<AgentPID> = []
    var restarts: [REPLRestart] = []
    // Foreground commands can read ahead. Keep the draft and history on the
    // selected conversation while dispatching to temporary recipients.
    var addressedCommand: (pid: AgentPID, inputFocus: REPLMessageTarget)?
    var commandTarget: AgentPID? { addressedCommand?.pid }
    var inputFocus: REPLMessageTarget { addressedCommand?.inputFocus ?? focus }
    var summary: REPLSummary?
    var foregroundCommand: String?
    var runningAlias = false
    var drainingThen = false
    var focus: REPLMessageTarget = .main
    var recoveredInputs = REPLRecoveredInput()
    var questions: [(question: UserQuestion, reply: REPLReply<UserQuestion.Answer>, chatID: UUID?)] = []
    var approvals: [Approval] = []
    var editingApproval: Approval?
    var compactions: [Compaction] = []
    var limitDecisions: [UUID: REPLLimitDecision] = [:]
    var pendingQueueMessage: String?
    var pendingQueueRedirection: REPLRedirection?
    var chatChop: REPLChatChop?
    var chatRewind: REPLChatRewind?
    /// Prompt/tab labels belong to this running REPL, never to saved configuration or chats.
    var chatTitles: [UUID: String] = [:]
    var tabTitles: [UUID: String] = [:]
    var resetID: UUID?
    /// True while the input thread waits for the loop before reading again.
    var readerParked = true
    var readerEnded = false
    var exiting = false

    var hasTurns: Bool {
      !chatTurns.isEmpty || !btwTurns.isEmpty || !conversationTurns.isEmpty || summary != nil
        || !restarting.isEmpty || !restarts.isEmpty
    }

    func turn(for pid: AgentPID) -> REPLTurn? {
      chatTurns[pid] ?? btwTurns[pid] ?? conversationTurns[pid]
    }

    mutating func update(_ turn: REPLTurn) {
      if turn.kind == .chat { chatTurns[turn.pid] = turn }
      else if turn.kind == .btw { btwTurns[turn.pid] = turn }
      else { conversationTurns[turn.pid] = turn }
    }

    func approvalIndex(for chatID: UUID?) -> Int? {
      approvals.firstIndex { chatID == nil || $0.chatID == nil || $0.chatID == chatID }
    }

    func compactionIndex(for chatID: UUID?) -> Int? {
      compactions.firstIndex { chatID == nil || $0.chatID == nil || $0.chatID == chatID }
    }

    func modalPrompt(for chatID: UUID, selected: Bool, scoped: Bool) -> REPLModalPrompt? {
      if selected {
        if let rewind = chatRewind { return .rewind(id: rewind.id, hasPins: rewind.hasPins) }
        if let resetID { return .reset(id: resetID) }
        if let chop = chatChop {
          return .chop(id: "\(chop.interrupt.rawValue)-\(chop.messageID)")
        }
        if pendingQueueMessage != nil { return .queue }
        if let editing = editingApproval {
          return .approval(editing.request, id: editing.reply.id, editing: true)
        }
      }
      if let index = approvalIndex(for: scoped ? chatID : nil),
        selected || approvals[index].chatID == chatID
      {
        let waiting = approvals[index]
        return .approval(waiting.request, id: waiting.reply.id, editing: false)
      }
      if let item = questions.first(where: { !scoped || $0.chatID == nil || $0.chatID == chatID }),
        selected || item.chatID == chatID {
        return .decision(item.question, id: item.reply.id)
      }
      if let index = compactionIndex(for: scoped ? chatID : nil),
        selected || compactions[index].chatID == chatID
      {
        let waiting = compactions[index]
        return .compaction(waiting.request, id: waiting.reply.id)
      }
      if let decision = limitDecisions[chatID] { return .limit(decision.reason, id: decision.id) }
      return nil
    }

    var turns: some Sequence<REPLTurn> {
      [chatTurns.values, btwTurns.values, conversationTurns.values].joined()
    }

    func interruptOperation(for chatID: UUID?) -> (id: REPLInterruptID, cancel: @Sendable () -> Void)? {
      let turn = turns.lazy.filter { chatID == nil || $0.ownerChatID == chatID }
        .max { $0.interrupt.rawValue < $1.interrupt.rawValue }
      if let summary, chatID == nil || summary.chatID == chatID,
        summary.interrupt.rawValue > (turn?.interrupt.rawValue ?? 0)
      {
        return (summary.interrupt, { summary.task.cancel() })
      }
      if let turn { return (turn.interrupt, { turn.task.cancel() }) }
      return nil
    }

    mutating func beginExit() {
      exiting = true
      restarts.removeAll()
      summary?.task.cancel()
      for turn in turns { turn.task.cancel() }
      for item in questions { item.reply.fail(CancellationError()) }
      questions.removeAll()
      cancelApprovals { _ in true }
      for pending in compactions { pending.reply.fail(CancellationError()) }
      compactions.removeAll()
    }

    /// Wake prompts without cancelling the owning run.
    mutating func interruptDecisions(for affected: Set<AgentPID>, reason: String) {
      approvals.removeAll { waiting in
        guard waiting.request.run.pid.map(affected.contains) == true else { return false }
        waiting.reply.resume(with: .deny(reason: reason))
        return true
      }
      if let waiting = editingApproval,
        waiting.request.run.pid.map(affected.contains) == true {
        waiting.reply.resume(with: .deny(reason: reason))
        editingApproval = nil
      }
      compactions.removeAll { waiting in
        guard waiting.request.run.pid.map(affected.contains) == true else { return false }
        waiting.reply.resume(with: .continueWithoutCompacting)
        return true
      }
    }

    mutating func cancelApprovals(matching matches: (ApprovalRequest) -> Bool) {
      approvals.removeAll { waiting in
        guard matches(waiting.request) else { return false }
        waiting.reply.fail(CancellationError())
        return true
      }
      if let waiting = editingApproval, matches(waiting.request) {
        waiting.reply.fail(CancellationError())
        editingApproval = nil
      }
    }
  }

  /// What a command may change under a running turn, taken before it runs
  /// so the person can be told how the change and the run meet.
  private struct REPLCommandSnapshot {
    let chatID: UUID
    let title: String
    let messages: [AgentMessage]
    let agent: AgentDefinition
    let directory: String

    init(session: REPLSession) {
      chatID = session.id
      title = session.title
      messages = session.history.messages
      agent = session.profile.agentDefinition
      directory = FileManager.default.currentDirectoryPath
    }
  }

  /// The value state a slash command may change. Commands run on a child task
  /// so Ctrl+C can cancel them while the event loop remains the sole owner of
  /// the live REPL state.
  struct REPLCommandResult: Sendable {
    var session: REPLSession
    var configuration: MaiConfiguration?
    var catalogs: [MCPServerCatalog]
    var exits: Bool
  }

  /// What a chat holds once a run that started from `sent` comes back with
  /// `result`. Usually nothing touched the chat meanwhile and the run's
  /// transcript is the chat. When the person edited it during the run, their
  /// edits stay and the run's additions follow. If they removed the prompt
  /// that started the run, its reply is discarded with it.
  static func mergedTranscript(
    current: [AgentMessage], sent: [AgentMessage], result: [AgentMessage]
  ) -> [AgentMessage] {
    AgentTranscriptEditor.mergeCompletedRun(current: current, sent: sent, result: result)
  }

  /// The REPL is one loop over one stream of events. Typed lines arrive from
  /// a thread of their own, so the prompt stays on screen while a turn runs;
  /// a turn ending, a tool asking for approval, and a change in the process
  /// table arrive on the same stream. On a terminal the prompt lives on two
  /// reserved rows under the output (`TerminalScreen`); piped input keeps the
  /// one-line-at-a-time behaviour, where a turn finishes before the next line
  /// is read.
  /// Only the event consumer mutates this state. Background tasks report back via the stream.
  final class REPLDriver {
    private var workspace: AgentChatWorkspace
    private var store: AgentChatStore
    private let home: AgentHome
    private var project: AgentProject
    private let runtime: AgentRuntime
    private let plugins: PluginRegistry
    private let ocrProvider: any OCRProvider
    private var configuration: MaiConfiguration?
    private var catalogs: [MCPServerCatalog]
    private let services: REPLServices
    private let remoteTools: RemoteWorkspaceTools
    private let pmaiBridge: PmaiCommandBridge
    private let promptFileAccess: PromptFileAccess
    private let terminal: TerminalWriter
    private let startup: CLIStartupTiming

    private var session: REPLSession
    private let localProfile: SessionProfile
    private let remoteServer: RemoteREPLServer
    private let editor: TerminalLineEditor
    private let aliases: CommandAliasStore
    private let continuation: AsyncStream<REPLEvent>.Continuation
    private var eventIterator: AsyncStream<REPLEvent>.Iterator
    private let quotaMonitor: REPLQuotaMonitor
    private lazy var interruptHandler = TerminalInterruptHandler { [continuation] in
      continuation.yield(.interrupt($0, endedInput: $1))
    }
    private lazy var reader = REPLInputReader(
      editor: editor,
      continuation: continuation,
      interrupt: { [interruptHandler] in interruptHandler.requestInterrupt(endedInput: true) })
    private lazy var screen = TerminalScreen()
    private var supervisorFeed: Task<Void, Never>?
    private var remoteReturnChatID: UUID?
    private var shellTabs: [UUID: LocalShell] = [:]
    private var remoteShell: ACPRemoteHost?
    private let remoteChat = RemoteREPLChat()
    private var agentsMarkdownChoice: (directory: URL, mode: AgentsMDMode, approved: Bool)?
    private var announcedAttention: Set<UUID> = []
    // One process per chat, not per turn: a background agent started three
    // turns ago is still the current run's child, so it stays collectable,
    // and a message typed while a turn runs has a pid to wait in.
    private var chatProcessIDs: [UUID: AgentPID] = [:]
    private var fileAccessLogs: [UUID: FileAccessLog]
    // Chats whose saved agents were put back in the process table this
    // session: once is enough, and clearing the table must not bring them
    // back.
    private var restoredChatIDs: Set<UUID> = []
    private var deferredEvents: [REPLEvent] = []
    private let supervisorUpdates = REPLSupervisorUpdates()
    private let progressClock = ContinuousClock()
    private var nextSubagentSave = ContinuousClock.now
    private var pendingChildUpdates = Set<AgentPID>()
    private var delayedSave: Task<Void, Never>?
    private var loop = REPLLoop()
    private var voiceSession: VoiceSession?
    private var voiceID = UUID()
    private var voicePID: AgentPID?
    private var voiceChatID: UUID?
    private var voiceHistory: [AgentMessage] = []
    private var voiceContextCount = 0
    private var voiceDiscardAfterCancel = false
    private var activityWasInterrupted = false
    private var visibleChatID: UUID
    private var savedForks: (rootID: UUID, projectID: UUID, entries: [REPLForkTree.Entry])?
    private var checkoutBranch: String?
    private var remoteGitStatus: (provider: ProviderID, cwd: String, branch: String?, box: String?)?
    private var tabs: [UUID]
    private var finishedTabs: Set<UUID> = []
    private var usesChatTabs = false
    private var pendingThen: [UUID?: [String]] = [:]
    private var pendingAliases: [UUID?: [REPLAliasLine]] = [:]
    private var registeredInterrupt: REPLInterruptID?
    private var agentPageRevisions: [AgentPID: UInt64] = [:]
    private var agentHistoryWindows: [AgentPID: ChatHistoryWindow] = [:]
    private var messageViewHistory: (id: UUID, updatedAt: Date, messages: [AgentMessage])?
    private var exitDeadline: Task<Void, Never>?

    init(
      workspace: AgentChatWorkspace,
      store: AgentChatStore,
      home: AgentHome,
      project: AgentProject,
      historyURL: URL,
      runtime: AgentRuntime,
      plugins: PluginRegistry,
      ocrProvider: any OCRProvider,
      configuration: MaiConfiguration?,
      catalogs: [MCPServerCatalog],
      services: REPLServices,
      remoteTools: RemoteWorkspaceTools,
      pmaiBridge: PmaiCommandBridge,
      promptFileAccess: PromptFileAccess,
      terminal: TerminalWriter,
      startup: CLIStartupTiming
    ) {
      self.workspace = workspace
      self.store = store
      self.home = home
      self.project = project
      self.runtime = runtime
      self.plugins = plugins
      self.ocrProvider = ocrProvider
      self.configuration = configuration
      self.catalogs = catalogs
      self.services = services
      self.remoteTools = remoteTools
      self.pmaiBridge = pmaiBridge
      self.promptFileAccess = promptFileAccess
      self.terminal = terminal
      self.startup = startup
      let session = REPLSession(chat: workspace.selectedChat!)
      self.session = session
      localProfile = session.profile
      visibleChatID = session.id
      tabs = [session.id]
      fileAccessLogs = [session.id: session.fileAccessLog]
      let executable = (try? LocalExecutable.resolve(platformCommandLineArguments(environment: ProcessInfo.processInfo.environment)[0]))
        ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
      remoteServer = RemoteREPLServer(home: home, executable: executable)
      editor = TerminalLineEditor(historyURL: historyURL)
      aliases = CommandAliasStore(home: home)
      let (events, continuation) = AsyncStream<REPLEvent>.makeStream()
      self.continuation = continuation
      eventIterator = events.makeAsyncIterator()
      quotaMonitor = REPLQuotaMonitor(store: services.providerStatus)
    }

    func run() async {
      startup.mark("REPL entered")
      do { try await AwakeController.shared.setEnabled(configuration?.awake ?? false) }
      catch { await terminal.line("awake: \(error.localizedDescription)", to: .standardError) }
      await logDiagnosticConfiguration(
        session: session, configuration: configuration, runtime: runtime, services: services)
      let reminderAlerts = Task { [home, terminal] in
        await deliverReminderAlerts(store: ReminderStore(directory: home.rootURL), terminal: terminal)
      }
      defer { reminderAlerts.cancel() }
      if configuration?.providers.isEmpty != false {
        await terminal.line(aboutMessage)
      } else {
        await terminal.line("pmai — MaiCore agent REPL")
      }
      await terminal.line(
        "Project: \(project.displayName) · \(abbreviatedPath(project.workingDirectory)) · /project shows more"
      )
      await terminal.line(
        "Type /help for commands. \(promptIdentity(session, endpoints: services.providerBaseURLs)) · \(session.title)")
      let earlier = workspace.chats.filter { $0.id != session.id && $0.hasConversation }
      if !earlier.isEmpty {
        await terminal.line(
          "\(earlier.count) earlier chat\(earlier.count == 1 ? "" : "s") in this project: /chat list shows them, /chat use N switches."
        )
      }

      defer { quotaMonitor.cancel() }
      let continuation = self.continuation
      let reader = self.reader
      if let screen {
        screen.configure(ui: tintedUI(configuration?.ui ?? .init(), project: project))
        screen.activate()
        TerminalScreen.install(screen)
        editor.install(surface: screen)
        await terminal.attach(screen: screen, supervisor: runtime.supervisor)
        await installInteractiveRunHost(screen: screen, inputGate: editor.inputGate)
        await services.approvalHandler.setPrompter { request in
          // Stream iteration wakes when the waiting agent's task is cancelled.
          let (decisions, pending) = AsyncThrowingStream<ApprovalDecision, any Error>.makeStream()
          let reply = REPLApprovalReply(pending)
          defer { continuation.yield(.approvalFinished(reply)) }
          if case .terminated = continuation.yield(.approval(request, reply)) {
            throw CancellationError()
          }
          var iterator = decisions.makeAsyncIterator()
          guard let decision = try await iterator.next() else { throw CancellationError() }
          try Task.checkCancellation()
          return decision
        }
      }
      if isatty(STDIN_FILENO) != 0 {
        try? await runtime.register(tool: AskUserTool { question, context in
          let (answers, pending) = AsyncThrowingStream<UserQuestion.Answer, any Error>.makeStream()
          let reply = REPLReply(pending)
          defer { continuation.yield(.questionFinished(reply)) }
          if case .terminated = continuation.yield(.question(question, context, reply)) {
            throw CancellationError()
          }
          var iterator = answers.makeAsyncIterator()
          guard let answer = try await iterator.next() else { throw CancellationError() }
          return answer
        })
        await services.approvalHandler.setCompactionPrompter { request in
          let (decisions, pending) = AsyncThrowingStream<AutocompactionDecision, any Error>.makeStream()
          let reply = REPLCompactionReply(pending)
          defer { continuation.yield(.compactionFinished(reply)) }
          if case .terminated = continuation.yield(.compaction(request, reply)) {
            throw CancellationError()
          }
          var iterator = decisions.makeAsyncIterator()
          guard let decision = try await iterator.next() else { throw CancellationError() }
          try Task.checkCancellation()
          return decision
        }
      }
      supervisorFeed = Task { [runtime, supervisorUpdates] in
        for await change in await runtime.supervisor.events() {
          if supervisorUpdates.insert(change) {
            Task {
              try? await Task.sleep(for: .milliseconds(100))
              continuation.yield(.supervisor)
            }
          }
        }
      }
      editor.onVoiceControl = { continuation.yield(.voiceControl($0)) }
      for tool in VoiceAgentTools.tools(supervisor: runtime.supervisor) {
        try? await runtime.register(tool: tool, replacingExisting: true)
      }
      if screen != nil {
        let switchTab: @Sendable (REPLTabSelection) -> Void = { selection in
          let handled = DispatchSemaphore(value: 0)
          if case .terminated = continuation.yield(.switchTab(selection, reply: { handled.signal() })) {
            return
          }
          handled.wait()
        }
        editor.onTabSwitch = switchTab
        editor.onAgentSwitch = { selection in
          let handled = DispatchSemaphore(value: 0)
          if case .terminated = continuation.yield(.switchAgent(selection, reply: { handled.signal() })) {
            return
          }
          handled.wait()
        }
        editor.onViewCommand = { argument, tab in
          let handled = DispatchSemaphore(value: 0)
          if case .terminated = continuation.yield(.viewCommand(argument, tab: tab, reply: { handled.signal() })) {
            return
          }
          handled.wait()
        }
      }

      await restoreSavedSubagents()
      reader.start()
      await releaseReader(workspace: workspace)
      startup.mark("prompt input released")

      while true {
        let event: REPLEvent
        if !deferredEvents.isEmpty { event = deferredEvents.removeFirst() }
        else if let incoming = await eventIterator.next() { event = incoming }
        else { break }
        if await dispatchEvent(event) { break }
        if loop.exiting { continue }
        await startRestarts()
        var exits = false
        // Turns must have settled their transcripts, and background children
        // must also have finished, before the next line reaches the dispatcher.
        loop.drainingThen = true
        while !loop.exiting, deferredEvents.isEmpty, modalPrompt(for: session.id) == nil,
          (!aliasLines.isEmpty || !thenLines.isEmpty)
        {
          // The first alias action behaves like typed input (including /stop
          // during a turn). Subsequent actions wait for the preceding work.
          if aliasLines.first?.startsInvocation != true {
            guard !loop.hasTurns, await runtime.supervisor.liveProcesses().allSatisfy({
              // Chat roots may have been allocated by /queue before their first
              // turn. With no REPL turn in flight, these are idle placeholders.
              $0.depth == 0 && chatProcessIDs.values.contains($0.pid)
            }) else { break }
          }
          let line: String
          let focus = loop.focus
          let previousCommand = loop.addressedCommand
          var restoreTarget = false
          if !aliasLines.isEmpty {
            let action = aliasLines.removeFirst()
            line = action.text
            do { try aliases.validateExecution(line) }
            catch {
              aliasLines.removeAll()
              await terminal.note("alias: \(error.localizedDescription)", tone: .error)
              break
            }
            if let target = action.target {
              restoreTarget = true
              loop.addressedCommand = (target, loop.inputFocus)
              loop.focus = action.focus
            }
            loop.runningAlias = true
          } else {
            line = thenLines.removeFirst()
            await terminal.note("then: \(line)")
          }
          let shouldExit = await dispatchEvent(.line(line, heredoc: false, promptID: nil))
          loop.runningAlias = false
          if restoreTarget {
            loop.focus = focus
            loop.addressedCommand = previousCommand
          }
          if shouldExit {
            exits = true
            break
          }
        }
        loop.drainingThen = false
        if exits { break }
        await publishRemoteChats()
        await releaseIfIdle(workspace: workspace)
      }

      exitDeadline?.cancel()
      loop.beginExit()
      reader.stop()
      await screen?.stopShellViews()
      for shell in shellTabs.values { await shell.stop() }
      screen?.deactivate()
      try? await AwakeController.shared.setEnabled(false)
      await stopVoice()
      await runtime.supervisor.shutdownLocalProcesses()
      await remoteServer.stop()
      await ForwirohRemote.shared.close()
      await MaiRunTerminalHost.shared.install(runner: nil)
      services.modelCatalog.cancel()
      services.voiceCatalog.cancel()
      supervisorFeed?.cancel()
      delayedSave?.cancel()
      continuation.finish()
      await services.approvalHandler.setPrompter(nil)
      await services.approvalHandler.setCompactionPrompter(nil)
      await recordSubagents()
      workspace.upsert(session.chat, selecting: true)
      await saveWorkspace(&workspace, store: store, terminal: terminal, closing: true)
      await terminal.attach(screen: nil)
      editor.install(surface: nil)
      TerminalScreen.install(nil)
    }

    /// Hands the loop's state to `pmai_run`, so a command the model runs
    /// starts from the same session, configuration and MCP catalogs the next
    /// typed command will see.
    private func shareStateWithPmaiTools(for chatID: UUID? = nil) {
      let id = chatID ?? session.id
      guard let owner = id == session.id ? session : workspace.chats.first(where: { $0.id == id }).map(REPLSession.init)
      else { return }
      pmaiBridge.sync(
        session: owner,
        configuration: configuration,
        catalogs: catalogs,
        chatProcess: chatProcessIDs[id])
    }
    /// Takes back what a command the model ran changed, so the loop keeps it
    /// instead of writing its own older copy over the saved file. A theme the
    /// tool applied repaints here, since the command's own terminal was a
    /// collector rather than the screen.
    private func adoptPmaiToolChanges(for chatID: UUID? = nil) async {
      let id = chatID ?? session.id
      guard let changes = pmaiBridge.takeChanges(for: id) else { return }
      if id == session.id {
        changes.apply(to: &session, configuration: &configuration, catalogs: &catalogs)
      } else {
        if let profile = changes.profile, var chat = workspace.chats.first(where: { $0.id == id }) {
          chat.assignPrimaryAgent(profile.agentDefinition, resettingTranscript: false)
          workspace.upsert(chat)
        }
        if changes.configurationChanged { configuration = changes.configuration }
        if let updated = changes.catalogs { catalogs = updated }
      }
      await terminal.configureColors(configuration?.ui ?? .init())
    }

    private var promptChatScope: UUID? { usesChatTabs ? session.id : nil }
    private var thenLines: [String] {
      get { pendingThen[promptChatScope, default: []] }
      _modify { yield &pendingThen[promptChatScope, default: []] }
    }
    private var aliasLines: [REPLAliasLine] {
      get { pendingAliases[promptChatScope, default: []] }
      _modify { yield &pendingAliases[promptChatScope, default: []] }
    }
    // A selected tab can have a different live run from the tab we just left.
    private var activeTurn: REPLTurn? { chatProcessIDs[session.id].flatMap { loop.chatTurns[$0] } }
    private var interruptOperation: (id: REPLInterruptID, cancel: @Sendable () -> Void)? {
      loop.interruptOperation(for: usesChatTabs ? session.id : nil)
    }

    private func restoreInterruptTarget() {
      if let registered = registeredInterrupt { interruptHandler.suspend(registered) }
      let operation = interruptOperation
      registeredInterrupt = operation?.id
      if let operation { interruptHandler.restore(operation.id, cancellation: operation.cancel) }
      if let chop = loop.chatChop { interruptHandler.restore(chop.interrupt) {} }
      if let rewind = loop.chatRewind { interruptHandler.restore(rewind.interrupt) {} }
    }

    private func modalPrompt(for chatID: UUID) -> REPLModalPrompt? {
      loop.modalPrompt(for: chatID, selected: chatID == session.id, scoped: usesChatTabs)
    }

    private func chatOwningProcess(_ pid: AgentPID?) async -> UUID? {
      guard let pid else { return nil }
      if let owner = loop.turn(for: pid)?.ownerChatID { return owner }
      let tree = await runtime.supervisor.tree()
      var process = tree.info(pid)
      while let parent = process?.parent {
        if let owner = loop.turn(for: parent)?.ownerChatID { return owner }
        process = tree.info(parent)
      }
      return chatProcessIDs.first(where: { $0.value == process?.pid })?.key
    }

    private func loadSessionHistory() async -> Bool {
      guard session.historyWindow != nil else { return true }
      let id = session.id
      let currentStore = store
      do {
        guard
          let chat = try await Task.detached(
            priority: .userInitiated,
            operation: {
              try currentStore.loadChatHistory(id: id)
            }
          ).value
        else { return false }
        session.history = AgentTranscript(messages: chat.messages)
        session.subagents = chat.subagents
        session.commands = chat.commands
        session.diagnostics = chat.diagnostics
        session.historyWindow = nil
        session.historyContextSize = nil
        session.historyChanges = chat.historyChanges
        return true
      } catch {
        await terminal.line(
          "Could not load the complete chat: \(error.localizedDescription)", to: .standardError)
        return false
      }
    }


    private func tabTitleOverride(for id: UUID) -> String? {
      loop.tabTitles[id] ?? loop.chatTitles[id]
    }

    private func tabBar() -> [TerminalChatTabs.Tab] {
      var workingTabs = Set(loop.turns.lazy.map(\.ownerChatID))
      workingTabs.formUnion(loop.restarts.map(\.turn.ownerChatID))
      if let summary = loop.summary { workingTabs.insert(summary.chatID) }
      return tabs.compactMap { id in
        let title: String
        if id == session.id {
          title = AgentChat.isPlaceholderTitle(session.title) ? AgentChat.placeholderTitle : session.title
        } else if let chat = workspace.chats.first(where: { $0.id == id }) {
          title = chat.displayTitle
        } else { return nil }
        let status: TerminalChatTabs.Status = if modalPrompt(for: id) != nil { .waiting }
          else if workingTabs.contains(id) { .working }
          else if finishedTabs.contains(id) { .finished }
          else { .idle }
        return TerminalChatTabs.Tab(id: id, title: tabTitleOverride(for: id) ?? title, status: status)
      }
    }

    private func markTabFinished(_ id: UUID) {
      if id != session.id, tabs.contains(id) { finishedTabs.insert(id) }
    }

    private func refreshConversation(processSnapshot: [AgentProcessInfo]? = nil) async {
      if voiceSession != nil, await runtime.internetAccessPolicy().isOffline,
        configuration?.voice.input == "openai" || configuration?.voice.output == "openai" {
        await stopVoice()
      }
      if visibleChatID != session.id {
        if !tabs.contains(session.id) {
          loop.tabTitles[visibleChatID] = nil
          if let index = tabs.firstIndex(of: visibleChatID) { tabs[index] = session.id }
          else { tabs.append(session.id) }
        }
        visibleChatID = session.id
        loop.focus = .main
        activityWasInterrupted = false
        restoreInterruptTarget()
      }
      let availableChats = Set(workspace.chats.map(\.id))
      tabs.removeAll { $0 != session.id && !availableChats.contains($0) }
      if let voiceChatID, !tabs.contains(voiceChatID) { await stopVoice() }
      if !finishedTabs.isEmpty {
        finishedTabs.remove(session.id)
        finishedTabs.formIntersection(tabs)
      }
      let processes: [AgentProcessInfo]
      if let processSnapshot { processes = processSnapshot }
      else { processes = await conversationTabs() }
      if case .agent(let pid) = loop.focus, !processes.contains(where: { $0.pid == pid }) {
        loop.focus = .main
      }
      if session.historyWindow == nil, session.history.count > 64,
        session.historyChanges.isCommitted(count: session.history.count),
        activeTurn?.chatID != session.id,
        loop.summary?.chatID != session.id,
        loop.conversationTurns.values.allSatisfy({ $0.chatID != session.id })
      {
        let currentStore = store
        let id = session.id
        if let page = try? await Task.detached(
          priority: .utility,
          operation: {
            try currentStore.loadChatPage(id: id)
          }
        ).value {
          let size = session.historyContextSize ?? AgentContextSize(messages: session.history.messages)
          session.history = AgentTranscript(messages: page.messages)
          session.historyContextSize = size
          session.historyWindow = page.historyWindow
          session.subagents = page.subagents
          workspace.upsert(session.chat)
          await runtime.supervisor.releaseFinishedTranscripts(page.subagents)
        }
      }
      guard let screen else { return }
      let focused: AgentPID? = if case .agent(let pid) = loop.focus { pid } else { nil }
      screen.setChatTabs(tabBar(), selected: session.id, subtabs: .init(processes, focused: focused))
      screen.watchViewDiffs(in: AgentExecutionScope.directory)
      if screen.viewShowsSessions { screen.updateViewSessions(sessionTree(processes)) }
      if screen.viewShowsForks { screen.updateViewForks(await forkTree()) }
      if !screen.viewNeedsMessages || session.historyWindow == nil { messageViewHistory = nil }
      if let window = session.historyWindow, window.range.isEmpty {
        let currentStore = store
        let id = session.id
        do {
          if let page = try await Task.detached(
            priority: .userInitiated,
            operation: {
              try currentStore.loadChatPage(id: id)
            }
          ).value {
            session.history = AgentTranscript(messages: page.messages)
            session.historyWindow = page.historyWindow
          }
        } catch { await terminal.line(error.localizedDescription, to: .standardError) }
      }
      if case .agent(let pid) = loop.focus {
        let id = "agent:\(pid.rawValue)"
        // Live tabs already retain the stream. Only a cold tab needs its
        // messages. Recheck a paged tab's bounds when its transcript grows.
        let retained = screen.hasConversation(id)
        if retained { screen.selectConversation(id, messages: []) }
        let revision = processes.first { $0.pid == pid }?.transcriptRevision
        if !retained || (screen.historyWindow != nil && agentPageRevisions[pid] != revision),
          let page = try? await runtime.supervisor.transcriptPage(
            pid, before: agentHistoryWindows[pid]?.range.upperBound)
        {
          agentPageRevisions[pid] = revision
          agentHistoryWindows[pid] = page.window
          if !retained {
            screen.selectConversation(
              id, messages: session.redactor?.unredact(page.messages) ?? page.messages, window: page.window)
          }
          screen.configureHistory(
            window: page.window, totalCount: page.window?.totalCount ?? page.messages.count
          ) { [continuation] direction in
            continuation.yield(.historyPage(direction))
          }
        }
      } else {
        screen.selectConversation(
          "chat:\(session.id)", messages: session.history.messages, window: session.historyWindow)
        screen.configureHistory(
          window: session.historyWindow,
          totalCount: session.historyWindow?.totalCount ?? session.history.count
        ) { [continuation] direction in
          continuation.yield(.historyPage(direction))
        }
      }
      if screen.viewNeedsMessages {
        let messages: [AgentMessage]
        if case .agent(let pid) = loop.focus {
          let transcript = await runtime.supervisor.transcript(pid)
          messages = session.redactor?.unredact(transcript) ?? transcript
        } else if let turn = activeTurn, turn.chatID == session.id {
          let transcript = await runtime.supervisor.transcript(turn.pid)
          messages = mergedTranscript(
            current: session.history.messages, sent: turn.sent,
            result: turn.redactor?.unredact(transcript) ?? transcript)
        } else if session.historyWindow != nil {
          if messageViewHistory?.id != session.id || messageViewHistory?.updatedAt != session.updatedAt {
            let currentStore = store
            let id = session.id
            do {
              let chat = try await Task.detached(priority: .userInitiated) {
                try currentStore.loadChatHistory(id: id)
              }.value
              messageViewHistory = (id, session.updatedAt, chat?.messages ?? session.history.messages)
            } catch {
              await terminal.line("Could not load the complete chat: \(error.localizedDescription)", to: .standardError)
              return
            }
          }
          messages = messageViewHistory?.messages ?? session.history.messages
        } else {
          messages = session.history.messages
        }
        screen.updateViewMessages(messages)
      }
      if let scope = screen.viewTodoScope {
        screen.updateViewTodo(services.todo.current(in: scope).listing)
      }
      if screen.viewNeedsPrompt {
        if case .agent(let pid) = loop.focus {
          if await runtime.supervisor.info(pid)?.state.isTerminal == true {
            screen.updateViewPrompt(await runtime.supervisor.transcript(pid))
          }
        } else if activeTurn?.chatID != session.id {
          screen.updateViewPrompt(session.history.messages)
        }
      }
    }

    private func conversationTabs() async -> [AgentProcessInfo] {
      guard let root = chatProcessIDs[session.id] else { return [] }
      return await runtime.supervisor.tree().subtree(of: root).filter { !$0.isArchived }.sorted { $0.pid < $1.pid }
    }

    private func sessionTree(_ processes: [AgentProcessInfo]) -> TerminalSessionTree {
      let focusedPID: AgentPID? = if case .agent(let pid) = loop.focus { pid } else { nil }
      let title = AgentChat.isPlaceholderTitle(session.title) ? AgentChat.placeholderTitle : session.title
      return TerminalSessionTree(chatID: session.id, title: title,
        processes: processes, focusedPID: focusedPID)
    }

    private func forkTree() async -> String {
      let rootID = session.fork?.rootID ?? session.id
      let projectID = project.id
      if savedForks?.rootID != rootID || savedForks?.projectID != projectID {
        let source = home
        do {
          let entries = try await Task.detached(priority: .utility) {
            try REPLForkTree.savedEntries(home: source, rootID: rootID, excluding: projectID)
          }.value
          savedForks = (rootID, projectID, entries)
        } catch { return "Could not load forks. \(error.localizedDescription)" }
      }
      let cwd = project.workingDirectory
      let current = REPLForkTree.Entry(id: session.id, fork: session.fork, title: session.title,
        cwd: cwd, createdAt: session.createdAt)
      let local = workspace.chats.compactMap { chat -> REPLForkTree.Entry? in
        guard chat.id == rootID || chat.fork?.rootID == rootID else { return nil }
        return .init(id: chat.id, fork: chat.fork, title: chat.displayTitle, cwd: cwd, createdAt: chat.createdAt)
      }
      return REPLForkTree.render([current] + local + (savedForks?.entries ?? []),
        selected: session.id, root: rootID, cwd: cwd)
    }

    private func selectChatTab(_ id: UUID) async {
      guard id != session.id else { return }
      await recordSubagents()
      workspace.upsert(session.chat, selecting: true)
      guard let chat = workspace.chats.first(where: { $0.id == id }) else { return }
      let previous = session
      session = REPLSession(chat: chat)
      restoreChatFileAccess(previous: previous)
      session.runtimeConfiguration = previous.runtimeConfiguration
      workspace.upsert(session.chat, selecting: true)
      await restoreSavedSubagents()
    }

    private func newChatTab(title: String = "") async {
      await recordSubagents()
      workspace.upsert(session.chat, selecting: true)
      let chat = workspace.startNewChat(
        primaryAgent: session.profile.agentDefinition, title: title.isEmpty ? nil : title,
        keeping: Set(tabs))
      openChatTab(chat)
    }

    private func openChatTab(_ chat: AgentChat) {
      let previous = session
      session = REPLSession(chat: chat)
      session.runtimeConfiguration = previous.runtimeConfiguration
      tabs.append(chat.id)
      if !usesChatTabs {
        pendingThen[previous.id] = pendingThen.removeValue(forKey: nil)
        pendingAliases[previous.id] = pendingAliases.removeValue(forKey: nil)
      }
      usesChatTabs = true
    }

    private func canChangeTab() -> Bool {
      loop.chatChop == nil && loop.chatRewind == nil && loop.resetID == nil
        && loop.pendingQueueMessage == nil && loop.editingApproval == nil && remoteShell == nil
    }

    private var canShowPicker: Bool {
      screen?.isBufferMode == true && !loop.drainingThen && REPLRedirection.current == nil
    }

    private func presentDialog<Result: Sendable>(
      _ read: @escaping @Sendable (TerminalLineEditor, TerminalScreen, @escaping () -> Bool) -> Result?
    ) async -> Result? {
      guard let screen, loop.readerParked, !loop.readerEnded else { return nil }
      let previous = interruptOperation
      let result = await reader.present(interrupts: interruptHandler) { editor, cancelled in
        read(editor, screen, cancelled)
      }
      if let previous { interruptHandler.restore(previous.id, cancellation: previous.cancel) }
      return result
    }

    private func pick<Value: Equatable & Sendable>(
      _ title: String, items: [(value: Value, label: String)], current: Value? = nil,
      placement: TerminalListPicker.Placement = .centered,
      selectionChanged: (@Sendable (Value?) -> Void)? = nil
    ) async -> Value? {
      let picker = TerminalListPicker(title: title, labels: items.map(\.label),
        selected: items.firstIndex { $0.value == current } ?? 0, placement: placement)
      let selected = await pickRow(picker) { index in selectionChanged?(index.map { items[$0].value }) }
      return selected.map { items[$0.index].value }
    }

    private func pickRow(_ picker: TerminalListPicker, selectionChanged: (@Sendable (Int?) -> Void)? = nil)
      async -> TerminalListPicker.Choice?
    {
      guard !picker.labels.isEmpty else {
        await terminal.note("No choices available.")
        return nil
      }
      return await presentDialog { editor, screen, cancelled in
        editor.readPicker(picker, on: screen, selectionChanged: selectionChanged, cancelled: cancelled)
      }
    }

    private func showToolPicker(_ root: REPLToolPicker, on screen: TerminalScreen) async -> Bool {
      defer { screen.closeDialog() }
      if case .groups = root {
        do { _ = try await toolGroupCatalog(runtime: runtime, plugins: plugins, configuration: configuration) }
        catch {
          await terminal.line("error: \(error.localizedDescription)", to: .standardError)
          return false
        }
      }
      let restriction = await runtime.toolsAreEnabled()
        ? (await runtime.internetAccessPolicy().isOffline ? " · offline" : "") : " · tools globally off"
      let usage = await runtime.toolUsageSnapshot()
      var parent: TerminalListPicker?
      var previous: TerminalListPicker?
      var page = root
      while canShowPicker {
        let title = page.title(agent: session.profile.agentID)
        let rows = await page.rows(
          agent: session.profile.agentDefinition, groups: runtime.availableToolGroups(), usage: usage,
          tools: runtime.availableTools(), servers: configuration?.mcpServers ?? [])
        guard !rows.isEmpty else {
          await terminal.line(page.toggle == .server ? "No configured MCP servers." : "No tools available.")
          break
        }
        let labels = rows.map(\.label)
        var list = previous ?? TerminalListPicker(title: title + restriction, labels: labels, selected: 0,
          returnsOnEscape: parent != nil)
        list.updateLabels(labels)
        list.toggle = page.toggle
        let picker = list
        let result: TerminalDialogResult<TerminalListPicker.Choice>? = await presentDialog { editor, screen, cancelled in
          editor.readListDialog(picker, on: screen, keepsOpen: true, cancelled: cancelled) { .submit($0) }
        }
        guard let result else { break }
        guard let choice = result.value else {
          guard parent != nil else { break }
          previous = parent
          parent = nil
          page = root
          continue
        }
        let row = rows[choice.index]
        if page.toggle != .item, choice.action == .select {
          guard let group = row.group, !group.toolNames.isEmpty else {
            screen.showPickerFeedback(row.group == nil ? "Connect the server with Space to see its tools." : "This server has no tools.")
            previous = screen.activePicker
            continue
          }
          parent = screen.activePicker
          page = .members(group)
          previous = nil
          continue
        }
        guard let edit = row.edit else {
          screen.showPickerFeedback("This server is managed outside the configuration.")
          previous = screen.activePicker
          continue
        }
        let command = page.toggle == .server ? "/mcp" : "/tools"
        let outcome = await TerminalWriter.$dialogFeedback.withValue(screen.showPickerFeedback) {
          await executeCommand(command + " " + edit, name: command, argument: edit, resumeInput: false)
        }
        if outcome.interrupted { return true }
        previous = screen.activePicker
      }
      return false
    }

    private func browseHelp(_ argument: String, detailed: Bool) async -> Bool {
      guard canShowPicker, loop.readerParked, loop.addressedCommand == nil,
        argument != "-t", !argument.hasPrefix("-t ") else { return false }
      let settings = try? await currentSetSettings(profile: session.profile, configuration: configuration,
        runtime: runtime, approvalHandler: services.approvalHandler)
      guard let browser = HelpBrowser(argument, detailed: detailed, settings: settings ?? [],
        profile: session.profile) else { return false }
      let draft = await presentDialog { editor, screen, cancelled in
        editor.readHelp(browser, on: screen, cancelled: cancelled)
      }
      if let draft { editor.recoverInput(draft) }
      await releaseIfIdle(workspace: workspace)
      return true
    }

    private func pickSetting(previous: TerminalListPicker?) async -> String? {
      guard let lines = await settingsForDisplay(
        profile: session.profile, configuration: configuration, runtime: runtime,
        approvalHandler: services.approvalHandler, terminal: terminal
      ) else { return nil }
      let config = configuration ?? .init()
      let settings = lines.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        .compactMap { REPLSettingPicker(line: $0, ui: config.ui) }
      let labels = settings.map(\.label)
      var list = previous ?? TerminalListPicker(title: "Select a setting", labels: labels, selected: 0)
      list.updateLabels(labels)
      list.editable = Set(labels.indices)
      let picker = list
      let voiceBackends = await plugins.voiceProviderKinds()
      return await presentDialog { editor, screen, cancelled in
        let result: TerminalDialogResult<String>? = editor.readListDialog(
          picker, on: screen, keepsOpen: true, cancelled: cancelled
        ) { choice in
          guard let parent = screen.activePicker else { return nil }
          let result = settings[choice.index].read(editor: editor, screen: screen, config: config,
            voiceBackends: voiceBackends, cancelled: cancelled)
          if case .submit = result {
            guard !cancelled(), screen.showDialog(.list(parent)) else { return nil }
          }
          return result
        }
        return result?.value
      }
    }

    private func pickTheme(on screen: TerminalScreen) async -> String? {
      let original = configuration?.ui ?? .init()
      let directory = services.themesDirectory
      let themes = TerminalTheme.names(directory: directory, color: original.color).compactMap { name in
        (try? TerminalTheme.load(name, directory: directory, ui: original, requiredColor: original.color))
          .map { (name: name, ui: $0) }
      }
      let palettes = Dictionary(uniqueKeysWithValues: themes.map { ($0.name, tintedUI($0.ui, project: project)) })
      let baseline = tintedUI(original, project: project)
      let current = themes.first { $0.ui == original }?.name
      var items = themes.map { (value: $0.name, label: $0.name) }
      if current == nil, !items.isEmpty { items.insert(("", "Current colors"), at: 0) }
      let selected = await pick("Select a theme", items: items, current: current ?? "",
        placement: .top(row: 2, column: 2, maxItems: 4)) { name in
        screen.configure(ui: name.flatMap { palettes[$0] } ?? baseline)
      }
      guard let selected, !selected.isEmpty else {
        screen.configure(ui: baseline)
        return nil
      }
      return "use \(selected)"
    }

    private func pickArgument(_ choices: REPLCommandPicker, ignoringCurrent: Bool = false) async -> String? {
      let items = choices.items
      let picker = TerminalListPicker(title: choices.title, labels: items.map(\.label),
        selected: items.firstIndex { $0.value == choices.current } ?? 0,
        editable: Set(items.indices.filter { items[$0].editArgument != nil }))
      guard let choice = await pickRow(picker) else { return nil }
      let item = items[choice.index]
      if choice.action == .edit { return item.editArgument }
      guard !ignoringCurrent || item.value != choices.current else { return nil }
      return choices.argument(for: item.value)
    }

    private func resolveMessageArgument(_ argument: String, messages: [AgentMessage]) async -> String? {
      guard canShowPicker, let choices = messagePicker(argument, messages: messages) else { return argument }
      return await pickArgument(choices)
    }

    private func switchChatTab(_ selection: REPLTabSelection, title: String = "") async {
      guard canChangeTab() else {
        await terminal.note("Finish the current prompt or leave the remote shell before switching tabs.")
        return
      }
      let previousID = session.id
      switch selection {
      case .new:
        await newChatTab(title: title)
      case .fork:
        guard let chat = await snapshotFork(title: title) else { return }
        workspace.upsert(chat, selecting: true)
        openChatTab(chat)
        await restoreSavedSubagents()
        await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
      case .close(let id):
        guard let index = tabs.firstIndex(of: id ?? session.id) else { return }
        if id != nil { await confirmCloseChatTab(at: index) }
        else { await closeChatTab(at: index) }
        return
      case .closeAgent(let chatID, let pid):
        await closeAgentTab(chatID: chatID, pid: pid)
        return
      case .slot(let number):
        guard number > 0, number <= tabs.count else {
          await terminal.note("No tab \(number). Use /tab list to see open tabs.")
          return
        }
        await selectChatTab(tabs[number - 1])
      case .chat(let id):
        guard tabs.contains(id) else { return }
        await selectChatTab(id)
      case .menu(let id, let column):
        await showChatTabMenu(id, column: column)
        return
      }
      if session.id != previousID { await refreshChatIdentity() }
      screen?.focusPrompt()
      if screen?.isBufferMode != true {
        let title = loop.tabTitles[session.id] ?? session.chat.displayTitle
        await terminal.line("Tab \((tabs.firstIndex(of: session.id) ?? 0) + 1): \(title)")
      }
      await refreshStatus()
    }

    private func startSummary(_ argument: String) async {
      guard loop.summary == nil else {
        await terminal.note("A summary is already running. Ctrl+C cancels it.")
        return
      }
      let id = UUID()
      let source = session
      let compactPrompt = configuration?.prompts?.compact
      let recapPrompt = configuration?.prompts?.recap
      let redirection = REPLRedirection.current
      let destination = usesChatTabs ? "chat:\(source.id)" : nil
      let task = Task { [runtime, terminal, continuation] in
        var result = source
        await withTaskCancellationHandler {
          await TerminalConversationScope.$id.withValue(destination) {
            await handleChatCommand(
              argument, session: &result, runtime: runtime,
              compactPrompt: compactPrompt, recapPrompt: recapPrompt,
              terminal: terminal, announceCompaction: false)
          }
        } onCancel: {
          redirection?.cancel()
        }
        continuation.yield(.summaryFinished(
          id, Task.isCancelled || result.history.messages == source.history.messages ? nil : result.history.messages))
      }
      let interrupt = interruptHandler.activate { task.cancel() }
      registeredInterrupt = interrupt
      loop.summary = REPLSummary(
        id: id, task: task, interrupt: interrupt, chatID: source.id,
        sent: source.history.messages, pendingContent: source.pendingContent,
        redirection: redirection)
      await refreshStatus()
    }

    private func showChatTabMenu(_ id: UUID, column: Int) async {
      guard let tab = tabBar().first(where: { $0.id == id }), canShowPicker else { return }
      enum Command: String, CaseIterable {
        case compact = "Compact chat"
        case interrupt = "Interrupt agents"
        case clear = "Clear buffer"
        case fork = "Fork into new tab"
        case close = "Close tab…"
      }
      let items = Command.allCases.map { (value: $0, label: $0.rawValue) }
      guard let command = await pick(tab.title, items: items,
        placement: .top(row: 2, column: column, maxItems: items.count)) else { return }

      switch command {
      case .interrupt:
        await interruptChatTab(id)
      case .close:
        if let index = tabs.firstIndex(of: id) { await confirmCloseChatTab(at: index) }
      case .compact, .clear, .fork:
        await switchChatTab(.chat(id))
        guard session.id == id else { return }
        switch command {
        case .compact:
          if await loadSessionHistory() { await startSummary("compact") }
        case .clear:
          if case .agent = loop.focus { await switchAgent(.session(chatID: id, pid: nil)) }
          await terminal.clearScreen()
        case .fork:
          await switchChatTab(.fork)
        default: break
        }
      }
    }

    private func interruptChatTab(_ id: UUID) async {
      let turns = loop.turns.filter { $0.ownerChatID == id }
      let root = chatProcessIDs[id]
      let live = if let root {
        await runtime.supervisor.tree().subtree(of: root).contains { !$0.state.isTerminal }
      } else { false }
      let restarting = loop.restarts.contains { $0.turn.ownerChatID == id }
      let summary = loop.summary.flatMap { $0.chatID == id ? $0 : nil }
      guard live || !turns.isEmpty || restarting || summary != nil else {
        await terminal.note("No running agents in this tab.")
        return
      }
      cancelTurns(turns)
      loop.restarts.removeAll { $0.turn.ownerChatID == id }
      summary?.task.cancel()
      var stopped = Set(turns.map(\.pid))
      if let root { stopped.formUnion(await runtime.supervisor.stop(root, reason: "Cancelled")) }
      cancelAgentPrompts(for: stopped)
      await refreshStatus()
    }

    private func cancelTurns(_ turns: [REPLTurn]) {
      for var turn in turns {
        turn.restartPrompt = nil
        loop.update(turn)
        turn.task.cancel()
      }
    }

    private func cancelAgentPrompts(for stopped: Set<AgentPID>) {
      loop.cancelApprovals { $0.run.pid.map(stopped.contains) ?? false }
      loop.compactions.removeAll { waiting in
        guard waiting.request.run.pid.map(stopped.contains) == true else { return false }
        waiting.reply.resume(with: .cancelRun)
        return true
      }
    }

    private func closeAgentTab(chatID: UUID, pid: AgentPID) async {
      guard chatID == session.id,
        let process = await conversationTabs().first(where: { $0.pid == pid && $0.depth > 0 })
      else { return }
      let restarting = loop.restarts.contains { $0.turn.pid == pid }
      if !process.state.isTerminal || loop.turn(for: pid) != nil || restarting {
        let title = visibleUITitle(process.displayName)
        let choices = [(value: false, label: "Cancel"), (value: true, label: "Interrupt and close")]
        guard await pick("Interrupt and close agent \(pid) “\(title)”?", items: choices) == true else { return }
        let branch = Set(await runtime.supervisor.tree().subtree(of: pid).map(\.pid))
        cancelTurns(loop.turns.filter { branch.contains($0.pid) })
        loop.restarts.removeAll { branch.contains($0.turn.pid) }
        let stopped = Set(await runtime.supervisor.stop(pid, reason: "Closed agent tab"))
        if stopped.isEmpty, await runtime.supervisor.info(pid)?.state.isTerminal == false {
          await terminal.note("Could not interrupt agent \(pid).")
          return
        }
        cancelAgentPrompts(for: stopped)
      }
      guard await runtime.supervisor.archiveProcess(pid) else { return }
      if case .agent(let focused) = loop.focus, focused == pid { loop.focus = .main }
      await recordSubagents(only: [chatID])
      workspace.upsert(session.chat, selecting: true)
      await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
      screen?.focusPrompt()
      await refreshStatus()
    }

    private func confirmCloseChatTab(at index: Int) async {
      if screen?.isBufferMode == true {
        await parkReader()
        let title = tabBar().first { $0.id == tabs[index] }?.title ?? AgentChat.placeholderTitle
        let choices = [(value: false, label: "Cancel"), (value: true, label: "Close tab")]
        guard await pick("Close tab \(index + 1) “\(title)”?", items: choices) == true else { return }
      }
      await closeChatTab(at: index)
    }

    private func closeChatTab(at index: Int) async {
      let closed = tabs[index]
      if closed == session.id {
        if tabs.count == 1 { await newChatTab() }
        else { await selectChatTab(tabs[index == tabs.count - 1 ? index - 1 : index + 1]) }
        await refreshChatIdentity()
      }
      if let shell = shellTabs.removeValue(forKey: closed) {
        await shell.stop()
        screen?.removeShellTab(closed)
        workspace.removeChat(id: closed)
      }
      tabs.remove(at: index)
      finishedTabs.remove(closed)
      loop.tabTitles[closed] = nil
      pendingThen[closed] = nil
      pendingAliases[closed] = nil
      restoreInterruptTarget()
      await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
      await refreshStatus()
      screen?.focusPrompt()
      await terminal.line("Closed tab \(index + 1).")
      if modalPrompt(for: closed) != nil { await notifyClosedTab(closed) }
    }

    private func handleTabCommand(_ argument: String) async {
      let fields = argument.split(maxSplits: 1, whereSeparator: \.isWhitespace)
      if fields.isEmpty, canShowPicker, canChangeTab() {
        let items = tabBar().enumerated().map { index, tab in
          (tab.id, "\(index + 1). \(tab.label)")
        }
        if let id = await pick("Select a tab", items: items, current: session.id) {
          await switchChatTab(.chat(id))
        }
        return
      }
      let action = fields.first?.lowercased() ?? "list"
      let rest = fields.count == 2 ? fields[1].trimmingCharacters(in: .whitespaces) : ""
      switch action {
      case "new":
        await switchChatTab(.new, title: rest)
      case "fork":
        await switchChatTab(.fork, title: rest)
      case "title":
        let title = visibleUITitle(rest)
        guard !title.isEmpty else {
          await terminal.line("Usage: /tab title TEXT|none")
          return
        }
        let clear = title.lowercased() == "none"
        loop.tabTitles[session.id] = clear ? nil : title
        await refreshTerminalTitle()
        await refreshConversation()
        await terminal.line(clear ? "Tab title cleared." : "Tab title set to '\(title)'.")
      case "list" where rest.isEmpty:
        await terminal.line(tabBar().enumerated().map { index, tab in
          "\(index + 1). \(tab.id == session.id ? "* " : "")\(tab.label)"
        }.joined(separator: "\n"))
      case "use":
        if let number = Int(rest) { await switchChatTab(.slot(number)) }
        else { await terminal.line("Usage: /tab use NUMBER") }
      case "next", "prev", "previous":
        guard rest.isEmpty, let index = tabs.firstIndex(of: session.id) else {
          await terminal.line("Usage: /tab next|prev")
          return
        }
        let offset = action == "next" ? 1 : -1
        await switchChatTab(.chat(tabs[(index + offset + tabs.count) % tabs.count]))
      case "close":
        guard canChangeTab() else {
          await terminal.note("Finish the current prompt or leave the remote shell before closing a tab.")
          return
        }
        let index = rest.isEmpty ? tabs.firstIndex(of: session.id) : Int(rest).flatMap {
          $0 > 0 && $0 <= tabs.count ? $0 - 1 : nil
        }
        guard let index else { await terminal.line("Usage: /tab close [NUMBER]"); return }
        await confirmCloseChatTab(at: index)
      default:
        await terminal.line(tabHelp)
      }
    }

    private func notifyClosedTab(_ id: UUID) async {
      guard usesChatTabs, !tabs.contains(id),
        let chat = workspace.chats.first(where: { $0.id == id })
      else { return }
      await terminal.note(
        "'\(chat.displayTitle)' is waiting for input. Open it with /chat use \(id.uuidString.prefix(8)).")
    }

    private func handleViewCommand(_ argument: String) async {
      let action = argument.lowercased()
      if action == "forks" {
        savedForks = nil
        let tree = await forkTree()
        if let screen, screen.isBufferMode {
          screen.setView(.forks, title: "conversation forks")
          screen.updateViewForks(tree)
        } else { await terminal.line(tree) }
        return
      }
      guard let screen, screen.isBufferMode else {
        await terminal.line(
          "error: /view requires ui.mode=buffer. Run /set ui.mode buffer in an interactive terminal.",
          to: .standardError)
        return
      }
      switch action {
      case "", "help": await terminal.line(viewHelp); return
      case "shell":
        do { try screen.openShellView() }
        catch { await terminal.line("Could not start shell: \(error.localizedDescription)", to: .standardError) }
        return
      case "clear": screen.clearView(); return
      case "toggle": screen.toggleView(); return
      case "off": screen.closeView(); return
      default: break
      }
      do {
        let processes = await conversationTabs()
        let selection = try viewSource(
          argument, processes: processes, tools: Set(await runtime.availableTools().map(\.name)),
          mainConversation: "chat:\(session.id)")
        for process in processes where process.depth > 0
          && (selection.source == .conversations
            || selection.source == .conversation("agent:\(process.pid.rawValue)"))
        {
          let messages = await runtime.supervisor.transcript(process.pid)
          screen.seedConversation(
            "agent:\(process.pid.rawValue)", messages: session.redactor?.unredact(messages) ?? messages)
        }
        if selection.source == .prompt {
          let instructions = argument.split(maxSplits: 1, whereSeparator: \.isWhitespace)
          let template = try viewPromptTemplate(
            String(instructions[1]), catalog: configuration?.promptCatalog() ?? PromptCatalog())
          var request = chatRequest()
          request.messages = []
          let promptRequest = request
          let redactor = session.redactor
          screen.runViewPrompt(title: selection.title) { [runtime] reply in
            let output = try await runtime.summarize(reply, request: promptRequest) { source in
              UserPrompt.message(text: template, arguments: source)
            }
            return redactor?.unredact(output) ?? output
          }
        } else {
          screen.setView(selection.source, title: selection.title)
          if selection.source == .jobs {
            screen.watchViewJobs { [runtime, terminal] width in
              let processes = await runtime.supervisor.processes()
              return await terminal.renderJobs(processes, width: width)
            }
          }
        }
      } catch {
        await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      }
    }

    private func refreshChatIdentity() async {
      session.redactor = await runtime.contentRedactor(sessionID: session.sessionID)
      await terminal.configureRedactor(session.redactor)
      await refreshTerminalTitle()
      services.memory.focus(project: project, chatID: session.id)
    }

    private func refreshTerminalTitle() async {
      await terminal.configureTerminalTitle(tabTitleOverride(for: session.id) ?? "")
    }

    private func refreshTerminalSettings() async {
      await refreshConversation()
      let ui = tintedUI(configuration?.ui ?? .init(), project: project)
      editor.configure(ui: ui)
      screen?.configure(ui: ui)
      await terminal.configureThinking(ui.thinking)
      await terminal.configureTools(ui.tools)
      await terminal.configureColors(ui)
      await terminal.configureSubagentOutput(ui.subagentOutput)
      await refreshChatIdentity()
      configureEditor(ui.editor)
      services.todo.focus(project: project)
      await runtime.configureMemory(services.memory.promptSection)
      let directory = AgentExecutionScope.directory.standardizedFileURL
      let use = configuration?.use ?? .init()
      let mode = use.agentsmd
      let approved: Bool
      switch mode {
      case .on:
        agentsMarkdownChoice = nil
        approved = true
      case .off:
        agentsMarkdownChoice = nil
        approved = false
      case .ask, .maybe:
        if let choice = agentsMarkdownChoice,
          choice.directory == directory, choice.mode == mode
        {
          approved = choice.approved
        } else {
          approved = await MaiCLI.askForAgentsMarkdown(
            from: directory, editor: editor, terminal: terminal)
          agentsMarkdownChoice = (directory, mode, approved)
        }
      }
      await runtime.configureProjectInstructionDirectory(approved ? directory : nil)
      await runtime.configurePlanning(use.plan, strategy: use.subagentStrategy)
    }

    private func statusLine() async -> (text: String, animating: Bool, context: ContextUsage?) {
      if let modal = modalPrompt(for: session.id) {
        return (modal.status, false, nil)
      }
      var facts: [String] = []
      if session.fork != nil { facts.append("fork") }
      let isRemote = session.profile.provider.rawValue.hasPrefix("remote.")
      if let branch = isRemote ? remoteGitStatus?.branch : checkoutBranch {
        facts.append("git \(visibleUITitle(branch))")
      }
      if isRemote, let name = remoteGitStatus?.provider,
        let label = configuration?.providers.first(where: { $0.id == name.rawValue })?.displayName {
        facts.append(visibleUITitle(label))
      }
      if let box = isRemote ? remoteGitStatus?.box : ProcessInfo.processInfo.environment["PMAI_BOX_ID"] {
        facts.append("box \(box.prefix(8).lowercased())")
      }
      let offline = await runtime.internetAccessPolicy().isOffline
      if offline { facts.append("✈ offline") }
      var liveContext: AgentContextSize?
      var identitySession = session
      if case .agent(let pid) = loop.focus {
        liveContext = await runtime.supervisor.info(pid)?.contextSize
        if let request = await runtime.conversationSettings(for: pid) {
          identitySession.profile.agentID = request.agentID
          identitySession.profile.provider = request.provider
          identitySession.profile.model = request.model
          identitySession.profile.autoModelMode = request.autoModelMode
          identitySession.profile.options = request.options
        } else if let info = await runtime.supervisor.info(pid), info.externalSessionID != nil {
          identitySession.profile.agentID = info.displayName
          identitySession.profile.provider = info.provider ?? identitySession.profile.provider
          identitySession.profile.model = info.model ?? "unknown"
          identitySession.profile.autoModelMode = nil
          identitySession.profile.options.reasoningEffort = info.reasoningEffort ?? "unknown"
        }
      } else if let turn = activeTurn, turn.chatID == session.id {
        liveContext = await runtime.supervisor.info(turn.pid)?.contextSize
      }
      let liveProcesses = await runtime.supervisor.liveProcesses()
      let counts = AgentProcessCounts(liveProcesses)
      let running = loop.foregroundCommand != nil || loop.summary != nil || (!activityWasInterrupted && counts.running > 0)
      let activityMarker = running ? "●" : "○"
      let activityPID: AgentPID? = if case .agent(let pid) = loop.focus { pid } else { activeTurn?.pid }
      if let activityPID, let selection = await runtime.activeSelection(for: activityPID) {
        identitySession.profile.provider = selection.provider
        identitySession.profile.model = selection.model
        identitySession.profile.autoModelMode = nil
      }
      if let activityPID, let process = await runtime.supervisor.info(activityPID), !process.state.isTerminal {
        if process.pauseRequested || process.state == .paused { facts.append("paused") }
        else if process.state.isWaiting || process.state == .queued { facts.append(process.state.shortLabel) }
        else if ["waiting ", "HTTP headers", "stream data", "receiving "].contains(where: process.activity.hasPrefix) {
          facts.append(process.activity)
        } else { facts.append(process.activity.isEmpty || process.activity == "thinking" ? "thinking" : "running \(process.activity)") }
        if let usage = process.usage {
          facts.append("spent \(ModelUsageFormat.tokens(usage.totalTokens, estimated: usage.isEstimated))")
          if let reasoning = usage.reasoningTokens {
            facts.append("think \(ModelUsageFormat.count(reasoning))")
          }
        }
      }
      if !loop.btwTurns.isEmpty {
        facts.append("\(loop.btwTurns.count) btw running")
      }
      if let command = loop.foregroundCommand { facts.append("running \(command)") }
      if loop.summary != nil { facts.append("summarizing · Ctrl+C to cancel") }
      let children = liveProcesses.filter { $0.depth > 0 }
      if !children.isEmpty { facts.append(AgentProcessCounts(children).summary) }
      let queued = await runtime.supervisor.queuedMessages()
      let queuedIDs = Set(queued.map(\.message.id))
      screen?.discardQueuedMessages { !queuedIDs.contains($0) }
      if !queued.isEmpty { facts.append("\(queued.count) queued") }
      if configuration?.ui.broadcast == true {
        facts.append("→ all active")
      } else if case .agent(let pid) = loop.focus {
        facts.append("→ agent#\(pid.rawValue)")
      }
      let detail = facts.isEmpty ? "" : " · " + facts.joined(separator: " · ")
      let window = await runtime.contextWindow(
        provider: identitySession.profile.provider, model: identitySession.profile.model,
        options: identitySession.profile.options)
      let threshold = configuration?.ui.usageWarningPercent ?? UsageWarnings.defaultThreshold
      let overridden = services.providerBaseURLs.overrideLabel(for: identitySession.profile.provider.rawValue) != nil
      if offline || threshold == 0 || overridden { quotaMonitor.cancel() }
      if threshold > 0, !offline, !overridden,
        let provider = configuration?.providers.first(where: { $0.id == identitySession.profile.provider.rawValue }) {
        quotaMonitor.refresh(provider: provider, model: identitySession.profile.model) { [continuation] in
          continuation.yield(.supervisor)
        }
      }
      let measured = liveContext ?? identitySession.historyContextSize
      let size = measured ?? AgentContextSize(messages: identitySession.history.messages)
      var usage = size.usage ?? ContextUsage(usedTokens: size.estimatedTokens, isPartial: true)
      if usage.windowTokens == nil { usage.windowTokens = window }
      let cached = services.providerStatus.cachedStatus()
      let quota = !overridden && cached?.provider == identitySession.profile.provider.rawValue ? cached : nil
      let warnings = UsageWarnings.messages(context: usage, quota: quota, threshold: threshold)
      let warning = warnings.isEmpty ? "" : " · ⚠ " + warnings.joined(separator: " · ")
      let identity = promptIdentity(
        identitySession, endpoints: services.providerBaseURLs, contextSize: liveContext,
        includeContext: loop.focus == .main || liveContext != nil, contextWindow: window)
      return ("\(activityMarker) \(identity)\(detail)\(warning)", running,
        loop.focus == .main || liveContext != nil ? usage : nil)
    }

    private func inputPrompt() async -> TerminalPrompt {
      if let modal = modalPrompt(for: session.id) {
        var prompt = modal.input
        prompt.hasMultipleTabs = tabs.count > 1
        return prompt
      }
      let prompt: String
      if shellTabs[session.id] != nil {
        return TerminalPrompt(text: "$ ", conversationID: "chat:\(session.id)",
          historyScope: "shell:\(session.id)", hasMultipleTabs: tabs.count > 1, shell: true)
      }
      if let remoteShell {
        prompt = "\(remoteShell.name)> "
      } else if configuration?.ui.broadcast == true {
        prompt = "@*> "
      } else if case .agent(let pid) = loop.inputFocus {
        prompt = "#\(pid.rawValue)> "
      } else {
        let branch = session.profile.provider.rawValue.hasPrefix("remote.") ? remoteGitStatus?.branch : checkoutBranch
        let location = visibleUITitle(currentDirectoryName())
        prompt = location + (branch.map { " [\(visibleUITitle($0))]" } ?? "") + "> "
      }
      let title = loop.chatTitles[session.id] ?? ""
      let conversationID: String
      let historyScope: String
      if case .agent(let pid) = loop.inputFocus {
        conversationID = "agent:\(pid.rawValue)"
        let id = await runtime.conversationID(for: pid)
        historyScope = id.map { "agent:\($0)" } ?? "chat:\(session.id):\(conversationID)"
      } else {
        conversationID = "chat:\(session.id)"
        historyScope = conversationID
      }
      return TerminalPrompt(text: title.isEmpty ? prompt : "[\(title)] \(prompt)",
        conversationID: conversationID, historyScope: historyScope, hasMultipleTabs: tabs.count > 1)
    }

    private func refreshStatus() async {
      await refreshConversation()
      guard screen != nil else { return }
      reader.update(await inputPrompt())
      await refreshStatusLine()
    }

    private func refreshStatusLine() async {
      guard let screen else { return }
      services.modelCatalog.select(session.profile.provider, runtime: runtime)
      let status = await statusLine()
      screen.setStatus(
        status.text, context: status.context, animating: status.animating, attention: modalPrompt(for: session.id) != nil,
        question: modalPrompt(for: session.id)?.question,
        waiting: status.animating || activeTurn != nil || loop.foregroundCommand != nil)
    }

    private func publishRemoteChat(_ id: UUID, running: Bool? = nil) async {
      let messages: [AgentMessage]
      let historyWindow: ChatHistoryWindow?
      if id == session.id {
        messages = session.history.messages
        historyWindow = session.historyWindow
      } else {
        guard let chat = workspace.chats.first(where: { $0.id == id }) else { return }
        messages = chat.messages
        historyWindow = chat.historyWindow
      }
      let limit = loop.limitDecisions[id]
      let question = modalPrompt(for: id)
      let modal = question.flatMap { prompt in
        prompt.input.id.map { ($0, String((prompt.question ?? prompt.status).prefix(2500))) }
      }
      let active = running ?? loop.chatTurns.values.contains { $0.chatID == id }
      await remoteChat.checkpoint(
        id, cwd: URL(fileURLWithPath: project.workingDirectory).resolvingSymlinksInPath().standardizedFileURL.path,
        messages: messages, running: active, limit: limit.map { ("limit-\($0.id)", $0.reason.summary) },
        modal: modal, historyStore: historyWindow == nil ? nil : store)
    }

    private func publishRemoteChats() async {
      let retained = Set(tabs + [session.id])
        .union(loop.chatTurns.values.compactMap(\.chatID)).union(loop.limitDecisions.keys)
      guard await remoteChat.retainIfEnabled(retained) else { return }
      for id in retained { await publishRemoteChat(id) }
    }

    /// Lets the input thread read the next line. Settings that the editor
    /// reads are refreshed here, while the thread is parked and cannot race.
    private func releaseReader(workspace: AgentChatWorkspace, duringForeground: Bool = false) async {
      let interactive = screen != nil || (isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0)
      if interactive { services.modelCatalog.select(session.profile.provider, runtime: runtime) }
      guard loop.readerParked, !loop.readerEnded, !loop.exiting,
        !loop.drainingThen || duringForeground else { return }
      let git = LocalGitWorkspace(directory: AgentExecutionScope.directory)
      checkoutBranch = await Task.detached(priority: .utility) { try? git.branchLabel() }.value
      await refreshRemoteGitStatus()
      await refreshTerminalSettings()
      if screen == nil {
        // Announcing while the classic editor owns the row would corrupt it,
        // so on a plain terminal this happens between prompts.
        await announceAgentAttention(
          runtime: runtime, announced: &announcedAttention, terminal: terminal)
      }
      // Piped input still records history and modal IDs, but has no status row
      // or Tab completion. Avoid collecting either snapshot for every line.
      guard interactive else {
        loop.readerParked = false
        reader.resume(with: .init(presentation: await inputPrompt(), completions: []))
        return
      }
      let status = await statusLine()
      screen?.setStatus(
        status.text, context: status.context, animating: status.animating, attention: modalPrompt(for: session.id) != nil,
        question: modalPrompt(for: session.id)?.question,
        waiting: status.animating || activeTurn != nil || loop.foregroundCommand != nil)
      if screen?.viewNeedsHistory == true {
        screen?.updateViewHistory((try? REPLHistoryCommand.run("", editor: editor)) ?? "No input history.")
      }
      loop.readerParked = false
      let availableProviders = await runtime.availableProviders()
      let availableToolGroups = await runtime.availableToolGroups()
      let completionSession = session
      let completionStore = store
      let completionWorkspace = workspace
      let completionConfiguration = configuration
      let completionOffline = await runtime.internetAccessPolicy().isOffline
      let completionCache = REPLCompletionCache()
      let shellMode = remoteShell != nil
      let localShell = shellTabs[session.id] != nil
      let focusedMessages: [AgentMessage]?
      if case .agent(let pid) = loop.inputFocus {
        let messages = await runtime.supervisor.transcript(pid)
        focusedMessages = session.redactor?.unredact(messages) ?? messages
      } else {
        focusedMessages = nil
      }
      reader.resume(
        with: REPLInputReader.Prompt(
          presentation: await inputPrompt(),
          // Skill and theme discovery belongs to Tab, not the first prompt
          // or every subsequent input handoff.
          completions: [],
          additionalCompletions: { [aliases, services, runtime, plugins] line in
            if localShell { return ["exit", "/tab ", "/view ", "/shell"] }
            if shellMode { return ["exit", "/remote shell off", "/remote ls ", "/remote get ", "/remote put "] }
            if line.hasPrefix("/msg unpin ") {
              // Paged histories may have pins outside the visible window.
              let messages = focusedMessages
                ?? (completionSession.historyWindow != nil
                  ? try? completionStore.loadChatHistory(id: completionSession.id)?.messages : nil)
                ?? completionSession.history.messages
              return messages.filter(\.isPinned).map { "/msg unpin \($0.id)" }
            }
            let aliasNames = ((try? aliases.load()) ?? [:]).keys.sorted()
            let aliasCompletions = aliasNames.flatMap { ["/" + $0, "/alias " + $0, "/unalias " + $0] }
            return completionCache.values {
              completionCandidates(
                workspace: completionWorkspace, configuration: completionConfiguration,
                availableProviders: availableProviders, toolGroups: availableToolGroups,
                skills: services.skills.catalog.skills, themesDirectory: services.themesDirectory)
            }
              + services.modelCatalog.completions(for: line, runtime: runtime)
              + services.voiceCatalog.completions(for: line, configuration: completionConfiguration ?? .init(),
                plugins: plugins, offline: completionOffline)
              + aliasCompletions
          },
          separator: screen == nil ? status.text : nil))
    }

    /// On a plain terminal a turn owns the screen, so the next line waits for
    /// it; on the persistent screen the prompt is always open.
    private func releaseIfIdle(workspace: AgentChatWorkspace) async {
      if screen != nil || !loop.hasTurns || !loop.compactions.isEmpty {
        await releaseReader(workspace: workspace)
      }
    }

    /// Local commands do not change providers, tools, or prompt settings.
    /// Reuse the published prompt instead of waiting on busy agent actors.
    private func releaseLocalInput() async {
      guard screen != nil else {
        await releaseIfIdle(workspace: workspace)
        return
      }
      guard loop.readerParked, !loop.readerEnded, !loop.exiting, !loop.drainingThen else { return }
      if screen?.viewNeedsHistory == true {
        screen?.updateViewHistory((try? REPLHistoryCommand.run("", editor: editor)) ?? "No input history.")
      }
      loop.readerParked = false
      reader.resume()
    }

    private func mainProcess() async -> AgentPID {
      if let pid = chatProcessIDs[session.id], await runtime.supervisor.info(pid) != nil {
        screen?.bindConversation("chat:\(session.id)", to: pid)
        return pid
      }
      let pid = await runtime.allocateProcess(agentID: session.profile.agentID, task: session.title)
      chatProcessIDs[session.id] = pid
      screen?.bindConversation("chat:\(session.id)", to: pid)
      return pid
    }

    /// Brings every chat's saved agents up to date with the process table:
    /// what runs under a chat's process, live or finished, replaces its
    /// saved copy, and what the table has since forgotten stays as saved.
    /// Called wherever the workspace is about to be written.
    private func recordSubagents(only changedChats: Set<UUID>? = nil) async {
      let commands = runtime.commandHistory.records(sessionID: session.sessionID, saved: session.commands)
      if commands != session.commands {
        session.commands = commands
        session.touch()
      }
      let diagnostics = runtime.diagnosticHistory.records(sessionID: session.sessionID, saved: session.diagnostics)
      if diagnostics != session.diagnostics {
        session.diagnostics = diagnostics
        session.touch()
      }
      fileAccessLogs[session.id] = session.fileAccessLog
      for (id, log) in fileAccessLogs where id != session.id {
        if var chat = workspace.chats.first(where: { $0.id == id }), chat.accessedFiles != log.snapshot() {
          chat.accessedFiles = log.snapshot()
          workspace.upsert(chat)
        }
      }
      if let configuration {
        session.runtimeConfiguration = AgentChatConfiguration(
          configuration: configuration, providerBaseURLs: services.providerBaseURLs.snapshot())
      }
      for (chatID, pid) in chatProcessIDs where changedChats?.contains(chatID) ?? true {
        guard
          let chat = chatID == session.id
            ? session.chat : workspace.chats.first(where: { $0.id == chatID })
        else { continue }
        let redactor = await runtime.contentRedactor(sessionID: chat.sessionID)
        let current = redactor.unredact(await runtime.conversationRecords(under: pid))
        if chatID == session.id {
          let records = AgentProcessRecord.merging(
            saved: session.subagents, current: current)
          if records != session.subagents {
            session.subagents = records
            session.touch()
          }
        } else if var chat = workspace.chats.first(where: { $0.id == chatID }) {
          let records = AgentProcessRecord.merging(saved: chat.subagents, current: current)
          let commands = runtime.commandHistory.records(sessionID: chat.sessionID, saved: chat.commands)
          let diagnostics = runtime.diagnosticHistory.records(sessionID: chat.sessionID, saved: chat.diagnostics)
          if records != chat.subagents || commands != chat.commands || diagnostics != chat.diagnostics {
            chat.subagents = records
            chat.commands = commands
            chat.diagnostics = diagnostics
            chat.touch()
            workspace.upsert(chat)
          }
        }
      }
    }

    private func restoreChatFileAccess(previous: REPLSession) {
      fileAccessLogs[previous.id] = previous.fileAccessLog
      if let log = fileAccessLogs[session.id] { session.fileAccessLog = log }
      else { fileAccessLogs[session.id] = session.fileAccessLog }
    }

    // Provider and task registries are shared by running agents. Build all
    // providers before changing them, and leave a failed switch on its old chat.
    private func restoreChatConfiguration(previous: REPLSession, isNewChat: Bool) async throws {
      guard previous.id != session.id else { return }
      restoreChatFileAccess(previous: previous)
      if isNewChat {
        session.runtimeConfiguration = previous.runtimeConfiguration
        return
      }
      let base: MaiConfiguration
      if let path = services.configurationPath, FileManager.default.fileExists(atPath: path) {
        base = try MaiConfiguration.load(from: URL(fileURLWithPath: path))
      } else {
        base = configuration ?? MaiConfiguration()
      }
      let draft = session.runtimeConfiguration?.applying(to: base) ?? base
      let saved = AgentChatConfiguration(configuration: draft)
      guard saved != previous.runtimeConfiguration else { return }
      guard await runtime.supervisor.liveProcesses().isEmpty else {
        throw CLIError.chatSettingsWhileRunning
      }
      var providers: [any ChatProvider] = []
      for provider in draft.providers {
        providers.append(
          try await plugins.makeProvider(
            from: provider, environment: ProcessInfo.processInfo.environment))
      }
      for provider in providers { try await runtime.register(provider, replacingExisting: true) }
      for agent in draft.agents {
        try await runtime.register(agent: agent, replacingExisting: true)
      }
      await runtime.configureTaskAgents(draft.taskAgents)
      configuration = draft
      services.providerBaseURLs.replace(draft.providers, configured: base.providers)
      services.modelCatalog.invalidate()
      session.runtimeConfiguration = saved
    }

    /// Puts the agents saved with the chat at the prompt back in the process
    /// table, once per chat and session, so `/job tree` and `/job log`
    /// show what earlier runs started before the chat's next turn.
    private func restoreSavedSubagents() async {
      runtime.commandHistory.restore(session.commands)
      runtime.diagnosticHistory.restore(session.diagnostics)
      guard restoredChatIDs.insert(session.id).inserted, !session.subagents.isEmpty else {
        return
      }
      let pid = await mainProcess()
      let restored = await runtime.restoreConversations(session.subagents, under: pid, sessionID: session.sessionID)
      // Idle between turns, like a chat that has already run: listed as done,
      // cleared with the rest, and reopened by its next turn.
      await runtime.supervisor.complete(pid)
      guard !restored.isEmpty else { return }
      await terminal.line(
        "\(restored.count) agent\(restored.count == 1 ? "" : "s") from earlier runs of this chat: /job tree lists them, /job log PID reads one, /job clear drops them."
      )
    }

    /// Drops the agents saved with the chat at the prompt that the process
    /// table no longer holds, after `/job clear`. Answers how many went.
    private func dropForgottenSubagents() async -> Int {
      let known = Set(await runtime.supervisor.processes().map(\.runID))
      var dropped = session.subagents.count
      session.subagents.removeAll { !known.contains($0.runID) }
      dropped -= session.subagents.count
      for var chat in workspace.chats
      where chat.id != session.id && restoredChatIDs.contains(chat.id) {
        guard chat.subagents.contains(where: { !known.contains($0.runID) }) else { continue }
        // A page cannot be committed. Only hydrate affected, inactive chats.
        do { chat = try MaiCLI.loadWorkspaceChat(chat, from: store, complete: true) }
        catch {
          await terminal.line("Could not clear jobs in \(chat.title): \(error.localizedDescription)", to: .standardError)
          continue
        }
        let before = chat.subagents.count
        chat.subagents.removeAll { !known.contains($0.runID) }
        if before != chat.subagents.count {
          dropped += before - chat.subagents.count
          chat.touch()
          workspace.upsert(chat)
        }
      }
      return dropped
    }

    private func beginTurn(
      _ request: AgentRequest, process pid: AgentPID, kind: REPLTurnKind, chatID: UUID? = nil,
      ownerChatID: UUID? = nil, notifyParent: Bool = false
    ) async {
      let chatID = kind == .chat ? (chatID ?? session.id) : nil
      let ownerChatID = chatID ?? ownerChatID ?? session.id
      let redactor = await runtime.contentRedactor(sessionID: request.sessionID ?? session.sessionID)
      await logDiagnosticConfiguration(
        session: session, configuration: configuration, runtime: runtime, services: services)
      if let chatID { loop.limitDecisions.removeValue(forKey: chatID) }
      let redirection = REPLRedirection.current
      if let chatID { screen?.bindConversation("chat:\(chatID)", to: pid) }
      shareStateWithPmaiTools(for: ownerChatID)
      if chatID == session.id {
        await recordSubagents()
        session.touch()
        workspace.upsert(session.chat, selecting: true)
        await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
      }
      let separateChatOutput = kind == .chat && screen != nil && redirection == nil
      let output: TerminalWriter
      if separateChatOutput { output = await terminal.chatOutput(redactor: redactor) }
      else if redirection != nil { output = TerminalWriter(outputMode: terminal.outputMode) }
      else if kind == .btw { output = TerminalWriter(capturesOutput: true) }
      else { output = terminal }
      if kind == .btw || redirection != nil {
        let ui = configuration?.ui ?? .init()
        await output.configureRedactor(redactor)
        await output.configureThinking(ui.thinking)
        await output.configureTools(ui.tools)
        await output.configureSubagentOutput(ui.subagentOutput)
        await output.configureColors(ui)
        if redirection != nil {
          await output.attach(screen: screen)
        }
      }
      if kind != .conversation && kind != .voice { await output.resetResponse() }
      let fileAccessLog = fileAccessLogs[ownerChatID] ?? session.fileAccessLog
      let voiceSink = pid == voicePID ? voiceSession : nil
      await voiceSink?.updateContext(AgentConversationContext.messages(from: request.messages))
      await voiceSink?.beginReply()
      if let chatID { await publishRemoteChat(chatID, running: true) }
      let localGit = request.provider.rawValue.hasPrefix("remote.") ? nil : LocalGitWorkspace(directory: AgentExecutionScope.directory)
      let title = session.chat.displayTitle
      let task = Task { [runtime, terminal, remoteChat] in
        let activity = try localGit?.registerRun(agent: request.agentID, title: title,
          conversationID: ownerChatID.uuidString.lowercased())
        defer { withExtendedLifetime(activity) {} }
        return try await withTaskCancellationHandler {
          try await REPLChatScope.$id.withValue(ownerChatID) {
            try await FileAccessLog.$current.withValue(fileAccessLog) {
              try await runtime.run(request, process: pid, deliverToParent: notifyParent) { event in
                if let chatID, event.terminalContext.pid == pid {
                  await remoteChat.record(event, chatID: chatID)
                }
                if separateChatOutput { await terminal.consumeChat(event, output: output, redactor: redactor) }
                else { await output.consume(event, redactor: redactor) }
                if event.terminalContext.pid == pid { await voiceSink?.consume(event) }
              }
            }
          }
        } onCancel: {
          redirection?.cancel()
        }
      }
      let interrupt = interruptHandler.activate { task.cancel() }
      registeredInterrupt = interrupt
      activityWasInterrupted = false
      let turn = REPLTurn(
        task: task, interrupt: interrupt, started: ContinuousClock.now, pid: pid, kind: kind,
        chatID: chatID, ownerChatID: ownerChatID, sent: request.messages, request: request, redactor: redactor,
        output: output, redirection: redirection, notifyParent: notifyParent
      )
      if kind == .btw {
        loop.btwTurns[pid] = turn
      } else if kind == .conversation || kind == .voice {
        loop.conversationTurns[pid] = turn
        await runtime.supervisor.attachForNextTurn(task, to: pid)
      } else {
        loop.chatTurns[pid] = turn
      }
      restoreInterruptTarget()
      Task { [continuation] in
        let outcome: Result<AgentResult, any Error>
        do {
          outcome = .success(try await task.value)
        } catch {
          outcome = .failure(error)
        }
        continuation.yield(.turnFinished(pid, outcome))
      }
      await refreshStatus()
    }

    /// Snapshot every recipient before cancelling a parent can stop its children.
    /// Adopt runtime-owned children into the loop so their old completion is
    /// handled before any replacement starts with the same PID.
    private func hey(_ addition: String, recipients: [AgentPID]) async {
      var targets: [REPLTurn] = []
      var idle: [AgentPID] = []
      let tree = await runtime.supervisor.tree()
      for pid in recipients {
        if let turn = loop.turn(for: pid) {
          targets.append(turn)
        } else if let info = tree.info(pid), !info.state.isTerminal,
          let task = await runtime.supervisor.handle(pid),
          let request = await runtime.conversationRequest(for: pid)
        {
          let interrupt = interruptHandler.activate { task.cancel() }
          registeredInterrupt = interrupt
          let turn = REPLTurn(
            task: task, interrupt: interrupt, started: .now, pid: pid, kind: .conversation,
            chatID: nil, ownerChatID: await chatOwningProcess(pid) ?? session.id,
            sent: request.messages, request: request, redactor: session.redactor,
            output: terminal, redirection: nil, notifyParent: true)
          loop.update(turn)
          Task { [continuation] in continuation.yield(.turnFinished(pid, await task.result)) }
          targets.append(turn)
        } else if !addition.isEmpty {
          idle.append(pid)
        } else {
          await terminal.note("Use /hey TEXT to start a new prompt for idle agent#\(pid.rawValue).")
        }
      }
      // Cancelled descendants also need to finish before a parent is restarted.
      for pid in Set(targets.flatMap { tree.subtree(of: $0.pid).map(\.pid) }) {
        loop.cancelledForRestart.insert(pid)
        if loop.turn(for: pid) == nil,
          let task = await runtime.supervisor.handle(pid),
          let request = await runtime.conversationRequest(for: pid)
        {
          let interrupt = interruptHandler.activate { task.cancel() }
          registeredInterrupt = interrupt
          loop.update(REPLTurn(
            task: task, interrupt: interrupt, started: .now, pid: pid, kind: .conversation,
            chatID: nil, ownerChatID: await chatOwningProcess(pid) ?? session.id,
            sent: request.messages, request: request, redactor: session.redactor,
            output: terminal, redirection: nil, notifyParent: true))
          Task { [continuation] in continuation.yield(.turnFinished(pid, await task.result)) }
        }
        if loop.turn(for: pid) != nil { loop.restarting.insert(pid) }
      }
      for var turn in targets {
        guard var prompt = turn.restartPrompt ?? turn.sent.last(where: { $0.role == .user }) else {
          continue
        }
        if !addition.isEmpty {
          if case .text(let previous) = prompt.content.last {
            prompt.content[prompt.content.count - 1] = .text(previous + "\n" + addition)
          } else {
            prompt.content.append(.text(addition))
          }
        }
        turn.restartPrompt = prompt
        loop.update(turn)
        turn.task.cancel()
      }
      for turn in targets {
        let stopped = Set(await runtime.supervisor.stop(turn.pid, reason: "Restarting with /hey"))
        loop.cancelApprovals { $0.run.pid.map(stopped.contains) ?? false }
      }
      if !targets.isEmpty { activityWasInterrupted = true }
      restoreInterruptTarget()
      for pid in idle { await deliver(addition, to: .agent(pid)) }
      await refreshStatus()
    }

    private func startRestarts() async {
      guard loop.restarting.isEmpty, !loop.exiting else { return }
      let cancelled = loop.cancelledForRestart
      loop.cancelledForRestart.removeAll()
      guard !loop.restarts.isEmpty else { return }
      let tree = await runtime.supervisor.tree()
      // Children are running again before their parent can finish an answer.
      let pending = loop.restarts.sorted {
        (tree.info($0.turn.pid)?.depth ?? 0) > (tree.info($1.turn.pid)?.depth ?? 0)
      }
      loop.restarts.removeAll()
      for pid in cancelled {
        if let parent = tree.info(pid)?.parent {
          await AgentProcessTools.discardDelivery(of: pid, for: parent, supervisor: runtime.supervisor)
        }
      }
      for restart in pending {
        let turn = restart.turn
        await REPLRedirection.$current.withValue(nil) {
          guard await preparePromptFileAccess(
            for: restart.request.messages.last?.text ?? "", runtime: runtime, configuration: configuration,
            environment: ProcessInfo.processInfo.environment,
            promptFileAccess: promptFileAccess, approvalHandler: services.approvalHandler,
            terminal: terminal) else { return }
          await beginTurn(
            restart.request, process: turn.pid, kind: turn.kind, chatID: turn.chatID,
            ownerChatID: turn.ownerChatID, notifyParent: turn.notifyParent)
        }
      }
    }

    /// Starts one turn with whatever is queued for the chat followed by the
    /// texts just typed. The turn runs in its own task; the loop hears about
    /// its end as an event.
    private func startTurn(_ texts: [String], ignoringQueue: Bool = false) async {
      guard !session.profile.provider.rawValue.isEmpty else {
        await terminal.line("No provider selected. Type /about for setup commands.")
        return
      }
      for text in texts {
        guard await preparePromptFileAccess(
          for: text, runtime: runtime, configuration: configuration,
          environment: ProcessInfo.processInfo.environment,
          promptFileAccess: promptFileAccess, approvalHandler: services.approvalHandler,
          terminal: terminal)
        else { return }
      }
      let pid = await mainProcess()
      let held =
        ignoringQueue
        ? Set(await runtime.supervisor.queuedMessages(for: pid).map(\.id)) : []
      let queued = await runtime.supervisor.drainInbox(pid, excluding: held)
      await terminal.showQueuedMessages(queued, destination: "chat:\(session.id)")
      var messages = queued
      messages.append(contentsOf: texts.map { AgentMessage.user($0) })
      guard !messages.isEmpty else { return }
      if !session.pendingContent.isEmpty {
        messages[0].content.append(contentsOf: session.pendingContent)
        session.pendingContent.removeAll()
      }
      for message in messages { session.history.append(message) }
      session.refreshTitle(from: messages[0].text)
      var request = chatRequest()
      request.ignoredQueuedMessageIDs = held
      await beginTurn(request, process: pid, kind: .chat)
    }

    /// The chat's whole local history. The runtime redacts every provider
    /// request, including later tool results, at the inference boundary.
    private func chatRequest() -> AgentRequest { chatRequest(for: session) }

    private func chatRequest(for session: REPLSession) -> AgentRequest {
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
      request.goal = session.goal?.isActive == true ? session.goal : nil
      request.autoModelMode = profile.autoModelMode
      request.autoModelSettings = configuration?.autoModel
      return request
    }

    /// Picks a paused or interrupted task up where it stopped: the history is
    /// run again with a fresh budget and nothing new said, so the model sees
    /// its last tool results and carries on. Queued messages go with it, the
    /// way they would with a typed one.
    @discardableResult
    private func continueTurn(
      limits: AgentRunLimits? = nil, withoutTools: Bool = false, retrying: Bool = false
    ) async -> Bool {
      let pid = await mainProcess()
      if !withoutTools, session.goal?.status == .paused {
        session.goal?.status = .active
        session.goal?.pauseReason = nil
      }
      if !retrying, limits == nil, !withoutTools, await runtime.supervisor.hasQueuedMessages(pid) {
        await startTurn([])
        return true
      }
      guard let last = session.history.messages.last, last.role != .system else {
        await terminal.line("Nothing to continue yet: this chat has no messages.")
        return false
      }
      if last.role == .assistant, last.toolCalls.isEmpty, loop.limitDecisions[session.id] == nil,
        session.goal?.isActive != true {
        await terminal.line(
          "Nothing to continue: the last reply was complete. Type a message instead.")
        return false
      }
      var request = chatRequest()
      if retrying {
        // Replay the saved prompt with its attachments, leaving new input queued.
        request.ignoredQueuedMessageIDs = Set(await runtime.supervisor.queuedMessages(for: pid).map(\.id))
      }
      if let limits { request.limits = limits }
      if withoutTools {
        request.disableTools()
        request.goal = nil
        if session.goal?.isActive == true { session.goal?.status = .paused }
      }
      await beginTurn(request, process: pid, kind: .chat)
      return true
    }

    /// Folds what an interrupted run had already added into the chat, with
    /// any tool call it never answered marked as such, so the next turn — a
    /// typed one or /continue — starts from there instead of from before the
    /// run. Returns how many messages were kept.
    private func keepPartialTranscript(of turn: REPLTurn, reason: String) async -> Int {
      guard let chatID = turn.chatID, let current = currentMessages(of: chatID) else { return 0 }
      let partial = await runtime.supervisor.transcript(turn.pid)
      guard !partial.isEmpty, partial != current else { return 0 }
      let kept = max(0, partial.count - turn.sent.count)
      settle(
        AgentTranscriptEditor.answeringUnansweredToolCalls(in: partial, reason: reason), from: turn)
      return kept
    }

    /// The messages a chat holds right now: the session's for the chat at the
    /// prompt, the workspace copy for any other. Nil once the chat is closed.
    private func currentMessages(of chatID: UUID) -> [AgentMessage]? {
      if chatID == session.id { return session.history.messages }
      return workspace.chats.first { $0.id == chatID }?.messages
    }

    /// Folds a run's transcript into the chat it started from. That is
    /// usually the chat at the prompt, but the person may have moved to
    /// another chat or edited this one while the run was going; the reply
    /// still lands where the run began, after any edits made there meanwhile.
    /// The transcript is unredacted before storage so the local history keeps
    /// the original words.
    /// Answers false when that chat was closed in the meantime.
    @discardableResult
    private func settle(_ transcript: [AgentMessage], from turn: REPLTurn) -> Bool {
      guard let chatID = turn.chatID, let current = currentMessages(of: chatID) else {
        return false
      }
      let unredacted = turn.redactor?.unredact(transcript) ?? transcript
      let merged = MaiCLI.mergedTranscript(current: current, sent: turn.sent, result: unredacted)
      if chatID == session.id {
        session.history.replaceAll(with: merged)
      } else if var chat = workspace.chats.first(where: { $0.id == chatID }) {
        chat.messages = merged
        chat.touch()
        workspace.upsert(chat)
      }
      return true
    }

    /// Runs a command with the running turn's Ctrl+C set aside, so a program
    /// the command hands the tty to — an editor, a shell — keeps its own
    /// Ctrl+C instead of ending the run.
    private func withTurnInterruptSetAside(_ body: () async -> Void) async {
      let operation = interruptOperation
      if let operation { interruptHandler.suspend(operation.id) }
      let shield = interruptHandler.activate(reports: false) {}
      await body()
      _ = interruptHandler.deactivate(shield)
      if let operation { interruptHandler.restore(operation.id, cancellation: operation.cancel) }
    }

    private func answerCompaction(_ text: String) async -> Bool {
      guard let index = loop.compactionIndex(for: promptChatScope) else { return false }
      let waiting = loop.compactions[index]
      var decision: AutocompactionDecision?
      switch text.lowercased() {
      case "y", "yes", "compact", "s", "summarize": decision = .compact
      case "a", "always", "yolo":
        await services.approvalHandler.setCompactionYolo(true)
        await terminal.line(
          "Autocompaction is automatic for this session. /set ctx.compact off disables it.")
        decision = .compact
      case "p", "prune":
        if waiting.request.pruning != nil {
          decision = .pruneToolOutput
        } else {
          await terminal.line("No older tool output can be shortened. Choose y to summarize, n to keep context, or c to stop.")
          return true
        }
      case "n", "no", "skip", "continue": decision = .continueWithoutCompacting
      case "c", "cancel", "stop": decision = .cancelRun
      case "m", "model":
        await terminal.line(
          "Use /model NAME to change all models, /model -chat NAME for chat only, or /model -compact NAME for the summarizer. Then choose y to summarize, p to prune available old tool output, or n to keep context."
        )
        return true
      case "x", "clear", "/chat clear":
        guard waiting.request.run.pid == chatProcessIDs[session.id] else {
          await terminal.line("Switch to the requesting chat before clearing it; c stops this run.")
          return true
        }
        decision = .clearChat
      default:
        if !text.hasPrefix("/") {
          await terminal.line("Choose y (summarize), a (always summarize, no more prompts), p (prune available old tool output), n (keep context), m (model), x (clear chat), or c (stop). Slash commands remain available.")
          return true
        }
      }
      if let decision {
        loop.compactions.remove(at: index)
        if decision == .clearChat {
          await terminal.line("Conversation cleared. Continuing with your latest message.")
        }
        waiting.reply.resume(with: decision)
        await refreshStatus()
        return true
      }
      return false
    }

    private func answerQuestion(_ text: String) async -> Bool {
      let command = text == "/ask" || text.hasPrefix("/ask ")
      guard case .decision(let question, let id) = modalPrompt(for: session.id),
        let index = loop.questions.firstIndex(where: { $0.reply.id == id })
      else {
        if command { await terminal.note("No pending question in this chat.") }
        return command
      }
      if text.hasPrefix("/") && !command { return false }
      if text == "/ask" { await terminal.line(question.displayText); return true }
      let value = command ? String(text.dropFirst(5)) : text
      do {
        if text == "/ask cancel" {
          loop.questions.remove(at: index).reply.fail(CancellationError())
        } else {
          let answer = text == "/ask skip" ? UserQuestion.Answer.skipped : try question.parse(value)
          loop.questions.remove(at: index).reply.resume(with: answer)
        }
      } catch { await terminal.note(error.localizedDescription) }
      await refreshStatus()
      return true
    }

    private func receiveQuestion(_ question: UserQuestion, _ context: AgentEventContext,
      _ reply: REPLReply<UserQuestion.Answer>) async {
      guard !loop.exiting else { reply.fail(CancellationError()); return }
      let chatID = await chatOwningProcess(context.pid)
      loop.questions.append((question, reply, chatID))
      let destination = usesChatTabs ? chatID.map { "chat:\($0)" } : nil
      await TerminalConversationScope.$id.withValue(destination) {
        await terminal.line(question.displayText)
      }
      if let chatID { await notifyClosedTab(chatID) }
      await refreshStatus()
    }

    private func answerAppModal(_ text: String) async -> Bool {
      if await answerApproval(text) { return true }
      if await answerQuestion(text) { return true }
      return await answerCompaction(text)
    }

    private func receiveApproval(_ request: ApprovalRequest, _ reply: REPLApprovalReply) async {
      if loop.exiting {
        reply.fail(CancellationError())
      } else if await services.approvalHandler.permitsUnattendedApproval(request) {
        reply.resume(with: .approve(arguments: request.call.arguments))
      } else {
        let chatID = await chatOwningProcess(request.run.pid)
        loop.approvals.append((request, reply, chatID))
        let destination = usesChatTabs ? chatID.map { "chat:\($0)" } : nil
        await TerminalConversationScope.$id.withValue(destination) {
          await terminal.approvalRequest(request)
        }
        if let chatID { await notifyClosedTab(chatID) }
      }
      await refreshStatus()
    }

    private func removeApproval(_ reply: REPLApprovalReply) async {
      loop.approvals.removeAll { $0.reply === reply }
      if loop.editingApproval?.reply === reply { loop.editingApproval = nil }
      await refreshStatus()
    }

    /// Gives Ctrl+C to one non-interactive command. Keep consuming input while
    /// it waits, buffering ordinary submissions until its state is applied.
    /// Commands that own stdin themselves leave resumeInput disabled.
    private func runForeground<Value: Sendable>(
      _ name: String,
      resumeInput: Bool = true,
      appSession: Bool = false,
      operation: @escaping @Sendable () async -> Value
    ) async -> (value: Value, interrupted: Bool) {
      let previous = interruptOperation
      if let previous { interruptHandler.suspend(previous.id) }
      let readsInput = screen != nil && resumeInput
      let id = UUID()
      let task = Task { [continuation] in
        let value = await operation()
        if readsInput { continuation.yield(.foregroundFinished(id)) }
        return value
      }
      let interrupt = interruptHandler.activate { task.cancel() }
      loop.foregroundCommand = name
      if readsInput {
        var appQuestion: AsyncThrowingStream<String, any Error>.Continuation?
        defer { appQuestion?.finish(throwing: CancellationError()) }
        await releaseReader(workspace: workspace, duringForeground: true)
        while let event = await eventIterator.next() {
          if case .foregroundFinished(let finished) = event, finished == id { break }
          switch event {
          case .line(let raw, let heredoc, let promptID, let pasted, _, let deferredEcho):
            loop.readerParked = true
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !heredoc, text == "/hurry" {
              // Stop a foreground program before replaying hurry to the
              // agent loops once this command has unwound.
              task.cancel()
              deferredEvents.append(.line(raw, heredoc: false, promptID: promptID, pasted: pasted, inputReleased: true))
            } else if !heredoc, text == "/stop" {
              interruptHandler.requestInterrupt()
            } else if appSession, !heredoc, await answerAppModal(text) {
              await refreshStatus()
            } else if let question = appQuestion, !["/exit", "/quit"].contains(text) {
              if deferredEcho { screen?.writeUserMessage(raw, prompt: "") }
              appQuestion = nil
              question.yield(raw)
              question.finish()
            } else {
              deferredEvents.append(.line(
                raw, heredoc: heredoc, promptID: promptID, pasted: pasted, inputReleased: true,
                deferredEcho: deferredEcho))
              if !heredoc, ["/exit", "/quit"].contains(text) {
                interruptHandler.requestInterrupt()
              } else {
                await terminal.note("Queued until \(name) finishes. Ctrl+C or /stop cancels it.")
              }
            }
            await releaseReader(workspace: workspace, duringForeground: true)
          case .editInput(let draft, let command, _):
            loop.readerParked = true
            deferredEvents.append(.editInput(draft, command: command, inputReleased: true))
            await terminal.note("Editor queued until \(name) finishes.")
            await releaseReader(workspace: workspace, duringForeground: true)
          case .interrupt(let operation, let endedInput):
            if endedInput { loop.readerParked = true }
            // The signal/input path cancelled the registered task already.
            // Replay its other effects without parking the reopened reader.
            deferredEvents.append(.interrupt(operation, endedInput: false))
            await terminal.note("Cancelling \(name)…")
            await releaseReader(workspace: workspace, duringForeground: true)
          case .endOfFile:
            loop.readerEnded = true
            loop.readerParked = true
            interruptHandler.requestInterrupt()
            deferredEvents.append(event)
          case .switchAgent(let selection, let reply):
            // Navigation waits for acknowledgement on the input thread.
            // Queue its state change, but let that thread keep handling keys.
            deferredEvents.append(.switchAgent(selection, reply: {}))
            reply()
            await terminal.note("Agent switch queued until \(name) finishes.")
          case .switchTab(_, let reply):
            reply()
            await terminal.note("Switch tabs after \(name) finishes.")
          case .viewCommand(_, _, let reply):
            reply()
            await terminal.note("Change the view after \(name) finishes.")
          case .question(let question, let context, let reply) where appSession:
            await receiveQuestion(question, context, reply)
          case .questionFinished(let reply) where appSession:
            loop.questions.removeAll { $0.reply === reply }
            await refreshStatus()
          case .approval(let request, let reply) where appSession:
            await receiveApproval(request, reply)
          case .approvalFinished(let reply) where appSession:
            await removeApproval(reply)
          case .compaction(let request, let reply) where appSession:
            loop.compactions.append((request, reply, nil))
            await terminal.line("App context limit. Choose y to summarize, n to keep context, or c to stop.")
            await refreshStatus()
          case .compactionFinished(let reply) where appSession:
            loop.compactions.removeAll { $0.reply === reply }
            await refreshStatus()
          case .appQuestion(let text, let reply) where appSession:
            appQuestion = reply
            await terminal.line("App asks: \(text)")
          default:
            deferredEvents.append(event)
          }
        }
      }
      let value = await task.value
      let interrupted = interruptHandler.deactivate(interrupt)
      loop.foregroundCommand = nil
      if let previous { interruptHandler.restore(previous.id, cancellation: previous.cancel) }
      return (value, interrupted)
    }

    private func runRemoteWorkspace(_ action: String, arguments: [String], host: ACPRemoteHost) async throws {
      guard !(await runtime.internetAccessPolicy().isOffline) else {
        throw JSONRPCError.invalidParams("Turn off Airplane Mode before accessing remote hosts.")
      }
      let connection = try remoteServer.hosts.connection(for: host).workspace()
      let directory = AgentExecutionScope.directory
      _ = await runForeground("/remote \(action)", resumeInput: false) { [terminal] in
        do {
          try await RemoteWorkspaceCommand.run(action, arguments: arguments,
            connection: connection, directory: directory, terminal: terminal)
        } catch {
          await terminal.line(Task.isCancelled
            ? "Stopped remote operation; a command on the host may still be running."
            : "error: \(error.localizedDescription)", to: .standardError)
        }
      }
    }

    private func openRemoteShell(_ host: ACPRemoteHost, mode: String = "auto") async throws {
      guard !(await runtime.internetAccessPolicy().isOffline) else {
        throw JSONRPCError.invalidParams("Turn off Airplane Mode before accessing remote hosts.")
      }
      if mode == "live", !RemoteTerminalRelay.available {
        throw JSONRPCError.invalidParams("Live shells require a supported terminal; use /remote shell HOST cmd.")
      }
      let connection = try remoteServer.hosts.connection(for: host).workspace()
      let result = await runForeground("/remote shell", resumeInput: false) { [terminal] in
        do {
          let live = mode != "cmd" && RemoteTerminalRelay.available
            ? try await connection.supportsInteractiveTerminal() : false
          if mode == "live", !live {
            throw JSONRPCError.invalidParams("This host supports command execution only; use cmd mode.")
          }
          if live { try await RemoteTerminalRelay.run(connection: connection, name: host.name) }
          await connection.close()
          return Optional(live)
        } catch {
          await connection.close()
          await terminal.line(Task.isCancelled ? "Stopped remote shell." : "error: \(error.localizedDescription)", to: .standardError)
          return Bool?.none
        }
      }
      if result.value == false && !result.interrupted {
        remoteShell = host
        await terminal.line("Remote shell \(host.name). Command mode: each command starts in \(host.cwd) with a fresh environment. Type exit to return to pmai.")
      } else {
        remoteShell = nil
        if result.value == true { await terminal.line("Left remote shell \(host.name).") }
      }
    }

    /// After a command ran under a turn: says how what it changed meets the
    /// run. Chat edits are merged when its reply lands; operational settings
    /// are pushed into the live request and observed at its next safe boundary.
    private func noteTurnEffects(since before: REPLCommandSnapshot) async {
      guard let turn = chatProcessIDs[before.chatID].flatMap({ loop.chatTurns[$0] }) else { return }
      if session.id != before.chatID {
        guard turn.chatID == before.chatID else { return }
        if workspace.chats.contains(where: { $0.id == before.chatID }) {
          await terminal.note(
            "The turn running in '\(before.title)' finishes there; its reply lands in that chat.")
        } else {
          await terminal.note(
            "The turn running in '\(before.title)' goes on without its chat; /job log \(turn.pid.rawValue) will show its reply, Ctrl+C cancels it."
          )
        }
        return
      }
      if session.history.messages != before.messages, turn.chatID == session.id {
        await terminal.note(
          "A turn is running; what it adds goes after this edit when it finishes.")
      }
      if FileManager.default.currentDirectoryPath != before.directory {
        await terminal.note("A turn is running; its tools now work in the new directory.")
      }
      if session.profile.agentDefinition != before.agent, turn.chatID == session.id,
        await runtime.reconfigure(turn.pid, with: chatRequest())
      {
        await terminal.note(
          "Updated the running agent; the operation already in flight finishes, and the next model or tool call uses these settings."
        )
      }
    }

    /// Runs a one-off prompt with the active profile and no conversation
    /// messages. Its task runs alongside the chat; its output is collected
    /// until completion so two root streams do not share rendering state.
    private func startBTW(_ text: String) async {
      guard let request = btwRequest(text, profile: session.profile, sessionID: session.sessionID)
      else {
        await terminal.line("Usage: /btw PROMPT")
        return
      }
      do {
        let request = try await runtime.taskRequest(.btw, from: request)
        let pid = await runtime.allocateProcess(
          agentID: request.agentID, task: "btw: \(text)")
        await terminal.note("🤖 btw#\(pid.rawValue) started · Ctrl+C cancels it; /job kill \(pid.rawValue) stops it by ID")
        await beginTurn(request, process: pid, kind: .btw)
      } catch {
        await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      }
    }

    /// Sends typed text where it belongs: to the chat as a new turn when it
    /// is idle, or into an inbox the running agent reads at its next turn.
    private func deliver(_ text: String, to target: REPLMessageTarget, echo: String? = nil) async {
      var pendingEcho = echo
      func echoInput() {
        guard let pending = pendingEcho else { return }
        pendingEcho = nil
        screen?.writeUserMessage(pending, prompt: "")
      }
      defer { echoInput() }
      if REPLRedirection.current != nil, target != .main || activeTurn != nil {
        await terminal.note("Redirected prompts need an idle main chat; finish the current turn and use /job focus main.", tone: .error)
        return
      }
      switch target {
      case .main:
        guard activeTurn != nil else {
          echoInput()
          let pid = await mainProcess()
          let count = await runtime.supervisor.queuedMessages(for: pid).count
          if count > 0 {
            loop.pendingQueueMessage = text
            loop.pendingQueueRedirection = REPLRedirection.current
            await terminal.line(
              "\(count) queued message(s). Submit them before this message, ignore them for this turn, or clear them? [submit/ignore/clear]"
            )
          } else {
            await startTurn([text])
          }
          return
        }
        let pid = await mainProcess()
        pendingEcho = nil
        await terminal.queueUserMessage(text, to: pid, supervisor: runtime.supervisor, label: "queued")
        if screen?.isBufferMode != true {
          let waiting = await runtime.supervisor.queuedMessages(for: pid).count
          await terminal.note(
            "queued (\(waiting) waiting): it joins the conversation at the next model turn · /queue")
        }
      case .agent(let pid):
        guard let info = await runtime.supervisor.info(pid) else {
          await terminal.note("No agent #\(pid.rawValue). /job tree lists the running ones.")
          return
        }
        if pid == chatProcessIDs[session.id] {
          pendingEcho = nil
          await deliver(text, to: .main, echo: echo)
          return
        }
        guard info.externalSessionID == nil else {
          await terminal.note("ACP subagent #\(pid.rawValue) is controlled by its parent. Direct messages are not supported; /job log shows its work and /job cancel requests cancellation.")
          return
        }
        if pid == voicePID, loop.conversationTurns[pid] == nil {
          echoInput()
          await startVoiceTurn(text)
          return
        }
        if info.depth > 0, info.state.isTerminal, loop.conversationTurns[pid] == nil {
          echoInput()
          guard await preparePromptFileAccess(
            for: text, runtime: runtime, configuration: configuration,
            environment: ProcessInfo.processInfo.environment,
            promptFileAccess: promptFileAccess, approvalHandler: services.approvalHandler,
            terminal: terminal) else { return }
          guard var request = await runtime.conversationRequest(for: pid) else {
            await terminal.note("This older saved job has no conversation settings. Select main or create a new fork.")
            return
          }
          request.messages = AgentTranscriptEditor.answeringUnansweredToolCalls(
            in: request.messages, reason: "the previous run ended")
          let queued = await runtime.supervisor.drainInbox(pid)
          await terminal.showQueuedMessages(queued, destination: "agent:\(pid.rawValue)")
          request.messages.append(contentsOf: queued)
          request.messages.append(.user(text))
          await beginTurn(request, process: pid, kind: .conversation)
          return
        }
        pendingEcho = nil
        let label = "queued for agent#\(pid.rawValue) (\(info.agentID))"
        await terminal.queueUserMessage(text, to: pid, supervisor: runtime.supervisor, label: label)
        if screen?.isBufferMode != true {
          let waiting = await runtime.supervisor.queuedMessages(for: pid).count
          let when =
            await runtime.supervisor.isPaused(pid)
            ? "it is paused, so /job continue \(pid.rawValue) delivers it"
            : "delivered at its next model turn"
          await terminal.note("\(label) (\(waiting) waiting): \(when)")
        }
      }
      await refreshStatus()
    }

    private func deliver(_ text: String, to addresses: [REPLMessageAddress], echo: String? = nil) async {
      do {
        let main = await mainProcess()
        let recipients = try await messageRecipients(
          addresses, main: main, supervisor: runtime.supervisor)
        let echoPID = recipients.contains(where: { $0.pid == main }) ? main : recipients.first?.pid
        for info in recipients where info.pid != main {
          await deliver(text, to: .agent(info.pid), echo: echoPID == info.pid ? echo : nil)
        }
        if recipients.contains(where: { $0.pid == main }) {
          await deliver(text, to: .main, echo: echo)
        }
      } catch {
        if let echo { screen?.writeUserMessage(echo, prompt: "") }
        await terminal.note(error.localizedDescription)
      }
    }

    private func closeChatChop() async {
      guard let chop = loop.chatChop else { return }
      loop.chatChop = nil
      _ = interruptHandler.deactivate(chop.interrupt)
      if let operation = interruptOperation {
        interruptHandler.restore(operation.id, cancellation: operation.cancel)
      }
      await terminal.note("Chat chop closed.")
    }

    private func closeChatRewind(cancelled: Bool = true) async {
      guard let rewind = loop.chatRewind else { return }
      loop.chatRewind = nil
      _ = interruptHandler.deactivate(rewind.interrupt)
      if let operation = interruptOperation {
        interruptHandler.restore(operation.id, cancellation: operation.cancel)
      }
      if cancelled { await terminal.note("Rewind cancelled.") }
    }

    private func showChatChopMessage() async {
      guard let chop = loop.chatChop,
        let index = session.history.index(ofMessageID: chop.messageID)
      else { return }
      await terminal.line(
        await renderChatMessage(
          session.history[index], index: index, count: session.history.count, terminal: terminal))
    }

    private func answerChatChop(_ text: String) async {
      guard let chop = loop.chatChop else { return }
      if ["q", "quit"].contains(text.lowercased()) {
        await closeChatChop()
        return
      }
      guard chop.chatID == session.id,
        let index = session.history.index(ofMessageID: chop.messageID)
      else {
        await terminal.note("The selected message is no longer in this chat.")
        await closeChatChop()
        return
      }
      let before = REPLCommandSnapshot(session: session)
      switch text.lowercased() {
      case "n", "next", "b", "back", "prev", "previous":
        let next = index + (["n", "next"].contains(text.lowercased()) ? 1 : -1)
        guard session.history.messages.indices.contains(next) else {
          await terminal.line(next < 0 ? "Already at the first message." : "Already at the last message.")
          return
        }
        loop.chatChop?.messageID = session.history[next].id
      case "p", "pin", "unpin":
        let message = session.history[index]
        let pinned = text.lowercased() == "p" ? !message.isPinned : text.lowercased() == "pin"
        session.history.setMessagePinned(pinned, id: message.id)
        await terminal.line("\(pinned ? "📌 Pinned" : "Unpinned") message \(index + 1) (id: \(message.id)).")
      case "e", "edit":
        await editChatMessage(at: index, session: &session, terminal: terminal)
      case "d", "delete":
        await removeChatMessage(at: index, session: &session, terminal: terminal)
      case "x", "chop":
        await trimChatMessages(through: index, session: &session, terminal: terminal)
      default:
        await terminal.line("Choose n (next), b (previous), p (pin/unpin), e (edit), d (delete), x (chop after), or q (quit).")
        return
      }
      if session.history.messages != before.messages {
        // Linked tool-message removal can also remove earlier messages. Pick
        // the next surviving neighbor by ID instead of reusing a shifted index.
        if session.history.index(ofMessageID: chop.messageID) == nil {
          let remaining = Set(session.history.messages.map(\.id))
          let neighbor = before.messages.dropFirst(index + 1).first { remaining.contains($0.id) }
            ?? before.messages.prefix(index).last { remaining.contains($0.id) }
          if let neighbor { loop.chatChop?.messageID = neighbor.id }
        }
        session.touch()
        await recordSubagents()
        workspace.upsert(session.chat, selecting: true)
        await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
        await noteTurnEffects(since: before)
      }
      if session.history.isEmpty {
        await terminal.line("No conversation messages left.")
        await closeChatChop()
      } else {
        await showChatChopMessage()
      }
    }

    /// A modal owns ordinary input until answered. Slash commands remain available.
    private func answerApproval(_ text: String) async -> Bool {
      if let editing = loop.editingApproval {
        // Settings and inspection remain available while an edit prompt is
        // open; only an ordinary line is interpreted as replacement JSON.
        if text.hasPrefix("/") { return false }
        if let data = text.data(using: .utf8),
          let value = try? JSONDecoder().decode(JSONValue.self, from: data),
          value.objectValue != nil
        {
          loop.editingApproval = nil
          editing.reply.resume(with: .approve(arguments: value))
          await terminal.note("approved \(editing.request.tool.name) with the edited arguments")
        } else {
          await terminal.note(
            "Enter a valid JSON object for \(editing.request.tool.name), or Ctrl+C to cancel.", tone: .warning)
        }
        return true
      }
      guard let index = loop.approvalIndex(for: promptChatScope) else { return false }
      let waiting = loop.approvals[index]
      if text.hasPrefix("/") { return false }
      if waiting.request.runLimitSummary != nil {
        guard let choice = ACP.RunLimitChoice(input: text) else {
          await terminal.note(REPLModalPrompt.remoteRunLimitHelp, tone: .warning)
          return true
        }
        loop.approvals.remove(at: index)
        waiting.reply.resume(with: .approve(arguments: .string(choice.rawValue)))
        return true
      }
      let tool = waiting.request.tool.name
      switch text.lowercased() {
      case "y", "yes":
        waiting.reply.resume(with: .approve(arguments: waiting.request.call.arguments))
        await terminal.note("approved \(tool)")
      case "a", "always":
        do {
          try await services.approvalHandler.saveApprovalMode(.yolo, includingPaths: true)
        } catch {
          await terminal.note("Could not save yolo: \(error.localizedDescription). Choose s for this session.", tone: .warning)
          return true
        }
        waiting.reply.resume(with: .approve(arguments: waiting.request.call.arguments))
        await terminal.note("approved \(tool); yolo for tools and path approvals (saved for this project)")
      case "s", "session":
        await services.approvalHandler.setApprovalMode(.yolo)
        waiting.reply.resume(with: .approve(arguments: waiting.request.call.arguments))
        await terminal.note("approved \(tool); tool.approval = yolo for this session, including path approvals (not saved)")
      case let answer where ["t", "tool", "tool-specific-yolo"].contains(answer)
        && tool != "files_path_access":
        do {
          try await services.approvalHandler.saveToolYolo(tool)
        } catch {
          await terminal.note("Could not save tool-specific yolo: \(error.localizedDescription).", tone: .warning)
          return true
        }
        waiting.reply.resume(with: .approve(arguments: waiting.request.call.arguments))
        await terminal.note("approved \(tool); yolo for this tool only (saved for this project); path approvals still apply")
      case "n", "no":
        waiting.reply.resume(with: .deny(reason: "Denied by user."))
        await terminal.note("denied \(tool)")
      case "e" where tool != "files_path_access", "edit" where tool != "files_path_access":
        loop.approvals.remove(at: index)
        loop.editingApproval = waiting
        await terminal.note("Type the replacement JSON arguments for \(tool):")
        return true
      case "c", "cancel":
        waiting.reply.resume(with: .cancelRun)
        await terminal.note("cancelling the run that asked for \(tool)")
      default:
        let prompt = REPLModalPrompt.approval(waiting.request, id: waiting.reply.id, editing: false)
        await terminal.note(
          "Answer \(prompt.input.choices.joined(separator: "/")) for \(tool). Slash commands remain available.", tone: .warning)
        return true
      }
      loop.approvals.remove(at: index)
      await releasePendingApprovalsIfUnattended()
      return true
    }

    /// Choosing yolo approval while calls already wait for approval releases them as
    /// well as future calls. Otherwise the setting is live but the run still
    /// appears blocked on decisions made under the old value.
    private func releasePendingApprovalsIfUnattended() async {
      if let editing = loop.editingApproval,
        await services.approvalHandler.permitsUnattendedApproval(editing.request)
      {
        editing.reply.resume(with: .approve(arguments: editing.request.call.arguments))
        loop.editingApproval = nil
      }
      var pending: [REPLLoop.Approval] = []
      for approval in loop.approvals {
        if await services.approvalHandler.permitsUnattendedApproval(approval.request) {
          pending.append(approval)
        }
      }
      let approvedIDs = Set(pending.map { $0.reply.id })
      loop.approvals.removeAll { approvedIDs.contains($0.reply.id) }
      for approval in pending {
        approval.reply.resume(with: .approve(arguments: approval.request.call.arguments))
      }
      if !pending.isEmpty {
        await terminal.note(
          "approved \(pending.count) waiting tool call\(pending.count == 1 ? "" : "s"); yolo enabled for these tools"
        )
      }
    }

    private func handleFocus(_ argument: String) async {
      let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        if configuration?.ui.broadcast == true {
          await terminal.line(
            "Messages go to every active agent. /set ui.broadcast off restores the focus.")
          return
        }
        switch loop.focus {
        case .main:
          await terminal.line(
            "Messages go to this chat. /job focus PID sends them to a running agent.")
        case .agent(let pid):
          await terminal.line(
            "Messages go to agent#\(pid.rawValue). /job focus main returns to the chat.")
        }
        return
      }
      guard let target = focusTarget(trimmed) else {
        await terminal.line("Usage: /job focus <PID|main>")
        return
      }
      switch target {
      case .main:
        loop.focus = .main
        await refreshConversation()
        await terminal.line(
          configuration?.ui.broadcast == true
            ? "Focus saved: main. Broadcast is on; @main TEXT addresses this chat."
            : "Messages go to this chat again.")
      case .agent(let pid):
        guard let info = await runtime.supervisor.info(pid) else {
          await terminal.line("No agent #\(pid.rawValue). /job tree lists the running ones.")
          return
        }
        guard info.depth > 0 else {
          if pid == chatProcessIDs[session.id] {
            await handleFocus("main")
          } else {
            await terminal.line("agent#\(pid.rawValue) belongs to another chat; /chat use selects its conversation.")
          }
          return
        }
        guard await conversationTabs().contains(where: { $0.pid == pid }) else {
          await terminal.line("agent#\(pid.rawValue) belongs to another chat; /chat use selects its conversation.")
          return
        }
        loop.focus = .agent(pid)
        await refreshConversation()
        if info.externalSessionID != nil {
          await terminal.line("Viewing ACP subagent #\(pid.rawValue). Its parent controls messages; /job cancel requests cancellation.")
          return
        }
        await terminal.line(
          configuration?.ui.broadcast == true
            ? "Focus saved: agent#\(pid.rawValue). Broadcast is on; @\(pid.rawValue) TEXT addresses this agent."
            : "Messages go to agent#\(pid.rawValue) (\(info.agentID)) until /job focus main; @main TEXT still reaches the chat."
        )
      }
    }

    private func forceQueue(_ pid: AgentPID, main: AgentPID) async {
      guard let info = await runtime.supervisor.info(pid) else {
        await terminal.note("No agent #\(pid.rawValue). /job tree lists the running ones.")
        return
      }
      if await runtime.forceQueue(for: pid) {
        loop.interruptDecisions(for: [pid], reason: "Interrupted by /queue force.")
        await terminal.note("Continuing agent#\(pid.rawValue) with queued prompts.")
        return
      }
      let queued = await runtime.supervisor.queuedMessages(for: pid)
      guard queued.contains(where: \.isUserInput) else {
        await terminal.note("No queued prompts for agent#\(pid.rawValue).")
        return
      }
      if pid == main, activeTurn == nil {
        await continueTurn()
      } else if info.depth > 0, info.state.isTerminal {
        await continueConversation(info)
      } else {
        await terminal.note("Queued prompts for agent#\(pid.rawValue) are held for a later turn.")
      }
    }

    private func continueConversation(_ info: AgentProcessInfo) async {
      let pid = info.pid
      if await runtime.supervisor.isPaused(pid) {
        await runtime.supervisor.resume(pid)
        await terminal.note("Continued agent#\(pid.rawValue).")
      } else if !info.state.isTerminal || loop.conversationTurns[pid] != nil {
        await terminal.note("agent#\(pid.rawValue) is already running.")
      } else if var request = await runtime.conversationRequest(for: pid) {
        let queued = await runtime.supervisor.drainInbox(pid)
        if queued.isEmpty, let last = request.messages.last,
          last.role == .assistant, last.toolCalls.isEmpty
        {
          await terminal.note("Nothing to continue: the last reply was complete. Type a message instead.")
        } else if request.messages.contains(where: { $0.role != .system }) || !queued.isEmpty {
          request.messages = AgentTranscriptEditor.answeringUnansweredToolCalls(
            in: request.messages, reason: "the previous run ended")
          await terminal.showQueuedMessages(queued, destination: "agent:\(pid.rawValue)")
          request.messages.append(contentsOf: queued)
          await beginTurn(request, process: pid, kind: .conversation)
        } else {
          await terminal.note("Nothing to continue yet: this agent has no messages.")
        }
      } else {
        await terminal.note("This older saved job has no conversation settings. Select main or create a new fork.")
      }
    }

    private func handleConversationCommand(_ name: String, argument: String) async -> Bool {
      guard case .agent(let pid) = loop.focus else { return false }
      let action = argument.split(maxSplits: 1, whereSeparator: \.isWhitespace).first?.lowercased() ?? ""
      let rating = MessageRating(rawValue: String(name.dropFirst()))
      let messageActions: Set<String> = ["list", "log", "last", "edit", "del", "delete", "rm", "undo", "trim", "rewind", "pin", "pins", "pinlist", "unpin"]
      guard rating != nil || name == "/copy" || name == "/last" || name == "/continue"
        || (name == "/msg" && messageActions.contains(action))
        || (name == "/chat" && action == "clear"),
        let info = await runtime.supervisor.info(pid) else { return false }
      if info.externalSessionID != nil, rating != nil || name == "/continue"
        || (name != "/copy" && name != "/last" && !["list", "log", "last", "pins", "pinlist"].contains(action)) {
        await terminal.note("ACP subagent conversations are read-only. Their parent controls new work.")
        return true
      }
      var focused = session
      let messages = await runtime.supervisor.transcript(pid)
      focused.history.replaceAll(with: session.redactor?.unredact(messages) ?? messages)
      focused.title = info.displayName
      if name == "/continue" {
        await continueConversation(info)
      } else if name == "/copy" {
        let copySession = focused
        let command = await runForeground(name) { [terminal] in
          await copyToClipboard(argument, session: copySession, terminal: terminal)
        }
        if command.interrupted { await terminal.note("cancelled \(name)") }
      } else if let rating {
        guard info.state.isTerminal else {
          await terminal.note("Wait for this agent's turn to finish before rating its reply.")
          return true
        }
        let source = focused
        let command = await runForeground(name) { [runtime, terminal] in
          var rated = source
          await handleRatingCommand(
            rating, argument: argument, session: &rated, runtime: runtime, terminal: terminal)
          return rated.history.messages
        }
        await runtime.supervisor.note(pid, transcript: command.value)
        await recordSubagents()
        workspace.upsert(session.chat, selecting: true)
        await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
        if command.interrupted { await terminal.note("cancelled \(name)") }
      } else {
        let readOnly = name == "/last" || ["list", "log", "last", "pins", "pinlist"].contains(action)
        guard readOnly || info.state.isTerminal else {
          await terminal.note("Wait for this agent's turn to finish before editing its transcript.")
          return true
        }
        if action == "clear" {
          focused.history.replaceAll(with: focused.history.messages.filter { $0.role == .system })
          await terminal.line("Conversation cleared.")
        } else {
          guard let selected = await resolveMessageArgument(
            name == "/last" ? "last" : argument, messages: focused.history.messages
          ) else { return true }
          await withTurnInterruptSetAside {
            await handleMessageCommand(
              selected, session: &focused, runtime: runtime, terminal: terminal)
          }
        }
        if !readOnly {
          await runtime.supervisor.note(pid, transcript: focused.history.messages)
          await recordSubagents()
          workspace.upsert(session.chat, selecting: true)
          await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
        }
      }
      return true
    }

    private func switchAgent(_ selection: REPLAgentSwitch, reply: () -> Void = {}) async {
      // The reader must see the new draft and destination before consuming
      // the next key. Provider status and quota work can follow the handoff.
      func select() async {
        let tabs = await conversationTabs()
        guard !tabs.isEmpty else { return }
        let root = chatProcessIDs[session.id]
        let current: AgentPID? = if case .agent(let pid) = loop.focus { pid } else { root }
        let index = tabs.firstIndex { $0.pid == current } ?? 0
        let target: AgentPID?
        switch selection {
        case .slot(let number):
          guard tabs.indices.contains(number - 1) else { return }
          target = tabs[number - 1].pid
        case .next:
          target = tabs[(index + 1) % tabs.count].pid
        case .previous:
          target = tabs[(index + tabs.count - 1) % tabs.count].pid
        case .parent:
          target = tabs[index].parent ?? root
        case .session(let chatID, let pid):
          guard chatID == session.id, pid == nil || tabs.contains(where: { $0.pid == pid }) else { return }
          target = pid ?? root
          screen?.focusPrompt()
        }
        loop.focus = target == root ? .main : target.map { .agent($0) } ?? .main
        await refreshConversation(processSnapshot: tabs)
        reader.update(await inputPrompt())
      }
      await select()
      reply()
      await refreshStatusLine()
    }

    private func handleSubagents(_ argument: String) async {
      let value = argument.trimmingCharacters(in: .whitespacesAndNewlines)
      let fields = value.split(maxSplits: 1, whereSeparator: \.isWhitespace)
      if fields.first?.lowercased() == "fork" {
        await forkSubagent(fields.count == 2 ? String(fields[1]) : "")
        return
      }
      switch value.lowercased() {
      case "" where canShowPicker:
        await pickSession()
      case "next": await switchAgent(.next)
      case "previous", "prev": await switchAgent(.previous)
      case "parent": await switchAgent(.parent)
      case "main", "0": await handleFocus("main")
      case "", "list":
        let tree = sessionTree(await conversationTabs())
        await terminal.line("Agent conversations:\n" + tree.text + "\n/sessions PID or /sessions main switches conversations.")
      default:
        await handleFocus(value)
      }
    }

    private func pickSession() async {
      let tree = sessionTree(await conversationTabs())
      if let row = await pick("Select an agent conversation",
        items: tree.rows.map { ($0, $0.label) }, current: tree.rows.first(where: \.focused)) {
        await handleFocus(row.pid.map { String($0.rawValue) } ?? "main")
      }
    }

    private func handleSessions(_ argument: String) async {
      switch argument.lowercased() {
      case "" where screen?.isBufferMode == true && REPLRedirection.current == nil:
        if screen?.viewShowsSessions != true { screen?.setView(.sessions, title: "sessions") }
      case "off":
        if screen?.viewShowsSessions == true { screen?.closeView() }
      case "pick" where canShowPicker:
        await pickSession()
      case "", "list", "pick":
        await handleSubagents("list")
      case "help":
        await terminal.line(conversationsHelp)
      default:
        await handleSubagents(argument)
      }
    }

    private func mainForkMessages(_ messages: [AgentMessage]) async -> [AgentMessage] {
      if let turn = activeTurn, let lastSent = turn.sent.last {
        let transcript = await runtime.supervisor.transcript(turn.pid)
        // A prompt can arrive while the supervisor still holds the previous turn's transcript.
        if AgentConversationContext.messages(from: transcript).contains(where: { $0.id == lastSent.id }) {
          return mergedTranscript(current: messages, sent: turn.sent,
            result: turn.redactor?.unredact(transcript) ?? transcript)
        }
      }
      return messages
    }

    private func snapshotFork(title: String) async -> AgentChat? {
      guard await loadSessionHistory() else { return nil }
      await recordSubagents()
      let source = session.chat
      var chat = source.forked(title: title)
      chat.messages = AgentTranscriptEditor.answeringUnansweredToolCalls(
        in: await mainForkMessages(source.messages), reason: "forked before the tool finished")
      workspace.upsert(source)
      return chat
    }

    private func forkChat(_ argument: String) async {
      do {
        if canShowPicker, argument.hasPrefix("--reuse") {
          let fields = argument.split(maxSplits: 2, whereSeparator: \.isWhitespace)
          if fields.first == "--reuse", fields.count == 1 || fields[1] == "--" {
            try await requireIdleWorkspace()
            let git = LocalGitWorkspace(directory: AgentExecutionScope.directory)
            let (repository, _) = try await gitRepository(git, remote: currentRemoteGit())
            let items = repository.worktrees.filter(\.canBrowse).map { ($0.path, "\($0.branchLabel) · \($0.path)") }
            guard let path = await pick("Fork chat into Git worktree", items: items,
              current: repository.currentWorktree?.path) else { return }
            let message = fields.count == 3 ? String(fields[2]) : ""
            try await forkChat(message, into: .existing(path))
            return
          }
        }
        let (choice, message) = try gitForkArguments(argument)
        try await forkChat(message, into: choice)
      } catch {
        await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      }
    }

    private func forkChat(_ message: String, into choice: GitWorktreeChoice?) async throws {
      let chatID = session.id
      let title = AgentChat.derivedTitle(from: message) ?? ""
      if let remote = try currentRemoteGit() {
        try await requireIdleWorkspace()
        guard let provider = await runtime.registeredProvider(session.profile.provider) as? ACPProvider else {
          throw JSONRPCError.invalidParams("This remote host does not support forking conversations.")
        }
        guard var chat = await snapshotFork(title: title) else { return }
        let cwd: String?
        if let choice {
          cwd = try await remoteCheckout(choice, remote: remote)
        } else { cwd = nil }
        let directory = AgentExecutionScope.directory
        let copy = try await provider.forkRemoteChat(sessionID: session.sessionID, localDirectory: directory,
          options: session.profile.options, destinationCwd: cwd)
        try await provider.adoptRemoteChat(copy.sessionID, sessionID: chat.sessionID, localDirectory: directory)
        chat.primaryAgent.options.additional[ACPProvider.remoteCheckoutOption] = .string(copy.cwd)
        workspace.upsert(chat, selecting: true)
        openChatTab(chat)
        await restoreSavedSubagents()
        await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
        await refreshChatIdentity()
        await terminal.note("Forked chat in \(remote.host.name) · \(copy.cwd).")
        if !message.isEmpty { await deliver(message, to: .main, echo: message) }
        return
      } else if let choice {
        try await requireIdleWorkspace()
        guard let chat = await snapshotFork(title: title) else { return }
        let directory = try await resolveWorktree(choice)
        if directory.path == project.workingDirectory {
          workspace.upsert(chat, selecting: true)
          openChatTab(chat)
          await restoreSavedSubagents()
          await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
        } else {
          try await openWorkspaceDirectory(directory.path, fork: chat)
        }
      } else {
        await switchChatTab(.fork, title: title)
      }
      guard chatID != session.id else { return }
      await terminal.note(choice == nil ? "Forked chat into a new tab." : "Forked chat into \(project.workingDirectory).")
      if !message.isEmpty { await deliver(message, to: .main, echo: message) }
    }

    private func requireIdleWorkspace() async throws {
      if !loop.hasTurns, canChangeTab() {
        let processes = await runtime.supervisor.liveProcesses()
        if processes.isEmpty { return }
      }
      throw JSONRPCError.invalidParams("Stop running agents and finish open prompts before changing the workspace.")
    }

    private func currentRemoteGit() throws -> REPLRemoteGit? {
      let provider = session.profile.provider.rawValue
      guard provider.hasPrefix("remote.") else { return nil }
      let name = String(provider.dropFirst("remote.".count))
      let hosts = remoteServer.hosts
      let host = try hosts.host(name)
      let cwd = session.profile.options.additional[ACPProvider.remoteCheckoutOption]?.stringValue ?? host.cwd
      return REPLRemoteGit(host: try hosts.connection(for: host), cwd: cwd)
    }

    private func refreshRemoteGitStatus() async {
      guard !(await runtime.internetAccessPolicy().isOffline),
        let remote = try? currentRemoteGit() else { remoteGitStatus = nil; return }
      let provider = session.profile.provider
      if remoteGitStatus?.provider == provider, remoteGitStatus?.cwd == remote.cwd { return }
      remoteGitStatus = (provider, remote.cwd, nil, nil)
      if let context = try? await remote.use({ try await $0.gitContext() }) {
        remoteGitStatus = (provider, remote.cwd, context.repository?.currentWorktree?.branchLabel, context.boxID)
      }
    }

    private func remoteCheckout(_ choice: GitWorktreeChoice, remote: REPLRemoteGit) async throws -> String {
      guard !(await runtime.internetAccessPolicy().isOffline) else { throw InternetAccessError.offline }
      return try await remote.use { connection in
        switch choice {
        case .existing(let selector):
          guard let repo = try await WorkspaceGitRepository.load(on: connection) else {
            throw JSONRPCError.invalidParams("The remote folder is outside a Git repository.")
          }
          return try repo.checkout(matching: selector, relativeTo: remote.cwd).path
        case .new(let name, let base):
          return try await connection.createWorktree(name: name, base: base)
        }
      }
    }

    private func openRemoteWorktree(_ path: String, remote: REPLRemoteGit) async throws {
      guard remote.host.backend != .openCode else {
        throw JSONRPCError.invalidParams("Remote worktree selection requires a pmai host.")
      }
      try await requireIdleWorkspace()
      await newChatTab()
      session.profile.options.additional[ACPProvider.remoteCheckoutOption] = .string(path)
      await refreshChatIdentity()
      await terminal.line("Opened worktree on \(remote.host.name) · \(path).")
    }

    private func openWorkspaceDirectory(_ path: String, fork: AgentChat? = nil) async throws {
      try await requireIdleWorkspace()
      let directory = try startupDirectory(path, option: "workspace", environment: ProcessInfo.processInfo.environment)
      #if os(macOS) || os(Linux)
      if try ProjectBoxes(home: home).find(at: directory)?.enabled == true {
        throw ProjectBoxes.Failure("This project is boxed. Launch pmai in that directory to enter its environment.")
      }
      #endif
      let target = try home.openProject(atWorkingDirectory: directory)
      if target.id == project.id {
        try enterStartupDirectory(directory)
        await terminal.line("Already in '\(project.displayName)'.")
        return
      }
      let nextStore = home.chatStore(for: target)
      var nextWorkspace = try nextStore.loadWorkspace(paged: true)
      let nextChat: AgentChat
      if var fork {
        // File approvals belong to the source checkout.
        fork.accessedFiles = []
        nextChat = fork
        nextWorkspace.upsert(fork, selecting: true)
      } else if let chat = nextWorkspace.orderedChats.first(where: { !$0.isArchived }) ?? nextWorkspace.orderedChats.first {
        nextChat = try loadWorkspaceChat(chat, from: nextStore)
        nextWorkspace.upsert(nextChat, selecting: true)
      } else {
        let agent = configuration?.agents.first { $0.id == configuration?.defaultAgent } ?? localProfile.agentDefinition
        nextChat = nextWorkspace.startNewChat(primaryAgent: agent)
      }
      await recordSubagents()
      workspace.upsert(session.chat, selecting: true)
      let write = await REPLWorkspaceWriter.shared.enqueue(workspace, store: store)
      workspace = try await write.value
      let previousSession = session
      let previousDirectory = FileManager.default.currentDirectoryPath
      session = REPLSession(chat: nextChat)
      do {
        try enterStartupDirectory(directory)
        try await restoreChatConfiguration(previous: previousSession, isNewChat: nextChat.isDisposable)
        try await services.approvalHandler.focusProject(home.storageDirectory(for: target).appendingPathComponent("settings.json"))
        let debugLog = await services.approvalHandler.isDebugEnabled()
          ? try AgentDebugLog(url: await services.approvalHandler.debugLogURL()) : nil
        if fork != nil {
          let write = await REPLWorkspaceWriter.shared.enqueue(nextWorkspace, store: nextStore)
          nextWorkspace = try await write.value
        }
        await runtime.configureDebugLog(debugLog)
      } catch {
        let attemptedSession = session
        session = previousSession
        _ = FileManager.default.changeCurrentDirectoryPath(previousDirectory)
        try? await restoreChatConfiguration(previous: attemptedSession, isNewChat: false)
        try? await services.approvalHandler.focusProject(home.storageDirectory(for: project).appendingPathComponent("settings.json"))
        throw error
      }
      project = target
      store = nextStore
      workspace = nextWorkspace
      remoteReturnChatID = nil
      services.memory.adopt(project: target, settings: configuration?.memory ?? .init())
      services.todo.focus(project: target)
      services.skills.focus(project: target)
      await restoreSavedSubagents()
      await refreshChatIdentity()
      await terminal.line("Opened project '\(target.displayName)' · \(target.workingDirectory) · chat '\(session.title)'.")
    }

    private func gitRepository(
      _ git: LocalGitWorkspace, remote: REPLRemoteGit?, conversations: Bool = false, sizes: Bool = false
    ) async throws -> (WorkspaceGitRepository, WorkspaceGitContext?) {
      let context: WorkspaceGitContext?
      let checkout: WorkspaceGitRepository?
      if let remote {
        guard !(await runtime.internetAccessPolicy().isOffline) else { throw InternetAccessError.offline }
        (checkout, context) = try await remote.use { connection in
          let info = try await connection.gitContext(includeConversations: conversations,
            includeWorktreeSizes: sizes)
          if let info { return (info.repository, info) }
          return (try await WorkspaceGitRepository.load(on: connection), nil)
        }
        remoteGitStatus = (session.profile.provider, remote.cwd, checkout?.currentWorktree?.branchLabel, context?.boxID)
      } else {
        context = nil
        checkout = try await Task.detached { try git.repository() }.value
      }
      guard let repository = checkout else {
        throw JSONRPCError.invalidParams("This directory is outside a Git repository.")
      }
      return (repository, context)
    }

    private func handleGit(_ argument: String) async throws {
      let action = argument.split(maxSplits: 1, whereSeparator: \.isWhitespace).first
      let fields = try shellWords(argument, stopAtDoubleDash: action == "split")
      if fields == ["help"] {
        await showCommandHelp("git", detailed: true, terminal: terminal)
        return
      }
      let git = LocalGitWorkspace(directory: AgentExecutionScope.directory)
      if fields == ["pr", "create"] {
        guard try currentRemoteGit() == nil else {
          throw WorkspaceFileError("Run /git pr create from a local Git checkout.")
        }
        guard !(await runtime.internetAccessPolicy().isOffline) else { throw InternetAccessError.offline }
        try await requireIdleWorkspace()
        _ = await runForeground("/git pr create") { [terminal] in
          do {
            let url = try await git.createGitHubPullRequest()
            await terminal.line("Opened pull request \(TerminalListPicker.singleLine(url))")
          } catch is CancellationError {
            await terminal.note("Pull request creation interrupted. Check GitHub before retrying.")
          } catch {
            await terminal.line("error: \(error.localizedDescription)", to: .standardError)
          }
        }
        return
      }
      if fields == ["status"] {
        let remote = try currentRemoteGit()
        if remote != nil, await runtime.internetAccessPolicy().isOffline { throw InternetAccessError.offline }
        let lookup = await runForeground("/git status") { () -> Result<Data, any Error> in
          do {
            if let remote { return .success(try await remote.use { try await WorkspaceGitStatus.read(on: $0) }) }
            return .success(try await git.status())
          } catch { return .failure(error) }
        }
        if lookup.interrupted { return }
        let status = String(decoding: try lookup.value.get(), as: UTF8.self)
        await terminal.line(status.trimmingCharacters(in: .newlines))
        return
      }
      if fields.first == "locdiff" {
        guard fields.count <= 2 else { throw JSONRPCError.invalidParams("Usage: /git locdiff [GITHUB_URL]") }
        let changes: GitLineChanges
        if fields.count == 2 {
          guard !(await runtime.internetAccessPolicy().isOffline) else { throw InternetAccessError.offline }
          let url = fields[1]
          let config = configuration
          let lookup = await runForeground("/git locdiff") { () -> Result<GitLineChanges, any Error> in
            do { return .success(try await gitHubLineChanges(url, configuration: config)) }
            catch { return .failure(error) }
          }
          if lookup.interrupted {
            await terminal.note("Line count cancelled.")
            return
          }
          changes = try lookup.value.get()
        } else if let remote = try currentRemoteGit() {
          guard !(await runtime.internetAccessPolicy().isOffline) else { throw InternetAccessError.offline }
          changes = try await remote.use { try await GitLineChanges.unstaged(on: $0) }
        } else {
          changes = try await Task.detached { try git.unstagedLineChanges() }.value
        }
        await terminal.line("+\(changes.additions) lines added, -\(changes.deletions) lines removed")
        return
      }
      let remote = try currentRemoteGit()
      let listWorktrees = fields == ["worktree"] || fields == ["worktree", "list"]
      let (repository, context) = try await gitRepository(git, remote: remote,
        conversations: fields.first == "worktree", sizes: listWorktrees)
      let args = Array(fields.dropFirst())
      switch fields.first {
      case nil:
        if let checkout = repository.currentWorktree {
          await terminal.line("\(checkout.branchLabel) · \(checkout.path)")
        } else { await terminal.line("No checkout is active.") }
      case "cleanup" where args.isEmpty:
        guard remote == nil, repository.root != nil else {
          throw WorkspaceFileError("Run /git cleanup from a local Git checkout.")
        }
        try await requireIdleWorkspace()
        await startTurn([gitCleanupPrompt])
      case "pull" where args.count <= 2:
        guard remote == nil, let root = repository.root else {
          throw WorkspaceFileError("Run /git pull from a local Git checkout.")
        }
        guard !(await runtime.internetAccessPolicy().isOffline) else { throw InternetAccessError.offline }
        try await requireIdleWorkspace()
        let source = try gitPullTarget(args)
        let target = LocalGitWorkspace(directory: URL(fileURLWithPath: root, isDirectory: true))
        let profile = session.profile
        let redaction = configuration?.redact ?? .off
        _ = await runForeground("/git pull") { [runtime, terminal] in
          do {
            try await pullGitChanges(in: target, target: source, profile: profile, runtime: runtime,
              redaction: redaction, terminal: terminal)
          } catch is CancellationError {
            await terminal.note("Pull cancelled. Use git status to check the checkout.")
          } catch {
            await terminal.line("error: \(error.localizedDescription)", to: .standardError)
          }
        }
        checkoutBranch = await Task.detached { try? target.branchLabel() }.value
      case "commit" where args.isEmpty:
        guard remote == nil, let root = repository.root else {
          throw WorkspaceFileError("Run /git commit from a local Git checkout.")
        }
        try await requireIdleWorkspace()
        let target = LocalGitWorkspace(directory: URL(fileURLWithPath: root, isDirectory: true))
        let profile = session.profile
        _ = await runForeground("/git commit") { [runtime, terminal] in
          do { try await commitGitChanges(in: target, profile: profile, runtime: runtime, terminal: terminal) }
          catch is CancellationError { await terminal.note("Commit cancelled.") }
          catch { await terminal.line("error: \(error.localizedDescription)", to: .standardError) }
        }
      case "squash" where args.isEmpty:
        guard remote == nil, let root = repository.root else {
          throw WorkspaceFileError("Run /git squash from a local Git checkout.")
        }
        try await requireIdleWorkspace()
        let target = LocalGitWorkspace(directory: URL(fileURLWithPath: root, isDirectory: true))
        _ = await runForeground("/git squash") { [terminal] in
          do {
            let result = try await target.squashUnpushedCommits()
            await terminal.line("Squashed \(result.count) unpushed commits into \(result.commit.prefix(12)).")
          } catch is CancellationError {
            await terminal.note("Squash cancelled. Use git status to check the branch.")
          } catch {
            await terminal.line("error: \(error.localizedDescription)", to: .standardError)
          }
        }
      case "split":
        guard remote == nil, let root = repository.root else {
          throw WorkspaceFileError("Run /git split from a local Git checkout.")
        }
        try await requireIdleWorkspace()
        let target = LocalGitWorkspace(directory: URL(fileURLWithPath: root, isDirectory: true))
        let options = try GitSplitOptions(args)
        let profile = session.profile
        let confirm = canShowPicker && !options.yes
        let planned = await runForeground("/git split", resumeInput: !confirm) { [runtime, terminal] () -> Result<PreparedGitSplit, any Error> in
          do {
            return .success(try await planGitSplit(in: target, options: options, profile: profile,
              runtime: runtime, terminal: terminal))
          } catch { return .failure(error) }
        }
        if planned.interrupted { return }
        let proposal = try planned.value.get()
        await terminal.line(proposal.preview)
        if confirm {
          guard await pick("Apply this commit split?", items: [(false, "Cancel"), (true, "Apply split")]) == true else {
            return
          }
        } else if !options.yes {
          await terminal.note("Use --yes to generate and apply a split in this mode.")
          return
        }
        let applied = await runForeground("/git split") { () -> Result<String, any Error> in
          do { return .success(try await target.applyGitSplit(proposal.split, groups: proposal.commits)) }
          catch { return .failure(error) }
        }
        if applied.interrupted { return }
        let tip = try applied.value.get()
        await terminal.line("Split into \(proposal.commits.count) commits. New tip \(tip.prefix(12)).")
      case "branch" where args.count <= 1:
        let branches = repository.branches.filter(\.canSwitch)
        let current = repository.currentWorktree?.branch
        let selector: String?
        if let name = args.first { selector = name }
        else if canShowPicker {
          var occupied = Set<String>()
          for worktree in repository.worktrees where worktree.canBrowse {
            if let branch = worktree.branch { occupied.insert(branch.id) }
          }
          let available = branches.filter { $0.id == current?.id || !occupied.contains($0.id) }
          selector = await pick("Switch Git branch", items: available.map { ($0.name, $0.name) },
            current: current?.name)
        } else {
          await terminal.line(branches.map { "\($0.name == current?.name ? "* " : "  ")\($0.name)" }.joined(separator: "\n"))
          return
        }
        guard let selector else { return }
        guard let branch = branches.first(where: { $0.name == selector }) else {
          throw JSONRPCError.invalidParams("Unknown local branch '\(selector)'.")
        }
        if branch.id == current?.id { return }
        try await requireIdleWorkspace()
        if let remote {
          try await remote.use { try await WorkspaceGitRepository.switchBranch(branch, on: $0) }
          remoteGitStatus?.branch = branch.name
        } else {
          try await Task.detached { try git.switchBranch(branch) }.value
          checkoutBranch = branch.name
        }
        await terminal.line("Switched branch to \(branch.name).")
      case "worktree" where args.first == "new":
        try await requireIdleWorkspace()
        let choice = try newGitWorktree(Array(args.dropFirst()))
        if let remote {
          let path = try await remoteCheckout(choice, remote: remote)
          try await openRemoteWorktree(path, remote: remote)
        } else {
          let path = try await resolveWorktree(choice)
          try await openWorkspaceDirectory(path.path)
        }
      case "worktree" where args.count <= 1:
        let choices = repository.worktrees.filter(\.canBrowse)
        let sizes: [String: Int64]
        if listWorktrees && remote == nil {
          let scan = await runForeground("/git worktree", resumeInput: false) {
            LocalGitWorkspace.worktreeDiskUsage(for: choices, in: repository)
          }
          guard !scan.interrupted else { return }
          sizes = scan.value
        } else { sizes = [:] }
        let items = choices.map { worktree in
          let size = (worktree.diskBytes ?? sizes[worktree.path]).map {
            ByteCountFormatter.string(fromByteCount: $0, countStyle: .binary)
          } ?? "size unavailable"
          return (worktree.path, "\(worktree.branchLabel) · \(size) · \(worktree.path)")
        }
        if args == ["list"] || args.isEmpty && !canShowPicker {
          var chats: [String: [String]] = [:]
          let active: [WorkspaceGitActivity]
          if remote != nil {
            if let context {
              for worktree in choices {
                let sessions = context.conversations(in: worktree)
                chats[worktree.path] = sessions.filter { $0.isArchived != true }.map(\.title)
              }
            }
            active = context?.activeAgents ?? []
          } else {
            let source = home
            chats = try await Task.detached(priority: .utility) {
              try MaiCLI.worktreeConversations(choices, home: source)
            }.value
            active = await Task.detached(priority: .utility) {
              choices.flatMap { worktree in
                (try? LocalGitWorkspace(directory: URL(fileURLWithPath: worktree.path)).activeRuns()) ?? []
              }
            }.value
          }
          for (path, label) in items {
            let current = path == repository.currentWorktree?.path
            await terminal.line((current ? "* " : "  ") + label)
            for chat in chats[path] ?? [] { await terminal.line("    \(chat)") }
            for agent in active where agent.checkout == path {
              await terminal.line("    Running · \(agent.agent) · \(agent.title)")
            }
          }
          return
        }
        let checkout: WorkspaceGitRepository.Worktree
        if let selector = args.first {
          checkout = try repository.checkout(matching: selector, relativeTo: remote?.cwd ?? git.directory.path)
        } else {
          guard !choices.isEmpty else { await terminal.note("No choices available."); return }
          let removable: Set<String>
          if remote != nil { removable = Set(context?.removableWorktreePaths ?? []) }
          else {
            removable = await Task.detached {
              Set(LocalGitWorkspace.removableWorktrees(in: repository).map(\.path))
            }.value
          }
          let picker = TerminalListPicker(title: "Open Git worktree", labels: items.map(\.1),
            selected: choices.firstIndex { $0.path == repository.currentWorktree?.path } ?? 0,
            deletable: Set(choices.indices.filter { removable.contains(choices[$0].path) }))
          guard let choice = await presentDialog({ editor, screen, cancelled in
            editor.readListDialog(picker, on: screen, cancelled: cancelled) { choice in
              guard choice.action == .delete else { return .submit(choice) }
              let worktree = choices[choice.index]
              var confirmation = TerminalListPicker(title: "Delete worktree “\(worktree.branchLabel)”?",
                labels: ["Cancel", "Delete worktree"], selected: 0, returnsOnEscape: true)
              confirmation.feedback = TerminalListPicker.singleLine(worktree.path)
              let confirmed = editor.readListDialog(confirmation, on: screen, cancelled: cancelled) {
                .submit($0.index == 1)
              }
              guard let confirmed else { return nil }
              return confirmed.value == true ? .submit(choice) : .back
            }?.value
          }) else { return }
          checkout = choices[choice.index]
          if choice.action == .delete {
            if let remote { try await remote.use { try await $0.removeWorktree(at: checkout.path) } }
            else { try await Task.detached { try git.removeWorktree(at: checkout.path) }.value }
            await terminal.line("Deleted worktree at \(TerminalListPicker.singleLine(checkout.path)).")
            return
          }
        }
        if let remote { try await openRemoteWorktree(checkout.path, remote: remote) }
        else { try await openWorkspaceDirectory(checkout.path) }
      default: throw JSONRPCError.invalidParams(gitHelp)
      }
    }

    private func forkSubagent(_ argument: String, thread: Bool = false) async {
      var title = thread ? (AgentChat.derivedTitle(from: argument) ?? "Thread")
        : argument.trimmingCharacters(in: .whitespacesAndNewlines)
      let empty = !thread && title.split(maxSplits: 1, whereSeparator: \.isWhitespace).first == "--empty"
      if empty { title = String(title.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines) }
      let parent: AgentPID
      var request: AgentRequest
      if case .agent(let pid) = loop.focus {
        parent = pid
        guard let snapshot = await runtime.conversationRequest(for: pid) else {
          await terminal.line("This older saved job has no runtime settings. Select main to fork the saved chat.")
          return
        }
        request = snapshot
      } else {
        guard await loadSessionHistory() else { return }
        parent = await mainProcess()
        request = chatRequest()
        if thread {
          request.messages = await mainForkMessages(request.messages)
        } else if activeTurn?.chatID == session.id,
          let snapshot = await runtime.conversationRequest(for: parent), !snapshot.messages.isEmpty
        {
          request = snapshot
        }
        if activeTurn == nil { await runtime.supervisor.complete(parent) }
      }
      if thread {
        request.messages = AgentTranscript(messages: request.messages).threadMessages()
        request.goal = nil
      }
      if empty { request.messages = request.messages.filter { $0.role == .system } }
      else {
        request.messages = AgentTranscriptEditor.answeringUnansweredToolCalls(
          in: request.messages, reason: "forked before the tool finished")
      }
      if title.isEmpty { title = empty ? "New conversation" : "Conversation fork" }
      guard let pid = await runtime.forkConversation(request, parent: parent, title: title) else { return }
      loop.focus = .agent(pid)
      await refreshConversation()
      await terminal.line("Forked agent#\(parent.rawValue) into agent#\(pid.rawValue) (\(title)) and switched to it. /sessions shows the tree.")
      await recordSubagents()
      workspace.upsert(session.chat, selecting: true)
      await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
      if thread, !argument.isEmpty { await deliver(argument, to: .agent(pid), echo: argument) }
    }

    private func resetVoiceTranscript(_ pid: AgentPID) async {
      do {
        let messages = try await runtime.supervisor.loadTranscript(pid)
        await runtime.supervisor.note(pid, transcript: AgentConversationContext.reset(messages))
      } catch {
        await terminal.line("Could not reset saved voice context: \(error.localizedDescription)", to: .standardError)
      }
    }

    private func stopVoice() async {
      voiceID = UUID()
      await voiceSession?.stop()
      voiceSession = nil
      await terminal.setVoiceProcess(nil)
      if let pid = voicePID {
        loop.conversationTurns[pid]?.task.cancel()
        _ = await runtime.supervisor.stop(pid, reason: "Voice disabled")
        await runtime.supervisor.setRetainedByHost(pid, false)
      }
      voicePID = nil; voiceChatID = nil; voiceHistory = []; voiceDiscardAfterCancel = false
      screen?.setVoiceStatus(nil)
    }

    private func voiceRequest(for owner: REPLSession) async throws -> AgentRequest {
      var request = chatRequest(for: owner)
      request.messages = AgentConversationContext.instructions(from: request.messages)
      request.goal = nil
      request = try await runtime.taskRequest(.voice, from: request)
      request.agentID = owner.profile.agentID + ".voice"
      return request
    }

    private func startVoiceTurn(_ text: String) async {
      guard let voiceSession, let voiceChatID, let pid = voicePID else { return }
      guard loop.conversationTurns[pid] == nil else {
        await terminal.queueUserMessage(
          text, to: pid, supervisor: runtime.supervisor, label: "queued for voice#\(pid.rawValue)")
        return
      }
      // Capture can finish while another tab is selected. Keep the voice agent
      // and its tools in the conversation that started it.
      let owner: REPLSession
      if voiceChatID == session.id {
        guard await loadSessionHistory() else {
          await voiceSession.finishReply(error: "Could not load voice chat history.")
          return
        }
        owner = session
      } else {
        guard let chat = workspace.chats.first(where: { $0.id == voiceChatID }) else {
          await stopVoice()
          return
        }
        do { owner = REPLSession(chat: try MaiCLI.loadWorkspaceChat(chat, from: store, complete: true)) }
        catch {
          await voiceSession.finishReply(error: error.localizedDescription)
          return
        }
      }
      var request: AgentRequest
      do { request = try await voiceRequest(for: owner) }
      catch {
        await voiceSession.finishReply(error: error.localizedDescription)
        return
      }
      let settings = await voiceSession.settings
      request.stream = true; request.context = .cache; request.responseFormat = .text
      request.toolNames.formUnion(VoiceAgentTools.names)
      for name in VoiceAgentTools.names { request.toolPolicy.tools[name] = .direct }
      let instructions = (configuration ?? .init()).systemPrompt(named: "voice")?.text
        ?? VoicePrompt.instructions
      if instructions != VoicePrompt.instructions {
        request.messages.removeAll { $0.role == .system && $0.text == VoicePrompt.instructions }
      }
      if !request.messages.contains(where: { $0.role == .system && $0.text == instructions }) {
        request.messages.append(.system(instructions))
      }
      request.messages.append(.system("Voice language: " + settings.languageIdentifier))
      voiceContextCount = request.messages.count
      request.messages += voiceHistory
      let queued = await runtime.supervisor.drainInbox(pid)
      await terminal.showQueuedMessages(queued, destination: "agent:\(pid.rawValue)")
      request.messages.append(contentsOf: queued)
      request.messages.append(.user(text))
      await terminal.voiceInput(text, pid: pid)
      await beginTurn(request, process: pid, kind: .voice, ownerChatID: voiceChatID)
    }

    private func handleVoice(_ argument: String) async {
      let command = argument.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if ["voices", "languages"].contains(command.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "") {
        await showVoiceCatalog(argument, configuration: configuration, plugins: plugins, terminal: terminal,
          cache: services.voiceCatalog)
        return
      }
      if command == "help" {
        await terminal.line(voiceHelp); return
      }
      if command == "off" || command == "stop" {
        await stopVoice()
        await terminal.line("Voice: off. Use /voice on to start with the configured settings.")
        return
      }
      if command == "status" {
        let state = await voiceSession?.state.rawValue ?? "off"
        await terminal.line("Voice: \(state)\(voicePID.map { " · agent#\($0.rawValue)" } ?? "")")
        let settings = await voiceSession?.settings ?? configuration?.voice ?? .init()
        await terminal.line("\(voiceSession == nil ? "Configured" : "Active"): mode=\(settings.mode.rawValue), language=\(settings.languageIdentifier), input=\(settings.input), output=\(settings.output), voice=\(settings.voice), speed=\(settings.speed)")
        if settings.input == "openai" || settings.output == "openai" {
          await terminal.line("Audio provider=\(settings.provider ?? "unset"), transcriptionModel=\(settings.transcriptionModel), speechModel=\(settings.speechModel)")
        }
        if let error = await voiceSession?.error { await terminal.line("voice: \(error)", to: .standardError) }
        if voiceSession != nil, settings != (configuration?.voice ?? .init()) {
          await terminal.line("Saved settings differ from active voice. Apply them with /voice off then /voice on.")
        }
        return
      }
      if ["discard", "cancel", "pause", "mute", "send", "record", "resume", "unmute"].contains(command), voiceSession == nil {
        await terminal.line("voice: Cannot \(command): voice is off. Start with /voice on, /voice realtime, or /voice walkie-talkie.", to: .standardError)
        return
      }
      if command == "discard" || command == "cancel" {
        await voiceSession?.discard()
        if let pid = voicePID, let turn = loop.conversationTurns[pid] {
          voiceDiscardAfterCancel = true
          turn.task.cancel()
        }
        return
      }
      if command == "pause" || command == "mute" {
        await voiceSession?.pause()
        return
      }
      if command == "send", let voiceSession {
        guard await voiceSession.state == .listening else {
          await terminal.line("voice: Nothing to send while \(await voiceSession.state.rawValue). Use /voice record to begin recording.", to: .standardError)
          return
        }
        await voiceSession.send(); return
      }
      if ["record", "resume", "unmute"].contains(command), let voiceSession {
        if await voiceSession.state == .listening {
          await terminal.line("Voice is already recording. Use /voice send or /voice discard.")
          return
        }
        if let pid = voicePID, loop.conversationTurns[pid] != nil {
          await voiceSession.interrupt()
        } else if await voiceSession.canRecord { await voiceSession.record() }
        else {
          await terminal.line("voice: Cannot record while \(await voiceSession.state.rawValue). Wait for the current turn or use /voice discard.", to: .standardError)
        }
        return
      }
      guard ["", "on", "realtime", "walkie-talkie", "walkie", "ptt"].contains(command) else {
        await terminal.line("voice: Unknown command '\(argument)'. Use /voice help.", to: .standardError)
        await terminal.line(voiceHelp); return
      }
      if command == "on", let voiceSession {
        await terminal.line("Voice is already enabled (\(await voiceSession.state.rawValue)). Use /voice resume, or /voice off then /voice on to apply saved settings.")
        return
      }
      if command.isEmpty, voiceSession != nil {
        await stopVoice()
        await terminal.line("Voice: off. Use /voice on to start with the configured settings.")
        return
      }
      await stopVoice()
      guard await loadSessionHistory() else { return }
      var settings = configuration?.voice ?? .init()
      if command == "realtime" { settings.mode = .realtime }
      if ["walkie-talkie", "walkie", "ptt"].contains(command) { settings.mode = .walkieTalkie }
      do {
        try settings.validate()
        let inputFactory = try await plugins.voiceFactory(kind: settings.input)
        let outputFactory = try await plugins.voiceFactory(kind: settings.output)
        let config = configuration ?? .init()
        let environment = ProcessInfo.processInfo.environment
        let input = try await inputFactory.makeInput(settings: settings, configuration: config, environment: environment)
        let output = try await outputFactory.makeOutput(settings: settings, configuration: config, environment: environment)
        let request = try await voiceRequest(for: session)
        let parent = await mainProcess()
        guard let pid = await runtime.forkConversation(request, parent: parent, title: "Voice agent") else { return }
        await runtime.supervisor.setRetainedByHost(pid, true)
        voicePID = pid; voiceChatID = session.id
        await terminal.setVoiceProcess(pid, parent: "chat:\(session.id)")
        let id = voiceID
        voiceSession = await VoiceSession(settings: settings, input: input, output: output,
          changed: { [continuation] in continuation.yield(.voiceStatus(id, $0)) },
          submit: { [continuation] in continuation.yield(.voiceTranscript(id, $0, $1)) },
          interruptReply: { [continuation] in continuation.yield(.voiceInterrupt(id)) })
        await voiceSession?.updateContext(request.messages)
        await terminal.note("Voice agent#\(pid.rawValue) · \(settings.mode.rawValue). Ctrl+Space interrupts, records or sends · Ctrl+G discards. /voice off stops voice; /subagents \(pid.rawValue) opens its text conversation.")
        await voiceSession?.start()
      } catch { await terminal.line("voice: \(error.localizedDescription)", to: .standardError) }
    }

    private func requestExit() async -> Bool {
      loop.beginExit()
      supervisorFeed?.cancel()
      delayedSave?.cancel()
      // The input reader has stopped. Give cancelled turns a chance to
      // settle, but a provider ignoring cancellation cannot own the tty.
      if loop.hasTurns {
        exitDeadline = Task { [continuation] in
          do { try await Task.sleep(for: .seconds(3)) } catch { return }
          continuation.yield(.exitDeadline)
        }
      }
      await runtime.supervisor.shutdownLocalProcesses()
      return !loop.hasTurns
    }

    private func handleEvent(_ event: REPLEvent) async -> Bool {
      switch event {
      case .remotePairing(let request):
        guard !loop.exiting, !loop.readerEnded else { return false }
        guard canShowPicker else {
          if let emoji = request.pairingEmoji {
            await terminal.line("Verify device: \(emoji) · Reject if the emoji differ.")
          }
          let description = request.id.hasPrefix("fw-")
            ? "Forwiroh pairing: \(request.name)"
            : "Pairing request \(request.id): \(request.name) from \(request.source)."
          await terminal.line("\(description) /remote accept \(request.id) or /remote reject \(request.id).")
          return false
        }
        do {
          guard try await remoteServer.pendingRequests().contains(where: { $0.id == request.id }) else { return false }
          await parkReader()
          guard !loop.readerEnded else { return false }
          let choices = [(value: true, label: "Accept"), (value: false, label: "Reject")]
          if let allow = await pick(request.label, items: choices, current: false) {
            await terminal.line(try remoteServer.resolvePairing(request.id, allow: allow))
          } else {
            await terminal.note("Pairing request still pending. Use /remote accept or /remote reject.")
          }
        } catch {
          await terminal.line("error: \(error.localizedDescription)", to: .standardError)
        }

      case .remoteInput(let input):
        return await handleRemoteInput(input)
      case .voiceControl(let control):
        if let voiceSession {
          switch control {
          case .interrupt:
            if await voiceSession.state != .listening { await handleVoice("record") }
          case .discard: await handleVoice("discard")
          case .toggleCapture:
            if await voiceSession.state == .listening { await voiceSession.send() }
            else { await handleVoice("record") }
          }
        }
      case .voiceInterrupt(let id):
        guard id == voiceID, await voiceSession?.interrupting == true, let pid = voicePID else { return false }
        loop.conversationTurns[pid]?.task.cancel()
      case .voiceStatus(let id, let status):
        guard id == voiceID else { return false }
        screen?.setVoiceStatus(status)
        if let status, status.contains(" · error  ") {
          await terminal.line("voice: \(await voiceSession?.error ?? status)", to: .standardError)
        } else if screen == nil, let status, !status.contains("listening") { await terminal.note(status) }
      case .voiceTranscript(let id, let token, let text):
        guard id == voiceID, await voiceSession?.acceptsSubmission(token) == true else { return false }
        await startVoiceTurn(text)
      case .historyPage(let direction):
        await handleHistoryPage(direction)
      case .switchTab(let selection, let reply):
        guard !loop.exiting else { reply(); return false }
        if case .menu = selection {
          guard canShowPicker, canChangeTab() else { reply(); return false }
          await parkReader(releasing: reply)
          await switchChatTab(selection)
          await releaseIfIdle(workspace: workspace)
          return false
        }
        let mayConfirmClose: Bool = switch selection {
        case .close(.some), .closeAgent: true
        default: false
        }
        if mayConfirmClose, canChangeTab(), screen?.isBufferMode == true {
          // The mouse handler is waiting for its reply on the input thread.
          // Park that thread before borrowing it for the confirmation.
          await parkReader(releasing: reply)
          await switchChatTab(selection)
          await releaseIfIdle(workspace: workspace)
        } else {
          await switchChatTab(selection)
          reply()
        }
      case .viewCommand(let argument, let tab, let reply):
        defer { reply() }
        guard !loop.exiting, session.id == tab, remoteShell == nil else { return false }
        await handleViewCommand(argument)
        await refreshConversation()
        if screen?.viewNeedsHistory == true {
          screen?.updateViewHistory((try? REPLHistoryCommand.run("", editor: editor)) ?? "No input history.")
        }
      case .switchAgent(let selection, let reply):
        guard modalPrompt(for: session.id) == nil, !loop.exiting else { reply(); return false }
        await switchAgent(selection, reply: reply)
      case .appQuestion(_, let reply):
        reply.finish(throwing: CancellationError())

      case .foregroundFinished:
        break
      case .readerParked:
        loop.readerParked = true
      case .editInput(let draft, let command, _):
        loop.readerParked = true
        guard modalPrompt(for: session.id) == nil else {
          editor.recoverInput(draft)
          await terminal.note("Finish the current question before editing a message. Your draft is kept.")
          await releaseIfIdle(workspace: workspace)
          return false
        }
        var message: String?
        await withTurnInterruptSetAside {
          message = await composeInput(from: draft, command: command, editor: editor, terminal: terminal)
        }
        if let message { await deliver(message, to: loop.focus) }
        await releaseIfIdle(workspace: workspace)
        return false
      case .line(let raw, let isHeredoc, let promptID, _, let inputReleased, let deferredEcho):
        return await handleLine(raw, isHeredoc: isHeredoc, promptID: promptID,
          inputReleased: inputReleased, deferredEcho: deferredEcho)
      case .interrupt(let cancelledOperation, let endedInput):
        await handleInterrupt(cancelledOperation, endedInput: endedInput)
      case .endOfFile:
        await stopVoice()
        loop.readerEnded = true
        loop.readerParked = true
        await closeChatRewind()
        await closeChatChop()
        return await requestExit()

      case .exitDeadline:
        guard loop.exiting else { return false }
        for turn in loop.turns where turn.chatID != nil && turn.restartPrompt == nil {
          _ = await keepPartialTranscript(of: turn, reason: "the session ended")
        }
        return true

      case .summaryFinished(let id, let messages):
        guard let summary = loop.summary, summary.id == id else { return false }
        loop.summary = nil
        markTabFinished(summary.chatID)
        let interrupted = interruptHandler.deactivate(summary.interrupt)
        restoreInterruptTarget()
        if interrupted {
          await terminal.note("cancelled /chat")
        } else if let messages {
          // A setting change or chat switch must survive completion. Apply
          // only the transcript, and only if nobody edited its source.
          if currentMessages(of: summary.chatID) == summary.sent {
            if session.id == summary.chatID {
              session.history.replaceAll(with: messages)
              if session.pendingContent == summary.pendingContent { session.pendingContent.removeAll() }
              session.touch()
              workspace.upsert(session.chat, selecting: true)
            } else if var chat = workspace.chats.first(where: { $0.id == summary.chatID }) {
              chat.messages = messages
              if chat.pendingContent == summary.pendingContent { chat.pendingContent.removeAll() }
              chat.touch()
              workspace.upsert(chat)
            }
            await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
            await terminal.line("Conversation compacted into a summary.")
          } else {
            await terminal.note("The chat changed while compacting; history was kept. Run /chat compact again.")
          }
        }
        if loop.exiting { return !loop.hasTurns }
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)

      case .turnFinished(let pid, let outcome):
        return await handleTurnFinished(pid, outcome: outcome)

      case .question(let question, let context, let reply):
        await receiveQuestion(question, context, reply)
      case .questionFinished(let reply):
        loop.questions.removeAll { $0.reply === reply }
        await refreshStatus()
      case .approval(let request, let reply):
        await receiveApproval(request, reply)

      case .approvalFinished(let reply):
        await removeApproval(reply)

      case .compaction(let request, let reply):
        if loop.exiting {
          reply.fail(CancellationError())
        } else {
          let chatID = await chatOwningProcess(request.run.pid)
          loop.compactions.append((request, reply, chatID))
          let destination = usesChatTabs ? chatID.map { "chat:\($0)" } : nil
          await TerminalConversationScope.$id.withValue(destination) {
            await terminal.note(
              "Context limit for \(request.run.agentID): about \(request.estimatedTokens) tokens (threshold \(request.threshold)).",
              tone: .warning)
            if let pruning = request.pruning {
              await terminal.line("Pruning preview: \(pruning.summary). Keeps the start and end of each output; the middle is dropped.")
            }
            await terminal.line(
              (request.pruning == nil ? "" : "[p] prune old tool output · ")
                + "[y] summarize older context · [a] always summarize (yolo, this session) · [n] keep context this response · [m] change model · [x] clear chat and continue · [c] stop\n/model, /model -chat, and /model -compact remain available before deciding."
            )
          }
          if let chatID { await notifyClosedTab(chatID) }
        }
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)

      case .compactionFinished(let reply):
        loop.compactions.removeAll { $0.reply === reply }
        await refreshStatus()

      case .supervisor:
        guard !loop.exiting else { return false }
        let batch = supervisorUpdates.take()
        for pid in batch.archived { await terminal.releaseProcess(pid, removing: false) }
        for pid in batch.removed { await terminal.releaseProcess(pid, removing: true) }
        for info in batch.finished.values.sorted(by: { $0.pid < $1.pid }) where info.depth > 0 {
          await terminal.processEnded(info)
        }
        if batch.needsAttention, screen != nil {
          await announceAgentAttention(
            runtime: runtime, announced: &announcedAttention, terminal: terminal,
            skippingApprovals: true)
        }
        // Background children may finish after the main turn. Save their
        // progress at most once a second, and always flush completions and
        // attention. Saving every change makes 80 agents starve typed input.
        if batch.hasChildren { pendingChildUpdates.formUnion(batch.changedPIDs) }
        let saveDue = progressClock.now >= nextSubagentSave
        if !pendingChildUpdates.isEmpty, batch.needsAttention || !batch.finished.isEmpty || saveDue {
          delayedSave?.cancel()
          delayedSave = nil
          nextSubagentSave = progressClock.now.advanced(by: .seconds(1))
          let tree = await runtime.supervisor.tree()
          var roots = Set<AgentPID>()
          for pid in pendingChildUpdates {
            var current = tree.info(pid)
            while let parent = current?.parent { current = tree.info(parent) }
            if let root = current?.pid { roots.insert(root) }
          }
          pendingChildUpdates.removeAll(keepingCapacity: true)
          let changedChats = Set(chatProcessIDs.compactMap { roots.contains($0.value) ? $0.key : nil })
          await recordSubagents(only: changedChats)
          workspace.upsert(session.chat, selecting: true)
          await saveWorkspace(&workspace, store: store, terminal: terminal, background: true, keepingTabs: tabs)
        } else if !pendingChildUpdates.isEmpty, delayedSave == nil {
          // A blocked child may send no further events to flush this batch.
          delayedSave = Task { [continuation, nextSubagentSave] in
            try? await Task.sleep(until: nextSubagentSave, clock: .continuous)
            if !Task.isCancelled { continuation.yield(.supervisor) }
          }
        }
        await refreshStatus()
      }
      return false
    }

    private func handleRemoteInput(_ input: RemoteREPLInput) async -> Bool {
      let cwd = URL(fileURLWithPath: project.workingDirectory).resolvingSymlinksInPath().standardizedFileURL.path
      guard !loop.exiting, ContinuousClock.now < input.deadline, input.cwd == cwd,
        await remoteChat.owns(input.chatID, cwd: cwd), currentMessages(of: input.chatID) != nil
      else {
        input.answer.finish(throwing: JSONRPCError.invalidParams("The live REPL chat is unavailable"))
        return false
      }
      let text = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty, text == "/stop" || input.promptID == modalPrompt(for: input.chatID)?.input.id,
        !text.hasPrefix("/") || ["/stop", "/continue"].contains(text)
      else {
        input.answer.finish(throwing: JSONRPCError.invalidParams("The terminal prompt changed or this input requires the terminal"))
        return false
      }
      if input.chatID != session.id {
        guard canChangeTab() else {
          input.answer.finish(throwing: JSONRPCError.invalidParams("Finish the current terminal prompt before switching chats"))
          return false
        }
        if tabs.contains(input.chatID) {
          await switchChatTab(.chat(input.chatID))
        } else if let chat = workspace.chats.first(where: { $0.id == input.chatID }) {
          openChatTab(chat)
          await switchChatTab(.chat(input.chatID))
        }
      }
      let question = modalPrompt(for: session.id)
      guard input.chatID == session.id, remoteShell == nil,
        text == "/stop" || input.promptID == question?.input.id
      else {
        input.answer.finish(throwing: JSONRPCError.invalidParams("The terminal prompt changed or this input requires the terminal"))
        return false
      }
      if let promptID = input.promptID, case .limit? = question, text != "/stop" {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard promptID == question?.input.id, let choice = words.first,
          ACP.RunLimitChoice(input: String(choice)) != nil,
          words.count == 1 || (choice == "extend" && words.count == 2 && (Int(words[1]) ?? 0) > 0)
        else {
          input.answer.finish(throwing: JSONRPCError.invalidParams("Choose continue or stop"))
          return false
        }
      }
      if question == nil, !text.hasPrefix("/"), !(await loadSessionHistory()) {
        input.answer.finish(throwing: JSONRPCError.internalError("Could not load the complete REPL chat"))
        return false
      }
      guard ContinuousClock.now < input.deadline else {
        input.answer.finish(throwing: JSONRPCError.invalidParams("The local REPL is busy"))
        return false
      }
      input.answer.yield(())
      input.answer.finish()
      if question != nil || text.hasPrefix("/") {
        return await handleEvent(.line(text, heredoc: false, promptID: question?.input.id, inputReleased: true))
      }
      await deliver(text, to: .main, echo: text)
      return false
    }

    private func handleHistoryPage(_ direction: TerminalHistoryPage) async {
      if case .agent(let pid) = loop.focus,
        let window = screen?.historyWindow ?? agentHistoryWindows[pid]
      {
        let before = direction.before(window)
        do {
          let page = try await runtime.supervisor.transcriptPage(pid, before: before)
          agentHistoryWindows[pid] = page.window
          screen?.replaceHistory(
            messages: session.redactor?.unredact(page.messages) ?? page.messages, window: page.window)
          screen?.configureHistory(
            window: page.window, totalCount: page.window?.totalCount ?? page.messages.count
          ) { [continuation] direction in
            continuation.yield(.historyPage(direction))
          }
        } catch { await terminal.line(error.localizedDescription, to: .standardError) }
        return
      }
      guard case .main = loop.focus, let window = screen?.historyWindow ?? session.historyWindow,
        direction == .earlier ? window.hasEarlier : window.hasLater
      else { return }
      let currentStore = store
      let id = session.id
      let before = direction.before(window)
      do {
        if let page = try await Task.detached(
          priority: .userInitiated,
          operation: {
            try currentStore.loadChatPage(id: id, before: before)
          }
        ).value, session.id == id, (screen?.historyWindow ?? session.historyWindow) == window {
          session.history = AgentTranscript(messages: page.messages)
          session.historyWindow = page.historyWindow
          screen?.replaceHistory(messages: page.messages, window: page.historyWindow)
          await refreshConversation()
        }
      } catch { await terminal.line(error.localizedDescription, to: .standardError) }
    }

    private func handleInterrupt(_ cancelledOperation: REPLInterruptID?, endedInput: Bool) async {
      aliasLines.removeAll()
      if endedInput { loop.readerParked = true }
      if let shell = shellTabs[session.id], cancelledOperation == nil {
        try? shell.send(Data([3]))
        await releaseIfIdle(workspace: workspace)
        return
      }
      if let rewind = loop.chatRewind, cancelledOperation == rewind.interrupt {
        await closeChatRewind()
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return
      }
      if let cancelledOperation,
        var turn = loop.turns.first(where: { $0.interrupt == cancelledOperation })
      {
        turn.restartPrompt = nil
        loop.update(turn)
      }
      if loop.resetID != nil {
        loop.resetID = nil
        await terminal.note("Reset cancelled.")
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return
      }
      if let chop = loop.chatChop, cancelledOperation == chop.interrupt {
        await closeChatChop()
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return
      }
      // Reflect Ctrl+C immediately, rather than waiting for a provider or
      // tool cancellation to make its way through the supervisor.
      activityWasInterrupted = !loop.btwTurns.isEmpty ? false
        : cancelledOperation == activeTurn?.interrupt
      if loop.pendingQueueMessage != nil {
        loop.pendingQueueMessage = nil
        loop.pendingQueueRedirection = nil
        await terminal.note("New message cancelled; the queue is unchanged.")
      } else if case .limit? = modalPrompt(for: session.id) {
        loop.limitDecisions.removeValue(forKey: session.id)
        await terminal.note("Stopped here. The work is saved; /continue resumes it.")
      } else if cancelledOperation != nil {
        // The input or signal path already cancelled exactly the operation
        // that was active when Ctrl+C arrived. Do not let a delayed event
        // cancel whatever became active afterwards.
      } else if loop.editingApproval != nil {
        loop.editingApproval?.reply.resume(with: .deny(reason: "Edit cancelled."))
        loop.editingApproval = nil
      } else if let index = loop.approvalIndex(for: promptChatScope) {
        loop.approvals.remove(at: index).reply.fail(CancellationError())
      } else if case .decision(_, let id) = modalPrompt(for: session.id),
        let index = loop.questions.firstIndex(where: { $0.reply.id == id })
      {
        loop.questions.remove(at: index).reply.fail(CancellationError())
      } else if let index = loop.compactionIndex(for: promptChatScope) {
        loop.compactions.remove(at: index).reply.resume(with: .cancelRun)
      } else if screen != nil {
        await terminal.note("Nothing to cancel. /exit quits. Ctrl+D closes the current tab.")
      }
      await refreshStatus()
      await releaseIfIdle(workspace: workspace)
    }

    private func handleTurnFinished(_ pid: AgentPID, outcome: Result<AgentResult, any Error>) async -> Bool {
      // A pmai_run call may have changed the session's profile, the
      // configuration or the MCP servers while the turn was running.
      let turn = loop.chatTurns.removeValue(forKey: pid)
        ?? loop.btwTurns.removeValue(forKey: pid)
        ?? loop.conversationTurns.removeValue(forKey: pid)
      if turn?.chatID == session.id, remoteGitStatus?.branch != nil { remoteGitStatus = nil }
      await adoptPmaiToolChanges(for: turn?.ownerChatID)
      if turn?.resetVoiceContext == true { await resetVoiceTranscript(pid) }
      if pid == voicePID {
        let replyError: String?
        switch outcome {
        case .success(let result):
          voiceHistory = Array(result.transcript.dropFirst(voiceContextCount))
          replyError = nil
        case .failure(let error):
          voiceHistory = AgentTranscriptEditor.answeringUnansweredToolCalls(
            in: Array(await runtime.supervisor.transcript(pid).dropFirst(voiceContextCount)),
            reason: "the voice reply was cancelled")
          replyError = voiceDiscardAfterCancel ? nil : error.localizedDescription
        }
        if turn?.resetVoiceContext == true { voiceHistory = AgentConversationContext.reset(voiceHistory) }
        await voiceSession?.updateContext(AgentConversationContext.messages(from: voiceHistory))
        await voiceSession?.finishReply(error: replyError)
        voiceDiscardAfterCancel = false
      }
      let wasInterrupted = turn.map { interruptHandler.deactivate($0.interrupt) } ?? false
      loop.restarting.remove(pid)
      restoreInterruptTarget()
      var succeeded = false
      var metrics: ReplyMetrics?
      var paused: AgentRunInterruption?
      var kept = 0
      var settled = true
      switch outcome {
      case .success(let result):
        if let turn, turn.chatID != nil, turn.restartPrompt == nil {
          settled = settle(result.transcript, from: turn)
          if turn.chatID == session.id, session.profile.provider == turn.request.provider,
            session.profile.model == turn.request.model, session.profile.options == turn.request.options,
            session.history.messages == (turn.redactor?.unredact(result.transcript) ?? result.transcript) {
            session.historyContextSize = await runtime.supervisor.info(pid)?.contextSize
          }
        }
        succeeded = true
        metrics = result.response.replyMetrics
        // A goal's fallback checkpoint has its own /goal resume action.
        let goalCheckpoint = turn?.request.goal?.isActive == true
          && turn?.request.limits.maxModelTurns == 0
          && result.interruption == .modelTurns(limit: AgentRuntime.unlimitedGoalTurnCheckpoint)
        paused = goalCheckpoint ? nil : result.interruption
      case .failure(let error):
        let cancelled = error is CancellationError || wasInterrupted || turn?.restartPrompt != nil
        if cancelled && !loop.exiting {
          if let turn {
            let stopped = Set(await runtime.supervisor.stop(turn.pid, reason: "Cancelled"))
            loop.cancelApprovals { $0.run.pid.map(stopped.contains) ?? false }
          }
        }
        if let turn, turn.kind == .conversation {
          await terminal.recoverConversation(turn.pid, error: cancelled ? nil : error)
        } else {
          await TerminalConversationScope.$id.withValue(turn?.chatID.map { "chat:\($0)" }) {
            if cancelled { await (turn?.output ?? terminal).recoverAfterCancellation() }
            else { await (turn?.output ?? terminal).recoverAfterError(error) }
          }
        }
        if !cancelled, let turn,
          let hint = providerScanHint(error: error, providerID: turn.request.provider,
            configuration: configuration, services: services) {
          let destination = usesChatTabs ? "chat:\(turn.ownerChatID)" : nil
          await TerminalConversationScope.$id.withValue(destination) { await terminal.note(hint) }
        }
        // What the run did before it broke off is not thrown away: the
        // supervisor has its transcript, and /continue picks it up.
        if let turn, turn.chatID != nil, turn.restartPrompt == nil {
          kept = await keepPartialTranscript(
            of: turn, reason: cancelled ? "the run was cancelled" : "the run failed")
        }
      }
      if let turn, let chatID = turn.chatID, let original = turn.request.goal {
        var goal: AgentGoal?
        if case .success(let result) = outcome { goal = result.goal }
        else {
          goal = await runtime.conversationSettings(for: pid)?.goal ?? original
          goal?.status = .paused
        }
        if chatID == session.id, session.goal?.objective == original.objective {
          session.goal = goal ?? session.goal
        } else if var chat = workspace.chats.first(where: { $0.id == chatID }),
          chat.goal?.objective == original.objective {
          chat.goal = goal ?? chat.goal
          chat.touch()
          workspace.upsert(chat)
        }
      }
      // The run's own chat is usually the one at the prompt; `elsewhere`
      // names it when the person moved to another chat during the run.
      let atPrompt = turn?.chatID == session.id
      if let turn, let prompt = turn.restartPrompt, let chatID = turn.chatID {
        // Keep earlier exchanges and the original message ID/attachments;
        // the interrupted attempt's replies and tool calls are superseded.
        if let current = currentMessages(of: chatID),
          let index = current.firstIndex(where: { $0.id == prompt.id })
        {
          let messages = Array(current.prefix(index)) + [prompt]
          if atPrompt {
            session.history.replaceAll(with: messages)
          } else if var chat = workspace.chats.first(where: { $0.id == chatID }) {
            chat.messages = messages
            chat.touch()
            workspace.upsert(chat)
          }
        } else {
          settled = false
        }
        paused = nil
      }
      var elsewhere: String?
      if let turn, let chatID = turn.chatID, !atPrompt {
        elsewhere = workspace.chats.first { $0.id == chatID }?.displayTitle
      }
      if let turn {
        if turn.kind == .btw, turn.redirection == nil {
          let destination = usesChatTabs ? "chat:\(turn.ownerChatID)" : nil
          await TerminalConversationScope.$id.withValue(destination) {
            await terminal.btwResponse(await turn.output.drainCaptured(), pid: turn.pid,
              question: turn.request.messages.last?.text ?? "")
          }
        }
        let prefix = turn.kind == .btw ? "btw " : ""
        let summary: String
        if let metrics {
          summary = metrics.turnSummary
        } else {
          let subtree = await runtime.supervisor.tree().subtree(of: turn.pid)
          summary = ReplyMetrics(
            elapsed: turn.started.duration(to: .now), usage: subtree.compactMap(\.usage),
            stats: try? outcome.get().modelStats).turnSummary
        }
        var took = prefix + summary
        if let elsewhere {
          took += " · saved in '\(elsewhere)'"
        } else if !settled {
          took += " · its chat was closed; /job log \(turn.pid.rawValue) shows the reply"
        }
        let destination = turn.kind == .conversation ? "agent:\(turn.pid.rawValue)"
          : (turn.kind == .chat || usesChatTabs ? "chat:\(turn.ownerChatID)" : nil)
        await TerminalConversationScope.$id.withValue(destination) {
          if let paused {
            await terminal.note("⏸ \(took) · \(paused.summary)", tone: .warning)
          } else {
            await terminal.note(
              succeeded ? "✓ \(took)" : "✗ \(took)", tone: succeeded ? .success : .error)
          }
        }
      }
      if !loop.exiting, let turn, turn.chatID != nil || turn.kind == .conversation {
        // The agents the run started, and earlier ones still going, are
        // saved with their chat as they stand now.
        await recordSubagents()
        if atPrompt {
          session.touch()
          workspace.upsert(session.chat, selecting: true)
        }
        await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
      }
      if loop.exiting {
        if loop.hasTurns { return false }
        return true
      }
      if let turn, let prompt = turn.restartPrompt, settled {
        var request = await runtime.conversationSettings(for: pid) ?? turn.request
        if let chatID = turn.chatID {
          request.messages = currentMessages(of: chatID) ?? []
        } else if let index = turn.sent.firstIndex(where: { $0.id == prompt.id }) {
          request.messages = Array(turn.sent.prefix(index)) + [prompt]
        }
        await runtime.supervisor.note(pid, transcript: request.messages)
        loop.restarts.append(REPLRestart(turn: turn, request: request))
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if let turn { markTabFinished(turn.ownerChatID) }
      if let turn, turn.kind == .chat {
        let waiting = await runtime.supervisor.queuedMessages(for: turn.pid).count
        // Entries deliberately ignored, or arriving after the last model
        // turn, stay queued until the person chooses to submit them.
        if let paused, settled, let chatID = turn.chatID {
          let decision = REPLLimitDecision(reason: paused)
          loop.limitDecisions[chatID] = decision
          if atPrompt {
            if screen?.isBufferMode != true {
              await terminal.line(REPLModalPrompt.limit(paused, id: decision.id).question ?? "")
            }
          } else {
            await notifyClosedTab(chatID)
          }
        }
        if case .failure(let error) = outcome, !(error is CancellationError), !wasInterrupted,
          atPrompt, session.history.messages.last?.role == .user {
          await terminal.note("Use /retry to resend the last message.")
        }
        if atPrompt, waiting > 0 {
          await terminal.note(
            "\(waiting) queued message\(waiting == 1 ? "" : "s") still waiting: /queue shows them; /continue submits them; a new message asks what to do."
          )
        } else if kept > 0, atPrompt {
          await terminal.note(
            "kept \(kept) message\(kept == 1 ? "" : "s") from the interrupted run · /continue resumes it"
          )
        }
        if let elsewhere {
          if waiting > 0 {
            await terminal.note(
              "\(waiting) queued message\(waiting == 1 ? "" : "s") wait in '\(elsewhere)'; /continue there submits them; a new message asks what to do."
            )
          } else if paused != nil || kept > 0 {
            await terminal.note(
              "/continue in '\(elsewhere)' picks that task up where it stopped.")
          }
        }
      }
      await refreshStatus()
      await releaseIfIdle(workspace: workspace)
      return false
    }

    private func handleLine(
      _ raw: String, isHeredoc: Bool, promptID: String?, inputReleased: Bool, deferredEcho: Bool
    ) async -> Bool {
      var echo = deferredEcho ? raw : nil
      func takeEcho() -> String? {
        defer { echo = nil }
        return echo
      }
      func echoInput() {
        if let echo = takeEcho() { screen?.writeUserMessage(echo, prompt: "") }
      }
      defer { echoInput() }
      var heredoc = isHeredoc
      if !loop.drainingThen && !inputReleased { loop.readerParked = true }
      var typed = heredoc ? raw : raw.trimmingCharacters(in: .whitespacesAndNewlines)
      // Resolve replies before aliases, addressed commands and prompt shortcuts.
      if !heredoc, let promptID, promptID.hasPrefix("decision-") {
        guard promptID == modalPrompt(for: session.id)?.input.id else {
          loop.recoveredInputs.keep(raw, promptID: promptID)
          await terminal.note("The question changed. Use /recover to review your reply.")
          await releaseIfIdle(workspace: workspace)
          return false
        }
        if await answerQuestion(typed) {
          await releaseIfIdle(workspace: workspace)
          return false
        }
      }
      if let shell = shellTabs[session.id], modalPrompt(for: session.id) == nil {
        echoInput()
        let parts = typed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let argument = parts.count > 1 ? String(parts[1]) : ""
        switch parts.first {
        case "/tab": await handleTabCommand(argument)
        case "/view": await handleViewCommand(argument)
        case "/shell": await openShell(argument)
        case "/quit": return await requestExit()
        case "exit" where argument.isEmpty, "/exit": await switchChatTab(.close(nil))
        default:
          do { try shell.send(Data((raw + "\n").utf8)) }
          catch { await terminal.note("Shell input failed: \(error.localizedDescription). Ctrl+D closes the tab.") }
        }
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if !heredoc, typed.hasPrefix("@") {
        do {
          if let addressed = try addressedMessage(typed), addressed.body.hasPrefix("/") {
            let pushesQueue = isQueuePush(addressed.body)
            if !pushesQueue { echoInput() }
            let main = await mainProcess()
            let recipients = try await messageRecipients(
              addressed.targets, main: main, supervisor: runtime.supervisor, allowFinished: true)
            if pushesQueue { _ = takeEcho() }
            let fields = addressed.body.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if fields.first == "/hey" {
              let addition = fields.count > 1
                ? fields[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
              await hey(addition, recipients: recipients.map(\.pid))
            } else {
              let focus = loop.focus
              let previousCommand = loop.addressedCommand
              let draining = loop.drainingThen
              loop.drainingThen = true
              var exits = false
              for recipient in recipients {
                loop.addressedCommand = (recipient.pid, loop.inputFocus)
                loop.focus = recipient.pid == main ? .main : .agent(recipient.pid)
                await terminal.note("agent#\(recipient.pid.rawValue): \(fields[0])")
                if await handleEvent(.line(addressed.body, heredoc: false, promptID: nil)) {
                  exits = true
                  break
                }
              }
              loop.focus = focus
              loop.addressedCommand = previousCommand
              loop.drainingThen = draining
              await refreshStatus()
              if exits { return true }
            }
            await releaseIfIdle(workspace: workspace)
            return false
          }
        } catch {
          await terminal.note(error.localizedDescription)
          await releaseIfIdle(workspace: workspace)
          return false
        }
      }
      if !typed.hasPrefix("/"), promptID != modalPrompt(for: session.id)?.input.id {
        loop.recoveredInputs.keep(raw, promptID: promptID)
        await terminal.note("The prompt changed before submission. Input kept as recovery item \(loop.recoveredInputs.entries.count); /recover lists it for review.", tone: .warning)
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if !heredoc, remoteShell == nil, typed.hasPrefix("/"), typed.hasSuffix("?"),
        let request = HelpIndex.shared.request(typed) {
        typed = request
      }
      let tabCommand = typed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
      if !heredoc, tabCommand.first == "/tab" {
        echoInput()
        await handleTabCommand(tabCommand.count == 2 ? String(tabCommand[1]) : "")
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if let host = remoteShell, modalPrompt(for: session.id) == nil, typed != "/quit", typed != "/remote",
        !typed.hasPrefix("/remote ") || typed == "/remote shell off" {
        echoInput()
        if ["exit", "/exit", "/remote shell off"].contains(typed) {
          remoteShell = nil
          await terminal.line("Left remote shell \(host.name).")
        } else {
          if !typed.isEmpty {
            do { try await runRemoteWorkspace("run", arguments: [raw], host: host) }
            catch { await terminal.line("error: \(error.localizedDescription)", to: .standardError) }
          }
        }
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if typed == "/recover" || typed.hasPrefix("/recover ") {
        let argument = typed.dropFirst("/recover".count).trimmingCharacters(in: .whitespaces)
        if argument == "clear" {
          loop.recoveredInputs.clear()
          await terminal.note("Recovered inputs cleared.")
        } else if let number = Int(argument) {
          if modalPrompt(for: session.id) != nil {
            await terminal.note("Finish or cancel the current prompt before restoring a draft. Your input is still kept.")
          } else if let text = loop.recoveredInputs.take(number) {
            editor.recoverInput(text)
            await terminal.note("Recovered input restored as an editable draft.")
          } else { await terminal.note("No recovered input \(number). /recover lists the available items.") }
        } else {
          let entries = loop.recoveredInputs.entries
          await terminal.line(entries.isEmpty ? "No recovered input." : entries.enumerated().map {
            "\($0.offset + 1). [\($0.element.promptID ?? "message")] \($0.element.text)"
          }.joined(separator: "\n"))
          if !entries.isEmpty { await terminal.note("/recover N restores a draft for review; /recover clear discards kept inputs.") }
        }
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if !heredoc, typed.hasPrefix("/") {
        do {
          if loop.runningAlias { try aliases.validateExecution(typed) }
          if let output = try aliases.handle(typed) {
            await terminal.line(output)
            await releaseIfIdle(workspace: workspace)
            return false
          }
          if let lines = try aliases.expand(typed) {
            aliasLines.append(contentsOf: lines.enumerated().map {
              REPLAliasLine(text: $0.element, focus: loop.focus, target: loop.commandTarget,
                startsInvocation: $0.offset == 0)
            })
            if modalPrompt(for: session.id) != nil {
              await terminal.note("Alias queued until the current prompt is resolved.")
            }
            await releaseIfIdle(workspace: workspace)
            return false
          }
        } catch {
          await terminal.note("alias: \(error.localizedDescription)", tone: .error)
          await releaseIfIdle(workspace: workspace)
          return false
        }
      }
      if let rewind = loop.chatRewind {
        let choice = typed.lowercased()
        if !heredoc, typed.hasPrefix("/") {
          await closeChatRewind()
        } else if !heredoc, ["c", "cancel"].contains(choice) || rewind.chatID != session.id {
          await closeChatRewind()
          await refreshStatus()
          await releaseIfIdle(workspace: workspace)
          return false
        } else if !heredoc, ["m", "lastmsg", "f", "firstmsg"].contains(choice)
          || (rewind.hasPins && ["p", "lastpin"].contains(choice)) {
          await closeChatRewind(cancelled: false)
          let action = ["m", "lastmsg"].contains(choice) ? "lastmsg"
            : ["f", "firstmsg"].contains(choice) ? "firstmsg" : "lastpin"
          typed = "/chat rewind " + action
        } else {
          await terminal.line(REPLModalPrompt.rewind(id: rewind.id, hasPins: rewind.hasPins).status)
          await releaseIfIdle(workspace: workspace)
          return false
        }
      }
      if loop.resetID != nil {
        if !heredoc, typed.lowercased() == "reset" {
          loop.resetID = nil
          let before = REPLCommandSnapshot(session: session)
          await adoptPmaiToolChanges()
          if await resetSettings(
            session: &session, runtime: runtime, plugins: plugins,
            configuration: &configuration, configurationPath: services.configurationPath,
            approvalHandler: services.approvalHandler, catalogs: &catalogs, terminal: terminal,
            remoteTerminalSettingsURL: services.remoteTerminalSettingsURL)
          {
            await stopVoice()
            await recordSubagents()
            workspace.upsert(session.chat, selecting: true)
            await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
            await noteTurnEffects(since: before)
            shareStateWithPmaiTools()
          }
          await refreshStatus()
          await releaseIfIdle(workspace: workspace)
          return false
        } else if !heredoc, typed.lowercased() == "cancel" || typed.hasPrefix("/") {
          loop.resetID = nil
          await terminal.note("Reset cancelled.")
          if !typed.hasPrefix("/") {
            await refreshStatus()
            await releaseIfIdle(workspace: workspace)
            return false
          }
        } else {
          await terminal.line("Choose reset or cancel. Ctrl+C cancels.")
          await releaseIfIdle(workspace: workspace)
          return false
        }
      }
      let promptShortcut = !heredoc && loop.chatChop == nil && typed.hasPrefix("$")
      var text = typed
      if promptShortcut { text = typed == "$" ? "/prompt user catalog" : "/prompt user " + typed.dropFirst() }
      if !heredoc, loop.chatChop == nil {
        if text == "👍" { text = "/good" }
        if text == "👎" { text = "/bad" }
      }
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if await handleTurnInput(text, heredoc: heredoc) { return false }
      if !heredoc, text.split(whereSeparator: \.isWhitespace).first == "." {
        do {
          let paths = try shellWords(String(text.dropFirst()))
          guard paths.count == 1, let path = paths.first, !path.isEmpty else {
            throw JSONRPCError.invalidParams("Usage: . FILE (quote paths containing spaces)")
          }
          let expanded = NSString(string: path).expandingTildeInPath
          let url = URL(fileURLWithPath: expanded, relativeTo: AgentExecutionScope.directory)
          text = try String(contentsOf: url, encoding: .utf8)
          // File contents form one literal prompt, like a heredoc message.
          heredoc = true
        } catch {
          await terminal.line("source: \(error.localizedDescription)", to: .standardError)
          await releaseIfIdle(workspace: workspace)
          return false
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          await releaseIfIdle(workspace: workspace)
          return false
        }
      }
      if !heredoc, text == "@" {
        await terminal.line("Usage: @TEXT or @@ TEXT or @PID TEXT or @2,3 TEXT")
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if !heredoc {
        do {
          if let addressed = try addressedMessage(text) {
            await deliver(addressed.body, to: addressed.targets, echo: takeEcho())
            await releaseIfIdle(workspace: workspace)
            return false
          }
        } catch {
          await terminal.note(error.localizedDescription)
          await releaseIfIdle(workspace: workspace)
          return false
        }
      }
      if !heredoc, text.hasPrefix("!") {
        echoInput()
        if loop.hasTurns {
          await terminal.note("A turn is running; what it prints waits until the command ends.")
        }
        await withTurnInterruptSetAside {
          await runShellCommand(String(text.dropFirst()), terminal: terminal)
        }
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if !heredoc, text.hasPrefix("/") {
        if !isQueuePush(text) { echoInput() }
        return await handleSlashCommand(text, promptShortcut: promptShortcut, bareShortcut: typed == "$", echo: &echo)
      }
      if configuration?.ui.broadcast == true {
        await deliver(text, to: [.active], echo: takeEcho())
      } else {
        await deliver(text, to: loop.focus, echo: takeEcho())
      }
      await releaseIfIdle(workspace: workspace)
      return false
    }

    /// Returns true when the input was consumed before regular command or message dispatch.
    private func handleTurnInput(_ text: String, heredoc: Bool) async -> Bool {
      let commandFields = text.split(whereSeparator: \Character.isWhitespace).map(String.init)
      let metadataCommands = [
        "/help", "/longhelp", "/history", "/version", "/about", "/then", "/unthen", "/stop", "/hurry", "/view", "/highlight",
        "/project", "/box", "/git", "/remote", "/shell", "/exit", "/quit", "/fork", "/thread", "/sessions", "/subagents",
      ]
      let chatNavigation =
        commandFields.first == "/chat"
        && (commandFields.count == 1 && canShowPicker || [
          "list", "chats", "ls", "use", "switch", "open", "next", "previous", "prev", "info", "resume",
          "new", "del", "delete", "rm",
        ].contains(commandFields.dropFirst().first ?? ""))
      if session.historyWindow != nil, !metadataCommands.contains(commandFields.first ?? ""),
        !chatNavigation
      {
        guard await loadSessionHistory() else {
          await releaseIfIdle(workspace: workspace)
          return true
        }
      }
      if !heredoc, commandFields.first == "/hurry" {
        if commandFields.count != 1 {
          await terminal.line("Usage: /hurry")
        } else {
          let affected = Set(await runtime.hurry(processes: loop.commandTarget.map { [$0] }))
          loop.interruptDecisions(for: affected, reason: "Finishing with /hurry.")
          await terminal.note(affected.isEmpty ? "No running task to hurry."
            : "Hurrying \(affected.count) agent(s): interrupted running work, disabled further tools, and lowered reasoning for this task.")
        }
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return true
      }
      if !heredoc, text == "/stop" {
        aliasLines.removeAll()
        if let pid = loop.commandTarget {
          if var turn = loop.turn(for: pid) {
            turn.restartPrompt = nil
            loop.update(turn)
            turn.task.cancel()
          }
          loop.restarts.removeAll { $0.turn.pid == pid }
          let stopped = Set(await runtime.supervisor.stop(pid, reason: "Cancelled"))
          loop.cancelApprovals { $0.run.pid.map(stopped.contains) ?? false }
          await refreshStatus()
          await releaseIfIdle(workspace: workspace)
          return true
        }
        // Use the same event as Ctrl+C, including pending queue decisions.
        interruptHandler.requestInterrupt()
        return true
      }
      if !heredoc {
        let fields = text.split(maxSplits: 1, whereSeparator: \Character.isWhitespace)
        if fields.first == "/then" {
          if fields.count > 1 {
            if loop.runningAlias {
              aliasLines.append(REPLAliasLine(text: String(fields[1]), focus: loop.focus, target: loop.commandTarget))
            } else {
              thenLines.append(String(fields[1]))
              await terminal.note("then: queued (\(thenLines.count) waiting)")
            }
          } else {
            await terminal.line(thenLines.isEmpty ? "No /then actions queued."
              : thenLines.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n"))
          }
          await releaseIfIdle(workspace: workspace)
          return true
        }
        if fields.first == "/unthen" {
          thenLines.removeAll()
          await terminal.note("Cleared /then queue.")
          await releaseIfIdle(workspace: workspace)
          return true
        }
      }
      if loop.chatChop != nil {
        if !heredoc, text.hasPrefix("/") {
          await closeChatChop()
        } else {
          await answerChatChop(text)
          await releaseIfIdle(workspace: workspace)
          return true
        }
      }
      if !heredoc, commandFields.first == "/hey" {
        let main = await mainProcess()
        let pid = loop.commandTarget ?? loop.focus.pid(main: main)
        let addition = text.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines)
        await hey(addition, recipients: [pid])
        await releaseIfIdle(workspace: workspace)
        return true
      }
      if !heredoc, case .limit(let reason, _)? = modalPrompt(for: session.id) {
        let fields = text.lowercased().split(whereSeparator: \.isWhitespace)
        switch fields.first {
        case "extend", "e", "continue", "/continue", "yolo":
          let value: Int
          if fields.first == "continue" || fields.first == "yolo" {
            guard fields.count == 1 else {
              await terminal.line("Choose continue or stop.")
              await releaseIfIdle(workspace: workspace)
              return true
            }
            value = 0
          } else if fields.count > 1 {
            guard fields.count == 2, let explicit = Int(fields[1]), explicit > 0 else {
              await terminal.line("Use extend or extend N, with a positive limit.")
              await releaseIfIdle(workspace: workspace)
              return true
            }
            value = explicit
          } else {
            value = reason.doubledLimit
          }
          await setLimit(
            reason.settingKey, parts: [reason.settingKey, String(value)], session: &session,
            configuration: &configuration, configurationPath: services.configurationPath,
            terminal: terminal)
          await continueTurn(limits: session.profile.limits)
        case "answer", "a":
          await continueTurn(withoutTools: true)
        case "stop", "s":
          loop.limitDecisions.removeValue(forKey: session.id)
          await terminal.note("Stopped here. The work is saved; /continue resumes it.")
        default:
          if text.hasPrefix("/") { break }
          await terminal.line("Choose continue or stop. Slash commands remain available.")
          await releaseIfIdle(workspace: workspace)
          return true
        }
        if ["extend", "e", "continue", "/continue", "yolo", "answer", "a", "stop", "s"].contains(fields.first ?? "") {
          await refreshStatus()
          await releaseIfIdle(workspace: workspace)
          return true
        }
      }
      if let pending = loop.pendingQueueMessage {
        switch text.lowercased() {
        case "submit", "s":
          loop.pendingQueueMessage = nil
          loop.pendingQueueRedirection = nil
          await startTurn([pending])
        case "ignore", "i":
          loop.pendingQueueMessage = nil
          loop.pendingQueueRedirection = nil
          await startTurn([pending], ignoringQueue: true)
        case "clear", "c":
          loop.pendingQueueMessage = nil
          loop.pendingQueueRedirection = nil
          let pid = await mainProcess()
          await runtime.supervisor.clearQueuedMessages(for: pid)
          await startTurn([pending])
        default:
          await terminal.line(
            "Choose submit, ignore, or clear. Ctrl+C or /stop cancels this new message and keeps the queue."
          )
        }
        await releaseIfIdle(workspace: workspace)
        return true
      }
      if !heredoc, await answerApproval(text) {
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return true
      }
      if !heredoc, await answerQuestion(text) {
        await releaseIfIdle(workspace: workspace)
        return true
      }
      if !heredoc, await answerCompaction(text) {
        await releaseIfIdle(workspace: workspace)
        return true
      }
      return false
    }

    private func resolveCommandArgument(
      _ name: String, submittedArgument: String, promptShortcut: Bool
    ) async -> String? {
      var argument = submittedArgument
      if canShowPicker, name == "/set", !argument.isEmpty, !argument.hasSuffix("."),
        !argument.contains(where: { $0.isWhitespace || $0 == "=" }), argument.lowercased() != "list" {
        let key = REPLSettingPicker.canonicalKey(argument)
        let config = configuration ?? .init()
        guard let lines = await settingsForDisplay(profile: session.profile, configuration: configuration,
          runtime: runtime, approvalHandler: services.approvalHandler, terminal: terminal),
          let setting = lines.lazy.compactMap({ REPLSettingPicker(line: $0, ui: config.ui) })
            .first(where: { $0.key.lowercased() == key }) else { return argument }
        let backends = await plugins.voiceProviderKinds()
        guard let edit = await presentDialog({ editor, screen, cancelled in
          setting.read(editor: editor, screen: screen, config: config,
            voiceBackends: backends, cancelled: cancelled)?.value
        }) else {
          await releaseIfIdle(workspace: workspace)
          return nil
        }
        argument = edit
      } else if canShowPicker, name == "/theme", ["", "use"].contains(argument.lowercased()), let screen {
        guard let selected = await pickTheme(on: screen) else {
          await releaseIfIdle(workspace: workspace)
          return nil
        }
        argument = selected
      } else if canShowPicker, name == "/model", argument.isEmpty {
        let provider = session.profile.provider
        let config = configuration
        let discovery = await runForeground("/model") { [runtime, services, terminal] in
          do {
            let models = try await services.modelCatalog.pickerModels(for: provider, runtime: runtime)
            guard !Task.isCancelled else { return nil as [ModelDescriptor]? }
            if models.isEmpty { await terminal.note("Provider '\(provider)' returned no models.") }
            return models
          } catch {
            if !Task.isCancelled {
              await terminal.line("error: \(error.localizedDescription)", to: .standardError)
              if let hint = providerScanHint(error: error, providerID: provider,
                configuration: config, services: services) {
                await terminal.line(hint, to: .standardError)
              }
            }
            return nil
          }
        }
        if discovery.interrupted { return nil }
        await parkReader()
        let auto = AutoModelMode.modelID
        let items = [(auto, "Auto · route by task")] + (discovery.value ?? []).map { model in
          let label = model.displayName == model.id ? model.id : "\(model.id) · \(model.displayName)"
          return ("\(provider)::\(model.id)", label)
        }
        let current = (session.profile.autoModelMode ?? .off) == .off
          ? "\(provider)::\(session.profile.model)" : auto
        guard let model = await pick("Select a model · \(provider)", items: items, current: current) else {
          await releaseIfIdle(workspace: workspace)
          return nil
        }
        argument = shellQuote(model)
      } else if canShowPicker, name == "/edit", argument.isEmpty {
        let choices = editPicker(configuration: configuration, skills: services.skills.catalog)
        guard let target = await pickArgument(choices) else {
          await releaseIfIdle(workspace: workspace)
          return nil
        }
        if target == editMessagePickerTarget {
          guard let messages = messagePicker("edit", messages: session.history.messages, editingChat: true),
            let selected = await pickArgument(messages)
          else {
            await releaseIfIdle(workspace: workspace)
            return nil
          }
          argument = selected
        } else {
          argument = target
        }
      } else if canShowPicker, name == "/prompt", argument.isEmpty {
        let items = systemPromptActions(session: session, configuration: configuration)
        guard let action = await pick("System prompt for \(session.profile.agentID)", items: items) else {
          await releaseIfIdle(workspace: workspace)
          return nil
        }
        switch action {
        case .showCurrent: argument = "show"
        case .editCurrent: argument = "edit"
        default:
          let choices = systemPromptPicker(action, session: session, configuration: configuration,
            writable: services.configurationPath != nil)
          guard let selected = await pickArgument(choices) else {
            await releaseIfIdle(workspace: workspace)
            return nil
          }
          argument = selected
        }
      } else if canShowPicker, !promptShortcut, let choices = await commandArgumentPicker(
        name, argument: argument, session: session, workspace: workspace,
        configuration: configuration, runtime: runtime, services: services
      ) {
        let ignoreCurrent = choices.action == "use" && name == "/agent"
        guard let selected = await pickArgument(choices, ignoringCurrent: ignoreCurrent) else {
          await releaseIfIdle(workspace: workspace)
          return nil
        }
        argument = selected
        if name == "/prompt user", argument.hasPrefix("send ") {
          editor.recoverInput("/prompt user " + argument + " ")
          await releaseIfIdle(workspace: workspace)
          return nil
        }
      }
      return argument
    }

    private func handleSlashCommand(
      _ text: String, promptShortcut: Bool, bareShortcut: Bool, echo: inout String?
    ) async -> Bool {
      let (name, submittedArgument) = splitSlashCommand(text)
      if name == "/help" || name == "/longhelp" || name == "/keys",
        await browseHelp(name == "/keys" ? "keys" : submittedArgument, detailed: name == "/longhelp") {
        return false
      }
      guard let argument = await resolveCommandArgument(
        name, submittedArgument: submittedArgument, promptShortcut: promptShortcut)
      else { return false }
      switch name {
      case "/app":
        await launchChatApp(argument)
        return false
      case "/shell":
        await openShell(argument)
        return false
      case "/remote":
        await handleRemote(argument)
        return false
      case "/view":
        await handleViewCommand(argument)
        await releaseIfIdle(workspace: workspace)
        return false
      case "/voice":
        await handleVoice(argument)
        await releaseIfIdle(workspace: workspace)
        return false
      case "/btw":
        await startBTW(argument)
        await releaseIfIdle(workspace: workspace)
        return false
      case "/reset" where argument.isEmpty:
        if configuration == nil || services.configurationPath == nil {
          await terminal.line("error: No writable configuration is active.", to: .standardError)
        } else {
          let id = UUID()
          loop.resetID = id
          await terminal.line(REPLModalPrompt.reset(id: id).question ?? "")
        }
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return false
      case "/history":
        do {
          await terminal.line(try REPLHistoryCommand.run(argument, editor: editor))
        } catch {
          await terminal.line("error: \(error.localizedDescription)", to: .standardError)
        }
        await releaseLocalInput()
        return false
      default:
        break
      }

      let editFields = name == "/edit" ? argument.split(maxSplits: 1, whereSeparator: \.isWhitespace) : []
      let editsQueue = editFields.first?.lowercased() == "queue"
      if name == "/queue" || editsQueue {
        echo = nil
        let main = await mainProcess()
        let queueArgument = editsQueue ? (editFields.count == 2 ? "edit \(editFields[1])" : "edit") : argument
        await handleQueue(queueArgument, main: main)
        return false
      }
      if await handleConversationCommand(name, argument: argument) {
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if name == "/git" {
        do { try await handleGit(argument) }
        catch { await terminal.line("error: \(error.localizedDescription)", to: .standardError) }
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if ["/fork", "/thread", "/subagents", "/sessions"].contains(name) {
        if name == "/sessions" { await handleSessions(argument) }
        else if name == "/subagents" { await handleSubagents(argument) }
        else if name == "/thread" { await forkSubagent(argument, thread: true) }
        else if argument.split(maxSplits: 1, whereSeparator: \.isWhitespace).first == "--empty" {
          await forkSubagent(argument)
        } else {
          await forkChat(argument)
        }
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return false
      }
      let jobArgument = jobsArgument(for: name, argument: argument)
      let jobFields =
        jobArgument?.split(maxSplits: 1, whereSeparator: \Character.isWhitespace) ?? []
      if jobFields.first?.lowercased() == "focus" {
        await handleFocus(jobFields.count > 1 ? String(jobFields[1]) : "")
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if jobFields.count == 1, jobFields.first?.lowercased() == "clear" {
        await clearFinishedJobs()
        return false
      }
      if name == "/exit" || name == "/quit" {
        await stopVoice()
        return await requestExit()
      }
      if name == "/retry" || (name == "/msg" && argument.lowercased() == "retry") {
        if name == "/retry", !argument.isEmpty {
          await terminal.line("Usage: /retry")
        } else if case .agent = loop.focus {
          await terminal.note("Use /continue to resume the focused agent.")
        } else if activeTurn != nil {
          await terminal.note("A turn is already running; Ctrl+C cancels it.")
        } else if session.history.messages.last?.role != .user {
          await terminal.note("No unanswered user message to retry. Use /continue for interrupted tool work.")
        } else {
          await continueTurn(retrying: true)
        }
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if name == "/continue" {
        if activeTurn != nil {
          await terminal.note("A turn is already running; Ctrl+C cancels it.")
        } else {
          await continueTurn()
        }
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if name == "/goal" {
        await handleGoal(argument)
        return false
      }
      if name == "/last" {
        if let lastMessage = session.history.messages.last {
          if lastMessage.role == .assistant {
            await terminal.line("\n--- Last Response ---")
            await terminal.line(lastMessage.text)
            if let rating = lastMessage.rating { await terminal.line(rating.emoji) }
            await terminal.line("---------------------\n")
          } else {
            await terminal.line("The last message was not a response from the assistant.")
          }
        } else {
          await terminal.line("No messages in the chat history.")
        }
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if name == "/version" {
        await terminal.line(MaiCLI.version)
        await releaseLocalInput()
        return false
      }
      if name == "/prompt user" {
        await handlePrompts(argument, shortcut: promptShortcut && !bareShortcut)
        return false
      }
      if name == "/skills", let request = skillPromptRequest(argument) {
        if request.name.isEmpty {
          await terminal.line("Usage: /skills prompt NAME [TEXT]   (/skills lists the names)")
        } else if let skill = services.skills.catalog.skill(named: request.name) {
          if isSkillEnabled(skill, profile: session.profile) {
            session.refreshTitle(from: "\(skill.name) \(request.arguments)")
            await deliver(skill.prompt(arguments: request.arguments), to: loop.focus)
          } else {
            await terminal.line(
              "Skill '\(skill.name)' has no enabled tool for this agent. /skills lists availability.")
          }
        } else {
          await terminal.line("Unknown skill '\(request.name)'. /skills lists them.")
        }
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if name == "/edit", argument.lowercased() == "input" {
        // The editor takes the terminal, as it does for /reply.
        var message: String?
        await withTurnInterruptSetAside {
          message = await composeInput(editor: editor, terminal: terminal)
        }
        if let message { await deliver(message, to: loop.focus) }
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if name == "/reply" {
        // The editor takes the terminal, so a running turn keeps its
        // Ctrl+C rather than ending on the one meant for the editor.
        var message: String?
        await withTurnInterruptSetAside {
          message = await composeReply(argument, session: session, terminal: terminal)
        }
        if let message { await deliver(message, to: loop.focus) }
        await releaseIfIdle(workspace: workspace)
        return false
      }
      // Every other command runs now. What it changes and the running
      // turn meet as noteTurnEffects describes, with a note, not a wait.
      #if os(macOS) || os(Linux)
      if name == "/box" {
        return await handleBox(argument)
      }
      #endif
      if name == "/project" {
        await handleProjects(argument)
        return false
      }
      // Summaries finish through the event loop, so submitted commands
      // and keyboard cancellation remain usable during model inference.
      if screen != nil, name == "/chat", ["compact", "recap"].contains(
        argument.split(whereSeparator: \.isWhitespace).first?.lowercased() ?? "")
      {
        await startSummary(argument)
        await releaseIfIdle(workspace: workspace)
        return false
      }
      if name == "/msg" || name == "/chat",
        name == "/msg" || !["compact", "recap"].contains(
          argument.split(whereSeparator: \.isWhitespace).first?.lowercased() ?? "")
      {
        await handleChatEdit(name, argument: argument)
        return false
      }
      if name == "/import" {
        await importChat(argument)
        return false
      }

      if canShowPicker, argument.isEmpty, let screen, ["/skills", "/tools", "/mcp"].contains(name) {
        let picker: REPLToolPicker?
        if name == "/mcp" {
          picker = .servers
        } else {
          let skills = await synchronizeSkillTools(runtime: runtime, state: services.skills).catalog.modelInvocable
          picker = name == "/tools" ? .groups : skills.isEmpty ? nil : .skills(skills)
        }
        if let picker {
          let interrupted = await showToolPicker(picker, on: screen)
          if !interrupted { await releaseIfIdle(workspace: workspace) }
          return false
        }
      }

      if canShowPicker, name == "/set", argument.isEmpty, let screen {
        var picker: TerminalListPicker?
        var interrupted = false
        while canShowPicker, let edit = await pickSetting(previous: picker) {
          let result = await TerminalWriter.$dialogFeedback.withValue(screen.showPickerFeedback) {
            await executeCommand("/set " + edit, name: name, argument: edit, resumeInput: false)
          }
          interrupted = result.interrupted
          if interrupted { break }
          screen.configure(ui: tintedUI(configuration?.ui ?? .init(), project: project))
          picker = screen.activePicker
        }
        screen.closeDialog()
        if !interrupted { await releaseIfIdle(workspace: workspace) }
        return false
      }

      let commandText = argument == submittedArgument ? text : "\(name) \(argument)"
      let result = await executeCommand(commandText, name: name, argument: argument, resumeInput: true)
      // A cancellation has an ordered interrupt event waiting behind this
      // command. It releases the prompt when the command unwinds.
      if !result.exits, !result.interrupted { await releaseIfIdle(workspace: workspace) }
      return result.exits
    }

    private func launchChatApp(_ argument: String) async {
      do {
        let fields = try shellWords(argument)
        guard fields.starts(with: ["run", "--allow-exec", "--chat"]), fields.count >= 4 else {
          throw CLIApp.Failure(message: "Usage: /app run --allow-exec --chat DIRECTORY [ARGS...]")
        }
        guard !loop.hasTurns else {
          throw CLIApp.Failure(message: "Wait for the chat turn to finish before starting an app.")
        }
        let scope = AgentExecutionScope(sessionID: session.sessionID, workingDirectory: AgentExecutionScope.directory)
        let canAsk = screen != nil
        let bridge = CLIAppSession(runtime: runtime, request: chatRequest(), scope: scope,
          fileAccessLog: session.fileAccessLog, terminal: terminal) { [continuation] text in
          guard canAsk else { throw JSONRPCError.internalError("A terminal is required to ask the user") }
          let (answers, reply) = AsyncThrowingStream<String, any Error>.makeStream()
          if case .terminated = continuation.yield(.appQuestion(text, reply)) {
            throw CancellationError()
          }
          var iterator = answers.makeAsyncIterator()
          guard let answer = try await iterator.next() else { throw CancellationError() }
          return answer
        }
        let directory = fields[3]
        let arguments = Array(fields.dropFirst(4))
        shareStateWithPmaiTools()
        _ = await runForeground("/app", appSession: true) { [terminal] in
          await CLIAppSession.launch(directory: directory, arguments: arguments,
            bridge: bridge, terminal: terminal)
        }
      } catch { await terminal.line("error: \(error.localizedDescription)", to: .standardError) }
      await releaseIfIdle(workspace: workspace)
    }

    private func openShell(_ argument: String) async {
      let mode = argument.isEmpty ? "auto" : argument
      if !["local", "auto", "live", "cmd"].contains(mode) {
        await terminal.line("Usage: /shell [local|auto|live|cmd]; /remote shell HOST [auto|live|cmd]", to: .standardError)
      } else if mode != "local", session.profile.provider.rawValue.hasPrefix("remote.") {
        do {
          guard let host = try remoteServer.hosts.hosts().first(where: { $0.providerID == session.profile.provider.rawValue }) else {
            throw JSONRPCError.invalidParams("The current remote host is no longer paired. Use /remote pair to reconnect, or /shell local.")
          }
          try await openRemoteShell(host, mode: mode)
        } catch { await terminal.line("error: \(error.localizedDescription)", to: .standardError) }
      } else if mode != "live", let screen, screen.isBufferMode, LocalShell.supported {
        guard canChangeTab() else {
          await terminal.note("Finish the current prompt before opening a shell.")
          await releaseIfIdle(workspace: workspace)
          return
        }
        await newChatTab()
        let id = session.id
        do {
          shellTabs[id] = try screen.openShellTab(id)
          loop.tabTitles[id] = "shell"
          await refreshChatIdentity()
          await refreshStatus()
          screen.focusPrompt()
        } catch {
          await switchChatTab(.close(nil))
          await terminal.line("Could not start shell: \(error.localizedDescription)", to: .standardError)
        }
      } else if mode == "cmd" {
        await terminal.line("Use !COMMAND for local command/result execution.")
      } else if isatty(STDIN_FILENO) == 0 || isatty(STDOUT_FILENO) == 0 {
        await terminal.line("A local shell requires a terminal. Use !COMMAND for command/result execution.", to: .standardError)
      } else {
        await terminal.line("Local shell. Type exit to return to pmai.")
        await withTurnInterruptSetAside {
          #if os(Windows)
          await runShellCommand("cmd", terminal: terminal)
          #else
          #if canImport(Android)
          let fallback = "/system/bin/sh"
          #else
          let fallback = "/bin/sh"
          #endif
          let shellEnvironment = ProcessInfo.processInfo.environment
          let configured = shellEnvironment["SHELL"] ?? fallback
          let shell = (try? LocalExecutable.resolve(configured, environment: shellEnvironment)) ?? fallback
          do { _ = try TerminalCommand.run("exec \(shellQuote(shell)) -i") }
          catch { await terminal.line("error: \(error.localizedDescription)", to: .standardError) }
          #endif
        }
        await terminal.line("Left local shell.")
      }
      await releaseIfIdle(workspace: workspace)
    }

    private func handleRemote(_ argument: String) async {
      do {
        let isRun = argument.split(whereSeparator: \.isWhitespace).first?.lowercased() == "run"
        var fields = try shellWords(argument, remainderAfter: isRun ? 2 : .max)
        if fields.isEmpty, canShowPicker {
          let picker = try await REPLRemotePicker(server: remoteServer.snapshot(), hosts: remoteServer.hosts.hosts(),
            provider: session.profile.provider.rawValue, shell: remoteShell)
          guard let selection = await presentDialog({ editor, screen, cancelled in
            picker.read(editor: editor, screen: screen, cancelled: cancelled)
          }) else {
            await releaseIfIdle(workspace: workspace)
            return
          }
          fields = selection
        }
        let action = fields.first?.lowercased() ?? "list"
        let arguments: [String]
        let hosts = remoteServer.hosts
        if canShowPicker, fields.count == 1, ["connect", "ls", "shell"].contains(action) {
          let items = try hosts.hosts().map { ($0.id.uuidString, "\($0.name) · \($0.url.host ?? "") · \($0.cwd)") }
          guard let host = await pick("Select a host for /remote \(action)", items: items) else {
            await releaseIfIdle(workspace: workspace)
            return
          }
          arguments = [host]
        } else { arguments = Array(fields.dropFirst()) }
        switch action {
        case "serve":
          guard !(await runtime.internetAccessPolicy().isOffline) else {
            throw JSONRPCError.invalidParams("Turn off Airplane Mode before serving remote clients.")
          }
          let draft = configuration ?? MaiConfiguration()
          let agent = session.profile.agentDefinition
          let cwd = AgentExecutionScope.directory
          _ = await runForeground("/remote serve", resumeInput: false) { [remoteServer, runtime, terminal, remoteChat, continuation] in
            do { try await remoteServer.start(arguments, configuration: draft, agent: agent, runtime: runtime,
              cwd: cwd, terminal: terminal, repl: (remoteChat, continuation)) }
            catch { await terminal.line("error: \(error.localizedDescription)", to: .standardError) }
          }
        case "stop":
          await remoteServer.stop()
          await terminal.line("Remote server stopped.")
        case "qr":
          await remoteServer.showPairing(terminal: terminal)
        case "list":
          await terminal.line(remoteServer.status())
          for host in try hosts.hosts() {
            await terminal.line("\(host.name) · \(host.url.absoluteString) · /remote connect \(shellQuote(host.name))")
          }
        case "pair":
          guard (1...3).contains(arguments.count) else {
            throw JSONRPCError.invalidParams("Usage: /remote pair URI_OR_QR_FILE [NAME] [CWD]")
          }
          let invitationText = try RemotePairingInput.read(arguments[0])
          if let link = try? OpenCodePairingLink.parse(invitationText) {
            guard !(await runtime.internetAccessPolicy().isOffline) else {
              throw JSONRPCError.invalidParams("Turn off Airplane Mode before pairing.")
            }
            guard arguments.count == 3, RemoteWorkspacePath.isAbsolute(arguments[2]) else {
              throw JSONRPCError.invalidParams("Use /remote pair OPENCODE_LINK NAME /absolute/project")
            }
            let directory = arguments[2], hostName = arguments[1]
            _ = await runForeground("/remote pair", resumeInput: false) { [terminal] in
              do {
                var profile = RemoteHostConnection(try await link.redeem())
                profile.cwd = directory
                let host = try hosts.pair(profile, name: hostName)
                await terminal.line("Paired \(host.name). /remote connect \(shellQuote(host.name)) opens a chat; /remote ls \(shellQuote(host.name)) lists its files.")
              } catch { await terminal.line("error: \(error.localizedDescription)", to: .standardError) }
            }
            break
          }
          var profile = try ACPRemoteConnection.parse(invitationText)
          if arguments.count == 3 { profile.cwd = arguments[2] }
          if profile.requiresApproval == true {
            guard !(await runtime.internetAccessPolicy().isOffline) else {
              throw JSONRPCError.invalidParams("Turn off Airplane Mode before pairing.")
            }
            let idFile = home.rootURL.appendingPathComponent("client-id.json")
            let clientID: String
            if FileManager.default.fileExists(atPath: idFile.path) {
              clientID = try JSONDecoder().decode(String.self, from: Data(contentsOf: idFile))
            } else {
              clientID = UUID().uuidString.lowercased()
              try ACPStateFiles.write(clientID, to: idFile)
            }
            let invitation = profile
            let pairing = await runForeground("/remote pair", resumeInput: false) { [terminal] in
              let client = ACPClient(configuration: .init(command: invitation.name,
                webSocketURL: invitation.url, bearerToken: invitation.token,
                forwirohInvitation: invitation.forwirohInvitation))
              await terminal.line("Waiting for \(invitation.name) to accept this client with /remote accept…")
              do {
                return Optional(try await client.requestPairing(clientID: clientID, name: ProcessInfo.processInfo.hostName) { emoji in
                  await terminal.line("Verify device: \(emoji) · Accept only if the host shows the same emoji.")
                })
              }
              catch { await client.disconnect(); await terminal.line("error: \(error.localizedDescription)", to: .standardError); return String?.none }
            }
            guard let token = pairing.value, !pairing.interrupted else {
              await releaseIfIdle(workspace: workspace)
              return
            }
            profile.token = token
            profile.requiresApproval = false
          }
          let host = try hosts.pair(profile, name: arguments.count >= 2 ? arguments[1] : nil)
          await terminal.line("Paired \(host.name). /remote connect \(shellQuote(host.name)) opens a chat.")
        case "tools":
          guard arguments.count == 2, ["on", "off"].contains(arguments[1]) else {
            throw JSONRPCError.invalidParams("Usage: /remote tools HOST on|off")
          }
          let host = try hosts.host(arguments[0])
          let enabled = arguments[1] == "on"
          try hosts.setAgentAccess(enabled, for: host)
          if !enabled { await remoteTools.revoke(host: host.id.uuidString.lowercased()) }
          await terminal.line("Agent access to \(host.name): \(enabled ? "on" : "off"). Enable the remote tools for your agent with /tools.")
        case "ls", "get", "put", "run":
          guard let hostName = arguments.first else {
            throw JSONRPCError.invalidParams("Usage: /remote \(action) HOST. /help -t remote lists arguments.")
          }
          try await runRemoteWorkspace(action, arguments: Array(arguments.dropFirst()), host: hosts.host(hostName))
        case "shell":
          guard (1...2).contains(arguments.count), arguments.count == 1 || ["auto", "live", "cmd"].contains(arguments[1]),
            arguments[0] != "off" || arguments.count == 1
          else { throw JSONRPCError.invalidParams("Usage: /remote shell HOST [auto|live|cmd] | off") }
          if arguments[0] == "off" {
            remoteShell = nil
            await terminal.line("Returned to pmai.")
          } else {
            guard !(await runtime.internetAccessPolicy().isOffline) else {
              throw JSONRPCError.invalidParams("Turn off Airplane Mode before accessing remote hosts.")
            }
            let host = try hosts.host(arguments[0])
            try await openRemoteShell(host, mode: arguments.count == 2 ? arguments[1] : "auto")
          }
        case "pending":
          let waiting = try await remoteServer.pendingRequests().map { request in
            if let emoji = request.pairingEmoji { return "\(emoji) · \(request.id) · \(request.name) (Forwiroh)" }
            let transport = request.id.hasPrefix("fw-") ? "Forwiroh" : "ACP"
            return "\(request.id) · \(request.name) (\(transport))"
          }
          await terminal.line(waiting.isEmpty ? "No pairing requests are waiting." : waiting.joined(separator: "\n"))
        case "accept", "reject":
          guard arguments.count <= 1 else { throw JSONRPCError.invalidParams("Usage: /remote \(action) [CODE]") }
          let allow = action == "accept"
          var code = arguments.first
          if code == nil, canShowPicker {
            let requests = try await remoteServer.pendingRequests()
            guard !requests.isEmpty else {
              await terminal.line("No pairing requests are waiting.")
              break
            }
            let title = allow ? "Accept a pairing request" : "Reject a pairing request"
            let items = requests.map { (value: $0.id, label: "\($0.label) · \($0.id)") }
            code = await pick(title, items: items)
            guard code != nil else { break }
          }
          await terminal.line(try remoteServer.resolvePairing(code, allow: allow))
        case "clients":
          for client in try await remoteServer.forwirohClients() { await terminal.line(client) }
          for client in try await remoteServer.pairingStore.clients() {
            await terminal.line("\(client.id) · \(client.name)")
          }
        case "del":
          guard arguments.count == 1 else { throw JSONRPCError.invalidParams("Usage: /remote del CLIENT_ID") }
          try await remoteServer.revokeClient(arguments[0])
          await terminal.line("Revoked client \(arguments[0]).")
        case "battery":
          guard arguments.count <= 1 else { throw JSONRPCError.invalidParams("Usage: /remote battery [NAME]") }
          if let name = arguments.first {
            guard !(await runtime.internetAccessPolicy().isOffline) else {
              throw JSONRPCError.invalidParams("Turn off Airplane Mode before accessing remote hosts.")
            }
            let host = try hosts.host(name)
            let probe = try hosts.connection(for: host).makeSession()
            _ = await runForeground("/remote battery", resumeInput: false) { [terminal] in
              do {
                let reading = try await (probe as? ACPClient)?.batteryStatus()
                await terminal.line("\(host.name): " + (reading?.summary ?? "Battery unavailable"))
              } catch { await terminal.line("error: \(error.localizedDescription)", to: .standardError) }
              await probe.disconnect()
              return true
            }
          } else {
            await terminal.line(await BatteryStatus.current()?.summary ?? "Battery unavailable")
          }
        case "connect":
          guard arguments.count == 1 else {
            throw JSONRPCError.invalidParams("Usage: /remote connect NAME")
          }
          guard !loop.hasTurns else {
            throw JSONRPCError.invalidParams("Finish or stop the current turn before connecting.")
          }
          guard !(await runtime.internetAccessPolicy().isOffline) else {
            throw JSONRPCError.invalidParams("Turn off Airplane Mode before connecting.")
          }
          let host = try hosts.host(arguments[0])
          let provider = hosts.provider(for: host)
          let probe = try hosts.connection(for: host).makeSession()
          let checked = await runForeground("/remote connect", resumeInput: false) { [terminal] in
            do { _ = try await probe.workspace(); await probe.disconnect(); return true }
            catch { await probe.disconnect(); await terminal.line("error: \(error.localizedDescription)", to: .standardError); return false }
          }
          if checked.value && !checked.interrupted {
            guard let configPath = services.configurationPath else {
              throw JSONRPCError.invalidParams("No writable configuration is active")
            }
            var draft = configuration ?? MaiConfiguration()
            draft.providers.removeAll { $0.id == provider.id }
            draft.providers.append(provider)
            let agent = AgentDefinition(id: host.providerID, displayName: host.name,
              description: "Remote agent on \(host.name)", instructions: "", systemContext: false,
              provider: .init(host.providerID), model: host.providerID)
            draft.upsertAgent(agent)
            let built = try await plugins.makeProvider(from: provider, environment: ProcessInfo.processInfo.environment)
            try draft.save(to: URL(fileURLWithPath: configPath))
            try await runtime.register(built, replacingExisting: true)
            try await runtime.register(agent: agent, replacingExisting: true)
            configuration = draft
            services.modelCatalog.invalidate()
            await recordSubagents()
            workspace.upsert(session.chat, selecting: true)
            if !session.profile.provider.rawValue.hasPrefix("remote.") { remoteReturnChatID = session.id }
            session = REPLSession(chat: workspace.startNewChat(primaryAgent: agent, keeping: Set(tabs)))
            await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
            await terminal.line("Connected to \(host.name). Messages run on that host; /remote disconnect returns to your local chat.")
          }
        case "disconnect":
          guard !loop.hasTurns else {
            throw JSONRPCError.invalidParams("Finish or stop the current turn before disconnecting.")
          }
          workspace.upsert(session.chat, selecting: true)
          let chat = workspace.chats.first { $0.id == remoteReturnChatID }
            ?? workspace.orderedChats.first { !$0.primaryAgent.provider.rawValue.hasPrefix("remote.") }
          if let chat {
            try await switchSession(
              to: chat, store: store, session: &session, workspace: &workspace, terminal: terminal)
          } else {
            let agent = configuration?.agents.first { $0.id == configuration?.defaultAgent }
              ?? localProfile.agentDefinition
            session = REPLSession(chat: workspace.startNewChat(primaryAgent: agent, keeping: Set(tabs)))
          }
          remoteReturnChatID = nil
          await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
          await terminal.line("Using your local chat.")
        case "help": await terminal.line(remoteHelp)
        default: throw JSONRPCError.invalidParams("Unknown /remote command. /help -t remote lists commands.")
        }
      } catch {
        await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      }
      await refreshStatus()
      await releaseIfIdle(workspace: workspace)
    }

    private func handleQueue(_ queueArgument: String, main: AgentPID) async {
      var selectedID: UUID?
      var filter: String?
      let queuePicker: QueuePicker? = canShowPicker ? { title, items in
        let manage = queueArgument.isEmpty
        var list = TerminalListPicker(title: title, labels: items.map(\.label),
          selected: items.firstIndex { $0.value.id == selectedID } ?? 0,
          editable: Set(items.indices.filter { items[$0].value.isUserInput }),
          deletable: manage ? Set(items.indices) : [])
        if let filter, items.contains(where: { $0.value.id == selectedID }) { list.setFilter(filter) }
        let picker = list
        guard manage else {
          return await self.pickRow(picker).map { (items[$0.index].value, $0.action) }
        }
        let selection: (TerminalListPicker.Choice, String?)? = await self.presentDialog { editor, screen, cancelled in
          editor.readListDialog(picker, on: screen, cancelled: cancelled) { choice in
            let query = screen.activePicker?.filter
            let item = items[choice.index]
            if choice.action != .delete && item.value.isUserInput {
              return .submit((choice, query))
            }
            var confirm = TerminalListPicker(title: "Delete queued message?",
              labels: ["Cancel", "Delete message"], selected: 0, returnsOnEscape: true)
            confirm.feedback = TerminalListPicker.singleLine(item.label)
            let answer = editor.readListDialog(confirm, on: screen, cancelled: cancelled) {
              .submit($0.index == 1)
            }
            guard let answer else { return nil }
            guard answer.value == true else { return .back }
            return .submit((TerminalListPicker.Choice(index: choice.index, action: .delete), query))
          }?.value
        }
        guard let (choice, query) = selection else { return nil }
        let entry = items[choice.index].value
        selectedID = entry.id
        filter = query
        return (entry, choice.action)
      } : nil
      await handleQueueCommand(
        queueArgument,
        defaultAddress: configuration?.ui.broadcast == true ? .active : .target(loop.focus),
        main: main, focusedPID: loop.focus.pid(main: main), addressedPID: loop.commandTarget,
        heldMessages: { loop.chatTurns[$0]?.request.ignoredQueuedMessageIDs ?? [] },
        supervisor: runtime.supervisor, terminal: terminal,
        forceQueue: { await forceQueue($0, main: main) }, pickMessage: queuePicker,
        editText: { body in
          var edited: String?
          await withTurnInterruptSetAside {
            edited = await editTemporaryText(body, suffix: "queued-message.md", terminal: terminal)
          }
          return edited
        })
      await refreshStatus()
      await releaseIfIdle(workspace: workspace)
    }

    private func clearFinishedJobs() async {
      let cleared = Set(await runtime.supervisor.clearFinished())
      // A chat whose idle process went with them gets a fresh one at
      // its next turn; nothing it said is lost, the session has it.
      chatProcessIDs = chatProcessIDs.filter { !cleared.contains($0.value) }
      // Clearing is also how the agents saved with this chat are
      // purged: what stays in its file is what the table still holds.
      let dropped = await dropForgottenSubagents()
      if dropped > 0 {
        workspace.upsert(session.chat, selecting: true)
        await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
      }
      let summary =
        switch (cleared.count, dropped) {
        case (0, 0): "No finished agents to clear."
        case (let count, 0):
          "Cleared \(count) finished agent\(count == 1 ? "" : "s"); /job tree lists what still runs."
        case (0, let dropped):
          "Dropped \(dropped) agent\(dropped == 1 ? "" : "s") saved with this chat."
        case (let count, let dropped):
          "Cleared \(count) finished agent\(count == 1 ? "" : "s") and dropped \(dropped) saved with this chat; /job tree lists what still runs."
        }
      await terminal.line(summary)
      await refreshStatus()
      await releaseIfIdle(workspace: workspace)
    }

    private func handleGoal(_ argument: String) async {
      do {
        let command = try GoalCommand(argument)
        let pid = await mainProcess()
        switch command {
        case .status:
          let goal = loop.turn(for: pid)?.request.goal != nil
            ? await runtime.conversationSettings(for: pid)?.goal ?? session.goal : session.goal
          await terminal.line(goal?.report ?? "No goal saved. Use /goal TASK to start one.")
        case .clear, .resume, .start:
          guard loop.focus == .main else {
            await terminal.note("Switch to /subagents main to manage this chat's goal.")
            return
          }
          guard activeTurn == nil, loop.turn(for: pid) == nil else {
            await terminal.note("A turn is running. Use /stop before replacing, resuming or clearing its goal.")
            return
          }
          switch command {
          case .clear:
            session.goal = nil
            session.touch()
            workspace.upsert(session.chat, selecting: true)
            await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
            await terminal.line("Goal cleared.")
          case .start(let goal):
            var request = chatRequest()
            request.goal = goal
            try await runtime.validateGoal(request)
            session.goal = goal
            await startTurn([goal.objective])
          case .resume:
            guard var goal = session.goal else {
              await terminal.line("No goal saved. Use /goal TASK to start one.")
              return
            }
            guard goal.status != .complete else {
              await terminal.line("This goal is complete. Use /goal TASK to start another.")
              return
            }
            goal.status = .active
            goal.pauseReason = nil
            var request = chatRequest()
            request.goal = goal
            try await runtime.validateGoal(request)
            session.goal = goal
            await continueTurn()
          case .status: break
          }
        }
      } catch {
        await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      }
      await refreshStatus()
      await releaseIfIdle(workspace: workspace)
    }

    private func handlePrompts(_ argument: String, shortcut: Bool) async {
      let before = REPLCommandSnapshot(session: session)
      var outcome = PromptsCommandOutcome.handled
      await withTurnInterruptSetAside {
        outcome = await handlePromptsCommand(
          argument,
          session: session,
          configuration: &configuration,
          configurationPath: services.configurationPath,
          skills: services.skills.catalog,
          terminal: terminal,
          shortcut: shortcut)
      }
      switch outcome {
      case .handled:
        break
      case .send(let message, let title):
        session.refreshTitle(from: title)
        await deliver(message, to: loop.focus)
      case .selectSystemPrompt(let promptName, let message):
        guard await selectSystemPrompt(
          promptName,
          session: &session,
          runtime: runtime,
          configuration: &configuration,
          configurationPath: services.configurationPath,
          terminal: terminal) else { break }
        session.touch()
        workspace.upsert(session.chat, selecting: true)
        await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
        await noteTurnEffects(since: before)
        if let message { await deliver(message, to: loop.focus) }
      }
      await releaseIfIdle(workspace: workspace)
    }

    #if os(macOS) || os(Linux)
    private func handleBox(_ argument: String) async -> Bool {
      do {
        guard activeTurn == nil, await runtime.supervisor.liveProcesses().isEmpty else {
          throw ProjectBoxes.Failure("Stop running agents before managing boxes.")
        }
        let fields = try shellWords(argument)
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let result = try await BoxCLI.run(fields, home: home, directory: directory,
          environment: ProcessInfo.processInfo.environment)
        await terminal.line(result)
        if ["create", "on"].contains(fields.first ?? "") { return true }
      } catch { await terminal.line("error: \(error.localizedDescription)", to: .standardError) }
      // Failed provisioning may already have persisted enabled policy.
      // Do not leave an unboxed REPL available for subsequent prompts.
      do {
        if try ProjectBoxes(home: home).find(at: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))?.enabled == true {
          await terminal.line("Restart pmai to enter this project's box.")
          return true
        }
      } catch { return true }
      return false
    }

    #endif

    private func handleProjects(_ argument: String) async {
      do {
        let fields = try shellWords(argument)
        let action = fields.first?.lowercased() ?? "info"
        let arguments = Array(fields.dropFirst())
        switch action {
        case "open":
          let index = try home.loadProjectIndex()
          let directory: String
          if arguments.isEmpty, canShowPicker {
            let items = index.orderedProjects.map { ($0.workingDirectory, "\($0.displayName) · \($0.workingDirectory)") }
            guard let path = await pick("Open project", items: items, current: project.workingDirectory) else {
              await releaseIfIdle(workspace: workspace)
              return
            }
            directory = path
          } else {
            guard arguments.count == 1 else { throw JSONRPCError.invalidParams("Usage: /project open INDEX|NAME|PATH") }
            let selector = arguments[0]
            directory = resolveProject(selector, in: index)?.workingDirectory
              ?? AgentProject.standardizedPath(AgentHome.expandUserPath(selector))
          }
          try await openWorkspaceDirectory(directory)
        case "rename" where arguments.count >= 2, "tint" where arguments.count >= 2:
          let index = try home.loadProjectIndex()
          guard arguments.count >= 2, var target = resolveProject(arguments[0], in: index) else {
            throw JSONRPCError.invalidParams("Usage: /project \(action) INDEX|NAME|PATH VALUE")
          }
          let value = arguments.dropFirst().joined(separator: " ")
          if action == "rename" { target.rename(to: value) }
          else if ["none", "off", "default", "-"].contains(value.lowercased()) { target.tint = nil }
          else {
            guard let tint = AgentProjectTint(rawValue: value) else { throw JSONRPCError.invalidParams("Use a preset color, #RRGGBB, or none.") }
            target.tint = tint
          }
          try home.saveProject(target)
          if target.id == project.id { project = target }
          await terminal.line("Updated project '\(target.displayName)'.")
        case "del":
          guard arguments.count == 1 else { throw JSONRPCError.invalidParams("Usage: /project del INDEX|NAME|PATH") }
          await handleProjectCommand("del " + arguments[0], project: &project, home: home, store: store, terminal: terminal)
        case "info" where !arguments.isEmpty, "show" where !arguments.isEmpty:
          let index = try home.loadProjectIndex()
          guard arguments.count == 1, let target = resolveProject(arguments[0], in: index) else {
            throw JSONRPCError.invalidParams("Usage: /project info INDEX|NAME|PATH")
          }
          await terminal.line(projectInfo(target, home: home, store: home.chatStore(for: target)))
        default:
          await handleProjectCommand(argument, project: &project, home: home, store: store, terminal: terminal)
        }
      } catch { await terminal.line("error: \(error.localizedDescription)", to: .standardError) }
      await refreshStatus()
      await releaseIfIdle(workspace: workspace)
    }

    private func importChat(_ argument: String) async {
      let before = REPLCommandSnapshot(session: session)
      await recordSubagents()
      workspace.upsert(session.chat, selecting: true)
      await withTurnInterruptSetAside {
        await handleImportCommand(
          argument,
          session: &session,
          workspace: &workspace,
          runtime: runtime,
          plugins: plugins,
          configuration: &configuration,
          catalogs: &catalogs,
          services: services,
          selectImportedChat: activeTurn == nil,
          terminal: terminal)
      }
      await restoreSavedSubagents()
      workspace.upsert(session.chat, selecting: true)
      await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
      await noteTurnEffects(since: before)
      await releaseIfIdle(workspace: workspace)
    }

    private func handleChatEdit(_ name: String, argument: String) async {
      let before = REPLCommandSnapshot(session: session)
      var argument = argument
      let fields = argument.split(whereSeparator: \.isWhitespace)
      if name == "/chat", fields.count == 1, fields.first?.lowercased() == "rewind" {
        let hasPins = session.history.messages.contains(where: \.isPinned)
        if hasPins || session.history.messages.contains(where: { $0.role != .system && $0.role != .developer }) {
          loop.chatRewind = REPLChatRewind(
            chatID: session.id, hasPins: hasPins, interrupt: interruptHandler.activate {})
        } else {
          await terminal.line("No conversation messages to rewind.")
        }
        await refreshStatus()
        await releaseIfIdle(workspace: workspace)
        return
      }
      if name == "/msg", fields.first?.lowercased() == "chop" {
        if fields.count != 1 {
          await terminal.line("Usage: /msg chop")
        } else if let message = session.history.messages.last(where: { $0.role != .system }) {
          let interrupt = interruptHandler.activate {}
          loop.chatChop = REPLChatChop(
            chatID: session.id, messageID: message.id, interrupt: interrupt)
          await terminal.line(
            "n next · b previous · p pin/unpin · e edit · d delete · x chop everything after this message · q quit\nChanges are saved immediately. /msg pins shows pinned messages. Slash commands leave chop.")
          await showChatChopMessage()
        } else {
          await terminal.line("No conversation messages to chop.")
        }
        await releaseIfIdle(workspace: workspace)
        return
      }
      if name == "/msg" {
        guard let selected = await resolveMessageArgument(argument, messages: session.history.messages) else {
          await releaseIfIdle(workspace: workspace)
          return
        }
        argument = selected
      }
      await recordSubagents()
      workspace.upsert(session.chat, selecting: true)
      let previousSession = session
      let previousWorkspace = workspace
      do {
        if name == "/msg" {
          await handleMessageCommand(
            argument, session: &session, runtime: runtime, terminal: terminal)
        } else {
          try await handleWorkspaceChatCommand(
            argument,
            store: store,
            home: home,
            project: project,
            configurationPath: services.configurationPath,
            session: &session,
            workspace: &workspace,
            chatTitles: &loop.chatTitles,
            openTabs: Set(tabs),
            runtime: runtime,
            configuration: configuration,
            chatProcess: chatProcessIDs[session.id],
            terminal: terminal)
          await refreshTerminalTitle()
        }
        try await restoreChatConfiguration(
          previous: previousSession,
          isNewChat: !previousWorkspace.chats.contains { $0.id == session.id })
        if name == "/chat", fields.count == 2, fields.first?.lowercased() == "context",
          fields.last == "reset", voiceChatID == session.id, let voicePID,
          session.sessionID != previousSession.sessionID {
          voiceHistory = AgentConversationContext.reset(voiceHistory)
          // A reply already in flight must not restore the old context on completion.
          loop.conversationTurns[voicePID]?.resetVoiceContext = true
          await resetVoiceTranscript(voicePID)
          await voiceSession?.updateContext([])
        }
      } catch {
        session = previousSession
        workspace = previousWorkspace
        await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      }
      await recordSubagents()
      await restoreSavedSubagents()
      workspace.upsert(session.chat, selecting: true)
      await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
      await noteTurnEffects(since: before)
      await releaseIfIdle(workspace: workspace)
    }

    private func executeCommand(
      _ commandText: String, name: String, argument: String, resumeInput: Bool
    ) async -> (exits: Bool, interrupted: Bool) {
      let before = REPLCommandSnapshot(session: session)
      await recordSubagents()
      var exits = false
      var commandWasInterrupted = false
      let editsInTerminal =
        ["/edit", "/attach"].contains(name)
        || argument.split(whereSeparator: \Character.isWhitespace).first?.lowercased() == "edit"
      if editsInTerminal {
        await withTurnInterruptSetAside {
          exits = await handleCommand(
            commandText,
            session: &session,
            runtime: runtime,
            plugins: plugins,
            ocrProvider: ocrProvider,
            configuration: &configuration,
            catalogs: &catalogs,
            services: services,
            chatProcess: chatProcessIDs[session.id],
            editor: editor,
            terminal: terminal)
        }
      } else {
        let commandSession = session
        let commandConfiguration = configuration
        let commandCatalogs = catalogs
        let commandChatProcess = chatProcessIDs[session.id]
        let changesProviders = name == "/provider"
          && ["add", "del", "delete", "remove", "rename", "use"].contains(
            (try? shellWords(argument).first?.lowercased()) ?? "")
        let changesInput =
          changesProviders || name == "/vdb" || name == "/theme" || name == "/reset" || name == "/highlight" || name == "/set"
          && argument.split(whereSeparator: \.isWhitespace).first?.lowercased()
            .hasPrefix("ui.") == true
        let command = await runForeground(name, resumeInput: resumeInput && !changesInput) { [runtime, plugins, ocrProvider, services, pmaiBridge, terminal] in
          await runCommand(
            commandText,
            session: commandSession,
            runtime: runtime,
            plugins: plugins,
            ocrProvider: ocrProvider,
            configuration: commandConfiguration,
            catalogs: commandCatalogs,
            services: services,
            chatProcess: commandChatProcess,
            pmaiBridge: pmaiBridge,
            terminal: terminal)
        }
        commandWasInterrupted = command.interrupted
        session = command.value.session
        configuration = command.value.configuration
        catalogs = command.value.catalogs
        exits = command.value.exits
        if commandWasInterrupted { await terminal.note("cancelled \(name)") }
      }
      if await runtime.internetAccessPolicy().isOffline {
        await remoteServer.stop()
        await ForwirohRemote.shared.close()
      }
      if exits {
        loop.exiting = true
        return (true, commandWasInterrupted)
      }
      await recordSubagents()
      await releasePendingApprovalsIfUnattended()
      session.touch()
      workspace.upsert(session.chat, selecting: true)
      await saveWorkspace(&workspace, store: store, terminal: terminal, keepingTabs: tabs)
      await restoreSavedSubagents()
      await noteTurnEffects(since: before)
      await refreshStatus()
      if name == "/highlight" || (name == "/set" || name == "/reset")
        && argument.lowercased().hasPrefix("ui.highlight")
      {
        screen?.configure(ui: tintedUI(configuration?.ui ?? .init(), project: project))
        screen?.scrollToHighlight()
      }
      return (false, commandWasInterrupted)
    }

    /// A buffered line may run an editor, switch terminal modes, or lend stdin
    /// to a shell. Park the current draft first, just like a fresh submission.
    private func parkReader(releasing reply: () -> Void = {}) async {
      guard screen != nil, !loop.readerParked, !loop.readerEnded else { reply(); return }
      editor.requestPark(true)
      reply()
      defer { editor.requestPark(false) }
      while let event = await eventIterator.next() {
        switch event {
        case .readerParked:
          loop.readerParked = true
          return
        case .line(let raw, let heredoc, let promptID, let pasted, _, let deferredEcho):
          deferredEvents.append(.line(
            raw, heredoc: heredoc, promptID: promptID, pasted: pasted, inputReleased: true,
            deferredEcho: deferredEcho))
          loop.readerParked = true
          return
        case .editInput(let draft, let command, _):
          deferredEvents.append(.editInput(draft, command: command, inputReleased: true))
          loop.readerParked = true
          return
        case .interrupt(let operation, let endedInput):
          deferredEvents.append(.interrupt(operation, endedInput: false))
          if endedInput { loop.readerParked = true; return }
        case .endOfFile:
          deferredEvents.append(event)
          loop.readerEnded = true
          loop.readerParked = true
          return
        case .switchAgent(let selection, let reply):
          deferredEvents.append(.switchAgent(selection, reply: {}))
          reply()
        case .switchTab(_, let reply), .viewCommand(_, _, let reply):
          reply()
        default:
          deferredEvents.append(event)
        }
      }
    }

    private func dispatchEvent(_ input: REPLEvent) async -> Bool {
      switch input {
      case .line(_, _, _, _, inputReleased: true, _), .editInput(_, _, inputReleased: true): await parkReader()
      default: break
      }
      var event = input
      var redirection: REPLRedirection?
      switch event {
      case .line(let raw, let heredoc, let promptID, let pasted, let inputReleased, _):
        let isCommand = raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/")
        redirection = isCommand ? nil : loop.pendingQueueRedirection
        // A queued line's redirection belongs to its eventual execution.
        let command = raw.split(whereSeparator: \Character.isWhitespace).first
        let shellInput = shellTabs[session.id] != nil || remoteShell != nil && modalPrompt(for: session.id) == nil && command != "/remote" && command != "/tab"
        let aliasInput = command == "/alias"
          || (command.map { (try? aliases.load()[String($0.dropFirst())]) != nil } ?? false)
        if !heredoc, isCommand, command != "/then", command != "/hey", command != "/fork", command != "/thread", !aliasInput, !shellInput {
          do {
            if let syntax = try REPLRedirectSyntax.parse(raw, pasted: pasted) {
              switch syntax.destination {
              case .file(let path, let append):
                let names = try shellWords(path)
                guard names.count == 1, let name = names.first, !name.isEmpty else {
                  throw REPLRedirectError("Redirection needs one filename; quote paths containing spaces.")
                }
                redirection = try REPLRedirection(path: name, append: append)
              case .process(let command):
                redirection = try REPLRedirection(command: command)
              }
              event = .line(syntax.input, heredoc: false, promptID: promptID, inputReleased: inputReleased)
            }
          } catch {
            if !loop.drainingThen && !inputReleased { loop.readerParked = true }
            await terminal.note("redirection: \(error.localizedDescription)", tone: .error)
            await releaseIfIdle(workspace: workspace)
            return false
          }
        }
      case .turnFinished(let pid, _):
        redirection = loop.turn(for: pid)?.redirection
      case .summaryFinished:
        redirection = loop.summary?.redirection
      case .interrupt, .endOfFile:
        redirection = loop.pendingQueueRedirection
      default: break
      }
      let exits = await REPLRedirection.$current.withValue(redirection) {
        await handleEvent(event)
      }
      if let redirection,
        loop.summary?.redirection !== redirection,
        !loop.turns.contains(where: { $0.redirection === redirection }),
        loop.pendingQueueRedirection !== redirection || exits
      {
        _ = await runForeground("redirection", resumeInput: false) { [terminal, inputGate = editor.inputGate] in
          await redirection.finish(terminal: terminal, inputGate: inputGate)
        }
      }
      return exits
    }

  }

  /// Reports background agents that are waiting on somebody, once each. A
  /// process that stops asking and asks again is announced again.
  private static func announceAgentAttention(
    runtime: AgentRuntime,
    announced: inout Set<UUID>,
    terminal: TerminalWriter,
    skippingApprovals: Bool = false
  ) async {
    // On the persistent screen an approval is already a question at the
    // prompt, so only the other kinds of attention need a line here.
    let waiting = await runtime.supervisor.processesNeedingAttention().filter { process in
      guard skippingApprovals, case .approval = process.attention else { return true }
      return false
    }
    // A follow-up can reuse a pid and finish within the same UI batch.
    announced.formIntersection(waiting.map(\.runID))
    let updates = waiting.filter { announced.insert($0.runID).inserted }
    await terminal.agentNotices(updates)
  }
}
