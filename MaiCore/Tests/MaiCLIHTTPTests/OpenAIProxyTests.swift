import Foundation
import MaiACPGateway
import MaiCore
import Testing

@testable import MaiCLI

private func proxyFixture() async throws -> (AgentRuntime, AgentDefinition) {
  let runtime = AgentRuntime()
  try await runtime.register(HelloProvider())
  let agent = AgentDefinition(id: "fixture", instructions: "", provider: .hello, model: "hello")
  try await runtime.register(agent: agent)
  return (runtime, agent)
}

@Test("HTTP chat routes through the configured agent runtime with isolated messages")
func httpProxyChatRoute() async throws {
  let (runtime, agent) = try await proxyFixture()
  let input = Data(#"{"messages":[{"role":"user","content":"hello"}]}"#.utf8)
  let response = try await OpenAIProxy.respond(
    .init(method: "POST", path: "/v1/chat/completions", body: input),
    runtime: runtime, agent: agent, configuration: nil, environment: [:], allowTools: false)
  #expect(response.status == 200)
  let root = try JSONDecoder().decode(JSONValue.self, from: response.body)
  #expect(root.objectValue?["model"]?.stringValue == "agent:fixture")
  #expect(
    root.objectValue?["choices"]?.arrayValue?.first?.objectValue?["message"]?.objectValue?[
      "content"]?.stringValue?.isEmpty == false)
}

@Test("HTTP streamed chat emits OpenAI SSE chunks and a completion marker")
func httpProxyStreamingRoute() async throws {
  let (runtime, agent) = try await proxyFixture()
  let input = Data(
    #"{"stream":true,"model":"agent:fixture","messages":[{"role":"user","content":"hello"}]}"#.utf8)
  let response = try await OpenAIProxy.respond(
    .init(method: "POST", path: "/v1/chat/completions", body: input),
    runtime: runtime, agent: agent, configuration: nil, environment: [:], allowTools: false)
  #expect(response.contentType == "text/event-stream")
  var data = Data()
  for try await chunk in try #require(response.stream) { data.append(chunk) }
  let events = String(decoding: data, as: UTF8.self)
  #expect(events.contains("chat.completion.chunk"))
  #expect(events.hasSuffix("data: [DONE]\n\n"))
}

@Test("HTTP models advertise configured agents and reject unknown audio providers")
func httpProxyCatalogAndValidation() async throws {
  let (runtime, agent) = try await proxyFixture()
  let catalog = try await OpenAIProxy.respond(
    .init(method: "GET", path: "/v1/models"),
    runtime: runtime, agent: agent, configuration: nil, environment: [:], allowTools: false)
  let root = try JSONDecoder().decode(JSONValue.self, from: catalog.body)
  #expect(
    root.objectValue?["data"]?.arrayValue?.contains {
      $0.objectValue?["id"]?.stringValue == "agent:fixture"
    } == true)
  #expect(
    root.objectValue?["data"]?.arrayValue?.contains {
      $0.objectValue?["id"]?.stringValue == "auto"
    } == true)
  await #expect(throws: (any Error).self) {
    _ = try await OpenAIProxy.respond(
      .init(
        method: "POST", path: "/v1/audio/speech",
        body: Data(#"{"model":"missing::model","input":"hello","voice":"default"}"#.utf8)),
      runtime: runtime, agent: agent, configuration: nil, environment: [:], allowTools: false)
  }
  let missing = try await OpenAIProxy.respond(
    .init(method: "GET", path: "/missing"),
    runtime: runtime, agent: agent, configuration: nil, environment: [:], allowTools: false)
  #expect(missing.status == 404)
}

@Test(
  "HTTP auto routes each request while qualified model IDs stay fixed", arguments: [false, true])
func httpProxyAutoModel(stream: Bool) async throws {
  let runtime = AgentRuntime()
  try await runtime.register(ProxyRoutingProvider(id: "base"))
  try await runtime.register(ProxyRoutingProvider(id: "target"))
  let agent = AgentDefinition(id: "fixture", instructions: "", provider: "base", model: "default")
  var settings = AutoModelSettings()
  settings.mode = .first
  settings.decisionModel = "base::classify"
  settings.profiles["review"] = "target::strong"
  settings.prompt = "For hard work choose profile:review."
  let configuration = MaiConfiguration(autoModel: settings)

  func complete(_ model: String, prompt: String) async throws -> String {
    let body = try JSONEncoder().encode(
      JSONValue.object([
        "model": .string(model), "stream": .bool(stream),
        "messages": .array([.object(["role": .string("user"), "content": .string(prompt)])]),
      ]))
    let response = try await OpenAIProxy.respond(
      .init(method: "POST", path: "/v1/chat/completions", body: body),
      runtime: runtime, agent: agent, configuration: configuration, environment: [:],
      allowTools: false)
    #expect(response.status == 200)
    if stream {
      var data = Data()
      for try await chunk in try #require(response.stream) { data.append(chunk) }
      let events = String(decoding: data, as: UTF8.self)
      #expect(events.hasSuffix("data: [DONE]\n\n"))
      return try events.split(separator: "\n").dropLast().map { event in
        let chunk = try JSONDecoder().decode(JSONValue.self, from: Data(event.dropFirst(6).utf8))
        #expect(chunk.objectValue?["model"]?.stringValue == model)
        return chunk.objectValue?["choices"]?.arrayValue?.first?.objectValue?["delta"]?
          .objectValue?["content"]?.stringValue ?? ""
      }.joined()
    }
    let root = try JSONDecoder().decode(JSONValue.self, from: response.body)
    #expect(root.objectValue?["model"]?.stringValue == model)
    return try #require(
      root.objectValue?["choices"]?.arrayValue?.first?.objectValue?["message"]?
        .objectValue?["content"]?.stringValue)
  }

  let routed = try await complete("auto", prompt: "Hard task")
  #expect(routed.contains("target::strong"))
  let next = try await complete("auto", prompt: "Keep the default")
  #expect(next.contains("base::default"))
  let fixed = try await complete("base::auto", prompt: "Hard task")
  #expect(fixed.contains("base::auto"))
}

private struct ProxyRoutingProvider: ChatProvider {
  let id: ProviderID
  var descriptor: ProviderDescriptor { .init(id: id, displayName: id.rawValue) }

  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws
    -> ProviderResponse
  {
    let text: String
    if request.model == "classify" {
      let instructions = request.messages.first?.text ?? ""
      #expect(instructions.contains("profile:review = target::strong"))
      #expect(instructions.contains("For hard work choose profile:review."))
      text = request.messages.last?.text == "Hard task" ? "profile:review" : "profile:missing"
    } else {
      text = "\(id)::\(request.model)"
    }
    if request.stream { await emit(.textDelta(text)) }
    return .init(message: .assistant(text))
  }
}
