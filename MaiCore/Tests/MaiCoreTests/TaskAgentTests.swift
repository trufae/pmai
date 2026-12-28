import Foundation
import Testing

@testable import MaiCore

@Test("Task assignments persist, preserve model IDs, and clear when an agent is removed")
func taskAgentConfiguration() throws {
  let main = AgentDefinition(id: "main", instructions: "main", provider: "remote", model: "large")
  var configuration = MaiConfiguration(
    defaultAgent: "main",
    providers: [
      ConfiguredProvider(id: "remote", kind: .hello),
      ConfiguredProvider(id: "local", kind: .hello),
    ], agents: [main])
  try configuration.assignTask(.compact, selector: "local::org/small:latest", current: main)
  let compact = try #require(
    configuration.agents.first { $0.id == configuration.taskAgents.compact })
  #expect(compact.provider == "local")
  #expect(compact.model == "org/small:latest")
  #expect(compact.toolNames.isEmpty)
  #expect(compact.systemPrompt == "compact")
  #expect(configuration.prompts?.system["compact"] == AgentTask.compact.instructions)
  try configuration.assignTask(.tool, selector: compact.id, current: main)
  try configuration.assignTask(.btw, selector: compact.id, current: main)
  let decoded = try JSONDecoder().decode(MaiConfiguration.self, from: configuration.encoded())
  #expect(decoded == configuration)
  try decoded.validate()
  configuration.removeAgent(compact.id)
  #expect(configuration.taskAgents == TaskAgentAssignments())
  try configuration.validate()
  try configuration.assignTask(.tool, selector: "small:7b", current: main)
  #expect(configuration.agents.last?.model == "small:7b")
  #expect(configuration.agents.last?.systemPrompt == "tool")
  try configuration.assignTask(.tool, selector: nil, current: main)
  #expect(configuration.taskAgents.tool == nil)
  #expect(throws: MaiConfigurationError.unknownProvider("missing")) {
    try configuration.assignTask(.compact, selector: "missing::small", current: main)
  }
}

@Test("Generated task prompt names migrate without losing custom text or changing agent IDs")
func taskPromptNamesMigrate() throws {
  var configuration = MaiConfiguration(
    taskAgents: .init(compact: "task-compact", tool: "task-tool"),
    providers: [ConfiguredProvider(id: "hello", kind: .hello)],
    agents: [
      AgentDefinition(
        id: "task-compact", instructions: "stale", systemPrompt: "task-compact", provider: "hello",
        model: "small"),
      AgentDefinition(
        id: "task-tool", instructions: "Custom tool instructions", provider: "hello", model: "tools"
      ),
    ],
    prompts: ConfiguredPrompts(system: ["task-compact": "Custom compact instructions"]))
  let migrated = configuration.associateSystemPrompts()
  #expect(migrated)
  #expect(configuration.agents.map(\.systemPrompt) == ["compact", "tool"])
  #expect(
    configuration.taskAgents == TaskAgentAssignments(compact: "task-compact", tool: "task-tool"))
  #expect(
    configuration.prompts?.system == [
      "compact": "Custom compact instructions", "tool": "Custom tool instructions",
    ])
  #expect(configuration.agents[0].instructions == "Custom compact instructions")
  let migratedAgain = configuration.associateSystemPrompts()
  #expect(!migratedAgain)
  try configuration.validate()
}

@Test("Task prompt migration preserves other prompts and explicit associations")
func taskPromptNameCollisions() {
  var configuration = MaiConfiguration(
    taskAgents: .init(compact: "task-compact", tool: "task-tool"),
    agents: [
      AgentDefinition(
        id: "task-compact", instructions: "Generated", provider: "hello", model: "small"),
      AgentDefinition(
        id: "task-tool", instructions: "Explicit", systemPrompt: "chosen", provider: "hello",
        model: "tools"),
      AgentDefinition(
        id: "other", instructions: "Shared", systemPrompt: "task-compact", provider: "hello",
        model: "large"),
    ],
    prompts: ConfiguredPrompts(system: ["compact": "Unrelated", "task-compact": "Shared"]))
  configuration.associateSystemPrompts()
  #expect(configuration.agents.map(\.systemPrompt) == ["compact-2", "chosen", "task-compact"])
  #expect(configuration.prompts?.system["compact"] == "Unrelated")
  #expect(configuration.prompts?.system["compact-2"] == "Shared")
  #expect(configuration.prompts?.system["task-compact"] == "Shared")
  let migratedAgain = configuration.associateSystemPrompts()
  #expect(!migratedAgain)
}

@Test("Model shorthand never rewrites an unrelated agent with a generated name")
func taskAgentShorthandCollision() throws {
  let main = AgentDefinition(
    id: "task-tool", instructions: "primary", provider: "local", model: "large")
  var configuration = MaiConfiguration(
    defaultAgent: main.id,
    providers: [ConfiguredProvider(id: "local", kind: .hello)], agents: [main])
  try configuration.assignTask(.tool, selector: "small", current: main)
  #expect(configuration.agents.first == main)
  #expect(configuration.taskAgents.tool == "task-tool-2")
  try configuration.assignTask(.tool, selector: "smaller", current: main)
  #expect(configuration.agents.count == 2)
  #expect(configuration.agents.last?.model == "smaller")
}

@Test("Task agent references are validated; older configurations inherit the current agent")
func taskAgentValidation() throws {
  let legacy = try JSONDecoder().decode(MaiConfiguration.self, from: Data("{}".utf8))
  #expect(legacy.taskAgents == TaskAgentAssignments())
  let older = try JSONDecoder().decode(
    TaskAgentAssignments.self, from: Data(#"{"compact":"summary"}"#.utf8))
  #expect(older.btw == nil)
  var configuration = legacy
  configuration.taskAgents.tool = "missing"
  #expect(throws: MaiConfigurationError.unknownAgent("missing")) { try configuration.validate() }
  configuration.providers = [ConfiguredProvider(id: "local", kind: .hello)]
  configuration.agents = [
    AgentDefinition(id: "missing", isEnabled: false, instructions: "", provider: "local", model: "")
  ]
  #expect(throws: MaiConfigurationError.disabledTaskAgent("missing")) {
    try configuration.validate()
  }
}

@Test("BTW borrows inference settings while retaining the chat's tools, context, and limits")
func taskAgentBTWRequest() async throws {
  let runtime = AgentRuntime()
  try await runtime.register(
    agent: AgentDefinition(
      id: "side", instructions: "Answer briefly.", provider: "other", model: "small",
      toolNames: ["forbidden"], options: GenerationOptions(reasoningEffort: "low"),
      toolCallingStrategy: .json))
  await runtime.configureTaskAgents(.init(btw: "side"))
  let original = AgentRequest(
    agentID: "main", provider: "primary", model: "large",
    messages: [.system("Main instructions"), .user("Side question")],
    toolNames: ["echo"], toolGroupNames: ["files"], subagentNames: ["helper"],
    options: GenerationOptions(reasoningEffort: "high"), sessionID: "same-session")
  let request = try await runtime.taskRequest(.btw, from: original)
  #expect(request.provider == "other")
  #expect(request.model == "small")
  #expect(request.options.reasoningEffort == "low")
  #expect(request.toolCallingStrategy == .json)
  #expect(request.messages.map(\.role) == [.system, .system, .user])
  #expect(request.messages.map(\.text) == ["Main instructions", "Answer briefly.", "Side question"])
  #expect(request.toolNames == original.toolNames)
  #expect(request.toolGroupNames == original.toolGroupNames)
  #expect(request.subagentNames == original.subagentNames)
  #expect(request.toolPolicy == original.toolPolicy)
  #expect(request.limits == original.limits)
  #expect(request.agentID == original.agentID)
  #expect(request.sessionID == original.sessionID)
  await runtime.configureTaskAgents(.init())
  let fallback = try await runtime.taskRequest(.btw, from: original)
  #expect(fallback.provider == original.provider)
  #expect(fallback.model == original.model)
  #expect(fallback.messages == original.messages)
  #expect(fallback.options == original.options)
}

@Test(
  "Tool decisions use a specialist then the primary writes the final answer",
  arguments: [false, true])
func taskAgentToolRouting(textProtocol: Bool) async throws {
  let toolCall = ToolCall(id: "c1", name: "echo", arguments: .object(["text": .string("evidence")]))
  let action: ContentPart =
    textProtocol
    ? .text(#"{"tool":"echo","arguments":{"text":"evidence"}}"#)
    : .toolCall(toolCall)
  let first = ProviderResponse(message: AgentMessage(
    role: .assistant, content: [.reasoning("Checking the evidence"), action]))
  let primary = TaskFixtureProvider(
    id: "primary", responses: [.init(message: .assistant("final answer"))])
  let specialist = TaskFixtureProvider(
    id: "local", responses: [first, .init(message: .assistant("private draft"))])
  let runtime = AgentRuntime()
  try await runtime.register(primary)
  try await runtime.register(specialist)
  try await runtime.register(tool: taskEchoTool())
  try await runtime.register(
    agent: AgentDefinition(
      id: "fast", instructions: "specialist instructions", provider: "local", model: "small",
      toolNames: ["forbidden"], options: GenerationOptions(reasoningEffort: "low"),
      toolCallingStrategy: textProtocol ? .json : .native))
  await runtime.configureTaskAgents(.init(tool: "fast"))
  let events = TaskFixtureEvents()
  let result = try await runtime.run(
    AgentRequest(
      provider: "primary", model: "large",
      messages: [.system("primary instructions"), .user("look it up")],
      toolNames: ["echo"], options: GenerationOptions(reasoningEffort: "high"), retry: .none,
      sessionID: "same-session")
  ) { event in await events.append(event) }
  #expect(result.response.text == "final answer")
  #expect(result.toolCalls == 1)
  #expect(result.modelTurns == 3)
  let localRequests = await specialist.requests
  #expect(localRequests.count == 2)
  #expect(localRequests.allSatisfy { $0.model == "small" && $0.options.reasoningEffort == "low" })
  #expect(localRequests.allSatisfy { $0.sessionID == "same-session" })
  #expect(!localRequests[0].tools.contains { $0.name == "forbidden" })
  #expect(localRequests[0].messages.contains { $0.text.contains("specialist instructions") })
  let mainRequest = try #require(await primary.requests.first)
  #expect(mainRequest.model == "large")
  #expect(mainRequest.options.reasoningEffort == "high")
  #expect(mainRequest.tools.map(\.name) == ["echo"])
  #expect(mainRequest.toolChoice == .automatic)
  #expect(mainRequest.messages.flatMap(\.toolResults).contains { $0.text.contains("evidence") })
  #expect(!mainRequest.messages.contains { $0.text.contains("private draft") })
  #expect(await events.reasoning == "Checking the evidence")
  #expect(await events.text == "final answer")
}

@Test("Automatic compaction uses the assigned provider, model, prompt and effort")
func taskAgentAutomaticCompaction() async throws {
  let primary = TaskFixtureProvider(
    id: "primary", responses: [.init(message: .assistant("answer"))])
  let compact = TaskFixtureProvider(id: "local", responses: [.init(message: .assistant("summary"))])
  let runtime = AgentRuntime()
  try await runtime.register(primary)
  try await runtime.register(compact)
  try await runtime.register(
    agent: AgentDefinition(
      id: "summarizer", instructions: "keep all paths", provider: "local", model: "tiny",
      options: GenerationOptions(reasoningEffort: "disabled")))
  await runtime.configureTaskAgents(.init(compact: "summarizer"))
  let result = try await runtime.run(
    AgentRequest(
      provider: "primary", model: "large",
      messages: [
        .user(String(repeating: "old context ", count: 100)), .assistant("old answer"),
        .user("continue"),
      ],
      retry: .none, autocompact: .init(tokens: 1), sessionID: "chat-session"))
  #expect(result.response.text == "answer")
  let request = try #require(await compact.requests.first)
  #expect(request.model == "tiny")
  #expect(request.tools.isEmpty)
  #expect(request.options.reasoningEffort == "disabled")
  #expect(request.messages.contains { $0.text.contains("keep all paths") })
  #expect(request.sessionID == "chat-session")
  #expect(result.transcript.contains { $0.text.contains("summary") })
}

@Test("Compaction requests clear permissions and do not mutate the main profile")
func taskAgentManualCompaction() async throws {
  let runtime = AgentRuntime()
  try await runtime.register(TaskFixtureProvider(id: "local", responses: []))
  try await runtime.register(
    agent: AgentDefinition(id: "compact", instructions: "", provider: "local", model: "tiny"))
  await runtime.configureTaskAgents(.init(compact: "compact"))
  let original = AgentRequest(
    provider: "primary", model: "large", messages: [.user("summarize")],
    toolNames: ["echo"], toolGroupNames: ["files"], subagentNames: ["worker"],
    options: .init(reasoningEffort: "xhigh"), autocompact: .init(tokens: 1))
  let request = try await runtime.taskRequest(.compact, from: original)
  #expect(request.provider == "local")
  #expect(request.toolNames.isEmpty && request.subagentNames.isEmpty)
  #expect(request.toolGroupNames == [])
  #expect(request.options.reasoningEffort == "disabled")
  #expect(!request.autocompact.isEnabled)
  #expect(original.model == "large")
  #expect(original.options.reasoningEffort == "xhigh")
  try await runtime.register(
    agent: AgentDefinition(
      id: "compact", instructions: "", provider: "local", model: "tiny",
      options: .init(reasoningEffort: "high")), replacingExisting: true)
  let explicit = try await runtime.taskRequest(.compact, from: original)
  #expect(explicit.options.reasoningEffort == "high")
  await runtime.configureTaskAgents(.init())
  let fallback = try await runtime.taskRequest(.compact, from: original)
  #expect(fallback.provider == original.provider && fallback.model == original.model)
  #expect(fallback.options.reasoningEffort == "disabled")
}

@Test("Tool selection inherits unset effort and preserves explicit task controls",
  arguments: [nil, "low", "automatic"] as [String?])
func taskAgentToolEffort(level: String?) async throws {
  let runtime = AgentRuntime()
  let configured = GenerationOptions(
    maxOutputTokens: 1234, reasoningEffort: level, additional: ["seed": .integer(7)])
  try await runtime.register(agent: AgentDefinition(
    id: "selector", provider: "other", model: "small", options: configured))
  await runtime.configureTaskAgents(.init(tool: "selector"))
  var original = AgentRequest(
    provider: "primary", model: "large", messages: [.user("Explain the function")],
    options: .init(reasoningEffort: "high", reasoningGuidance: "Check relevant assumptions."))
  let first = try await runtime.taskRequest(.tool, from: original)
  #expect(first.options.reasoningEffort == (level ?? "high"))
  #expect(first.options.reasoningGuidance == (level == nil ? original.options.reasoningGuidance : nil))
  #expect(first.options.maxOutputTokens == 1234)
  #expect(first.options.additional == configured.additional)
  original.options.reasoningEffort = "disabled"
  let changed = try await runtime.taskRequest(.tool, from: original)
  #expect(changed.options.reasoningEffort == (level ?? "disabled"))
  #expect(await runtime.availableAgents().first { $0.id == "selector" }?.options == configured)
}

@Test("A primary without native tools can continue after a native specialist")
func taskAgentPrimaryNeedsNoNativeTools() async throws {
  let primary = TaskFixtureProvider(
    id: "primary",
    responses: [
      .init(message: .assistant("{\"tool\":\"echo\",\"arguments\":{\"text\":\"evidence\"}}")),
      .init(message: .assistant("answer")),
    ], nativeTools: false)
  let specialist = TaskFixtureProvider(
    id: "local", responses: [.init(message: .assistant("ready"))])
  let runtime = AgentRuntime()
  try await runtime.register(primary)
  try await runtime.register(specialist)
  try await runtime.register(tool: taskEchoTool())
  try await runtime.register(
    agent: AgentDefinition(
      id: "fast", instructions: "decide", provider: "local", model: "small",
      toolCallingStrategy: .native))
  await runtime.configureTaskAgents(.init(tool: "fast"))
  let result = try await runtime.run(
    AgentRequest(
      provider: "primary", model: "large", messages: [.user("answer")], toolNames: ["echo"],
      toolCallingStrategy: .native, retry: .none))
  #expect(result.response.text == "answer")
  #expect(result.toolCalls == 1)
  let requests = await primary.requests
  try #require(requests.count == 2)
  #expect(requests.allSatisfy { $0.tools.isEmpty && $0.toolChoice == .none })
  #expect(requests[0].messages.contains { $0.text.contains("echo") })
  #expect(requests[1].messages.flatMap(\.toolResults).map(\.text) == ["evidence"])
  #expect(await specialist.requests.count == 1)
}

@Test(
  "The primary receives schemas and finishes tool work without returning to the specialist",
  arguments: [false, true])
func taskAgentPrimaryContinuesWork(textProtocol: Bool) async throws {
  let calls = ["first evidence", "second evidence"].enumerated().map { index, text in
    ToolCall(id: "c\(index)", name: "echo", arguments: .object(["text": .string(text)]))
  }
  let responses = calls.map { call in
    textProtocol
      ? ProviderResponse(
        message: .assistant(
          "{\"tool\":\"echo\",\"arguments\":\(call.arguments.compactJSONString)}"))
      : ProviderResponse(message: AgentMessage(role: .assistant, content: [.toolCall(call)]))
  }
  let primary = TaskFixtureProvider(
    id: "primary", responses: responses + [.init(message: .assistant("final answer"))])
  let specialist = TaskFixtureProvider(
    id: "local", responses: [.init(message: .assistant("ready"))])
  let runtime = AgentRuntime()
  try await runtime.register(primary)
  try await runtime.register(specialist)
  try await runtime.register(tool: taskEchoTool())
  try await runtime.register(
    agent: AgentDefinition(
      id: "fast", instructions: "select tools", provider: "local", model: "small",
      toolNames: ["forbidden"]))
  await runtime.configureTaskAgents(.init(tool: "fast"))
  let result = try await runtime.run(
    AgentRequest(
      provider: "primary", model: "large", messages: [.user("look it up")], toolNames: ["echo"],
      limits: AgentRunLimits(maxModelTurns: 4, maxToolCalls: 3),
      toolCallingStrategy: textProtocol ? .json : .native, retry: .none, sessionID: "same-session"))
  #expect(result.response.text == "final answer")
  #expect(result.modelTurns == 4)
  #expect(result.toolCalls == 2)
  #expect(await specialist.requests.count == 1)
  let requests = await primary.requests
  try #require(requests.count == 3)
  #expect(requests.allSatisfy { $0.model == "large" && $0.sessionID == "same-session" })
  if textProtocol {
    #expect(requests.allSatisfy { $0.tools.isEmpty && $0.toolChoice == .none })
    #expect(requests.allSatisfy { $0.messages.contains { $0.text.contains("echo") } })
  } else {
    #expect(requests.allSatisfy { $0.tools.map(\.name) == ["echo"] && $0.toolChoice == .automatic })
  }
  let results = result.transcript.flatMap(\.toolResults)
  #expect(results.allSatisfy { !$0.isError })
  #expect(results.map(\.text) == ["first evidence", "second evidence"])
  #expect(requests[2].messages.flatMap(\.toolResults) == results)
}

@Test("Primary tool work after a handoff retains validation, approvals and tool permissions")
func taskAgentPrimaryToolValidation() async throws {
  let unavailable = ToolCall(id: "unavailable", name: "forbidden", arguments: .object([:]))
  let invalid = ToolCall(id: "invalid", name: "echo", arguments: .object(["text": .array([])]))
  let denied = ToolCall(id: "denied", name: "needs_approval", arguments: .object([:]))
  let valid = ToolCall(id: "valid", name: "echo", arguments: .object(["text": .string("evidence")]))
  let primary = TaskFixtureProvider(
    id: "primary",
    responses: [
      .init(
        message: AgentMessage(
          role: .assistant,
          content: [.toolCall(unavailable), .toolCall(invalid), .toolCall(denied)])),
      .init(message: AgentMessage(role: .assistant, content: [.toolCall(valid)])),
      .init(message: .assistant("final answer")),
    ])
  let specialist = TaskFixtureProvider(
    id: "local", responses: [.init(message: .assistant("ready"))])
  let runtime = AgentRuntime()
  try await runtime.register(primary)
  try await runtime.register(specialist)
  try await runtime.register(tool: taskEchoTool())
  try await runtime.register(
    tool: ClosureTool(
      definition: ToolDefinition(
        name: "forbidden", description: "Not granted to the conversation",
        annotations: ToolAnnotations(approval: .automatic))
    ) { _, _ in
      Issue.record("A tool outside the conversation's permissions ran")
      return ToolOutput(text: "forbidden")
    })
  try await runtime.register(
    tool: ClosureTool(
      definition: ToolDefinition(name: "needs_approval", description: "Requires confirmation")
    ) { _, _ in
      Issue.record("A tool ran without approval")
      return ToolOutput(text: "unapproved")
    })
  try await runtime.register(
    agent: AgentDefinition(
      id: "fast", instructions: "select tools", provider: "local", model: "small",
      toolNames: ["forbidden"]))
  await runtime.configureTaskAgents(.init(tool: "fast"))
  let result = try await runtime.run(
    AgentRequest(
      provider: "primary", model: "large", messages: [.user("look it up")],
      toolNames: ["echo", "needs_approval"],
      retry: .none))
  #expect(result.response.text == "final answer")
  #expect(await specialist.requests.count == 1)
  let results = result.transcript.flatMap(\.toolResults)
  #expect(results.map(\.callID) == ["unavailable", "invalid", "denied", "valid"])
  #expect(results.map(\.isError) == [true, true, true, false])
  #expect(results.last?.text == "evidence")
}

@Test(
  "Primary tool work after a handoff cannot exceed the shared tool budget",
  arguments: [false, true])
func taskAgentPrimaryToolBudget(textProtocol: Bool) async throws {
  let calls = ["allowed", "over-budget"].map {
    ToolCall(id: $0, name: "echo", arguments: .object(["text": .string($0)]))
  }
  let primary = TaskFixtureProvider(
    id: "primary",
    responses: [
      .init(message: AgentMessage(role: .assistant, content: calls.map(ContentPart.toolCall))),
      .init(message: .assistant("final answer")),
    ])
  let specialist = TaskFixtureProvider(
    id: "local", responses: [.init(message: .assistant("ready"))])
  let runtime = AgentRuntime()
  try await runtime.register(primary)
  try await runtime.register(specialist)
  try await runtime.register(tool: taskEchoTool())
  try await runtime.register(
    agent: AgentDefinition(
      id: "fast", instructions: "select tools", provider: "local", model: "small"))
  await runtime.configureTaskAgents(.init(tool: "fast"))
  let events = TaskFixtureEvents()
  let result = try await runtime.run(
    AgentRequest(
      provider: "primary", model: "large", messages: [.user("look it up")], toolNames: ["echo"],
      limits: AgentRunLimits(maxModelTurns: 3, maxToolCalls: 1),
      toolCallingStrategy: textProtocol ? .json : .native, retry: .none)
  ) { event in await events.append(event) }
  #expect(result.response.text == "final answer")
  #expect(await events.text == "final answer")
  #expect(result.toolCalls == 1)
  #expect(await specialist.requests.count == 1)
  let results = result.transcript.flatMap(\.toolResults)
  #expect(results.map(\.callID) == ["allowed", "over-budget"])
  #expect(results.map(\.isError) == [false, true])
  #expect(results.last?.text.contains("budget") == true)
  let requests = await primary.requests
  try #require(requests.count == 2)
  if !textProtocol { #expect(requests[0].tools.map(\.name) == ["echo"]) }
  #expect(requests[1].tools.isEmpty && requests[1].toolChoice == .none)
  #expect(requests[1].messages.contains { $0.text == AgentRuntime.toolBudgetExhaustedPrompt })
}

@Test("Tool decisions retain recent and pinned reads, and the primary receives the full evidence",
  arguments: [AgentContextMode.cache, .adaptive])
func toolDecisionReadHistory(mode: AgentContextMode) async throws {
  let runtime = AgentRuntime()
  let specialist = TaskFixtureProvider(id: "small", responses: [.init(message: .assistant("Ready"))])
  let primary = TaskFixtureProvider(id: "large", responses: [.init(message: .assistant("Done"))])
  try await runtime.register(specialist)
  try await runtime.register(primary)
  try await runtime.register(tool: ClosureTool(definition: ToolDefinition(name: "files_read", description: "Read",
    inputSchema: .object(["type": .string("object")]))) { _, _ in
    ToolOutput(text: "file")
  })
  try await runtime.register(agent: AgentDefinition(id: "router", provider: "small", model: "small",
    options: .init(contextWindowTokens: 8_192)))
  await runtime.configureTaskAgents(.init(tool: "router"))
  var messages: [AgentMessage] = [.user("Preserve the exact constraints.")]
  for i in 0..<6 {
    let id = "read-\(i)"
    let call = ToolCall(id: id, name: "files_read", arguments: .object(["path": .string("\(i).swift")]))
    let body = String(repeating: "evidence-\(i) ", count: i < 2 ? 1_200 : 100)
    messages.append(AgentMessage(role: .assistant, content: [.toolCall(call)]))
    var result = AgentMessage(role: .tool, content: [.toolResult(.init(callID: id, content: [.text(body)], isError: i == 3))])
    result.isPinned = i == 2
    messages.append(result)
  }
  _ = try await runtime.run(AgentRequest(provider: "large", model: "large", messages: messages,
    toolNames: ["files_read"], options: .init(contextWindowTokens: 131_072),
    autocompact: .init(tokens: 0), context: mode))
  let selected = try #require(await specialist.requests.first).messages.flatMap(\.toolResults)
  let original = messages.flatMap(\.toolResults)
  #expect(selected.map(\.callID) == original.map(\.callID))
  #expect(selected[0].text.contains("0.swift") && !selected[0].text.contains("evidence-0"))
  #expect(!selected[1].text.contains("evidence-1"))
  #expect(Array(selected[2...]) == Array(original[2...]))
  #expect(try #require(await primary.requests.first).messages.flatMap(\.toolResults) == original)
}

private func taskEchoTool() -> ClosureTool {
  ClosureTool(
    definition: ToolDefinition(
      name: "echo", description: "Echo",
      inputSchema: .object([
        "type": .string("object"),
        "properties": .object(["text": .object(["type": .string("string")])]),
      ]),
      annotations: ToolAnnotations(approval: .automatic))
  ) { arguments, _ in
    ToolOutput(text: arguments.objectValue?["text"]?.stringValue ?? "")
  }
}

private actor TaskFixtureProvider: ChatProvider {
  nonisolated let descriptor: ProviderDescriptor
  var responses: [ProviderResponse]
  let models: [ModelDescriptor]
  private(set) var requests: [ProviderRequest] = []
  init(
    id: ProviderID, responses: [ProviderResponse], nativeTools: Bool = true, decision: Bool = false,
    models: [ModelDescriptor] = [], effortDecision: Bool = false
  ) {
    descriptor = ProviderDescriptor(
      id: id, displayName: id.rawValue,
      capabilities: effortDecision ? [.toolDecision, .effortDecision]
        : decision ? [.toolDecision] : nativeTools ? [.nativeToolCalling] : [])
    self.responses = responses
    self.models = models
  }
  func availableModels() async throws -> [ModelDescriptor] { models }

  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws
    -> ProviderResponse
  {
    requests.append(request)
    guard !responses.isEmpty else { throw TaskFixtureError.unexpectedCall }
    let response = responses.removeFirst()
    if !response.message.reasoning.isEmpty { await emit(.reasoningDelta(response.message.reasoning)) }
    if !response.message.text.isEmpty { await emit(.textDelta(response.message.text)) }
    return response
  }
}
private enum TaskFixtureError: Error { case unexpectedCall }
private actor TaskFixtureEvents {
  var text = ""
  var reasoning = ""
  func append(_ event: AgentEvent) {
    if case .provider(_, .reasoningDelta(let value)) = event { reasoning += value }
    if case .provider(_, .textDelta(let value)) = event { text += value }
  }
}

@Test(
  "System One routes a concrete tool, primary supplies arguments, and none produces an answer",
  arguments: [false, true])
func systemOneRuntimeRouting(textProtocol: Bool) async throws {
  let tool = taskEchoTool()
  let call = ToolCall(id: "echo-1", name: "echo", arguments: .object(["text": .string("evidence")]))
  let primary = TaskFixtureProvider(
    id: "primary",
    responses: [
      textProtocol
        ? .init(message: .assistant(#"{"tool":"echo","arguments":{"text":"evidence"}}"#))
        : .init(message: AgentMessage(role: .assistant, content: [.toolCall(call)])),
      .init(message: .assistant("answer")),
    ], nativeTools: !textProtocol)
  let decision = TaskFixtureProvider(
    id: "decision",
    responses: [
      .init(message: .assistant(""), toolDecision: .tool("echo")),
      .init(message: .assistant(""), toolDecision: ToolChoice.none),
    ], decision: true)
  let runtime = AgentRuntime()
  try await runtime.register(primary)
  try await runtime.register(decision)
  try await runtime.register(tool: tool)
  try await runtime.register(
    agent: AgentDefinition(id: "router", instructions: "", provider: "decision", model: "tev1"))
  await runtime.configureTaskAgents(.init(tool: "router"))
  let result = try await runtime.run(
    .init(
      provider: "primary", model: "chat", messages: [.user("echo evidence")],
      toolNames: ["echo"], toolCallingStrategy: textProtocol ? .json : .native,
      useToolProxy: true, useSystemOne: true, proxyExposedTools: [], retry: .none))
  #expect(result.response.text == "answer")
  #expect(result.modelTurns == 4)
  #expect(result.toolCalls == 1)
  #expect(await decision.requests.map { $0.tools.map(\.name) } == [["echo"], ["echo"]])
  let requests = await primary.requests
  #expect(requests.count == 2)
  #expect(requests.last?.tools.isEmpty == true)
  #expect(requests.last?.toolChoice == ToolChoice.none)
  if !textProtocol { #expect(requests.first?.tools.map(\.name) == ["echo"]) }
  #expect(result.transcript.flatMap(\.toolResults).last?.text == "evidence")
}

@Test("System One selects effort in the existing tool turn")
func systemOneEffortRouting() async throws {
  let runtime = AgentRuntime()
  let primary = TaskFixtureProvider(id: "chat", responses: [.init(message: .assistant("done"))])
  var response = ProviderResponse(message: .assistant(""), toolDecision: ToolChoice.none)
  response.selectedEffort = .high
  let router = TaskFixtureProvider(id: "decision", responses: [response], effortDecision: true)
  try await runtime.register(primary)
  try await runtime.register(router)
  try await runtime.register(tool: taskEchoTool())
  try await runtime.register(
    agent: AgentDefinition(id: "router", instructions: "", provider: "decision", model: "tev1"))
  await runtime.configureTaskAgents(.init(tool: "router"))
  let result = try await runtime.run(.init(
    provider: "chat", model: "main", messages: [.user("check")], toolNames: ["echo"],
    options: .init(reasoningEffort: "automatic"), useSystemOne: true, retry: .none))
  #expect(result.modelTurns == 2)
  #expect(await router.requests.map(\.selectsEffort) == [true])
  #expect(await primary.requests.map(\.options.reasoningEffort) == ["high"])
}

@Test("System One stays opt-in and old agent files default to false")
func systemOneOptIn() async throws {
  let decoded = try JSONDecoder().decode(
    AgentDefinition.self, from: Data(#"{"id":"old","provider":"hello"}"#.utf8))
  #expect(!decoded.useSystemOne)
  var enabled = decoded
  enabled.useSystemOne = true
  #expect(
    try JSONDecoder().decode(AgentDefinition.self, from: JSONEncoder().encode(enabled)).useSystemOne
  )
  let runtime = AgentRuntime()
  try await runtime.register(TaskFixtureProvider(id: "primary", responses: []))
  try await runtime.register(TaskFixtureProvider(id: "decision", responses: [], decision: true))
  try await runtime.register(tool: taskEchoTool())
  try await runtime.register(
    agent: AgentDefinition(id: "router", instructions: "", provider: "decision", model: "tev1"))
  await runtime.configureTaskAgents(.init(tool: "router"))
  await #expect(throws: AgentRuntimeError.self) {
    try await runtime.run(
      .init(provider: "primary", messages: [.user("echo")], toolNames: ["echo"]))
  }
}

@Test("Automatic effort adapts to failed and recovered work without leaking decisions into chat")
func adaptiveReasoningEffort() async throws {
  let runtime = AgentRuntime()
  await runtime.configureEffort(prompt: "Prefer low for routine checks.")
  let check = ClosureTool(definition: ToolDefinition(
    name: "check", description: "Check", inputSchema: .object(["type": .string("object")]),
    annotations: .init(approval: .automatic))
  ) { arguments, _ in
    let failed = arguments.objectValue?["target"] == .string("old")
    return ToolOutput(text: failed ? "missing dependency" : "verified", isError: failed)
  }
  try await runtime.register(tool: check)
  func attempt(_ target: String) -> AgentMessage {
    let call = ToolCall(id: target, name: "check", arguments: .object(["target": .string(target)]))
    return AgentMessage(role: .assistant, content: [.toolCall(call)])
  }
  let replies: [AgentMessage] = [
    .assistant("low"), attempt("old"), .assistant("high"), attempt("new"),
    .assistant("minimal"), .assistant("Done."),
  ]
  let provider = TaskFixtureProvider(id: "chat", responses: replies.map {
    ProviderResponse(message: $0, usage: .init(inputTokens: 10, outputTokens: 1))
  })
  try await runtime.register(provider)
  let events = TaskFixtureEvents()
  let result = try await runtime.run(AgentRequest(
    provider: "chat", model: "main", messages: [.user("Check the build")], toolNames: ["check"],
    options: .init(reasoningEffort: "automatic", reasoningGuidance: "Report briefly."),
    limits: .init(maxModelTurns: 3), retry: .none)
  ) { event in await events.append(event) }

  #expect(result.response.text == "Done.")
  #expect(await events.text == "Done.")
  #expect(result.transcript.filter { $0.role == .assistant }.map(\.text) == ["", "", "Done."])
  #expect(result.usage?.totalTokens == 66)
  let requests = await provider.requests
  let decisions = requests.filter { $0.tools.isEmpty }
  #expect(decisions.allSatisfy { !$0.stream && $0.toolChoice == .none })
  #expect(decisions.contains { $0.messages.last?.text.contains("missing dependency") == true })
  #expect(decisions.contains { $0.messages.first?.text.contains("Prefer low for routine checks.") == true })
  let chat = requests.filter { !$0.tools.isEmpty }
  #expect(chat.map(\.options.reasoningEffort) == ["low", "high", "minimal"])
  #expect(chat.allSatisfy { $0.messages.contains { $0.text.contains("Report briefly.") } })
  #expect(!chat.contains { $0.messages.contains { $0.text.contains("Prefer low for routine checks.") } })
}

@Test("Invalid effort labels fall back locally and a new prompt gets a fresh decision")
func automaticEffortFallback() async throws {
  let runtime = AgentRuntime()
  let provider = TaskFixtureProvider(id: "chat", responses: [
    .init(message: .assistant("automatic")), .init(message: .assistant("Hello.")),
    .init(message: .assistant("XHIGH\n")), .init(message: .assistant("Solved.")),
    .init(message: .assistant("minimal")), .init(message: .assistant("Seven.")),
    .init(message: .assistant("Fixed.")), .init(message: .assistant("Default.")),
  ])
  try await runtime.register(provider)
  var request = AgentRequest(provider: "chat", messages: [.user("Hi")],
    options: .init(reasoningEffort: "auto"), retry: .none)
  let first = try await runtime.run(request)
  #expect(first.response.text == "Hello.")
  #expect(await provider.requests.last?.options.reasoningEffort == "low")
  request.messages = first.transcript + [.user("Investigate the intermittent failure")]
  let second = try await runtime.run(request)
  #expect(second.response.text == "Solved.")
  #expect(await provider.requests.last?.options.reasoningEffort == "xhigh")
  request.model = "gpt-oss:20b"
  request.messages = [.user("Say seven")]
  #expect(try await runtime.run(request).response.text == "Seven.")
  #expect(await provider.requests.last?.options.reasoningEffort == "low")
  request.options.reasoningEffort = "high"
  #expect(try await runtime.run(request).response.text == "Fixed.")
  request.options.reasoningEffort = nil
  #expect(try await runtime.run(request).response.text == "Default.")
}

@Test("Automatic effort reuses a saved decision and sends only bounded task text to a helper")
func automaticEffortSelector() async throws {
  let runtime = AgentRuntime()
  let chat = TaskFixtureProvider(id: "chat", responses: ["seven", "eight", "answer", "done"].map {
    .init(message: .assistant($0), usage: .init(inputTokens: 10, outputTokens: 2))
  })
  let helper = TaskFixtureProvider(id: "small", responses: ["low", "high"].map {
    .init(message: .assistant($0), usage: .init(inputTokens: 5, outputTokens: 1))
  }, nativeTools: false)
  try await runtime.register(chat)
  try await runtime.register(helper)
  var request = AgentRequest(provider: "chat", model: "main",
    messages: [.user("old private data"), .assistant("old private reply"), .user("Say seven")],
    options: .init(reasoningEffort: "automatic", effortModel: "small::judge"), retry: .none)
  let first = try await runtime.run(request)
  #expect(first.usage?.totalTokens == 18)
  request.messages = try JSONDecoder().decode([AgentMessage].self, from: JSONEncoder().encode(first.transcript))
  request.messages.append(.user("Say eight"))
  let followUp = try await runtime.run(request)
  #expect(followUp.response.text == "eight")
  #expect(followUp.usage?.totalTokens == 12)
  #expect(await helper.requests.count == 1)
  request.messages = followUp.transcript + [.user(String(repeating: "text ", count: 800) + "debug a deadlock")]
  let difficult = try await runtime.run(request)
  request.messages = difficult.transcript + [.user("continue")]
  #expect(try await runtime.run(request).response.text == "done")
  let calls = await helper.requests
  #expect(calls.count == 2)
  #expect(calls.allSatisfy { $0.model == "judge" && $0.tools.isEmpty && !$0.stream })
  #expect(calls.allSatisfy { $0.messages.count == 2 && !$0.messages[1].text.contains("old private") })
  #expect(calls.last?.messages.last?.text.contains("debug a deadlock") == true)
  #expect((calls.last?.messages.last?.text.utf8.count ?? 0) < 900)
  let answers = await chat.requests
  #expect(answers.map(\.options.reasoningEffort) == ["low", "low", "high", "high"])
  #expect(answers.allSatisfy { $0.messages.allSatisfy { $0.autoEffortSelection == nil } })
}

@Test("Local effort and unavailable or tool-only selectors never call the main model for a decision")
func automaticEffortWithoutCalls() async throws {
  let runtime = AgentRuntime()
  let chat = TaskFixtureProvider(id: "chat", responses: ["a", "b", "c", "d"].map {
    .init(message: .assistant($0))
  })
  let tools = TaskFixtureProvider(id: "tools", responses: [], decision: true)
  try await runtime.register(chat)
  try await runtime.register(tools)
  var request = AgentRequest(provider: "chat", model: "main", messages: [.user("Say hi")],
    options: .init(reasoningEffort: "automatic", effortModel: "local"), retry: .none)
  let result = try await runtime.run(request)
  request.messages = result.transcript + [.user("Debug an intermittent failure")]
  _ = try await runtime.run(request)
  for selector in ["missing::small", "tools::specialist"] {
    request.options.effortModel = selector
    _ = try await runtime.run(request)
  }
  #expect(await chat.requests.map(\.options.reasoningEffort) == ["low", "high", "high", "high"])
  #expect(await tools.requests.isEmpty)
}

@Test("AutoModel routes an opted-in request and leaves fixed requests alone")
func autoModelOneShot() async throws {
  let runtime = AgentRuntime()
  let chat = TaskFixtureProvider(id: "chat", responses: [.init(message: .assistant("default"))])
  let local = TaskFixtureProvider(id: "local", responses: [.init(message: .assistant("coding"))])
  let target = TaskFixtureProvider(
    id: "target", responses: [.init(message: .assistant("routed"))])
  try await runtime.register(chat)
  try await runtime.register(local)
  try await runtime.register(target)

  var request = AgentRequest(agentID: "main", provider: "chat", model: "base", messages: [.user("Original task")])
  var settings = AutoModelSettings()
  settings.decisionModel = "local::classify"
  settings[.coding] = "target::code"
  request.autoModelSettings = settings

  request.autoModelMode = .automatic
  request.options.reasoningEffort = "automatic"
  let routed = try await runtime.run(request)
  #expect(routed.response.text == "routed")
  #expect(routed.autoModelNotice == "target::code · programming task")
  let decision = try #require(await local.requests.first)
  #expect(decision.model == "classify")
  #expect(decision.tools.isEmpty)
  #expect(decision.messages.last?.text.contains("Original task") == true)
  #expect(decision.stream == false)
  #expect(await target.requests.first?.model == "code")
  #expect(await target.requests.first?.options.reasoningEffort == "medium")
  #expect(await target.requests.count == 1)

  request.options.reasoningEffort = nil
  request.messages = routed.transcript + [.user("Follow-up")]
  request.autoModelMode = nil
  let plain = try await runtime.run(request)
  #expect(plain.response.text == "default")
  #expect(await local.requests.count == 1)

}

@Test("Configured first-prompt routing survives a saved chat and a fixed-model reply")
func autoModelFirstPrompt() async throws {
  let runtime = AgentRuntime()
  let chat = TaskFixtureProvider(id: "chat", responses: [.init(message: .assistant("unchanged"))])
  let local = TaskFixtureProvider(id: "local", responses: [.init(message: .assistant("mechanical"))])
  let target = TaskFixtureProvider(
    id: "target", responses: [.init(message: .assistant("first")), .init(message: .assistant("follow-up"))])
  try await runtime.register(chat)
  try await runtime.register(local)
  try await runtime.register(target)
  let settings = try JSONDecoder().decode(AutoModelSettings.self,
    from: Data(#"{"mode":"first","decisionModel":"local::classify","profiles":{"fast":"target::small"}}"#.utf8))
  var request = AgentRequest(agentID: "main", provider: "chat", model: "base", messages: [.user("First")])
  request.autoModelSettings = settings
  request.autoModelMode = .automatic
  let first = try await runtime.run(request)
  #expect(first.response.text == "first")

  request.messages = try JSONDecoder().decode([AgentMessage].self, from: JSONEncoder().encode(first.transcript))
  request.messages.append(.user("Fixed model"))
  request.autoModelMode = nil
  let fixed = try await runtime.run(request)
  #expect(fixed.response.text == "unchanged")
  #expect(await chat.requests.first?.model == "base")

  request.messages = fixed.transcript + [.user("Follow up")]
  request.autoModelMode = .automatic
  let followUp = try await runtime.run(request)
  #expect(followUp.response.text == "follow-up")
  #expect(await local.requests.count == 1)
  #expect(await target.requests.map(\.model) == ["small", "small"])
}

@Test("Turn routing distinguishes mechanical work, hard debugging, and follow-ups", arguments: [false, true])
func autoModelEachTurn(knownRates: Bool) async throws {
  let runtime = AgentRuntime()
  let chat = TaskFixtureProvider(id: "chat", responses: [.init(message: .assistant("default"))])
  let local = TaskFixtureProvider(id: "local", responses: [
    .init(message: .assistant("mechanical"), usage: .init(inputTokens: 10, outputTokens: 2)),
    .init(message: .assistant("hard")),
    .init(message: .assistant("continuation")),
    .init(message: .assistant("99")),
  ])
  let target = TaskFixtureProvider(id: "target", responses: [
    .init(message: .assistant("renamed"), usage: .init(inputTokens: 20, outputTokens: 3)),
    .init(message: .assistant("debugged")),
    .init(message: .assistant("continued")),
  ], models: knownRates ? [
    .init(id: "small", pricing: .init(catalog: .object(["prompt": .number(0.000002), "completion": .number(0.000002)]))),
    .init(id: "fast", pricing: .init(catalog: .object(["prompt": .number(0.000001), "completion": .number(0.000001)]))),
  ] : [])
  try await runtime.register(chat)
  try await runtime.register(local)
  try await runtime.register(target)

  let rename = "Mechanically rename these helpers: " + (1...40).map { "helper\($0)" }.joined(separator: ", ")
  var request = AgentRequest(agentID: "main", provider: "chat", model: "base", messages: [.user(rename)])
  var settings = AutoModelSettings()
  settings.mode = .turn
  settings.decisionModel = "local::classify"
  settings[.cheap] = "target::small"
  settings[.fast] = "target::fast"
  settings[.hard] = "target::strong"
  request.autoModelSettings = settings
  request.autoModelMode = .automatic

  let first = try await runtime.run(request)
  #expect(first.response.text == "renamed")
  let routineModel = knownRates ? "fast" : "small"
  #expect(first.autoModelNotice == "target::\(routineModel) · mechanical task")
  #expect(first.usage?.totalTokens == 35)

  request.messages = first.transcript + [.user("Fix the CI-only crash.")]
  let second = try await runtime.run(request)
  #expect(second.response.text == "debugged")
  #expect(second.autoModelNotice == "target::strong · difficult task")

  request.messages = try JSONDecoder().decode([AgentMessage].self, from: JSONEncoder().encode(second.transcript))
  request.messages.append(.user("Now fix the other one."))
  let followUp = try await runtime.run(request)
  #expect(followUp.response.text == "continued")
  #expect(followUp.autoModelNotice == "target::strong · continuing the previous task")
  #expect(await target.requests.map(\.model) == [routineModel, "strong", "strong"])

  request.messages = followUp.transcript + [.user("New task")]
  let invalid = try await runtime.run(request)
  #expect(invalid.response.text == "default")
  #expect(invalid.autoModelNotice == "chat::base · invalid task classification")
  let classificationInputs = await local.requests.compactMap { $0.messages.last?.text }
  #expect(classificationInputs == [rename, "Fix the CI-only crash.", "Now fix the other one.", "New task"])
}

@Test("Only opted-in named subagents get the decision model", arguments: [false, true])
func autoModelSubagent(optedIn: Bool) async throws {
  let runtime = AgentRuntime()
  let child = TaskFixtureProvider(id: "child", responses: [.init(message: .assistant("standard"))])
  let local = TaskFixtureProvider(id: "local", responses: [.init(message: .assistant("mechanical"))])
  let target = TaskFixtureProvider(id: "target", responses: [.init(message: .assistant("routed"))])
  try await runtime.register(child)
  try await runtime.register(local)
  try await runtime.register(target)
  try await runtime.register(agent: AgentDefinition(id: "worker", autoModelMode: optedIn ? .turn : nil,
    provider: "child", model: "base"))

  let parent = await runtime.allocateProcess(agentID: "parent")
  let context = AgentEventContext(runID: UUID(), parentRunID: nil, agentID: "parent", depth: 0, pid: parent)
  var request = AgentRequest(agentID: "parent", provider: "child",
    messages: [.user("Delegate work")], subagentNames: ["worker"])
  var settings = AutoModelSettings()
  settings.mode = .turn
  settings.decisionModel = "local::classify"
  settings[.fast] = "target::small"
  request.autoModelSettings = settings
  let call = ToolCall(id: "delegate", name: AgentProcessTools.startToolName,
    arguments: .object(["agent": .string("worker"), "task": .string("Summarize this task")]))
  let result = await runtime.startAgent(call, legacyName: call.name, request: request,
    parent: context, depth: 0, emit: { _ in })
  #expect(!result.isError)
  #expect(await local.requests.count == (optedIn ? 1 : 0))
  #expect(await child.requests.count == (optedIn ? 0 : 1))
  #expect(await target.requests.count == (optedIn ? 1 : 0))
}
