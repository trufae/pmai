import Foundation
import MaiACP
import MaiChat
import MaiCore
import MaiMCP
import MaiStandardTools
import Observation

@MainActor @Observable final class MobileQuestion {
  private var pending: (String, UserQuestion, CheckedContinuation<UserQuestion.Answer, Error>)?

  func ask(_ question: UserQuestion) async throws -> UserQuestion.Answer {
    let id = UUID().uuidString
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { reply in
        guard pending == nil, !Task.isCancelled else { reply.resume(throwing: CancellationError()); return }
        pending = (id, question, reply)
      }
    } onCancel: { Task { @MainActor in if self.pending?.0 == id { self.cancel() } } }
  }

  func cancel() {
    pending?.2.resume(throwing: CancellationError())
    pending = nil
  }

  func answer(_ id: String, _ choice: String, _ text: String) throws {
    guard let (key, question, reply) = pending, key == id else { return }
    let answer: UserQuestion.Answer = choice == "skip" ? .skipped :
      try question.parse(choice == "text" ? "=" + text : text)
    pending = nil
    reply.resume(returning: answer)
  }

  var snapshot: [String: Any]? {
    guard let (id, question, _) = pending else { return nil }
    return ["id": id, "title": question.title ?? "", "question": question.question,
      "type": question.type.rawValue, "recommended": question.recommended ?? -1,
      "options": question.choices.map { ["label": $0.label, "description": $0.description ?? ""] }]
  }
}

private struct MobileMCP: Codable {
  var id: String
  var name: String
  var url: URL
  var token: String
  var enabled = true
}
private struct MobileAgentSettings: Codable {
  var enabled = false
  var askUser: Bool?
  var disabledTools: Set<String> = []
  var disabledGroups: Set<String>?
  var remindersWriteEnabled: Bool?
  var servers: [MobileMCP] = []
}
private struct ToolActivity {
  var id: String
  var name: String
  var text: String
  var state: String
}

struct MobileModelRetry {
  let attempt: Int
  let limit: Int
  let delaySeconds: Double
  let error: String

  var snapshot: [String: Any] {
    ["attempt": attempt, "limit": limit, "delaySeconds": delaySeconds, "error": error]
  }

  static func decode(_ value: JSONValue?) -> Self? {
    guard let fields = value?.objectValue, let attempt = fields["attempt"]?.intValue, attempt > 0,
      let limit = fields["limit"]?.intValue, limit >= attempt,
      let delay = fields["delaySeconds"]?.numberValue, delay.isFinite, delay >= 0,
      let error = fields["error"]?.stringValue, !error.isEmpty else { return nil }
    return Self(attempt: attempt, limit: limit, delaySeconds: delay, error: error)
  }
}

@MainActor @Observable final class MobileTools: ApprovalHandler {
  private let directory: URL
  let webxdc: MobileWebXDC
  private var settings: MobileAgentSettings
  private var definitions: [ToolDefinition] = []
  private var groups: [ToolGroupDefinition] = []
  private var activity: [ToolActivity] = []
  var ranTools: Bool { !activity.isEmpty }
  private(set) var modelRetry: MobileModelRetry?
  let question = MobileQuestion()
  private var questionGroup: ToolGroupDefinition {
    .init(id: "interaction", displayName: "Interaction", toolNames: [AskUserTool.name])
  }
  private var approvals: [ApprovalRequest] = []
  @ObservationIgnored private var replies: [String: CheckedContinuation<ApprovalDecision, Never>] = [:]
  private var skills: AgentSkillCatalog
  var error = ""
  var loading = false
  private var reminderStore: ReminderStore { ReminderStore(directory: directory) }
  private var toolFactory: MaiStandardToolFactory { MaiStandardToolFactory(reminders: reminderStore) }
  private var skillsRoot: URL { directory.appendingPathComponent("skills") }
  private var settingsFile: URL { directory.appendingPathComponent("agent.json") }

  init(directory: URL) throws {
    self.directory = directory
    webxdc = MobileWebXDC(directory: directory)
    let file = directory.appendingPathComponent("agent.json")
    settings = FileManager.default.fileExists(atPath: file.path)
      ? try JSONDecoder().decode(MobileAgentSettings.self, from: Data(contentsOf: file)) : .init()
    skills = AgentSkillCatalog.load(directories: [directory.appendingPathComponent("skills")])
  }

  func loadCatalog() async {
    loading = true
    defer { loading = false }
    do {
      definitions = try await standardTools().map(\.definition)
      groups = try await toolFactory.toolGroups(context: toolContext) + [questionGroup]
    }
    catch { self.error = error.localizedDescription }
  }

  private func standardTools() async throws -> [any AgentTool] {
    let workspace = directory.appendingPathComponent("workspace")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    let tools = try await toolFactory.makeTools(context: toolContext)
    // Mobile hosts have no bundled pmai executable or desktop process environment.
    return [AskUserTool { [question] item, _ in try await question.ask(item) }] + tools.filter { !$0.definition.name.hasPrefix("run") && !$0.definition.name.hasPrefix("pmai") }
  }

  private var toolContext: PluginFactoryContext {
    PluginFactoryContext(id: "mobile", options: [
      "filesRoot": .string(directory.appendingPathComponent("workspace").path),
      ReminderTools.writeOption: .bool(settings.remindersWriteEnabled ?? true),
    ])
  }

  func run(_ request: ProviderRequest, agent: AgentDefinition, provider: any ChatProvider,
    emit: @escaping ProviderEventHandler) async throws -> [AgentMessage] {
    activity = []
    defer { clearModelRetry() }
    let hasProfile = PortableAgentProfile.owns(agent)
    let buildsWebXDC = PortableAgentProfile.id(of: agent) == MobileWebXDC.builderID
    guard buildsWebXDC || (settings.enabled && (!hasProfile || !agent.toolNames.isEmpty || !agent.toolGroupNames.isEmpty)) else {
      let response = try await provider.complete(request, emit: emit)
      return request.messages + [response.message]
    }
    let runtime = AgentRuntime(approvalHandler: self)
    try await runtime.register(provider)
    let policy = AgentToolPolicy(automatic: false,
      groups: Dictionary(uniqueKeysWithValues: (settings.disabledGroups ?? []).map { ($0, .disabled) }),
      tools: Dictionary(uniqueKeysWithValues: settings.disabledTools.map { ($0, .disabled) }))
    func allowed(_ name: String) -> Bool {
      policy.mode(for: name, in: groups, enabled: true, useToolProxy: false) != .disabled
    }
    func selected(_ name: String) -> Bool { !hasProfile || agent.toolNames.contains(name) }
    if buildsWebXDC {
      try await runtime.register(tools: webxdc.authoringTools())
    } else {
      let standard = try await standardTools()
      definitions = standard.map(\.definition)
      groups = try await toolFactory.toolGroups(context: toolContext) + [questionGroup]
      let enabled = standard.filter {
        let name = $0.definition.name
        return (name != AskUserTool.name || settings.askUser == true) && allowed(name) && selected(name)
      }
      try await runtime.register(tools: enabled)
      let catalog = skills
      let skillTools = MaiSkillTools.makeTools(catalog: { catalog })
        .filter { allowed($0.definition.name) && selected($0.definition.name) }
      try await runtime.register(tools: skillTools)
    }
    var clients: [MCPClient] = []
    do {
      for server in settings.servers
        where !buildsWebXDC && server.enabled && (!hasProfile || agent.toolGroupNames.contains("mcp/" + server.id))
      {
        let client = MCPClient(configuration: .init(id: server.id, displayName: server.name, url: server.url,
          headers: server.token.isEmpty ? [:] : ["Authorization": "Bearer \(server.token)"], defaultApproval: .confirm))
        clients.append(client)
        _ = try await runtime.register(mcp: client)
      }
      let available = await runtime.availableTools()
      let tools = Set(available.map(\.name).filter { buildsWebXDC || allowed($0) })
      let scope = AgentExecutionScope(sessionID: request.sessionID ?? UUID().uuidString,
        workingDirectory: directory.appendingPathComponent("workspace"))
      let result = try await AgentExecutionScope.$current.withValue(scope) {
        try await runtime.run(AgentRequest(provider: provider.descriptor.id,
        model: request.model, messages: request.messages, toolNames: tools, options: request.options,
        sessionID: request.sessionID)) { [weak self] event in
          switch event {
          case .provider(_, let value):
            await self?.clearModelRetry()
            await emit(value)
          default: await self?.receive(event)
          }
        }
      }
      for client in clients { await client.close() }
      return result.transcript
    } catch {
      for client in clients { await client.close() }
      cancelApprovals()
      throw error
    }
  }

  // ApprovalHandler is actor-safe; Kotlin only receives immutable request data.
  nonisolated func toolApprovalMode() async -> ToolApprovalMode? { .ask }
  func decide(_ request: ApprovalRequest) async throws -> ApprovalDecision {
    try Task.checkCancellation()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled { continuation.resume(returning: .cancelRun); return }
        approvals.append(request)
        replies[request.call.id] = continuation
      }
    } onCancel: { Task { @MainActor [weak self] in self?.answer(request.call.id, choice: "cancel") } }
  }
  func answer(_ id: String, choice: String) {
    let request = approvals.first { $0.call.id == id }
    approvals.removeAll { $0.call.id == id }
    let reply = replies.removeValue(forKey: id)
    if choice == "approve", let request { reply?.resume(returning: .approve(arguments: request.call.arguments)) }
    else if choice == "cancel" { reply?.resume(returning: .cancelRun) }
    else { reply?.resume(returning: .deny(reason: "Denied by the user")) }
  }
  func cancelApprovals() { for id in Array(replies.keys) { answer(id, choice: "cancel") } }

  private func receive(_ event: AgentEvent) {
    switch event {
    case .retrying(_, let attempt, let limit, let delaySeconds, let error):
      modelRetry = MobileModelRetry(attempt: attempt, limit: limit, delaySeconds: delaySeconds, error: error)
    case .modelStarted:
      clearModelRetry()
    case .toolStarted(_, let call):
      activity.append(.init(id: call.id, name: call.name, text: call.arguments.compactJSONString, state: "Running"))
      if activity.count > 30 { activity.removeFirst() }
    case .toolFinished(_, let result):
      if let i = activity.firstIndex(where: { $0.id == result.callID }) {
        activity[i].state = result.isError ? "Failed" : "Done"
        activity[i].text = String(result.text.prefix(16000))
      }
    default: break
    }
  }

  private func clearModelRetry() {
    if modelRetry != nil { modelRetry = nil }
  }

  func configure(_ command: [String: String]) throws {
    let action = command["action"] ?? ""
    switch action {
    case "toolsEnabled": settings.enabled = command["enabled"] == "true"
    case "remindersWriteEnabled": settings.remindersWriteEnabled = command["enabled"] == "true"
    case "toolEnabled":
      if command["name"] == AskUserTool.name { settings.askUser = command["enabled"] == "true" }
      if command["enabled"] == "true" { settings.disabledTools.remove(command["name"] ?? "") }
      else { settings.disabledTools.insert(command["name"] ?? "") }
    case "groupEnabled":
      var disabled = settings.disabledGroups ?? []
      if command["enabled"] == "true" { disabled.remove(command["id"] ?? "") }
      else { disabled.insert(command["id"] ?? "") }
      settings.disabledGroups = disabled
    case "saveMcp":
      guard let url = URL(string: command["url"] ?? ""), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
        url.host != nil, url.user == nil, url.password == nil else { throw PortableAgentError.invalidServer }
      let id = command["id"].flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString.lowercased()
      let old = settings.servers.first { $0.id == id }
      let server = MobileMCP(id: id, name: command["name"] ?? "MCP", url: url,
        token: command["token"].flatMap { $0.isEmpty ? nil : $0 } ?? old?.token ?? "")
      settings.servers.removeAll { $0.id == id }; settings.servers.append(server)
    case "mcpEnabled":
      if let i = settings.servers.firstIndex(where: { $0.id == command["id"] }) { settings.servers[i].enabled = command["enabled"] == "true" }
    case "removeMcp": settings.servers.removeAll { $0.id == command["id"] }
    case "saveSkill":
      let name = command["name"] ?? ""
      if let existing = skills.skill(named: name) {
        _ = try AgentSkillManager.saveDocument(AgentSkillManager.document(name: name,
          description: command["description"] ?? "", prompt: command["body"] ?? ""), for: existing)
      } else {
        _ = try AgentSkillManager.create(name: name, description: command["description"] ?? "",
          prompt: command["body"] ?? "", in: skillsRoot)
      }
      skills = AgentSkillCatalog.load(directories: [skillsRoot])
    case "removeSkill":
      if let skill = skills.skill(named: command["name"] ?? "") { try AgentSkillManager.remove(skill) }
      skills = AgentSkillCatalog.load(directories: [skillsRoot])
    default: throw CocoaError(.coderInvalidValue)
    }
    try ACPStateFiles.write(settings, to: settingsFile)
  }

  func manageReminder(_ command: [String: String]) async {
    do {
      if command["action"] == "remindersAlerts" {
        try await reminderStore.setNotificationsEnabled(command["enabled"] == "true")
      } else if let op = ReminderTools.Operation(rawValue: command["action"] ?? "") {
        var arguments = command.mapValues(JSONValue.string)
        for key in ["completed", "clear_due"] {
          if let value = command[key] { arguments[key] = .bool(value == "true") }
        }
        _ = try await ReminderTools.execute(op, arguments: arguments, backend: reminderStore)
      }
      error = ""
    } catch { self.error = error.localizedDescription }
  }

  var snapshot: [String: Any] {
    ["enabled": settings.enabled, "loading": loading, "error": error,
      "remindersWriteEnabled": settings.remindersWriteEnabled ?? true,
      "tools": definitions.map { ["name": $0.name, "description": $0.description,
        "enabled": $0.name == AskUserTool.name ? settings.askUser == true : !settings.disabledTools.contains($0.name)] as [String: Any] },
      "groups": groups.compactMap { group -> [String: Any]? in
        let names = group.toolNames.intersection(Set(definitions.map(\.name))).sorted()
        guard !names.isEmpty else { return nil }
        return ["id": group.catalogID, "name": group.displayName, "description": group.description,
          "enabled": !(settings.disabledGroups ?? []).contains(group.catalogID), "tools": names]
      },
      "servers": settings.servers.map { ["id": $0.id, "name": $0.name,
        "url": $0.url.absoluteString, "enabled": $0.enabled, "hasToken": !$0.token.isEmpty] as [String: Any] },
      "skills": skills.skills.map { ["name": $0.name, "description": $0.description,
        "body": $0.body, "toolName": $0.toolName, "enabled": !settings.disabledTools.contains($0.toolName)] as [String: Any] },
      "activity": activity.map { ["id": $0.id, "name": $0.name, "text": $0.text, "state": $0.state] },
      "approvals": approvals.map { ["id": $0.call.id, "name": $0.tool.name, "description": $0.tool.description,
        "arguments": $0.call.arguments.compactJSONString] },
    ]
  }
}

private enum PortableAgentError: LocalizedError {
  case invalidServer
  var errorDescription: String? { "Enter an HTTP or HTTPS MCP endpoint without embedded credentials." }
}
