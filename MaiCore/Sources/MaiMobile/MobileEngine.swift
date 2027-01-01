import Foundation
import MaiACP
import MaiChat
import MaiCore
import MaiOpenAI
import MaiDocuments
import MaiStandardTools
import Observation

/// UI-independent mobile application facade. JSON is a snapshot of app data,
/// never a view tree. All provider requests and persistence remain in MaiChat.
@MainActor @Observable public final class MobileEngine {
  let chat: PortableChat
  private let remote: RemoteState
  private let awake = AwakeController(acquire: { {} })
  private let preferences: UserDefaults
  private let tools: MobileTools
  private let folders: ConversationFolders
  private let directory: URL
  private let update: (String) -> Void
  private let makeProvider: @Sendable (ConfiguredProvider) throws -> any ChatProvider
  private var shells: [String: MobileShell] = [:]
  private var catalogRequested = false
  private var sendReceipt: (id: UUID, accepted: Bool)?
  private var alertOpenReceipt: (id: UUID, opened: Bool)?
  private var providerUpdateReceipt: (id: UUID, error: String)?
  private var agentSaveReceipt: (id: UUID, error: String)?
  private var webXdcUpdateReceipt: (id: UUID, error: String)?
  private var deletedChat: (id: UUID, chatID: String, hostID: String)?
  private var worktreeOpenReceipt: (id: UUID, error: String, created: Bool)?
  @ObservationIgnored private var alertOpenRequest: UUID?
  @ObservationIgnored private var pendingSnapshot: (@Sendable () -> String)?
  @ObservationIgnored private var snapshotTask: Task<Void, Never>?
  private var webTasks: [String: Task<Void, Never>] = [:]
  @ObservationIgnored private var audioTasks: [UUID: Task<String, Error>] = [:]
  @ObservationIgnored private var remoteReadTasks: [UUID: Task<String, Error>] = [:]
  @ObservationIgnored private var providerModelTasks: [UUID: Task<[String], Error>] = [:]
  private let pebble: PebbleBridge
  private static let savedPromptsKey = "chat.savedPrompts"
  private var savedPrompts: [UserPrompt]
  private var pebblePrompts: [UserPrompt] = []
  private var pebbleChatID: UUID?

  public init(directory: URL, clientName: String = "PocketMai", update: @escaping (String) -> Void,
    preferences: UserDefaults = .standard,
    makeProvider: @escaping @Sendable (ConfiguredProvider) throws -> any ChatProvider = {
      try OpenAIConfiguredProviderFactory().makeProvider(from: $0, environment: [:])
    }
  ) throws {
    self.directory = directory
    self.preferences = preferences
    self.makeProvider = makeProvider
    savedPrompts = preferences.data(forKey: Self.savedPromptsKey)
      .flatMap { try? JSONDecoder().decode([UserPrompt].self, from: $0) } ?? UserPrompt.builtins
    folders = try ConversationFolders(directory: directory)
    let tools = try MobileTools(directory: directory)
    self.tools = tools
    chat = try PortableChat(directory: directory, makeProvider: makeProvider,
      runAgentTurn: { agent, request, provider, emit in try await tools.run(request, agent: agent, provider: provider, emit: emit) })
    remote = RemoteState(directory: directory.appendingPathComponent("remotes"), clientName: clientName)
    self.update = update
    pebble = PebbleBridge(preferences: preferences)
    if let data = preferences.data(forKey: "pebble.prompts") {
      pebblePrompts = (try? JSONDecoder().decode([UserPrompt].self, from: data)) ?? []
    }
    pebble.configure(presets: { [weak self] in self?.pebblePrompts ?? [] }, newChat: { [weak self] in
      self?.pebbleChatID = nil
    }) { [weak self] text, _ in
      guard let self else { throw PebbleChatError.unavailable }
      return try await self.sendPebbleTurn(text)
    }
    try awake.setEnabled(preferences.bool(forKey: AwakeController.preferenceKey))
  }

  private func sendPebbleTurn(_ text: String) async throws -> String {
    guard !chat.isIncognito, !chat.isGenerating, !chat.isLoadingModels else { throw PortableChatError.busy }
    guard !chat.model.isEmpty else { throw PortableChatError.missingModel }
    if let id = pebbleChatID, id == chat.chat.id || chat.chats.contains(where: { $0.id == id }) {
      if chat.chat.id != id { try chat.openChat(id) }
    } else {
      try chat.newChat()
      try folders.assignNew(chat.chat.id.uuidString)
    }
    pebbleChatID = chat.chat.id
    let priorID = chat.messages.last { $0.role == .assistant }?.id
    let sent = await chat.sendAndWait(text)
    if let error = chat.errorMessage { throw PebbleChatError.message(error) }
    if chat.status == "Stopped" { throw PebbleChatError.message("Reply stopped.") }
    guard sent,
      let reply = chat.messages.last(where: { $0.role == .assistant && !$0.text.isEmpty }),
      reply.id != priorID else {
      throw PebbleChatError.message("The agent returned no text.")
    }
    return reply.text
  }

  public func configureRemote(identity: Data?) { remote.configure(identity: identity) }

  public func workspaceAgentRequest(_ json: String) async -> String {
    await remoteRead(json, kind: .agents)
  }

  public func hostSavedPromptsRequest(_ json: String) async -> String {
    await remoteRead(json, kind: .savedPrompts)
  }

  public func providerModelsRequest(_ json: String) async -> String {
    let response: [String: Any]
    do {
      let request = try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
      guard let token = request["token"].flatMap(UUID.init(uuidString:)), providerModelTasks[token] == nil else {
        throw CocoaError(.coderInvalidValue)
      }
      guard let configuration = chat.providers.first(where: { $0.id == request["providerID"] }) else {
        throw PortableChatError.providerUnavailable
      }
      let task = Task {
        let provider = try makeProvider(configuration)
        let models = try await provider.availableModels()
        try Task.checkCancellation()
        return models.map(\.id)
      }
      providerModelTasks[token] = task
      defer { providerModelTasks[token] = nil }
      let models = try await task.value
      guard chat.providers.contains(configuration) else {
        throw JSONRPCError.invalidParams("The provider changed. Find models again.")
      }
      response = ["models": models]
    } catch {
      response = ["error": error.localizedDescription]
    }
    let data = try? JSONSerialization.data(withJSONObject: response)
    return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }

  private enum RemoteRead { case agents, savedPrompts }

  private func remoteRead(_ json: String, kind: RemoteRead) async -> String {
    do {
      let request = try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
      guard let token = request["token"].flatMap(UUID.init(uuidString:)), remoteReadTasks[token] == nil,
        let hostID = request["hostID"], let chatID = request["chatID"] else {
        throw CocoaError(.coderInvalidValue)
      }
      let task = Task {
        return switch kind {
        case .agents: try await remote.workspaceAgentRequest(hostID: hostID, chatID: chatID, agentID: request["agentID"])
        case .savedPrompts: try await remote.hostSavedPrompts(hostID: hostID, chatID: chatID)
        }
      }
      remoteReadTasks[token] = task
      defer { remoteReadTasks[token] = nil }
      return try await task.value
    } catch {
      return JSONValue.object(["error": .string(error.localizedDescription)]).compactJSONString
    }
  }

  public func audioTranscriptionRequest(_ json: String) async -> String {
    let response: [String: String]
    do {
      let request = try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
      guard let token = request["token"].flatMap(UUID.init(uuidString:)), audioTasks[token] == nil,
        let filename = request["filename"], !filename.isEmpty, filename.utf8.count <= 512,
        let mime = request["mime"], mime.hasPrefix("audio/") || mime == "application/ogg"
      else { throw AudioAPIError.invalidRequest("Choose a supported audio file to transcribe.") }
      guard let provider = chat.providers.first(where: { $0.id == request["provider"] && $0.kind == .openAI }),
        let endpoint = provider.baseURL, endpoint.absoluteString == request["endpoint"]
      else { throw AudioAPIError.invalidRequest("Choose an audio provider again. Its settings changed.") }
      guard let client = try OpenAIConfiguredProviderFactory().makeProvider(from: provider, environment: [:])
        as? OpenAICompatibleProvider
      else { throw AudioAPIError.invalidRequest("The selected provider does not support audio transcription.") }
      let chosen = request["model"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let model = chosen.isEmpty ? (GroqSpeech.isDirectEndpoint(endpoint) ? GroqSpeech.defaultTranscriptionModel : "whisper-1") : chosen
      let root = directory.appendingPathComponent("audio-inbox").resolvingSymlinksInPath()
      let file = root.appendingPathComponent(token.uuidString.lowercased() + ".audio").resolvingSymlinksInPath()
      let task = Task.detached(priority: .userInitiated) {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard file.deletingLastPathComponent().path == root.path, values.isRegularFile == true,
          let size = values.fileSize, (1...25_000_000).contains(size)
        else { throw AudioAPIError.invalidRequest("Choose an audio file under 25 MB.") }
        let audio = try Data(contentsOf: file)
        try Task.checkCancellation()
        return try await client.transcribeAudio(audio: audio, filename: filename, model: model, contentType: mime)
      }
      audioTasks[token] = task
      defer { audioTasks[token] = nil }
      response = ["text": try await task.value]
    } catch {
      response = ["error": error.localizedDescription]
    }
    let data = try? JSONSerialization.data(withJSONObject: response)
    return data.map { String(decoding: $0, as: UTF8.self) } ?? "{\"error\":\"Could not read the transcript.\"}"
  }

  public func conversationArchiveRequest(_ json: String) async -> String {
    var response: [String: Any]
    do {
      let request = try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
      guard let token = request["token"].flatMap(UUID.init(uuidString:)) else {
        throw CocoaError(.coderInvalidValue)
      }
      let transfer = MobileConversationArchive(directory: directory.appendingPathComponent("conversation-files"))
      switch request["action"] {
      case "export":
        guard !chat.isGenerating else { throw PortableChatError.busy }
        let conversations: [AgentChat]
        if let value = request["chatID"] {
          guard let id = UUID(uuidString: value) else { throw CocoaError(.coderInvalidValue) }
          conversations = chat.chats.filter { $0.id == id }
        } else {
          conversations = chat.chats
        }
        let filename = try await Task.detached(priority: .userInitiated) {
          try transfer.write(conversations, token: token)
        }.value
        response = ["filename": filename]
      case "document":
        guard let id = request["chatID"].flatMap(UUID.init(uuidString:)),
          let format = request["format"].flatMap(ChatExportFormat.init(argument:)),
          [.markdown, .docx, .epub].contains(format)
        else { throw CocoaError(.coderInvalidValue) }
        let filename: String
        if let hostID = request["hostID"], !hostID.isEmpty {
          let document = try remote.exportDocument(hostID: hostID, chatID: id)
          filename = try await Task.detached(priority: .userInitiated) {
            try transfer.writeDocument(document, format: format, token: token)
          }.value
        } else {
          guard let conversation = chat.chats.first(where: { $0.id == id }) else {
            throw MobileConversationArchive.TransferError.emptyConversations
          }
          filename = try await Task.detached(priority: .userInitiated) {
            guard conversation.historyWindow == nil else { throw ChatHistoryError.partialExport }
            var visible = conversation
            visible.messages = conversation.conversationMessages.filter { $0.role != .developer }
            let document = ChatExport.document(for: visible, generator: "PocketMai Android")
            return try transfer.writeDocument(document, format: format, token: token)
          }.value
        }
        response = ["filename": filename]
      case "import":
        let conversations = try await Task.detached(priority: .userInitiated) {
          try transfer.read(token)
        }.value
        var imported = 0
        var skipped = 0
        var failures = 0
        var saveError: String?
        for conversation in conversations {
          do {
            if try await chat.importConversation(conversation) { imported += 1 }
            else { skipped += 1 }
          } catch {
            failures += 1
            saveError = error.localizedDescription
          }
        }
        response = ["imported": imported, "skipped": skipped, "failed": failures]
        response["saveError"] = saveError
      default:
        throw CocoaError(.coderInvalidValue)
      }
    } catch {
      response = ["error": error.localizedDescription]
    }
    let data = try? JSONSerialization.data(withJSONObject: response)
    return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }

  /// Kotlin checks the per-app permission before entering this API. Keys never
  /// cross into JavaScript; requests use the shared configured provider.
  public func webRequest(_ json: String, reply: @escaping (String) -> Void) {
    guard let request = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
      let id = request["id"] as? String, id.count <= 100,
      let method = request["method"] as? String else { return }
    if method == "cancel" { webTasks[id]?.cancel(); return }
    guard webTasks[id] == nil else { return }
    let emitter = WebReplyEmitter(reply)
    func emit(_ object: [String: Any]) { emitter.send(object) }
    guard webTasks.count < 8 else {
      emit(["id": id, "error": ["code": "BusyError", "message": "At most eight requests may run at once."]])
      return
    }
    webTasks[id] = Task { @MainActor in
      defer { webTasks[id] = nil }
      do {
        let options = request["options"] as? [String: Any] ?? [:]
        let providerID = options["provider"] as? String ?? chat.selectedProviderID
        guard var configuration = chat.providers.first(where: {
          $0.id == (providerID == "configured" ? chat.selectedProviderID : providerID)
        }) else { throw PortableChatError.providerUnavailable }
        if configuration.id == chat.selectedProviderID { configuration.defaultModel = chat.model }
        let provider = try makeProvider(configuration)
        let result: Any
        switch method {
        case "providers":
          result = chat.providers.map { ["id": $0.id, "name": $0.displayName ?? $0.id,
            "available": true, "capabilities": ["inference"]] as [String: Any] }
        case "models": result = try await provider.availableModels().map(\.id)
        case "complete":
          guard (options["scope"] as? String ?? "isolated") == "isolated" else {
            throw JSONRPCError.invalidParams("This Android host currently supports isolated inference")
          }
          let system = options["systemPrompt"] as? String ?? "You are a helpful assistant."
          guard let messages = options["messages"] as? [[String: String]],
            (1...200).contains(messages.count), system.utf8.count <= 64000,
            messages.reduce(0, { $0 + ($1["content"]?.utf8.count ?? 0) }) <= 256000 else {
            throw JSONRPCError.invalidParams("Supply 1–200 messages, up to 256 KB")
          }
          let input: [AgentMessage] = try messages.map {
            guard let content = $0["content"] else { throw CocoaError(.coderInvalidValue) }
            switch $0["role"] {
            case "user": return .user(content)
            case "assistant": return .assistant(content)
            default: throw CocoaError(.coderInvalidValue)
            }
          }
          let model = options["model"] as? String ?? configuration.defaultModel ?? ""
          guard !model.isEmpty else { throw PortableChatError.missingModel }
          let text = WebReplyText()
          let response = try await provider.complete(ProviderRequest(model: model,
            messages: [.system(system)] + input, toolChoice: .none)) { event in
              if case .textDelta(let delta) = event {
                let value = await text.append(delta)
                await emitter.text(id: id, value: value)
              }
          }
          result = ["text": response.message.text]
        default: throw JSONRPCError.invalidParams("Unsupported PocketMai method")
        }
        try Task.checkCancellation()
        emit(["id": id, "result": result])
      } catch {
        emit(["id": id, "error": ["code": error is CancellationError ? "AbortError" : "OperationError",
          "message": error.localizedDescription]])
      }
    }
  }

  public func observe() {
    if !catalogRequested {
      catalogRequested = true
      Task { await tools.loadCatalog() }
    }
    pendingSnapshot = withObservationTracking {
      snapshotBuilder()
    } onChange: { [weak self] in
      Task { @MainActor in self?.observe() }
    }
    guard snapshotTask == nil else { return }
    snapshotTask = Task { [weak self] in
      while let build = self?.pendingSnapshot {
        self?.pendingSnapshot = nil
        let json = await Task.detached(priority: .userInitiated, operation: build).value
        self?.update(json)
      }
      self?.snapshotTask = nil
    }
  }

  public func execute(_ json: String) {
    var requestID: UUID?
    var providerUpdateID: UUID?
    var agentSaveID: UUID?
    var webXdcUpdateID: UUID?
    var remoteSend = false
    do {
      let command = try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
      func value(_ key: String) -> String { command[key] ?? "" }
      let location = MobileWorkspaceLocation(hostID: value("hostID"), cwd: value("cwd"), chatID: value("chatID"))
      func activeWorkspace() throws -> RemoteWorkspaceState {
        guard remote.workspace.location == location, remote.matchesWorkspaceLocation(location) else {
          throw WorkspaceFileError("The remote workspace changed. Open the project again.")
        }
        return remote.workspace
      }
      switch value("action") {
      case "saveMessagePrompt":
        let name = value("name").trimmingCharacters(in: .whitespacesAndNewlines)
        let text = value("text").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !text.isEmpty else {
          throw JSONRPCError.invalidParams("Enter a name and a message.")
        }
        var prompts = savedPrompts
        if value("id").isEmpty {
          prompts.append(UserPrompt(name: name, text: text))
        } else {
          guard let id = UUID(uuidString: value("id")), let index = prompts.firstIndex(where: { $0.id == id })
          else { throw JSONRPCError.invalidParams("This saved prompt is no longer available.") }
          prompts[index] = UserPrompt(id: id, name: name, text: text)
        }
        try updateSavedPrompts(prompts)
      case "deleteMessagePrompt":
        guard let id = UUID(uuidString: value("id")) else { throw CocoaError(.coderInvalidValue) }
        try updateSavedPrompts(savedPrompts.filter { $0.id != id })
      case "pebbleEnable": pebble.setEnabled(value("enabled") == "true")
      case "pebblePair": pebble.beginPairing()
      case "pebbleApprove": pebble.approvePairing()
      case "pebbleForget": pebble.unpair()
      case "pebblePrompt":
        let id = UUID(uuidString: value("id"))
        if value("remove") == "true" {
          pebblePrompts.removeAll { $0.id == id }
        } else {
          let name = value("name").trimmingCharacters(in: .whitespacesAndNewlines)
          let prompt = UserPrompt(id: id ?? UUID(), name: name, text: value("text"))
          guard !name.isEmpty, !prompt.message(arguments: "").isEmpty else {
            throw PebbleChatError.message("Enter a name and message for the Pebble prompt.")
          }
          if let index = pebblePrompts.firstIndex(where: { $0.id == prompt.id }) {
            pebblePrompts[index] = prompt
          } else if pebblePrompts.count < PebbleBridge.presetLimit {
            pebblePrompts.append(prompt)
          }
        }
        preferences.set(try JSONEncoder().encode(pebblePrompts), forKey: "pebble.prompts")
      #if os(Android)
      case "deviceBattery":
        BatteryStatus.androidReading = BatteryStatus(percent: Int(value("percent")) ?? -1,
          pluggedIn: value("pluggedIn") == "true")
      #endif
      case "awake":
        guard ["true", "false"].contains(value("enabled")) else {
          throw JSONRPCError.invalidParams("awake requires enabled=true or false")
        }
        try awake.setEnabled(value("enabled") == "true")
        preferences.set(awake.isEnabled, forKey: AwakeController.preferenceKey)
      case "remindersAlerts", "reminders_add", "reminders_update", "reminders_remove":
        Task { await tools.manageReminder(command) }
      case "remindersWriteEnabled":
        guard !chat.isGenerating else { throw PortableChatError.busy }
        try tools.configure(command)
        Task { await tools.loadCatalog() }
      case "toolsEnabled", "toolEnabled", "groupEnabled", "saveMcp", "mcpEnabled", "removeMcp", "saveSkill", "removeSkill":
        guard !chat.isGenerating else { throw PortableChatError.busy }
        try tools.configure(command)
      case "questionAnswer":
        try tools.question.answer(value("id"), value("choice"), value("text"))
        try remote.question.answer(value("id"), value("choice"), value("text"))
      case "toolApproval": tools.answer(value("id"), choice: value("choice"))
      case "selectFolder", "saveFolder", "removeFolder", "moveChat":
        if value("action") == "moveChat", chat.isIncognito,
          UUID(uuidString: value("id")) == chat.chat.id { return }
        try folders.execute(command)
      case "pair": remote.pair(value("invitation"), name: value("name"))
      case "host": remote.selectHost(value("id"))
      case "local": remote.disconnect(); remote.selectedHostID = ""; remote.conversationID = ""
      case "folder": remote.selectFolder(value("cwd"))
      case "remoteOpen":
        if let host = command["hostID"], host != remote.selectedHostID {
          throw JSONRPCError.invalidParams("The selected host changed. Open New chat again.")
        }
        remote.open(value("id"), cwd: value("cwd"), agentID: value("agentID").isEmpty ? nil : value("agentID"))
      case "remoteNewChatAgents":
        remote.loadNewChatAgents(hostID: value("hostID"), cwd: value("cwd"))
      case "remoteForeground": remote.resumeConnectionOnForeground()
      case "remoteNetworkAvailable":
        let hostID = value("hostID")
        let chatID = value("chatID")
        Task { await remote.resumeConnectionOnNetworkAvailability(hostID: hostID, chatID: chatID) }
      case "remoteReconnect":
        remote.reconnectConversation(hostID: value("hostID"), chatID: value("chatID"))
      case "remoteCancelConnection":
        remote.cancelConversationConnection(hostID: value("hostID"), chatID: value("chatID"))
      case "remoteOrganizeChat":
        guard let action = ACPSessionAction(rawValue: value("organizeAction")) else { throw CocoaError(.coderInvalidValue) }
        try remote.organizeChat(value("id"), hostID: value("hostID"), action: action, title: command["title"])
      case "remoteSend":
        remoteSend = true
        requestID = UUID(uuidString: value("requestID"))
        if requestID != nil,
          (remote.selectedHostID != value("hostID") || remote.conversationID != value("conversationID")) {
          throw JSONRPCError.invalidParams("The selected conversation changed. Send again from the intended chat.")
        }
        let parts = try importAttachments(value("attachments"))
        let prompt = RemotePromptRequest(text: value("text"), attachments: parts)
        if let requestID {
          try remote.send(prompt, messageID: requestID) { [weak self] accepted in
            self?.sendReceipt = (requestID, accepted)
          }
        } else {
          try remote.send(prompt)
        }
      case "remoteStop": remote.stop()
      case "remoteEdit": remote.changeMessage(value("id"), text: value("text"))
      case "remotePinMessage":
        guard let pinned = Bool(value("pinned")) else { throw CocoaError(.coderInvalidValue) }
        try remote.setMessagePinned(value("id"), hostID: value("hostID"),
          conversationID: value("conversationID"), pinned: pinned)
      case "remoteDelete": remote.changeMessage(value("id"), text: nil)
      case "remoteRetry": remote.retryMessage(value("id"))
      case "remoteRetryFailedReply":
        remote.retryFailedReply(value("id"), hostID: value("hostID"), conversationID: value("conversationID"))
      case "remoteRestart": remote.retryMessage(value("id"), restarting: true)
      case "disconnect": remote.disconnect()
      case "shellOpen":
        let id = value("id")
        guard UUID(uuidString: id) != nil else { throw CocoaError(.coderInvalidValue) }
        if shells[id] == nil {
          shells[id] = try value("hostID").isEmpty
            ? MobileShell(id: id, cwd: directory.appendingPathComponent("workspace").path, profile: nil, preparation: nil)
            : remote.shell(id: id, hostID: value("hostID"), cwd: value("cwd"),
              remoteID: value("remoteID"), offset: Int(value("offset")) ?? 0)
        }
        shells[id]?.connect()
      case "shellInput":
        if let data = Data(base64Encoded: value("data")) { shells[value("id")]?.send(data) }
      case "shellResize": shells[value("id")]?.resize(columns: Int(value("columns")) ?? 80, rows: Int(value("rows")) ?? 24)
      case "shellAck": shells[value("id")]?.acknowledge(Int(value("sequence")) ?? -1)
      case "shellRun": shells[value("id")]?.run(id: value("commandID"), script: value("script"))
      case "shellStop": shells[value("id")]?.command.stop()
      case "shellReconnect": shells[value("id")]?.connect()
      case "shellClose":
        if let shell = shells[value("id")] {
          Task { await shell.close() }
        }
      case "shellForget":
        if shells[value("id")]?.status == "Closed" { shells[value("id")] = nil }
      case "terminalRun":
        remote.runTerminal(id: value("id"), hostID: value("hostID"), cwd: value("cwd"), script: value("script"))
      case "terminalStop": remote.terminal.stop()
      case "terminalClose": remote.terminal.close()
      case "browse": try activeWorkspace().browse(value("path").isEmpty ? "." : value("path"))
      case "downloadXdc": try activeWorkspace().open(value("path"), archive: true)
      case "consumeDownload": remote.workspace.consumeDownload()
      case "workspaceOpen":
        try remote.prepareWorkspace(location)
        let console = value("kind") == "console"
        remote.workspace.show(console: console)
        if !console { remote.workspace.browse(value("path").isEmpty ? location.cwd : value("path")) }
      case "workspaceChanges": try remote.prepareWorkspace(location); remote.workspace.showReview(.changes)
      case "workspaceChangesSelect": try activeWorkspace().review.select(Int(value("id")), in: .changes)
      case "workspaceGit": try remote.prepareWorkspace(location); remote.workspace.showReview(.git)
      case "workspaceGitSearch": try activeWorkspace().reviewHistory(query: value("query"))
      case "workspaceGitMore": try activeWorkspace().reviewHistory(query: nil)
      case "workspaceGitCommit": try activeWorkspace().reviewCommit(value("id"))
      case "workspaceGitFile": try activeWorkspace().review.select(Int(value("id")), in: .git)
      case "workspaceGitCloseCommit": try activeWorkspace().review.closeCommit()
      case "workspaceGitWorktree": try activeWorkspace().reviewWorktree(value("path"))
      case "workspaceGitCloseWorktree": try activeWorkspace().review.closeWorktree()
      case "workspaceOpenWorktreeChat", "workspaceCreateWorktreeChat":
        guard let request = UUID(uuidString: value("requestID")) else { return }
        let creating = value("action") == "workspaceCreateWorktreeChat"
        let fork = value("fork") == "true"
        do {
          if creating || fork {
            let destination: RemoteState.WorktreeDestination = creating
              ? .new(name: value("name"), base: value("base")) : .existing(value("path"))
            try remote.prepareWorktreeChat(in: location, destination: destination, fork: fork) { [weak self] failure, created in
                self?.worktreeOpenReceipt = (request, failure, created)
              }
          } else {
            try remote.openWorktreeChat(in: location, path: value("path"), sessionID: value("sessionID"))
            worktreeOpenReceipt = (request, "", false)
          }
        } catch {
          worktreeOpenReceipt = (request, error.localizedDescription, false)
        }
      case "workspaceTodos":
        guard let action = ACPWorkspaceTodoRequest.Action(rawValue: value("todoAction")) else { return }
        if action != .list { _ = try activeWorkspace() }
        try remote.workspaceTodos(in: location,
          request: .init(action, title: command["title"], index: Int(value("index")),
            isDone: Bool(value("done")), revision: command["revision"]),
          requestID: value("requestID"))
      case "workspaceDismiss":
        if remote.workspace.location == location { remote.workspace.hide() }
      case "workspaceClose": remote.workspace.close()
      case "filesMore": try activeWorkspace().more()
      case "filesUp": try activeWorkspace().up()
      case "filesHidden": try activeWorkspace().hidden(value("enabled") == "true")
      case "fileOpen": try activeWorkspace().open(value("path"))
      case "fileSave": try activeWorkspace().save(value("text"))
      case "fileUpload":
        let source = value("path")
        guard let workspace = try? activeWorkspace() else {
          MobileRemoteDisk.remove(source)
          remote.error = "The remote workspace changed. Open the destination folder and choose the file again."
          return
        }
        workspace.upload(source, name: value("name"), destinationDirectory: value("directory"))
      case "fileMkdir": try activeWorkspace().mkdir(value("name"))
      case "consoleRun": try remote.prepareWorkspace(); remote.workspace.execute(value("command"))
      case "consoleStop": remote.workspace.stop()
      case "consoleClear": remote.workspace.clear(history: value("history") == "true")
      case "renameHost": remote.editHost(value("id"), name: value("name"))
      case "pinHost": remote.editHost(value("id"), name: nil, pin: true)
      case "removeHost": remote.editHost(value("id"), name: nil, remove: true)
      case "permission":
        let id = value("id")
        if !id.isEmpty, UUID(uuidString: id) == nil { return }
        remote.answer(value("option").isEmpty ? nil : value("option"), id: UUID(uuidString: id))
      case "remoteOption":
        guard value("hostID").isEmpty || (remote.selectedHostID == value("hostID")
          && remote.conversationID == value("conversationID")) else {
          remote.error = "The selected remote chat changed. Reopen its settings to make changes."
          return
        }
        remote.setOption(value("id"), value: value("value"))
      case "provider":
        providerUpdateID = UUID(uuidString: value("providerUpdateID"))
        try chat.saveProvider(id: value("id"), name: value("name"), baseURL: value("baseURL"),
          apiKey: value("apiKey"), model: value("model"))
        if let providerUpdateID { providerUpdateReceipt = (providerUpdateID, "") }
        if value("discover") == "true" { chat.discoverModels() }
      case "selectProvider":
        providerUpdateID = UUID(uuidString: value("providerUpdateID"))
        try chat.selectProvider(value("id"))
        if let providerUpdateID { providerUpdateReceipt = (providerUpdateID, "") }
      case "removeProvider": try chat.removeProvider(value("id"))
      case "models": chat.discoverModels()
      case "reasoning":
        providerUpdateID = UUID(uuidString: value("providerUpdateID"))
        guard value("chatID") == chat.chat.id.uuidString, value("providerID") == chat.selectedProviderID else {
          throw JSONRPCError.invalidParams("The selected conversation changed. Reopen its settings.")
        }
        try chat.setReasoning(effort: value("effort"), budget: value("budget"))
        if let providerUpdateID { providerUpdateReceipt = (providerUpdateID, "") }
      case "model":
        providerUpdateID = UUID(uuidString: value("providerUpdateID"))
        if let provider = command["providerID"], provider != chat.selectedProviderID {
          throw JSONRPCError.invalidParams("The selected provider changed. Choose a model for the current provider.")
        }
        try chat.chooseModel(value("id"))
        if let providerUpdateID { providerUpdateReceipt = (providerUpdateID, "") }
      case "prompt":
        try chat.savePrompt(id: UUID(uuidString: value("id")),
          name: value("name"), text: value("text"))
      case "selectPrompt": try chat.selectPrompt(value("id"))
      case "new":
        let agentID = UUID(uuidString: value("agentID"))
        guard value("agentID").isEmpty || agentID != nil else { throw PortableChatError.agentUnavailable }
        try chat.newChat(agentID: agentID)
        try folders.assignNew(chat.chat.id.uuidString)
      case "newWebXdcChat":
        guard let id = UUID(uuidString: value("id")) else { throw CocoaError(.coderInvalidValue) }
        guard !remote.busy, !remote.discovering else { throw PortableChatError.busy }
        let profile = PortableAgentProfile(id: MobileWebXDC.builderID, name: "WebXDC builder",
          providerID: chat.selectedProviderID, model: chat.model, promptID: chat.selectedPrompt?.id,
          toolNames: MobileWebXDC.toolNames, mcpServerIDs: [])
        try chat.newChat(id: id, profile: profile)
        remote.disconnect()
        remote.selectedHostID = ""
        remote.conversationID = ""
        try folders.execute(["action": "selectFolder", "id": "all"])
      case "removeWebXdcApp", "selectWebXdcRevision":
        webXdcUpdateID = UUID(uuidString: value("requestID"))
        guard let id = UUID(uuidString: value("id")) else { throw CocoaError(.coderInvalidValue) }
        if value("action") == "removeWebXdcApp" {
          try tools.webxdc.remove(id)
        } else {
          guard let revision = Int(value("revision")) else { throw CocoaError(.coderInvalidValue) }
          try tools.webxdc.selectRevision(revision, appID: id)
        }
        if let webXdcUpdateID { webXdcUpdateReceipt = (webXdcUpdateID, "") }
      case "saveAgentProfile":
        agentSaveID = UUID(uuidString: value("agentSaveID"))
        let id = UUID(uuidString: value("id"))
        let promptID = UUID(uuidString: value("promptID"))
        guard value("id").isEmpty || id != nil else { throw PortableChatError.agentUnavailable }
        guard value("promptID").isEmpty || promptID != nil else { throw PortableChatError.agentPromptUnavailable }
        let tools = try JSONDecoder().decode(Set<String>.self, from: Data(value("tools").utf8))
        let servers = try JSONDecoder().decode(Set<String>.self, from: Data(value("mcpServers").utf8))
        let profile = PortableAgentProfile(id: id ?? UUID(), name: value("name"), providerID: value("providerID"),
          model: value("model"), promptID: promptID, toolNames: tools, mcpServerIDs: servers)
        let creating = id == nil || value("creating") == "true"
        if !creating || !chat.agentProfiles.contains(profile) {
          try chat.saveAgentProfile(profile, creating: creating)
        }
        if let agentSaveID { agentSaveReceipt = (agentSaveID, "") }
      case "removeAgentProfile":
        guard let id = UUID(uuidString: value("id")) else { throw PortableChatError.agentUnavailable }
        try chat.removeAgentProfile(id)
      case "newIncognito":
        try chat.newChat(incognito: true)
        remote.disconnect()
        remote.selectedHostID = ""
        remote.conversationID = ""
      case "closeIncognito":
        guard chat.isIncognito else { return }
        try chat.closeIncognitoChat()
        if !value("hostID").isEmpty { remote.selectHost(value("hostID")) }
      case "open":
        guard let id = UUID(uuidString: value("id")) else { throw CocoaError(.coderInvalidValue) }
        try chat.openChat(id, restoreDraft: value("restoreDraft") == "true")
      case "renameChat":
        guard let id = UUID(uuidString: value("id")) else { throw CocoaError(.coderInvalidValue) }
        try chat.renameChat(id, to: value("title"))
      case "deleteChat":
        guard let id = UUID(uuidString: value("id")) else { throw CocoaError(.coderInvalidValue) }
        let hostID = value("hostID")
        if hostID.isEmpty {
          try chat.deleteChat(id)
          deletedChat = (UUID(), id.uuidString, hostID)
          try folders.forgetChat(id.uuidString)
        } else {
          try remote.organizeChat(id.uuidString, hostID: hostID, action: .delete, title: nil) { [weak self] in
            self?.deletedChat = (UUID(), id.uuidString, hostID)
          }
        }
      case "pinChat":
        guard let id = UUID(uuidString: value("id")), let pinned = Bool(value("pinned")) else {
          throw CocoaError(.coderInvalidValue)
        }
        try chat.setChatPinned(id, pinned: pinned)
      case "archiveChat":
        guard let id = UUID(uuidString: value("id")), let archived = Bool(value("archived")) else {
          throw CocoaError(.coderInvalidValue)
        }
        try chat.setChatArchived(id, archived: archived)
      case "openAlertChat":
        guard let request = UUID(uuidString: value("requestID")),
          let id = UUID(uuidString: value("chatID")) else { return }
        let hostID = value("hostID")
        alertOpenRequest = request
        Task { await openAlertChat(id, hostID: hostID, request: request) }
      case "send":
        requestID = UUID(uuidString: value("requestID"))
        if requestID != nil, chat.chat.id != UUID(uuidString: value("conversationID")) {
          throw JSONRPCError.invalidParams("The selected conversation changed. Send again from the intended chat.")
        }
        guard !chat.isGenerating, !chat.isLoadingModels else { throw PortableChatError.busy }
        guard !chat.model.isEmpty else { throw PortableChatError.missingModel }
        if chat.isIncognito, !value("attachments").isEmpty, value("attachments") != "[]" {
          throw JSONRPCError.invalidParams("Attachments are unavailable in incognito chat.")
        }
        let parts = try importAttachments(value("attachments"))
        chat.draft = value("text")
        if let requestID {
          chat.sendDraft(attachments: parts, messageID: requestID.uuidString) { [weak self] accepted in
            self?.sendReceipt = (requestID, accepted)
          }
        } else {
          chat.sendDraft(attachments: parts)
        }
      case "editMessage": try chat.editMessage(value("id"), text: value("text"))
      case "pinMessage":
        guard chat.chat.id == UUID(uuidString: value("conversationID")), let pinned = Bool(value("pinned")) else {
          throw CocoaError(.coderInvalidValue)
        }
        try chat.setMessagePinned(value("id"), pinned: pinned)
      case "deleteMessage": try chat.deleteMessage(value("id"))
      case "retryMessage": try chat.retryMessage(value("id"))
      case "retryFailedReply":
        guard chat.chat.id == UUID(uuidString: value("conversationID")),
          let id = retryPromptID, id == value("id") else { return }
        try chat.retryMessage(id)
        chat.dismissReplyFailure()
      case "restartMessage": try chat.retryMessage(value("id"), restarting: true)
      case "stop": chat.stop(); tools.cancelApprovals()
      case "dismissError": chat.errorMessage = nil; remote.error = ""; tools.error = ""
      case "cancelAudioTranscription":
        if let token = UUID(uuidString: value("token")) { audioTasks[token]?.cancel() }
      case "cancelRemoteRead":
        if let token = UUID(uuidString: value("token")) { remoteReadTasks[token]?.cancel() }
      case "cancelProviderModels":
        if let token = UUID(uuidString: value("token")) { providerModelTasks[token]?.cancel() }
      default: throw CocoaError(.coderInvalidValue)
      }
    } catch {
      if let providerUpdateID {
        providerUpdateReceipt = (providerUpdateID, error.localizedDescription)
      } else if let agentSaveID {
        agentSaveReceipt = (agentSaveID, error.localizedDescription)
      } else if let webXdcUpdateID {
        webXdcUpdateReceipt = (webXdcUpdateID, error.localizedDescription)
      } else {
        if let requestID { sendReceipt = (requestID, false) }
        if remoteSend { remote.error = error.localizedDescription }
        else { chat.errorMessage = error.localizedDescription }
      }
    }
  }

  private func openAlertChat(_ id: UUID, hostID: String, request: UUID) async {
    if !hostID.isEmpty { await remote.loadBookmarks() }
    guard alertOpenRequest == request else { return }
    var opened = false
    defer { alertOpenReceipt = (request, opened) }
    guard !chat.isGenerating, !remote.busy else { return }
    if !hostID.isEmpty {
      opened = remote.open(id.uuidString, cwd: "", hostID: hostID)
    } else {
      do { try chat.openChat(id) } catch { return }
      guard chat.chat.id == id else { return }
      remote.disconnect()
      remote.selectedHostID = ""
      remote.conversationID = ""
      opened = true
    }
  }

  public func snapshotJSON() -> String {
    snapshotBuilder()()
  }

  public nonisolated static func markdownQuote(_ text: String) -> String {
    MarkdownQuote.quotePreservingLines(text)
  }

  public nonisolated static func expandSavedPrompt(_ text: String, details: String) -> String {
    UserPrompt.message(text: text, arguments: details)
  }

  private func updateSavedPrompts(_ prompts: [UserPrompt]) throws {
    preferences.set(try JSONEncoder().encode(prompts), forKey: Self.savedPromptsKey)
    savedPrompts = prompts
  }

  private var retryPromptID: String? {
    guard !chat.isGenerating, !chat.isLoadingModels, !chat.model.isEmpty,
      let failure = chat.replyFailure, failure.conversationID == chat.chat.id,
      chat.messages.last?.id == failure.promptID, (chat.isIncognito || !tools.ranTools) else { return nil }
    return failure.promptID
  }

  private func snapshotBuilder() -> @Sendable () -> String {
    var agentSnapshot = tools.snapshot
    agentSnapshot["question"] = remote.question.snapshot ?? tools.question.snapshot
    let remote = remote.snapshotBuilder()
    let messages = chat.messages
    let directory = directory
    let error = chat.errorMessage ?? ""
    let errorConversationID = chat.errorConversationID
    let failure = chat.replyFailure
    let snapshot = MobileSnapshotFields(values: [
      "ready": true, "awake": awake.isEnabled,
      "webXdcApps": tools.webxdc.snapshot,
      "webXdcUpdateReceipt": webXdcUpdateReceipt.map { ["id": $0.id.uuidString, "error": $0.error] } as Any? ?? NSNull(),
      "webXdcHelloWorldPrompt": WebXDCStore.helloWorldPrompt,
      "agentProfiles": chat.agentProfiles.map {
        ["id": $0.id.uuidString, "name": $0.name, "providerID": $0.providerID, "model": $0.model,
          "promptID": $0.promptID?.uuidString ?? "", "tools": $0.toolNames.sorted(),
          "mcpServers": $0.mcpServerIDs.sorted()] as [String: Any]
      },
      "agentSaveReceipt": agentSaveReceipt.map { ["id": $0.id.uuidString, "error": $0.error] } as Any? ?? NSNull(),
      "currentAgentName": PortableAgentProfile.owns(chat.chat.primaryAgent) ? chat.chat.primaryAgent.displayName : "",
      "deletedChat": deletedChat.map {
        ["id": $0.id.uuidString, "chatID": $0.chatID, "hostID": $0.hostID]
      } as Any? ?? NSNull(),
      "savedPrompts": savedPrompts.map { ["id": $0.id.uuidString, "name": $0.name, "text": $0.text] },
      "pebble": ["enabled": pebble.enabled, "listening": pebble.listening, "paired": pebble.paired,
        "pairing": pebble.pairing, "code": pebble.pairingCode ?? "", "error": pebble.error,
        "prompts": pebblePrompts.map { ["id": $0.id.uuidString, "name": $0.name, "text": $0.text] }],
      "shells": shells.values.map(\.snapshot),
      "reasoningEffort": chat.chat.primaryAgent.options.reasoningEffort ?? "automatic",
      "reasoningLevels": ReasoningEffort.allCases.map { ["id": $0.rawValue, "name": $0.displayName] },
      "thinkingBudget": chat.chat.primaryAgent.options.thinkingBudget.map(String.init) ?? "",
      "supportsBudget": chat.thinkingBudgetSupport != .unavailable,
      "budgetHint": chat.thinkingBudgetSupport.hint,
      "baseURL": chat.baseURL, "apiKey": chat.apiKey, "model": chat.model,
      "chatID": chat.chat.id.uuidString, "title": chat.chat.displayTitle,
      "incognito": chat.isIncognito,
      "isGenerating": chat.isGenerating, "isLoadingModels": chat.isLoadingModels,
      "activeReplyID": chat.activeReplyID?.uuidString ?? "",
      "privateReplyCompletionID": chat.privateReplyCompletionID?.uuidString ?? "",
      "hasDiscoveredModels": chat.hasDiscoveredModels, "modelDiscoveryError": chat.modelDiscoveryError ?? "",
      "streamedText": chat.streamedText, "streamedReasoning": chat.streamedReasoning,
      "error": errorConversationID == nil ? error : "", "status": chat.status,
      "replyError": failure?.conversationID == chat.chat.id ? failure?.message ?? "" : "",
      "replyRetry": tools.modelRetry?.snapshot as Any? ?? NSNull(),
      "retryPromptID": retryPromptID ?? "",
      "sendReceipt": sendReceipt.map { ["id": $0.id.uuidString, "accepted": $0.accepted] as [String: Any] } as Any? ?? NSNull(),
      "completedReply": chat.completedReply.map {
        ["id": $0.id.uuidString, "chatID": $0.chatID.uuidString, "messageID": $0.messageID]
      } as Any? ?? NSNull(),
      "alertOpenReceipt": alertOpenReceipt.map { ["id": $0.id.uuidString, "opened": $0.opened] as [String: Any] } as Any? ?? NSNull(),
      "worktreeOpenReceipt": worktreeOpenReceipt.map {
        ["id": $0.id.uuidString, "error": $0.error, "created": $0.created] as [String: Any]
      } as Any? ?? NSNull(),
      "selectedPromptID": chat.selectedPromptID,
      "selectedProviderID": chat.selectedProviderID,
      "hasUnavailableProvider": chat.hasUnavailableProvider,
      "providerUpdateReceipt": providerUpdateReceipt.map {
        ["id": $0.id.uuidString, "error": $0.error]
      } as Any? ?? NSNull(),
      "providers": chat.providers.map { ["id": $0.id, "name": $0.displayName ?? $0.id,
        "baseURL": $0.baseURL?.absoluteString ?? "", "apiKey": $0.apiKey ?? "", "model": $0.defaultModel ?? "",
        "kind": $0.kind.rawValue] },
      "organization": folders.snapshot,
      "agent": agentSnapshot,
      "models": chat.models.map { ["id": $0.id] },
      "prompts": chat.prompts.map {
        ["id": $0.id.uuidString, "name": $0.name, "text": $0.text]
      },
      "chats": chat.chats.map {
        ["id": $0.id.uuidString, "title": $0.displayTitle,
          "model": $0.primaryAgent.model, "updatedAt": $0.updatedAt.timeIntervalSince1970,
          "folderID": folders.folder(for: $0.id.uuidString), "pinned": $0.isPinned, "archived": $0.isArchived]
      },
    ])
    return {
      var values = snapshot.values
      values["remote"] = remote()
      values["messages"] = messages.map { message -> [String: Any] in
        let calls = message.toolCalls.map { $0.name + "\n" + $0.arguments.compactJSONString }
        let results = message.toolResults.map(\.text)
        let text = message.content.compactMap { part -> String? in
          if case .text(let value) = part { return value }; return nil
        }.joined(separator: "\n")
        return ["id": message.id, "role": calls.isEmpty && results.isEmpty ? message.role.rawValue : "tool",
          "text": ([text] + calls + results).filter { !$0.isEmpty }.joined(separator: "\n\n"),
          "partialReply": message.isPartialReply, "pinned": message.isPinned,
          "attachments": Self.attachmentSummaries(message, directory: directory)]
      }
      do {
        return String(decoding: try JSONSerialization.data(withJSONObject: values), as: UTF8.self)
      } catch {
        return "{\"ready\":false,\"error\":\"Cannot encode application state\"}"
      }
    }
  }

  private func importAttachments(_ json: String) throws -> [ContentPart] {
    guard !json.isEmpty else { return [] }
    let attachments = try JSONDecoder().decode([[String: String]].self, from: Data(json.utf8))
    guard attachments.count <= 12 else { throw CocoaError(.fileReadTooLarge) }
    let root = directory.appendingPathComponent("incoming").resolvingSymlinksInPath().path + "/"
    return try attachments.map { entry in
      let url = URL(fileURLWithPath: entry["path"] ?? "").resolvingSymlinksInPath()
      guard url.path.hasPrefix(root),
        (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 25_000_000 else {
        throw CocoaError(.fileReadNoPermission)
      }
      let data = try Data(contentsOf: url)
      let name = entry["name"] ?? url.lastPathComponent
      let mime = entry["mime"] ?? "application/octet-stream"
      if mime.hasPrefix("image/") { return .image(.init(source: .data(data), mimeType: mime, name: name)) }
      return try DocumentAttachmentImporter.attachment(data: data, filename: name, mimeType: mime).content
    }
  }

  nonisolated private static func attachmentSummaries(_ message: AgentMessage, directory: URL) -> [[String: String]] {
    message.content.enumerated().compactMap { index, part in
      switch part {
      case .file(let file): return ["name": file.name, "mime": file.mimeType, "path": ""]
      case .image(let image):
        let root = directory.appendingPathComponent("previews")
        let safeID = String(Data(message.id.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_").prefix(80))
        let file = root.appendingPathComponent("\(safeID)-\(index).image")
        if !FileManager.default.fileExists(atPath: file.path), case .data(let data) = image.source {
          do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); try data.write(to: file, options: .atomic) }
          catch { return ["name": image.name ?? "Photo", "mime": image.mimeType, "path": ""] }
        }
        return ["name": image.name ?? "Photo", "mime": image.mimeType, "path": file.path]
      default: return nil
      }
    }
  }
}

/// Snapshot builders capture only immutable JSON primitives and value collections.
/// The erased JSON dictionary is read on a worker and never mutated across executors.
struct MobileSnapshotFields: @unchecked Sendable {
  let values: [String: Any]
}

private actor WebReplyText {
  private var value = ""
  func append(_ text: String) -> String { value += text; return value }
}

@MainActor private final class WebReplyEmitter {
  let reply: (String) -> Void
  init(_ reply: @escaping (String) -> Void) { self.reply = reply }
  func send(_ object: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: object) {
      reply(String(decoding: data, as: UTF8.self))
    }
  }
  func text(id: String, value: String) { send(["id": id, "event": "text", "text": value]) }
}
