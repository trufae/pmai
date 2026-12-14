import Foundation
import Testing

@testable import MaiCore
@testable import MaiStandardTools

// What a model gets back when it uses a tool the way models tend to: with an
// absolute path it just saw, with the other tool's parameter name, or with
// the same call again after the directory changed.

@Test("File tools accept absolute paths inside the workspace and say where the workspace is")
func fileToolsAcceptAbsolutePathsInsideTheWorkspace() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(
    "mai-usability-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(
    at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
  try Data("int main(void) { return 0; }\n".utf8).write(
    to: root.appendingPathComponent("src/main.c"))
  defer { try? FileManager.default.removeItem(at: root) }
  // The temporary directory is a symlink on macOS; both spellings must work.
  let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
  let tools = MaiFileWorkspaceTool.makeTools(
    configuration: MaiFileWorkspaceConfiguration(
      rootURL: root, followsProcessWorkingDirectory: false))

  let read = try await usabilityCall(
    usabilityTool(tools, .read),
    ["path": .string(resolvedRoot.appendingPathComponent("src/main.c").path)])
  #expect(!read.isError)
  #expect(read.text.contains("int main"))
  let unresolved = try await usabilityCall(
    usabilityTool(tools, .read), ["path": .string(root.appendingPathComponent("src/main.c").path)])
  #expect(!unresolved.isError)
  let list = try await usabilityCall(usabilityTool(tools, .list), ["path": .string(resolvedRoot.path)])
  #expect(!list.isError)
  #expect(list.text.contains("src/"))

  let outside = try await usabilityCall(usabilityTool(tools, .read), ["path": .string("/etc/hosts")])
  #expect(outside.isError)
  #expect(outside.text.contains("outside the configured workspace"))
  #expect(outside.text.contains("The workspace is \(root.path)"))
  let missing = try await usabilityCall(usabilityTool(tools, .read), ["path": .string("src/nope.c")])
  #expect(missing.isError)
  #expect(missing.text.contains("does not exist"))
  #expect(missing.text.contains("The workspace is \(root.path)"))
  let notFolder = try await usabilityCall(usabilityTool(tools, .list), ["path": .string("src/main.c")])
  #expect(notFolder.isError)
  #expect(notFolder.text.contains("not a folder; files_read reads a file"))
}

@Test("run_shell takes command and script as aliases of each other")
func runToolsAcceptAliases() async throws {
  let tools = MaiRunTool.makeTools(configuration: MaiRunConfiguration())
  let shell = try #require(tools.first { $0.definition.name == "run_shell" })

  let viaCommand = try await usabilityCall(shell, ["command": .string("printf via-command")])
  #expect(!viaCommand.isError)
  #expect(viaCommand.text == "via-command")
  let viaScript = try await usabilityCall(shell, ["script": .string("printf via-script")])
  #expect(!viaScript.isError)
  #expect(viaScript.text == "via-script")
  let viaCommands = try await usabilityCall(
    shell, ["commands": .array([.string("printf one"), .string("printf two")])])
  #expect(!viaCommands.isError)
  #expect(viaCommands.text == "onetwo")
  let empty = try await usabilityCall(shell, [:])
  #expect(empty.isError)
  #expect(empty.text.contains("Provide script"))

  // The schema itself admits both spellings, so the runtime's validation
  // never rejects the call before the tool can read the alias.
  let schema = try #require(shell.definition.inputSchema.objectValue)
  #expect(schema["required"] == .array([]))
  let properties = try #require(schema["properties"]?.objectValue)
  #expect(properties["command"] != nil)
  #expect(properties["script"] != nil)
  #expect(properties["commands"] != nil)
}

@Test("Schema errors name the fields the call had and the fields the tool takes")
func schemaErrorsNameFields() {
  let definition = ToolDefinition(
    name: "run_shell",
    description: "Run",
    inputSchema: .object([
      "type": .string("object"),
      "properties": .object([
        "script": .object(["type": .string("string")]),
        "cwd": .object(["type": .string("string")]),
      ]),
      "required": .array([.string("script")]),
      "additionalProperties": .bool(false),
    ]),
    annotations: ToolAnnotations(approval: .automatic))

  let missing = ToolSchemaValidator.validate(
    arguments: .object(["command": .string("ls")]), definition: definition)
  #expect(
    missing
      == "missing required field: script. Received: command. Accepted fields: cwd, script (required)")
  let unknown = ToolSchemaValidator.validate(
    arguments: .object(["script": .string("ls"), "cmd": .string("x")]), definition: definition)
  #expect(unknown == "unknown field: cmd. Received: cmd, script. Accepted fields: cwd, script (required)")
  let nothing = ToolSchemaValidator.validate(arguments: .object([:]), definition: definition)
  #expect(nothing?.contains("No fields were given") == true)
  #expect(ToolSchemaValidator.validate(arguments: .object(["script": .string("ls")]), definition: definition) == nil)
}

@Test("A call may repeat three times, and refused or invalid calls are still shown")
func repeatedCallsAreCappedAndShown() async throws {
  let same = JSONValue.object(["n": .string("a")])
  let calls =
    (1...5).map { ToolCall(id: "same-\($0)", name: "tick", arguments: same) }
    + [ToolCall(id: "bad", name: "tick", arguments: .object(["wrong": .string("x")]))]
  let provider = UsabilityScriptedProvider(responses: [
    ProviderResponse(
      message: AgentMessage(role: .assistant, content: calls.map(ContentPart.toolCall)),
      stopReason: .toolCall),
    ProviderResponse(message: .assistant("done"), stopReason: .stop),
  ])
  let executions = UsabilityCounter()
  let recorder = UsabilityEventRecorder()
  let runtime = AgentRuntime()
  try await runtime.register(provider)
  try await runtime.register(
    tool: ClosureTool(
      definition: ToolDefinition(
        name: "tick",
        description: "Tick",
        inputSchema: .object([
          "type": .string("object"),
          "properties": .object(["n": .object(["type": .string("string")])]),
          "required": .array([.string("n")]),
          "additionalProperties": .bool(false),
        ]),
        annotations: ToolAnnotations(approval: .automatic))
    ) { _, _ in
      await executions.increment()
      return ToolOutput(text: "tock")
    })

  let result = try await runtime.run(
    AgentRequest(
      provider: "usability-scripted",
      model: "fixture",
      messages: [.user("tick a lot")],
      toolNames: ["tick"],
      limits: AgentRunLimits(maxModelTurns: 3, maxToolCalls: 10))
  ) { event in
    await recorder.append(event)
  }

  #expect(result.response.text == "done")
  #expect(await executions.value == AgentRuntime.maximumIdenticalCalls)
  let results = result.transcript.flatMap(\.toolResults)
  #expect(results.count == 6)
  #expect(results.prefix(3).allSatisfy { !$0.isError && $0.text == "tock" })
  #expect(results[3].isError)
  #expect(results[3].text.contains("already run 3 times"))
  #expect(results[4].isError)
  #expect(results[5].isError)
  #expect(results[5].text.contains("missing required field: n"))
  #expect(results[5].text.contains("Received: wrong"))
  // Every call the model made was announced, including the two that were
  // refused and the one that never validated.
  let started = await recorder.events.filter {
    if case .toolStarted(_, let call) = $0 { return call.name == "tick" }
    return false
  }
  #expect(started.count == 6)
}

@Test("Native boolean spellings are normalized before validation without hiding bad arguments")
func nativeBooleanArguments() async throws {
  let values: [JSONValue] = [.string("true"), .string("false"), .integer(1), .integer(0),
                            .string("a.*b"), .array([]), .null]
  let calls = values.enumerated().map { index, value in
    ContentPart.toolCall(ToolCall(id: "bool-\(index)", name: "grep",
      arguments: .object(["query": .string("a.*b"), "regex": value])))
  }
  let runtime = AgentRuntime()
  try await runtime.register(UsabilityScriptedProvider(responses: [
    ProviderResponse(message: AgentMessage(role: .assistant, content: calls), stopReason: .toolCall),
    ProviderResponse(message: .assistant("done"), stopReason: .stop),
  ]))
  try await runtime.register(tool: ClosureTool(definition: ToolDefinition(
    name: "grep", description: "Search",
    parameters: [
      ToolParameterDef(name: "query", type: "string", description: "Text", required: true),
      ToolParameterDef(name: "regex", type: "boolean", description: "Use regex", required: false),
    ], annotations: ToolAnnotations(approval: .automatic)
  )) { arguments, _ in
    ToolOutput(text: arguments.objectValue?["regex"]?.compactJSONString ?? "missing")
  })
  let result = try await runtime.run(AgentRequest(
    provider: "usability-scripted", model: "fixture", messages: [.user("search")],
    toolNames: ["grep"], limits: AgentRunLimits(maxModelTurns: 2, maxToolCalls: 10)))
  let results = result.transcript.flatMap(\.toolResults)
  #expect(results.prefix(4).map(\.text) == ["true", "false", "true", "false"])
  #expect(results.dropFirst(4).count == 3)
  #expect(results.dropFirst(4).allSatisfy { $0.isError && $0.text.contains("regex must be boolean") })

  let definition = ToolDefinition(name: "nested", description: "Nested", inputSchema: .object([
    "type": .string("object"), "additionalProperties": .bool(false),
    "properties": .object(["flags": .object([
      "type": .string("array"), "items": .object(["type": .string("boolean")]),
    ])]),
  ]))
  let normalized = ToolSchemaValidator.coerceBooleans(
    .object(["flags": .array([.string("true"), .string("false")]), "unknown": .integer(1)]),
    schema: definition.inputSchema)
  #expect(normalized.objectValue?["flags"] == .array([.bool(true), .bool(false)]))
  #expect(ToolSchemaValidator.validate(arguments: normalized, definition: definition)?.contains("unknown field") == true)
}

@Test("Native malformed run_shell calls execute after recovery, preserving heredocs")
func nativeRunArgumentsPreserveHeredocs() async throws {
  let body = "  field_peek\\|placement  \n\t$HOME `pwd` \\n\nprint(\"nested quotes\")"
  let script = "cat <<'PYEOF'\n\(body)\nPYEOF\nprintf finished"
  let arguments: [JSONValue] = [
    .object(["": .string(""), "script": .string("printf first")]),
    .object(["script=\"printf second\"": .string("")]),
    .object(["": .string("script=\"\(script)\"")]),
    .object(["command=\"printf fourth\"": .string("")]),
    .object([#"args='{"script":"printf fifth"}'"#: .string("")]),
    .object(["script": .string("printf '%s' \"$1\""), "args": .string(#"["sixth"]"#)]),
    .object(["script": .string("printf '%s' \"$1\""), #"args="["seventh"]""#: .string("")]),
    .object(["script": .string("printf valid"), "script=\"printf conflicting\"": .string("")]),
  ]
  let calls = arguments.enumerated().map { index, arguments in
    ContentPart.toolCall(ToolCall(id: "repair-\(index)", name: "run_shell", arguments: arguments))
  }
  let runtime = AgentRuntime(approvalHandler: AllowAllApprovals())
  try await runtime.register(UsabilityScriptedProvider(responses: [
    ProviderResponse(message: AgentMessage(role: .assistant, content: calls), stopReason: .toolCall),
    ProviderResponse(message: .assistant("done"), stopReason: .stop),
  ]))
  try await runtime.register(tool: MaiRunTool(configuration: MaiRunConfiguration()))
  let recorder = UsabilityEventRecorder()
  let result = try await runtime.run(AgentRequest(
    provider: "usability-scripted", model: "fixture", messages: [.user("test shell arguments")],
    toolNames: ["run_shell"], limits: AgentRunLimits(maxModelTurns: 2, maxToolCalls: 10))
  ) { await recorder.append($0) }
  let results = result.transcript.flatMap(\.toolResults)
  #expect(results.count == arguments.count)
  #expect(results.prefix(7).allSatisfy { !$0.isError })
  #expect(results.prefix(7).map(\.text) == ["first", "second", body + "\nfinished", "fourth", "fifth", "sixth", "seventh"])
  #expect(results.last?.isError == true)
  let approvals = await recorder.events.compactMap { event -> ApprovalRequest? in
    if case .approvalRequested(_, let request) = event { return request }
    return nil
  }
  #expect(approvals.count == 7)
  #expect(approvals.first { $0.call.id == "repair-2" }?.call.arguments == .object(["script": .string(script)]))
}

@Test("Unknown tool names receive enabled tool names and fields")
func malformedToolNamesHaveRepairHints() async throws {
  let names = ["run_shell_command", "run_shell_think</think>Wait,", "shell_command", "files_read_section"]
  let runtime = AgentRuntime(approvalHandler: AllowAllApprovals())
  try await runtime.register(UsabilityScriptedProvider(responses: [
    ProviderResponse(message: AgentMessage(role: .assistant, content: names.enumerated().map {
      .toolCall(ToolCall(id: "unknown-\($0.offset)", name: $0.element,
        arguments: .object(["not an argument": .string("")])))
    }), stopReason: .toolCall),
    ProviderResponse(message: .assistant("done"), stopReason: .stop),
  ]))
  let files = MaiFileWorkspaceTool.makeTools(configuration: MaiFileWorkspaceConfiguration(
    rootURL: FileManager.default.temporaryDirectory, followsProcessWorkingDirectory: false))
  let read = try #require(files.first { $0.definition.name == "files_read" })
  for definition in [MaiRunTool(configuration: MaiRunConfiguration()).definition, read.definition] {
    try await runtime.register(tool: ClosureTool(definition: definition) { _, _ in
      Issue.record("An unknown tool name must not execute a guessed replacement")
      return ToolOutput(text: "unexpected")
    })
  }
  let recorder = UsabilityEventRecorder()
  let result = try await runtime.run(AgentRequest(
    provider: "usability-scripted", model: "fixture", messages: [.user("read source")],
    toolNames: ["run_shell", "files_read"], limits: AgentRunLimits(maxModelTurns: 2))
  ) { await recorder.append($0) }
  let results = result.transcript.flatMap(\.toolResults)
  #expect(results.count == names.count)
  #expect(results.allSatisfy { $0.isError && $0.text.contains("Retry with an exact tool name") })
  #expect(results.dropLast().allSatisfy { $0.text.contains("run_shell:") && $0.text.contains("script (string)") })
  #expect(results.last?.text.contains("files_read:") == true)
  #expect(results.last?.text.contains("path (string)") == true)
  #expect(await recorder.events.allSatisfy {
    if case .approvalRequested = $0 { return false }
    return true
  })
  let bounded = AgentTooling.unavailableToolError(
    name: "run_shell_think</think>\n" + String(repeating: "x", count: 20_000),
    tools: [MaiRunTool(configuration: MaiRunConfiguration()).definition])
  #expect(bounded.count < 1_000)
  #expect(!bounded.contains("\n"))
  let patch = MaiFileWorkspaceTool(operation: .patch, configuration: .init(rootURL: FileManager.default.temporaryDirectory))
  let wrongTool = AgentTooling.unavailableToolError(
    name: "bash", tools: [read.definition, patch.definition],
    arguments: .object(["path": .string("x"), "find": .string("x"), "replace": .string("x")]))
  #expect(wrongTool.contains("files_patch:"))
  #expect(wrongTool.contains("edits (array)"))
  let shell = AgentTooling.unavailableToolError(
    name: "bash", tools: [MaiRunTool(configuration: MaiRunConfiguration()).definition])
  #expect(shell.contains("run_shell:"))
}

@Test("Recovered native names are approved and executed with their canonical name")
func nativeToolAliasesUseCanonicalDispatch() async throws {
  let definition = MaiRunTool(configuration: MaiRunConfiguration()).definition
  let calls = [
    ToolCall(id: "valid", name: "run_shell</think>The",
      arguments: .object(["command=\"printf repaired\"": .string("")])),
    ToolCall(id: "invalid", name: "run_shell</think>The", arguments: .object([
      #"The test harness hardcodes its source:<tool_call>run_shell command="cat test_parser.ts | tr '\n' '|'" | head -c 2000"#: .string("")
    ])),
  ]
  let runtime = AgentRuntime(approvalHandler: AllowAllApprovals())
  try await runtime.register(UsabilityScriptedProvider(responses: [
    ProviderResponse(message: AgentMessage(role: .assistant, content: calls.map(ContentPart.toolCall)),
      stopReason: .toolCall),
    ProviderResponse(message: .assistant("done"), stopReason: .stop),
  ]))
  try await runtime.register(tool: ClosureTool(definition: definition) { arguments, _ in
    #expect(arguments == .object(["command": .string("printf repaired")]))
    return ToolOutput(text: "repaired")
  })
  let recorder = UsabilityEventRecorder()
  let result = try await runtime.run(AgentRequest(
    provider: "usability-scripted", model: "fixture", messages: [.user("read source")],
    toolNames: ["run_shell"], limits: AgentRunLimits(maxModelTurns: 2))
  ) { await recorder.append($0) }
  let results = result.transcript.flatMap(\.toolResults)
  #expect(results.count == 2)
  #expect(results.first?.isError == false)
  #expect(results.first?.text == "repaired")
  #expect(results.last?.isError == true)
  #expect(results.last?.text.contains("Use exact field names as JSON keys") == true)
  let approvals = await recorder.events.compactMap { event -> ApprovalRequest? in
    if case .approvalRequested(_, let request) = event { return request }
    return nil
  }
  #expect(approvals.count == 1)
  #expect(approvals.first?.call.name == "run_shell")
  #expect(approvals.first?.call.arguments == .object(["command": .string("printf repaired")]))
}

@Test("The acting model sees actual patch lines and command exits in the edit receipt")
func editReceiptUsesToolOutcomes() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let file = root.appendingPathComponent("example.txt")
  try Data("before\n".utf8).write(to: file)
  func call(_ id: String, _ tool: String, _ arguments: [String: JSONValue]) -> ProviderResponse {
    .init(message: .init(role: .assistant, content: [
      .toolCall(.init(id: id, name: tool, arguments: .object(arguments))),
    ]), stopReason: .toolCall)
  }
  let provider = UsabilityScriptedProvider(responses: [
    call("patch", "files_patch", ["path": .string("example.txt"), "find": .string("before"), "replace": .string("after")]),
    call("pass", "run_shell", ["script": .string("exit 0")]),
    call("fail", "run_shell", ["script": .string("exit 7")]),
    .init(message: .assistant("Done"), stopReason: .stop),
  ])
  let runtime = AgentRuntime(approvalHandler: AllowAllApprovals())
  try await runtime.register(provider)
  try await runtime.register(tool: MaiFileWorkspaceTool(operation: .patch,
    configuration: .init(rootURL: root)))
  for tool in MaiRunTool.makeTools(configuration: .init()) { try await runtime.register(tool: tool) }
  let result = try await runtime.run(.init(provider: provider.descriptor.id, model: "fixture",
    messages: [.user("Edit the file and run the checks")], toolNames: ["files_patch", "run_shell"], retry: .none))
  #expect(try String(contentsOf: file, encoding: .utf8) == "after\n")
  let request = try #require(await provider.requests.last)
  let report = try #require(request.messages.flatMap(\.toolResults).last?.text)
  let payload = try #require(report.split(separator: "\n").last)
  let receipt = try JSONDecoder().decode(JSONValue.self, from: Data(payload.utf8)).objectValue
  let patch = receipt?["patches"]?.arrayValue?.first?.objectValue
  #expect(patch?["changed_paths"] == .array([.string("example.txt")]))
  let lines = patch?["diffs"]?.arrayValue?.first?.objectValue?["lines"]?.arrayValue
  #expect(lines?.contains(.string("-before")) == true)
  #expect(lines?.contains(.string("+after")) == true)
  let commands = receipt?["commands"]?.arrayValue?.compactMap(\.objectValue)
  #expect(commands?.map { $0["exit_code"] } == [.integer(0), .integer(7)])
  #expect(receipt?["other_checks_exit_code"] == .null)
  #expect(!result.transcript.flatMap(\.toolResults).contains { $0.text.contains("Edit receipt for this run") })
}

// MARK: - Fixtures

private func usabilityTool(
  _ tools: [MaiFileWorkspaceTool],
  _ operation: MaiFileWorkspaceTool.Operation
) -> MaiFileWorkspaceTool {
  tools.first { $0.operation == operation }!
}

private func usabilityCall(
  _ tool: any AgentTool,
  _ arguments: [String: JSONValue]
) async throws -> ToolOutput {
  try await tool.call(
    arguments: .object(arguments),
    context: ToolExecutionContext(
      run: AgentEventContext(runID: UUID(), parentRunID: nil, agentID: "usability", depth: 0),
      modelTurn: 1))
}

private actor UsabilityScriptedProvider: ChatProvider {
  nonisolated let descriptor = ProviderDescriptor(
    id: "usability-scripted",
    displayName: "Usability scripted",
    capabilities: [.streaming, .nativeToolCalling])
  private var responses: [ProviderResponse]
  private(set) var requests: [ProviderRequest] = []

  init(responses: [ProviderResponse]) {
    self.responses = responses
  }

  func complete(
    _ request: ProviderRequest,
    emit: @escaping ProviderEventHandler
  ) async throws -> ProviderResponse {
    requests.append(request)
    guard !responses.isEmpty else { throw UsabilityTestError.missingResponse }
    return responses.removeFirst()
  }
}

private actor UsabilityCounter {
  private(set) var value = 0
  func increment() { value += 1 }
}

private actor UsabilityEventRecorder {
  private(set) var events: [AgentEvent] = []
  func append(_ event: AgentEvent) { events.append(event) }
}

private enum UsabilityTestError: Error {
  case missingResponse
}
