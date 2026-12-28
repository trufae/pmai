import Foundation
import Testing

@testable import MaiCore
@testable import MaiTestSupport

@Test("Restricted agents warn and answer with managed providers, including task inference")
func localOnlyToolPolicy() async throws {
  let provider = ScriptedProvider(
    responses: [.init(message: .assistant("Hello"), stopReason: .stop)],
    capabilities: [.managedToolLoop])
  let runtime = AgentRuntime()
  try await runtime.register(provider)
  let policy = AgentToolPolicy(groups: ["mcp": .disabled], localOnly: true)
  #expect(try JSONDecoder().decode(AgentToolPolicy.self, from: JSONEncoder().encode(policy)) == policy)
  #expect(!AgentToolPolicy().localOnly)
  let request = AgentRequest(
    provider: "scripted", messages: [.user("hi")], toolCallingStrategy: .off, toolPolicy: policy)
  let warnings = ToolPolicyWarnings()
  let result = try await runtime.run(request) { event in
    if case .warning(_, let message) = event { await warnings.append(message) }
  }
  #expect(result.response.text == "Hello")
  #expect(await warnings.messages == [
    "Provider 'scripted' manages its own native tools and permissions. This agent's tool restrictions apply only to pmai tools."
  ])
  for task in [AgentTask.tool, .compact, .approval, .btw] {
    #expect(try await runtime.taskRequest(task, from: request).provider == "scripted")
  }
  #expect(await provider.requests.count == 1)
}

private actor ToolPolicyWarnings {
  var messages: [String] = []
  func append(_ message: String) { messages.append(message) }
}

private let githubPolicyGroup = ToolGroupDefinition(
  id: "github", sourceID: "standard", toolNames: ["github_pr", "github_issue", "github_ci_log"])

@Test("Catalog lists count effective modes and expose only direct schemas plus the proxy")
func toolCatalogProjection() {
  var agent = AgentDefinition(id: "main", provider: "hello", model: "", toolGroupNames: ["github"])
  agent.setToolGroupMode(.proxy, for: githubPolicyGroup)
  agent.setToolMode(.direct, for: "github_pr")
  agent.setToolMode(.disabled, for: "github_ci_log")
  let tools = githubPolicyGroup.toolNames.sorted().map {
    ToolDefinition(name: $0, description: $0, parameters: [])
  }
  let catalog = AgentToolCatalog(
    groups: [githubPolicyGroup], tools: tools + tools,
    modes: agent.toolModes(in: [githubPolicyGroup]))
  #expect(catalog.tools.count == 3)
  #expect(
    catalog.definitions(in: githubPolicyGroup).map(\.name) == githubPolicyGroup.toolNames.sorted())
  let summary = catalog.summary(for: githubPolicyGroup)
  #expect(summary.direct == 1)
  #expect(summary.proxy == 1)
  #expect(summary.disabled == 1)
  #expect(summary.enabled == 2)
  #expect(summary.total == 3)
  #expect(
    Set(catalog.visibleDefinitions.map(\.name)) == [
      "github_pr", ToolProxy.listName, ToolProxy.callName,
    ])
  #expect(Set(catalog.enabledDefinitions.map(\.name)) == ["github_pr", "github_issue"])
  #expect(Set(catalog.callableDefinitions.map(\.name)) == [
    "github_pr", "github_issue", ToolProxy.listName, ToolProxy.callName,
  ])
}

@Test("Catalog updates when inheritance, group membership, or default exposure changes")
func toolCatalogInheritance() {
  var group = githubPolicyGroup
  group.toolNames.insert("github_new")
  var agent = AgentDefinition(id: "main", provider: "hello", model: "", toolGroupNames: ["github"])
  agent.setToolMode(.disabled, for: "github_ci_log")
  agent.useToolProxy = false
  let tools = group.toolNames.map { ToolDefinition(name: $0, description: "", parameters: []) }
  func catalog() -> AgentToolCatalog {
    AgentToolCatalog(groups: [group], tools: tools, modes: agent.toolModes(in: [group]))
  }
  #expect(catalog().summary().direct == 3)
  #expect(catalog().summary().disabled == 1)
  agent.setToolGroupMode(.proxy, for: group)
  #expect(catalog().summary().proxy == 3)
  agent.setToolMode(nil, for: "github_ci_log")
  #expect(catalog().summary().proxy == 4)
  agent.setToolGroupMode(.disabled, for: group)
  #expect(catalog().enabledDefinitions.isEmpty)
  #expect(catalog().visibleDefinitions.isEmpty)
  #expect(catalog().callableDefinitions.isEmpty)
}

@Test("Hidden members stay enabled without appearing in schemas or discovery")
func hiddenToolCatalog() throws {
  var agent = AgentDefinition(id: "main", provider: "hello", model: "", toolGroupNames: ["github"])
  agent.setToolGroupMode(.hidden, for: githubPolicyGroup)
  agent.setToolMode(.direct, for: "github_pr")
  agent.setToolMode(.disabled, for: "github_ci_log")
  let tools = githubPolicyGroup.toolNames.map {
    ToolDefinition(name: $0, description: $0, parameters: [])
  }
  let catalog = AgentToolCatalog(
    groups: [githubPolicyGroup], tools: tools, modes: agent.toolModes(in: [githubPolicyGroup]))
  #expect(catalog.summary().hidden == 1)
  #expect(catalog.summary().enabled == 2)
  #expect(catalog.summary().total == 3)
  #expect(Set(catalog.enabledDefinitions.map(\.name)) == ["github_pr", "github_issue"])
  #expect(catalog.listedDefinitions.map(\.name) == ["github_pr"])
  #expect(Set(catalog.visibleDefinitions.map(\.name)) == [
    "github_pr", ToolProxy.listName, ToolProxy.callName,
  ])
  #expect(!catalog.visibleDefinitions.map(\.description).joined().contains("github_issue"))
  #expect(!ToolProxy.listTools(
    arguments: ["keywords": .string("github_issue")],
    definitions: catalog.listedDefinitions).contains("- github_issue:"))
  let saved = try JSONDecoder().decode(AgentDefinition.self, from: JSONEncoder().encode(agent))
  #expect(saved == agent)
  #expect(AgentRequest(provider: "hello", messages: [], useToolProxy: false,
    toolPolicy: saved.toolPolicy).usesToolProxy)

  var expanded = githubPolicyGroup
  expanded.toolNames.insert("github_new")
  var usage = AgentToolUsage()
  for _ in 0..<10 { usage.record("github_issue"); usage.record("github_new") }
  #expect(agent.toolMode(for: "github_new", in: [expanded], usage: usage) == .hidden)
  #expect(agent.toolMode(for: "github_issue", in: [expanded], usage: usage) == .hidden)
  agent.setToolMode(nil, for: "github_pr")
  #expect(agent.toolMode(for: "github_pr", in: [expanded]) == .hidden)
  agent.setToolGroupMode(nil, for: expanded)
  #expect(agent.toolMode(for: "github_pr", in: [expanded]) != .hidden)
}

@Test("A hidden-only catalog still offers a call path without naming its tools")
func hiddenOnlyToolCatalog() {
  let catalog = AgentToolCatalog(
    groups: [], tools: [ToolDefinition(name: "secret", description: "Secret operation")],
    modes: ["secret": .hidden])
  #expect(catalog.enabledDefinitions.count == 1)
  #expect(catalog.listedDefinitions.isEmpty)
  #expect(catalog.visibleDefinitions.map(\.name) == [ToolProxy.listName, ToolProxy.callName])
  #expect(!catalog.visibleDefinitions.map(\.description).joined().contains("secret"))
}

@Test("Hybrid and automatic exposure default on, with explicit legacy settings preserved")
func toolPolicyDefaultsAndPersistence() throws {
  let legacy = Data(#"{"id":"main","provider":"hello","toolNames":["files_read"]}"#.utf8)
  var agent = try JSONDecoder().decode(AgentDefinition.self, from: legacy)
  #expect(agent.useToolProxy)
  #expect(agent.toolPolicy.automatic)
  agent.useToolProxy = false
  agent.proxyExposedTools = []
  agent.toolPolicy = .init(automatic: false, groups: ["github": .proxy], tools: ["github_pr": .direct])
  let saved = try JSONDecoder().decode(AgentDefinition.self, from: JSONEncoder().encode(agent))
  #expect(saved == agent)
  #expect(!saved.useToolProxy)
  #expect(saved.proxyExposedTools == [])
  #expect(!AgentRequest(provider: "hello", messages: []).useToolProxy)
  #expect(try JSONDecoder().decode(AgentToolPolicy.self, from: Data(#"{"tools":{}}"#.utf8)).automatic)
  #expect(throws: DecodingError.self) {
    try JSONDecoder().decode(AgentToolPolicy.self, from: Data(#"{"tools":{"x":"typo"}}"#.utf8))
  }
}

@Test("Exact tool settings override a group and persist when its membership grows")
func toolPolicyMemberOverrides() {
  var agent = AgentDefinition(id: "main", provider: "hello", model: "", toolGroupNames: ["github"])
  agent.setToolGroupMode(.proxy, for: githubPolicyGroup)
  agent.setToolMode(.direct, for: "github_pr")
  agent.setToolMode(.disabled, for: "github_ci_log")
  var expanded = githubPolicyGroup
  expanded.toolNames.insert("github_new")
  let states = agent.toolModes(in: [expanded])
  #expect(states["github_pr"] == .direct)
  #expect(states["github_issue"] == .proxy)
  #expect(states["github_ci_log"] == .disabled)
  #expect(states["github_new"] == .proxy)
  agent.setToolGroupMode(.disabled, for: expanded)
  #expect(agent.toolMode(for: "github_pr", in: [expanded]) == .direct)
  #expect(agent.toolMode(for: "github_issue", in: [expanded]) == .disabled)
  agent.setToolMode(nil, for: "github_pr")
  #expect(agent.toolMode(for: "github_pr", in: [expanded]) == .disabled)
}

@Test("Saved subagent tool settings still apply after the tools are renamed")
func renamedSubagentToolPolicy() async throws {
  let saved = Data("""
    {
      "id": "main", "provider": "hello",
      "toolNames": ["agent_start", "agent_status", "agent_result", "agent_stop"],
      "proxyExposedTools": ["agent_status"],
      "toolPolicy": {"tools": {"agent_start": "disabled"}}
    }
    """.utf8)
  var agent = try JSONDecoder().decode(AgentDefinition.self, from: saved)
  let groups = [AgentRuntime.agentToolGroup]
  #expect(agent.toolMode(for: "subagent_start", in: groups) == .disabled)
  #expect(agent.toolMode(for: "subagent_status", in: groups) == .direct)
  let runtime = AgentRuntime()
  #expect(try await runtime.isToolEnabled("subagent_start", for: agent) == false)
  agent.setToolMode(nil, for: "subagent_start")
  #expect(try await runtime.isToolEnabled("subagent_start", for: agent))
}

@Test("Native, skill, and MCP selectors address groups and individual members without collisions")
func toolPolicySelectors() {
  let mcp = ToolGroupDefinition(id: "github", sourceID: "mcp", toolNames: ["gh::search", "gh::read"])
  let skills = MaiSkillTools.group(toolNames: ["skills_review"])
  let groups = [githubPolicyGroup, mcp, skills]
  let names = Set(groups.flatMap(\.toolNames))
  #expect(AgentToolSelection.resolve("github", groups: groups, names: names) == .group(githubPolicyGroup))
  #expect(AgentToolSelection.resolve("github/pr", groups: groups, names: names) == .tool("github_pr"))
  #expect(AgentToolSelection.resolve("tool:github_issue", groups: groups, names: names) == .tool("github_issue"))
  #expect(AgentToolSelection.resolve("mcp/github", groups: groups, names: names) == .group(mcp))
  #expect(AgentToolSelection.resolve("mcp/github/search", groups: groups, names: names) == .tool("gh::search"))
  #expect(AgentToolSelection.resolve("gh::read", groups: groups, names: names) == .tool("gh::read"))
  #expect(AgentToolSelection.resolve("skills/review", groups: groups, names: names) == .tool("skills_review"))
  #expect(AgentToolSelection.resolve("github/missing", groups: groups, names: names) == nil)
  let policy = AgentToolPolicy(groups: ["github": .direct, "mcp": .disabled, "mcp/github": .proxy])
  #expect(policy.mode(for: "github_pr", in: groups, enabled: false, useToolProxy: true) == .direct)
  #expect(policy.mode(for: "gh::search", in: groups, enabled: true, useToolProxy: true) == .proxy)
}

@Test("Refreshing proxied MCP tools preserves the prompt and updates discovery")
func mcpDiscoveryPrefix() {
  func catalog(_ names: Set<String>) -> AgentToolCatalog {
    let server = ToolGroupDefinition(id: "fixture", sourceID: "mcp", toolNames: names)
    let tools = names.union(["files_patch"]).sorted().map { ToolDefinition(name: $0, description: $0) }
    return AgentToolCatalog(groups: [server], tools: tools,
      modes: Dictionary(uniqueKeysWithValues: tools.map { ($0.name, .proxy) }))
  }
  let before = catalog(["fixture::old"])
  let after = catalog(["fixture::new", "custom", "a", "b", "c", "d"])
  #expect(before.visibleDefinitions == after.visibleDefinitions)
  let listing = ToolProxy.listTools(arguments: [:], definitions: after.listedDefinitions)
  #expect(listing.contains("fixture::new") && !listing.contains("fixture::old"))
}

@Test("Automatic exposure is bounded, adapts to recent use, and never overrides manual choices")
func automaticToolExposure() {
  var usage = AgentToolUsage()
  for name in ["github_pr", "github_issue", "github_ci_log", "github_new", "fifth", "disabled"] {
    for _ in 0..<5 { usage.record(name) }
  }
  var group = githubPolicyGroup
  group.toolNames.formUnion(["github_new", "fifth", "disabled", "unused"])
  var agent = AgentDefinition(id: "main", provider: "hello", model: "", toolGroupNames: ["github"])
  agent.toolPolicy.tools = ["github_pr": .proxy, "disabled": .disabled]
  let states = agent.toolModes(in: [group], usage: usage)
  #expect(states["github_pr"] == .proxy)
  #expect(states["disabled"] == .disabled)
  #expect(Set(states.filter { $0.value == .direct }.keys) == ["github_new", "fifth"])
  #expect(states["unused"] == .proxy)
  #expect(usage.count(for: group) == 30)
  agent.toolPolicy.automatic = false
  #expect(agent.toolMode(for: "github_new", in: [group], usage: usage) == .proxy)
  agent.toolPolicy.automatic = true
  agent.proxyExposedTools = []
  #expect(agent.toolMode(for: "github_new", in: [group], usage: usage) == .proxy)
  for _ in 0..<AgentToolUsage.recentWindow { usage.record("other_workflow") }
  agent.proxyExposedTools = nil
  #expect(agent.toolMode(for: "github_new", in: [group], usage: usage) == .proxy)
  #expect(usage.counts["github_new"] == 5)
  #expect(usage.recent.count == AgentToolUsage.recentWindow)
}

@Test("Separate usage stores preserve concurrent increments and reload lifetime counters")
func toolUsagePersistence() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = directory.appendingPathComponent("usage.json")
  let first = AgentToolUsageStore(url: url)
  let second = AgentToolUsageStore(url: url)
  await withTaskGroup(of: Void.self) { group in
    for store in [first, second] {
      group.addTask { for _ in 0..<10 { await store.record("github_pr") } }
    }
  }
  await first.flush()
  await second.flush()
  let reloaded = AgentToolUsageStore(url: url)
  #expect(await reloaded.usage.counts["github_pr"] == 20)
  #expect(await reloaded.usage.promotedTools(among: ["github_pr"]) == ["github_pr"])
  #expect(await first.lastPersistenceError == nil)
  #expect(await second.lastPersistenceError == nil)
}

@Test("A counter persistence failure retains in-memory learning without failing tool use")
func toolUsagePersistenceFailure() async throws {
  let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: file) }
  try Data("not a directory".utf8).write(to: file)
  let store = AgentToolUsageStore(url: file.appendingPathComponent("usage.json"))
  let usage = await store.record("github_pr")
  #expect(usage.counts["github_pr"] == 1)
  await store.flush()
  #expect(await store.lastPersistenceError != nil)
}

@Test("Small-context providers discover inherited schemas while preserving explicit tool policies")
func compactProviderToolCatalog() async throws {
  for compact in [false, true] {
    let provider = ScriptedProvider(responses: [], capabilities: compact ? [.compactToolCatalog] : [])
    let runtime = AgentRuntime()
    try await runtime.register(provider)
    for name in ["files_read", "files_write", "files_hidden", "files_disabled", "promoted"] {
      try await runtime.register(tool: ClosureTool(
        definition: ToolDefinition(name: name, description: "Read fixture data."),
        operation: { _, _ in ToolOutput(text: "Done") }))
    }
    for _ in 0..<5 { await runtime.recordToolUse("promoted") }
    var request = AgentRequest(
      provider: "scripted", messages: [.user("hi")],
      toolNames: ["files_read", "files_write", "files_hidden", "files_disabled", "promoted"],
      toolGroupNames: [], useToolProxy: true,
      toolPolicy: .init(tools: ["files_write": .direct, "files_hidden": .hidden, "files_disabled": .disabled]))
    let definitions = try await runtime.visibleDefinitions(for: request, depth: 0)
    let exposed = await runtime.exposedTools(in: definitions, request: request)
    #expect(exposed == (compact ? ["files_write"] : ["files_read", "files_write", "promoted"]))
    #expect(!definitions.contains { $0.name == "files_disabled" })
    let listed = await runtime.listedDefinitions(in: definitions, request: request)
    #expect(!listed.contains { $0.name == "files_hidden" })
    let hidden = await runtime.hiddenTools(for: request)
    let proxy = ToolProxy.definitions(for: definitions, exposing: exposed, hiding: hidden)
    let discovery = try #require(proxy.first { $0.name == ToolProxy.listName })
    #expect(discovery.description.contains("files_read") == compact)
    // Fixed exposure and disabling the proxy still override the provider preference.
    request.proxyExposedTools = ["files_read"]
    #expect(await runtime.exposedTools(in: definitions, request: request) == ["files_read", "files_write"])
    request.proxyExposedTools = nil
    request.useToolProxy = false
    #expect(await runtime.exposedTools(in: definitions, request: request) == ["files_read", "files_write", "promoted"])
  }
}

@Test("Compact catalogs keep inherited tools discoverable and executable through the text protocol")
func compactProviderToolDiscovery() async throws {
  let provider = ScriptedProvider(responses: [
    .init(message: .assistant(#"{"name":"list-tools","arguments":{"keywords":"files_read"}}"#), stopReason: .stop),
    .init(message: .assistant(#"{"name":"call-tool","arguments":{"name":"files_read","arguments":{}}}"#), stopReason: .stop),
    .init(message: .assistant("Read the fixture."), stopReason: .stop),
  ], capabilities: [.compactToolCatalog])
  let runtime = AgentRuntime()
  try await runtime.register(provider)
  try await runtime.register(tool: ClosureTool(
    definition: .init(
      name: "files_read", description: "Full schema available through discovery.",
      annotations: .init(approval: .automatic)),
    operation: { _, _ in ToolOutput(text: "Fixture contents") }))
  let result = try await runtime.run(AgentRequest(
    provider: "scripted", messages: [.user("Read the fixture")], toolNames: ["files_read"],
    toolGroupNames: [], useToolProxy: true))
  let results = result.transcript.flatMap(\.toolResults)
  #expect(results.contains { $0.text.contains("Full schema available through discovery.") && !$0.isError })
  #expect(results.contains { $0.text == "Fixture contents" && !$0.isError })
  #expect(result.transcript.last?.text == "Read the fixture.")
  let request = try #require(await provider.requests.first)
  #expect(!request.messages.contains { $0.text.contains("Full schema available through discovery.") })
}

@Test("Questions return user choices in order even with automatic approvals")
func askUserChoices() async throws {
  let runtime = AgentRuntime(approvalHandler: AllowAllApprovals())
  let arguments = JSONValue(json: ["questions": [
    ["type": "multi", "question": "Formats?", "options": [["label": "PDF"], ["label": "HTML"]]],
    ["type": "confirm", "question": "Publish?", "recommended": 0],
  ]])
  let call = ToolCall(id: "choice", name: "ask_user", arguments: arguments)
  try await runtime.register(ScriptedProvider(responses: [
    .init(message: .init(role: .assistant, content: [.toolCall(call)]), stopReason: .toolCall),
    .init(message: .assistant("done"), stopReason: .stop),
  ]))
  try await runtime.register(tool: AskUserTool { question, _ in
    question.type == .multi ? .selected([0, 1]) : .selected([1])
  })
  let result = try await runtime.run(.init(provider: "scripted", messages: [.user("Export")],
    toolNames: ["ask_user"]))
  let answer = try #require(result.transcript.flatMap(\.toolResults).first)
  #expect(answer.text == #"{"answers":[{"selected":["PDF","HTML"]},{"selected":["No"]}]}"#)
}
