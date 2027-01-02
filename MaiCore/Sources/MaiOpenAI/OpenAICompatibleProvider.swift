import Foundation
import MaiCore

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

public final class OpenAICompatibleProvider: StoredChatCompletionProvider, @unchecked Sendable {
  public struct Configuration: Sendable {
    public var id: ProviderID
    public var displayName: String
    public var baseURL: URL
    public var apiKey: String?
    public var additionalHeaders: [String: String]
    public var requestTimeout: TimeInterval
    public var httpTransport: ProviderHTTPTransport
    public var modelPricing: [String: ModelPricing]

    public init(
      id: ProviderID = .openAI,
      displayName: String = "OpenAI-compatible",
      baseURL: URL,
      apiKey: String? = nil,
      additionalHeaders: [String: String] = [:],
      requestTimeout: TimeInterval = 600,
      httpTransport: ProviderHTTPTransport = .automatic,
      modelPricing: [String: ModelPricing] = [:]
    ) {
      self.id = id
      self.displayName = displayName
      self.baseURL = baseURL
      self.apiKey = apiKey
      self.additionalHeaders = additionalHeaders
      self.requestTimeout = requestTimeout
      self.httpTransport = httpTransport
      self.modelPricing = modelPricing
    }
  }

  public let descriptor: ProviderDescriptor
  private let configuration: Configuration
  private let regularSession: URLSession
  private let hasSessionOverride: Bool
  private var session: URLSession {
    IncognitoChat.active && !hasSessionOverride ? ProviderHTTPTransport.incognitoSession : regularSession
  }
  /// What `{{session}}` becomes for a request made outside any chat: one
  /// session for the life of this provider, so such requests still present a
  /// stable session to a backend that requires one.
  private let standaloneSessionID = ChatSession.newID()

  public init(
    configuration: Configuration,
    session: URLSession? = nil
  ) {
    self.configuration = configuration
    hasSessionOverride = session != nil
    regularSession = session ?? configuration.httpTransport.makeSession()
    var capabilities: ProviderCapabilities = [
      .streaming, .nativeToolCalling, .imageInput, .audioInput, .reasoning,
      .structuredOutput, .backgroundCompaction,
    ]
    if ThinkingBudgetSupport(provider: "\(configuration.id.rawValue) \(configuration.displayName)",
      baseURL: configuration.baseURL.absoluteString) != .unavailable {
      capabilities.insert(.thinkingBudget)
    }
    descriptor = ProviderDescriptor(
      id: configuration.id, displayName: configuration.displayName, capabilities: capabilities)
  }

  public func complete(
    _ request: ProviderRequest,
    emit: @escaping ProviderEventHandler
  ) async throws -> ProviderResponse {
    let model = request.model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else { throw OpenAICompatibleProviderError.missingModel }

    let resolver = ToolNameResolver(definitions: request.tools)
    let urlRequest = try makeURLRequest(request, model: model, resolver: resolver)
    await ProviderProcessScope.current?.reportTransport("request", details: [
      "host": .string(urlRequest.url?.host ?? ""),
      "bodyBytes": .integer(urlRequest.httpBody?.count ?? 0),
      "stream": .bool(request.stream),
      "transport": .string(configuration.httpTransport.resolved.rawValue),
      "timeoutSeconds": .number(urlRequest.timeoutInterval),
    ], activity: request.stream ? "waiting for HTTP response" : "waiting for buffered HTTP response")
    let storageRequested = request.options.additional["store"]?.boolValue == true
    let sessionID = request.sessionID ?? standaloneSessionID
    if request.stream {
      return try await stream(
        urlRequest, resolver: resolver, storageRequested: storageRequested, sessionID: sessionID,
        emit: emit)
    }
    let started = ContinuousClock.now
    do {
      return try await completeOnce(
        urlRequest, resolver: resolver, storageRequested: storageRequested, sessionID: sessionID,
        emit: emit)
    } catch let error as URLError where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
      throw transportError(error, request: urlRequest, started: started, statusCode: nil)
    }
  }

  public func completeInBackground(
    _ request: ProviderRequest, emit: @escaping ProviderEventHandler
  ) async throws -> ProviderResponse {
    let connection = URLSession(configuration: session.configuration)
    defer { connection.finishTasksAndInvalidate() }
    return try await OpenAICompatibleProvider(configuration: configuration, session: connection)
      .complete(request, emit: emit)
  }

  public func rateCompletion(_ completion: StoredChatCompletion, rating: MessageRating) async throws {
    let endpoint = try endpointURL("chat/completions")
    guard completion.endpoint == Self.completionEndpointIdentity(endpoint) else {
      throw StoredChatCompletionError.endpointChanged
    }
    guard !completion.id.isEmpty, completion.id.utf8.allSatisfy({
      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        || $0 == 45 || $0 == 95
    }) else { throw StoredChatCompletionError.invalidID }
    var request = URLRequest(url: endpoint.appendingPathComponent(completion.id))
    request.httpMethod = "POST"
    request.timeoutInterval = min(10, max(1, configuration.requestTimeout))
    applyHeaders(to: &request, sessionID: completion.sessionID)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(["metadata": ["rating": rating.rawValue]])
    let (data, response) = try await session.providerData(for: request)
    try validate(response: response, data: data)
    let updated = try decodeRoot(data)
    guard updated["id"]?.stringValue == completion.id,
      updated["metadata"]?.objectValue?["rating"]?.stringValue == rating.rawValue
    else {
      throw OpenAICompatibleProviderError.invalidResponse(
        "The provider did not confirm the completion rating.")
    }
  }

  private static func completionEndpointIdentity(_ url: URL) -> URL? {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
    components.user = nil
    components.password = nil
    return components.url
  }

  private func withStoredCompletion(
    _ result: ProviderResponse, request: URLRequest, response: URLResponse,
    storageRequested: Bool, sessionID: String
  ) -> ProviderResponse {
    guard !IncognitoChat.active, let id = result.completionID, let url = request.url,
      let endpoint = Self.completionEndpointIdentity(url)
    else { return result }
    let learningTurn = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Learn-Turn")
    guard storageRequested || learningTurn.map({ "chatcmpl-\($0)" }) == id else { return result }
    var result = result
    result.message.storedCompletion = StoredChatCompletion(
      id: id, provider: descriptor.id, endpoint: endpoint, sessionID: sessionID)
    return result
  }

  public func availableModels() async throws -> [ModelDescriptor] {
    var values: [JSONValue] = []
    var afterID: String?
    var seenCursors = Set<String>()
    repeat {
      let root = try await catalog("models", afterID: afterID)
      guard let page = root["data"]?.arrayValue ?? root["models"]?.arrayValue else {
        throw OpenAICompatibleProviderError.invalidResponse(
          "Expected a model catalog in the provider response.")
      }
      values.append(contentsOf: page)
      guard root["has_more"]?.boolValue == true,
        let cursor = root["last_id"]?.stringValue,
        !cursor.isEmpty, seenCursors.insert(cursor).inserted
      else { break }
      afterID = cursor
    } while true
    let models = values.compactMap { value -> ModelDescriptor? in
      guard let object = value.objectValue, var model = ModelDescriptor.catalogEntry(object) else { return nil }
      model.pricing = configuration.modelPricing[model.id] ?? model.pricing
      if OpenAISpeech.isDirectEndpoint(configuration.baseURL), OpenAISpeech.models.contains(model.id) {
        model.capabilities.formUnion([.audioOutput, .speechSynthesis])
        model.voices = OpenAISpeech.voices(for: model.id)
      } else if GroqSpeech.isDirectEndpoint(configuration.baseURL) {
        if GroqSpeech.speechModels.contains(model.id) {
          model.capabilities.formUnion([.audioOutput, .speechSynthesis])
          model.voices = GroqSpeech.voices(for: model.id)
        } else if GroqSpeech.transcriptionModels.contains(model.id) {
          model.capabilities.formUnion([.audioInput, .transcription])
        }
      }
      return model
    }
    let isOllama = configuration.baseURL.port == 11434
      || configuration.baseURL.host?.lowercased().contains("ollama") == true
      || configuration.id.rawValue.lowercased().contains("ollama")
      || configuration.displayName.lowercased().contains("ollama")
      || models.contains { $0.ownedBy == "library" || $0.ownedBy == "ollama" }
    guard isOllama else { return ModelCatalogFilter().applying(to: models) }
    // A failed optional /show request must never hide a model from /v1/models.
    // Bound fan-out and elapsed discovery time for large or slow installations.
    let deadline = Date().addingTimeInterval(8)
    let enriched = await withTaskGroup(of: (Int, ModelDescriptor).self) { group in
      var result = models
      var next = 0
      func enqueue(_ index: Int) {
        group.addTask {
          let model = models[index]
          let metadata = try? await self.ollamaModelInfo(model.id)
          return (index, metadata.flatMap { ModelDescriptor.catalogEntry($0, enriching: model) } ?? model)
        }
      }
      for index in 0..<min(4, models.count) { enqueue(index); next += 1 }
      while let (index, model) = await group.next() {
        result[index] = model
        if next < models.count, Date() < deadline, !Task.isCancelled {
          enqueue(next)
          next += 1
        }
      }
      return result
    }
    try Task.checkCancellation()
    return ModelCatalogFilter().applying(to: enriched)
  }

  private func ollamaModelInfo(_ model: String) async throws -> [String: JSONValue] {
    var url = try endpointURL("models").deletingLastPathComponent()
    if url.lastPathComponent == "v1" || url.lastPathComponent == "api" {
      url.deleteLastPathComponent()
    }
    url.appendPathComponent("api/show")
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = min(3, max(1, configuration.requestTimeout))
    applyHeaders(to: &request)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(JSONValue.object(["model": .string(model)]))
    let (data, response) = try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
      group.addTask { [session, request] in try await session.providerData(for: request) }
      group.addTask { [request] in
        try await Task.sleep(for: .seconds(request.timeoutInterval))
        throw URLError(.timedOut)
      }
      defer { group.cancelAll() }
      guard let result = try await group.next() else { throw CancellationError() }
      return result
    }
    try validate(response: response, data: data)
    return try decodeRoot(data)
  }

  /// Direct OpenAI has built-in voices; other providers retain `/voices` discovery.
  public func availableVoices(model: String = OpenAISpeech.defaultModel) async throws -> [String] {
    if OpenAISpeech.isDirectEndpoint(configuration.baseURL) {
      return OpenAISpeech.voices(for: model)
    }
    if GroqSpeech.isDirectEndpoint(configuration.baseURL) {
      return GroqSpeech.voices(
        for: model == OpenAISpeech.defaultModel ? GroqSpeech.defaultSpeechModel : model)
    }
    if configuration.baseURL.port == 11434
      || configuration.baseURL.host?.lowercased().contains("ollama") == true
      || configuration.id.rawValue.lowercased().contains("ollama")
      || configuration.displayName.lowercased().contains("ollama") {
      if let metadata = try? await ollamaModelInfo(model),
        let descriptor = ModelDescriptor.catalogEntry(metadata, enriching: .init(id: model)),
        descriptor.capabilities.contains(.audioOutput) {
        return descriptor.voices.flatMap { $0.isEmpty ? nil : $0 } ?? ["default"]
      }
    }
    let root = try await catalog("voices")
    let voices = (root["data"]?.arrayValue ?? []).compactMap { value in
      value.stringValue
        ?? value.objectValue?["id"]?.stringValue
        ?? value.objectValue?["name"]?.stringValue
    }
    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    .sorted()
    guard !voices.isEmpty else {
      throw OpenAICompatibleProviderError.invalidResponse("The endpoint returned no voices.")
    }
    return voices
  }

  /// Synthesizes speech through an OpenAI-compatible `/audio/speech` endpoint.
  public func synthesizeSpeech(
    input: String,
    voice: String,
    responseFormat: String = "wav",
    model: String? = nil,
    speed: Double = 1
  ) async throws -> Data {
    let request = try makeSpeechRequest(
      input: input, voice: voice, responseFormat: responseFormat, model: model, speed: speed)
    let (data, response) = try await session.providerData(for: request)
    try validate(response: response, data: data)
    guard !data.isEmpty else { throw OpenAICompatibleProviderError.emptyResponse }
    if let root = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue {
      if let error = providerError(in: root, response: response as? HTTPURLResponse) {
        throw error
      }
      throw OpenAICompatibleProviderError.invalidResponse(
        "Speech synthesis returned JSON instead of audio.")
    }
    return data
  }

  func makeSpeechRequest(
    input: String, voice: String, responseFormat: String = "wav", model: String? = nil, speed: Double = 1
  ) throws -> URLRequest {
    guard speed.isFinite, (0.25...4).contains(speed) else {
      throw AudioAPIError.invalidRequest("Speech speed must be between 0.25 and 4.")
    }
    var model = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let voice = voice.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !voice.isEmpty else {
      throw OpenAICompatibleProviderError.invalidResponse("Choose a voice in Settings > Voices.")
    }
    if OpenAISpeech.isDirectEndpoint(configuration.baseURL) {
      if model.isEmpty { model = OpenAISpeech.defaultModel }
      try OpenAISpeech.validate(voice: voice, model: model)
    }
    if GroqSpeech.isDirectEndpoint(configuration.baseURL) {
      if model.isEmpty { model = GroqSpeech.defaultSpeechModel }
      guard GroqSpeech.voices(for: model).contains(voice), input.count <= 200,
        responseFormat == "wav"
      else {
        throw AudioAPIError.invalidRequest(
          "Groq Orpheus requires a supported voice, WAV output, and at most 200 characters per request."
        )
      }
    }
    var body: [String: JSONValue] = [
      "input": .string(input),
      "voice": .string(voice),
      "response_format": .string(responseFormat),
    ]
    if !model.isEmpty {
      body["model"] = .string(model)
    }
    if speed != 1 { body["speed"] = .number(speed) }
    var request = URLRequest(url: try endpointURL("audio/speech"))
    request.httpMethod = "POST"
    request.timeoutInterval = max(1, configuration.requestTimeout)
    request.httpBody = try JSONEncoder().encode(JSONValue.object(body))
    applyHeaders(to: &request)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(Self.speechAcceptHeader(responseFormat), forHTTPHeaderField: "Accept")

    return request
  }

  /// Shares the configured credentials, custom headers and redirect policy with chat.
  public func transcribeAudio(
    audio: Data, filename: String, model: String, language: String? = nil, prompt: String? = nil,
    contentType: String = "application/octet-stream"
  ) async throws -> String {
    var parts = [
      AudioMultipart.Part(name: "model", data: Data(model.utf8)),
      AudioMultipart.Part(name: "file", filename: filename, contentType: contentType, data: audio),
      AudioMultipart.Part(name: "response_format", data: Data("json".utf8)),
    ]
    if let language, !language.isEmpty {
      parts.append(.init(name: "language", data: Data(language.utf8)))
    }
    if let prompt, !prompt.isEmpty {
      parts.append(.init(name: "prompt", data: Data(prompt.utf8)))
    }
    let boundary = "pmai-\(UUID().uuidString)"
    let response = try await audioRequest(
      endpoint: "audio/transcriptions",
      body: AudioMultipart(parts: parts).encoded(boundary: boundary),
      contentType: "multipart/form-data; boundary=\(boundary)")
    let root = try JSONDecoder().decode(JSONValue.self, from: response.body)
    guard let text = root.objectValue?["text"]?.stringValue,
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      throw OpenAICompatibleProviderError.invalidResponse("The transcription returned no text.")
    }
    return text
  }

  /// Raw audio forwarding preserves request options and binary provider responses.
  /// On Apple platforms, speech bytes reach callers as the upstream generates them.
  public func audioRequest(
    endpoint: String, body: Data, contentType: String,
    streaming: Bool = false
  ) async throws -> AudioAPIResponse {
    guard ["audio/speech", "audio/transcriptions"].contains(endpoint) else {
      throw AudioAPIError.invalidRequest("Unsupported audio endpoint.")
    }
    var request = URLRequest(url: try endpointURL(endpoint))
    request.httpMethod = "POST"
    request.timeoutInterval = max(1, configuration.requestTimeout)
    request.httpBody = body
    applyHeaders(to: &request)
    request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    #if !canImport(FoundationNetworking)
      if streaming {
        let (bytes, response) = try await session.bytes(
          for: request,
          delegate: ProviderRedirectDelegate(originalRequest: request))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
          var errorBody = Data()
          for try await byte in bytes {
            errorBody.append(byte)
            if errorBody.count >= 65536 { break }
          }
          try validate(response: response, data: errorBody)
        }
        let stream = AsyncThrowingStream<Data, Error> { continuation in
          let task = Task {
            do {
              var chunk = Data()
              for try await byte in bytes {
                try Task.checkCancellation()
                chunk.append(byte)
                if chunk.count == 8192 {
                  if case .terminated = continuation.yield(chunk) { return }
                  chunk.removeAll(keepingCapacity: true)
                }
              }
              if !chunk.isEmpty { continuation.yield(chunk) }
              continuation.finish()
            } catch { continuation.finish(throwing: error) }
          }
          continuation.onTermination = { _ in task.cancel() }
        }
        return AudioAPIResponse(
          contentType: response.mimeType ?? "application/octet-stream", stream: stream)
      }
    #endif
    let (data, response) = try await session.providerData(for: request)
    try validate(response: response, data: data)
    guard !data.isEmpty else { throw OpenAICompatibleProviderError.emptyResponse }
    return AudioAPIResponse(
      contentType: response.mimeType ?? "application/octet-stream", body: data)
  }

  func makeURLRequest(_ request: ProviderRequest, model: String) throws -> URLRequest {
    try makeURLRequest(
      request,
      model: model,
      resolver: ToolNameResolver(definitions: request.tools))
  }

  private func makeURLRequest(
    _ request: ProviderRequest,
    model: String,
    resolver: ToolNameResolver
  ) throws -> URLRequest {
    let provider = "\(descriptor.id.rawValue) \(descriptor.displayName)"
    let baseURL = configuration.baseURL.absoluteString
    let family = ReasoningEffort.APIFamily.detect(model: model, provider: provider, baseURL: baseURL)
    let additional = IncognitoChat.active ? ["store": JSONValue.bool(false)] : request.options.additional
    var body = additional
    body["model"] = .string(model)
    let includesReasoningHistory = family != .deepSeek || !request.tools.isEmpty
    body["messages"] = .array(
      try Self.normalizedMessages(
        ReasoningEffort.messages(request.messages, options: request.options, model: model))
        .flatMap {
          try openAIMessages(
            $0, resolver: resolver, family: family,
            includesReasoningHistory: includesReasoningHistory)
        })
    body["stream"] = .bool(request.stream)
    if request.stream && request.options.includeStreamUsage {
      body["stream_options"] = .object(["include_usage": .bool(true)])
    }
    if !request.tools.isEmpty {
      body["tools"] = .array(request.tools.map { openAITool($0, resolver: resolver) })
      body["tool_choice"] = openAIToolChoice(request.toolChoice, resolver: resolver)
    }
    if let temperature = request.options.temperature {
      body["temperature"] = .number(temperature)
    }
    if let maxOutputTokens = request.options.maxOutputTokens {
      body["max_tokens"] = .integer(maxOutputTokens)
    }
    for (key, value) in request.options.reasoningFields(
      model: model, family: family, budgetSupport: .init(provider: provider, baseURL: baseURL),
      explicit: additional)
    {
      body[key] = value
    }
    if let responseFormat = openAIResponseFormat(request.responseFormat) {
      body["response_format"] = responseFormat
    }

    var urlRequest = URLRequest(url: try endpointURL("chat/completions"))
    urlRequest.httpMethod = "POST"
    urlRequest.timeoutInterval = max(1, configuration.requestTimeout)
    // Local chat templates serialize schemas in received key order. Keep
    // that prompt prefix stable across turns and launches for cache reuse
    // and consistent argument examples, especially with small tool models.
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    urlRequest.httpBody = try encoder.encode(JSONValue.object(body))
    applyHeaders(to: &urlRequest, sessionID: request.sessionID)
    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
    return urlRequest
  }

  /// Some chat templates accept only one system message at the start and
  /// require user and assistant turns to alternate. A compacted summary may
  /// be stored as a later system message, and queued prompts may leave
  /// adjacent turns with the same role. Normalize only the wire request so
  /// the saved transcript and its message IDs stay unchanged.
  private static func normalizedMessages(_ messages: [AgentMessage]) -> [AgentMessage] {
    var system: AgentMessage?
    var developers: [AgentMessage] = []
    var conversation: [AgentMessage] = []
    for message in messages {
      switch message.role {
      case .system:
        if var first = system {
          appendContent(message.content, to: &first)
          system = first
        } else {
          system = message
        }
      case .developer:
        developers.append(message)
      case .user, .assistant:
        if let index = conversation.indices.last,
          conversation[index].role == message.role,
          conversation[index].toolCalls.isEmpty,
          conversation[index].toolResults.isEmpty,
          message.toolCalls.isEmpty,
          message.toolResults.isEmpty
        {
          appendContent(message.content, to: &conversation[index])
        } else {
          conversation.append(message)
        }
      case .tool:
        conversation.append(message)
      }
    }
    return (system.map { [$0] } ?? []) + developers + conversation
  }

  private static func appendContent(_ content: [ContentPart], to message: inout AgentMessage) {
    guard !content.isEmpty else { return }
    guard !message.content.isEmpty else {
      message.content = content
      return
    }
    if case .text(let previous) = message.content[message.content.count - 1],
      case .text(let next) = content[0]
    {
      message.content[message.content.count - 1] = .text(previous + "\n\n" + next)
      message.content.append(contentsOf: content.dropFirst())
    } else if case .text(let next) = content[0] {
      message.content.append(.text("\n\n" + next))
      message.content.append(contentsOf: content.dropFirst())
    } else if case .text(let previous) = message.content[message.content.count - 1] {
      message.content[message.content.count - 1] = .text(previous + "\n\n")
      message.content.append(contentsOf: content)
    } else {
      message.content.append(contentsOf: content)
    }
  }

  private func applyHeaders(to request: inout URLRequest, sessionID: String? = nil) {
    let headers = ProviderHeaders.expand(
      configuration.additionalHeaders, sessionID: sessionID ?? standaloneSessionID)
    for (name, value) in headers {
      request.setValue(value, forHTTPHeaderField: name)
    }
    let key = configuration.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !key.isEmpty {
      request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    }
  }

  private func endpointURL(_ endpoint: String) throws -> URL {
    try Self.endpointURL(endpoint, baseURL: configuration.baseURL)
  }

  package static func modelCatalogURL(baseURL: URL) throws -> URL {
    try endpointURL("models", baseURL: baseURL)
  }

  private static func endpointURL(_ endpoint: String, baseURL: URL) throws -> URL {
    guard
      var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
      let scheme = components.scheme?.lowercased(),
      ["http", "https"].contains(scheme),
      components.host?.isEmpty == false
    else {
      throw OpenAICompatibleProviderError.invalidBaseURL(baseURL.absoluteString)
    }

    var path = components.path
    while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
    for suffix in [
      "/chat/completions", "/audio/speech", "/audio/transcriptions", "/models", "/voices",
    ]
    where path.hasSuffix(suffix) {
      path.removeLast(suffix.count)
      break
    }
    if path == "/" { path = "" }
    if endpoint == "audio/speech", path.isEmpty,
      OpenAISpeech.isDirectEndpoint(baseURL)
    {
      path = "/v1"
    }
    path += "/\(endpoint)"
    components.path = path.hasPrefix("/") ? path : "/\(path)"
    components.query = nil
    components.fragment = nil
    guard let url = components.url else {
      throw OpenAICompatibleProviderError.invalidBaseURL(baseURL.absoluteString)
    }
    return url
  }

  private func completeOnce(
    _ request: URLRequest,
    resolver: ToolNameResolver,
    storageRequested: Bool,
    sessionID: String,
    emit: @escaping ProviderEventHandler
  ) async throws -> ProviderResponse {
    let (data, response) = try await session.providerData(for: request)
    try validate(response: response, data: data)
    let result = try await decodedResponse(
      data, response: response as? HTTPURLResponse, resolver: resolver, emit: emit)
    return withStoredCompletion(
      result, request: request, response: response, storageRequested: storageRequested,
      sessionID: sessionID)
  }

  private func decodedResponse(
    _ data: Data,
    response: HTTPURLResponse?,
    resolver: ToolNameResolver,
    emit: @escaping ProviderEventHandler
  ) async throws -> ProviderResponse {
    let root = try decodeRoot(data)
    if let error = providerError(in: root, response: response) {
      throw error
    }
    guard let choice = root["choices"]?.arrayValue?.first?.objectValue else {
      throw OpenAICompatibleProviderError.emptyResponse
    }
    let payload = choice["message"]?.objectValue ?? choice
    let message = try agentMessage(from: payload, resolver: resolver)
    let stopReason = ProviderStopReason(choice["finish_reason"]?.stringValue)
    guard
      !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !message.toolCalls.isEmpty
        || stopReason == .length
    else {
      throw OpenAICompatibleEmptyReply(
        finishReason: choice["finish_reason"]?.stringValue,
        reasoningCharacters: message.reasoning.count, usage: try tokenUsage(root))
    }

    await emitParts(message.content, emit: emit)
    for (index, call) in message.toolCalls.enumerated() {
      await emit(
        .toolCallDelta(
          ToolCallDelta(
            index: index,
            id: call.id,
            name: call.name,
            argumentsFragment: call.arguments.compactJSONString)))
    }
    let usage = try tokenUsage(root)
    if let usage { await emit(.usage(usage)) }
    return ProviderResponse(
      message: message,
      usage: usage,
      stopReason: stopReason,
      completionID: root["id"]?.stringValue)
  }

  private func transportError(
    _ error: URLError, request: URLRequest, started: ContinuousClock.Instant, statusCode: Int?
  ) -> ProviderTransportError {
    let host = request.url?.host ?? "unknown host"
    let port = request.url?.port.map { ":\($0)" } ?? ""
    return ProviderTransportError(
      host: host + port, statusCode: statusCode, elapsed: started.duration(to: .now) / .seconds(1),
      code: error.errorCode, message: error.localizedDescription)
  }

  private func stream(
    _ request: URLRequest,
    resolver: ToolNameResolver,
    storageRequested: Bool,
    sessionID: String,
    emit: @escaping ProviderEventHandler
  ) async throws -> ProviderResponse {
    let delegate = ProviderRedirectDelegate(originalRequest: request)
    let started = ContinuousClock.now
    let bytes: URLSession.AsyncBytes
    let response: URLResponse
    do {
      (bytes, response) = try await session.bytes(for: request, delegate: delegate)
    } catch let error as URLError where error.code != .cancelled {
      throw transportError(error, request: request, started: started, statusCode: nil)
    }
    await ProviderProcessScope.current?.reportTransport("headers", details: [
      "statusCode": (response as? HTTPURLResponse).map { .integer($0.statusCode) } ?? .null,
      "contentType": .string(response.mimeType ?? ""),
      "elapsedSeconds": .number(started.duration(to: .now) / .seconds(1)),
    ], activity: "HTTP headers received; waiting for stream data")
    #if !canImport(FoundationNetworking)
      let urlTask = bytes.task
    #endif
    return try await withTaskCancellationHandler {
      do {
        let result = try await decodedStream(bytes, response: response, resolver: resolver, emit: emit)
        return withStoredCompletion(
          result, request: request, response: response, storageRequested: storageRequested,
          sessionID: sessionID)
      } catch let error as URLError where error.code != .cancelled {
        throw transportError(error, request: request, started: started, statusCode: (response as? HTTPURLResponse)?.statusCode)
      }
    } onCancel: {
      #if !canImport(FoundationNetworking)
        urlTask.cancel()
      #endif
    }
  }

  private func decodedStream(
    _ bytes: URLSession.AsyncBytes,
    response: URLResponse,
    resolver: ToolNameResolver,
    emit: @escaping ProviderEventHandler
  ) async throws -> ProviderResponse {
    guard let http = response as? HTTPURLResponse else {
      throw OpenAICompatibleProviderError.invalidResponse(
        "The provider returned a non-HTTP response.")
    }
    guard (200..<300).contains(http.statusCode) else {
      var body = Data()
      for try await byte in bytes {
        guard body.count < 64 * 1_024 else { break }
        body.append(byte)
      }
      throw httpError(response: http, data: body)
    }

    var hasContent = false
    var completionID: String?
    var reasoningStream = ReasoningStream()
    var usage: TokenUsage?
    var stopReason = ProviderStopReason.unknown
    var toolCalls: [Int: ToolCallAccumulator] = [:]
    var reasoningDetailsSnapshot = ""
    var rawLines: [String] = []
    var rawCharacterCount = 0

    var receivedLine = false
    for try await line in bytes.lines {
      try Task.checkCancellation()
      if !receivedLine {
        receivedLine = true
        await ProviderProcessScope.current?.reportTransport("first_line", details: [
          "lineBytes": .integer(line.utf8.count)
        ], activity: "stream data received; waiting for model output")
      }
      guard line.hasPrefix("data:") else {
        appendRawLine(line, to: &rawLines, characterCount: &rawCharacterCount)
        continue
      }
      let payload = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
      if payload == "[DONE]" { break }
      guard let data = payload.data(using: .utf8) else { continue }
      guard let root = try? decodeRoot(data) else {
        appendRawLine(String(payload), to: &rawLines, characterCount: &rawCharacterCount)
        continue
      }
      if let error = providerError(in: root, response: http) {
        throw error
      }
      if completionID == nil { completionID = root["id"]?.stringValue }
      // Some servers attach usage to every chunk, zero or cumulative until
      // the last one. Only the final figures count, announced once below.
      if let value = try tokenUsage(root) { usage = value }
      guard let choice = root["choices"]?.arrayValue?.first?.objectValue else { continue }
      let delta = choice["delta"]?.objectValue ?? choice["message"]?.objectValue ?? [:]
      var reasoningDelta = decodedReasoning(delta)
      if configuration.baseURL.host?.contains("minimax") == true,
        delta["reasoning_details"] != nil,
        delta["reasoning_content"]?.stringValue?.isEmpty != false,
        delta["reasoning"]?.stringValue?.isEmpty != false
      {
        let snapshot = reasoningDelta
        if snapshot.hasPrefix(reasoningDetailsSnapshot) {
          reasoningDelta = String(snapshot.dropFirst(reasoningDetailsSnapshot.count))
        }
        reasoningDetailsSnapshot = snapshot
      }
      if !reasoningDelta.isEmpty {
        await emitParts(reasoningStream.appendReasoning(reasoningDelta), emit: emit)
      }
      let textDelta = decodedText(delta["content"])
      if !textDelta.isEmpty {
        hasContent = hasContent || !textDelta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        await emitParts(reasoningStream.append(textDelta), emit: emit)
      }
      if delta["tool_calls"]?.arrayValue?.isEmpty == false {
        await emitParts(reasoningStream.flush(), emit: emit)
      }
      for (position, rawCall) in (delta["tool_calls"]?.arrayValue ?? []).enumerated() {
        guard let object = rawCall.objectValue else { continue }
        let function = object["function"]?.objectValue ?? [:]
        let id = object["id"]?.stringValue
        // Compatible endpoints may omit index. Reuse the call's ID, then
        // its array position, rather than starting a new call on every chunk.
        let index: Int
        if let explicit = object["index"]?.intValue {
          index = explicit
        } else if let id, !id.isEmpty {
          index = toolCalls.first(where: { $0.value.id == id })?.key
            ?? (toolCalls[position]?.id.isEmpty != false
              ? position : (toolCalls.keys.max() ?? -1) + 1)
        } else {
          index = position
        }
        let name = function["name"]?.stringValue
        let arguments = function["arguments"]?.stringValue ?? ""
        if let id, !id.isEmpty { toolCalls[index, default: .init()].id = id }
        if let name, !name.isEmpty { toolCalls[index, default: .init()].name = name }
        toolCalls[index, default: .init()].append(arguments)
        let deltaName = name.flatMap(resolver.canonicalName) ?? name ?? ""
        await emit(
          .toolCallDelta(
            ToolCallDelta(
              index: index,
              id: id,
              name: deltaName.isEmpty ? nil : deltaName,
              argumentsFragment: arguments)))
      }
      if let value = choice["finish_reason"]?.stringValue {
        stopReason = ProviderStopReason(value)
      }
    }

    await emitParts(reasoningStream.flush(), emit: emit)
    let completedCalls = try toolCalls.keys.sorted().compactMap { index -> ToolCall? in
      guard let accumulator = toolCalls[index] else { return nil }
      return try accumulator.toolCall(index: index, resolver: resolver)
    }
    if !hasContent,
      completedCalls.isEmpty,
      !rawLines.isEmpty,
      let data = rawLines.joined(separator: "\n").data(using: .utf8)
    {
      do {
        return try await decodedResponse(data, response: http, resolver: resolver, emit: emit)
      } catch let error as ProviderPolicyError {
        throw error
      } catch {
        // Non-JSON stream fragments still count as an empty reply.
      }
    }
    guard hasContent || !completedCalls.isEmpty
      || stopReason == .length
    else {
      throw OpenAICompatibleEmptyReply(
        finishReason: String(describing: stopReason),
        reasoningCharacters: reasoningStream.parts.reduce(0) { count, part in
          if case .reasoning(let text) = part { return count + text.count }
          return count
        }, usage: usage)
    }
    var parts = reasoningStream.parts
    parts.append(contentsOf: completedCalls.map(ContentPart.toolCall))
    if let usage { await emit(.usage(usage)) }
    return ProviderResponse(
      message: AgentMessage(role: .assistant, content: parts),
      usage: usage,
      stopReason: completedCalls.isEmpty ? stopReason : .toolCall,
      completionID: completionID)
  }

  private func emitParts(_ parts: [ContentPart], emit: ProviderEventHandler) async {
    for part in parts {
      switch part {
      case .text(let text): await emit(.textDelta(text))
      case .reasoning(let text): await emit(.reasoningDelta(text))
      default: break
      }
    }
  }

  private func appendRawLine(
    _ line: String,
    to lines: inout [String],
    characterCount: inout Int
  ) {
    guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      characterCount < 32_000
    else { return }
    characterCount += line.count + (lines.isEmpty ? 0 : 1)
    lines.append(line)
  }

  private func openAIMessages(
    _ message: AgentMessage,
    resolver: ToolNameResolver,
    family: ReasoningEffort.APIFamily,
    includesReasoningHistory: Bool
  ) throws -> [JSONValue] {
    if message.role == .tool || !message.toolResults.isEmpty {
      return try message.toolResults.map { result in
        var content = result.content
        // Structured content is for programs; the model reads the text. It is
        // sent only when there is no text to carry the result, so a listing or
        // a file is not paid for twice on every later request.
        let hasText = content.contains { part in
          switch part {
          case .text(let text):
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          case .file(let file):
            return file.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
          case .resource(let resource):
            return resource.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
          default:
            return false
          }
        }
        if !hasText, let structured = result.structuredContent {
          content.append(
            .text("<structured_content>\n\(structured.compactJSONString)\n</structured_content>"))
        }
        return .object([
          "role": .string("tool"),
          "tool_call_id": .string(result.callID),
          "content": try openAIContent(content),
        ])
      }
    }

    var object: [String: JSONValue] = ["role": .string(message.role.rawValue)]
    let visibleParts = message.content.filter { part in
      switch part {
      case .reasoning, .toolCall, .toolResult: false
      default: true
      }
    }
    object["content"] = visibleParts.isEmpty ? .null : try openAIContent(visibleParts)
    if includesReasoningHistory, !message.reasoning.isEmpty {
      if family == .minimax {
        object["content"] = .string(ReasoningText.render(message.content))
      } else {
        // Ollama reads `reasoning`, matching its response field. Sending
        // DeepSeek's field here silently drops tool-loop reasoning history.
        object[family == .ollama ? "reasoning" : "reasoning_content"] = .string(message.reasoning)
      }
    }
    if !message.toolCalls.isEmpty {
      object["tool_calls"] = .array(
        message.toolCalls.map { call in
          .object([
            "id": .string(call.id),
            "type": .string("function"),
            "function": .object([
              "name": .string(resolver.providerName(for: call.name)),
              "arguments": .string(call.arguments.compactJSONString),
            ]),
          ])
        })
    }
    return [.object(object)]
  }

  private func openAIContent(_ parts: [ContentPart]) throws -> JSONValue {
    if parts.count == 1, case .text(let text) = parts[0] { return .string(text) }
    var values: [JSONValue] = []
    for part in parts {
      switch part {
      case .text(let text):
        values.append(.object(["type": .string("text"), "text": .string(text)]))
      case .reasoning, .toolCall, .toolResult:
        continue
      case .image(let image):
        values.append(
          .object([
            "type": .string("image_url"),
            "image_url": .object([
              "url": .string(try encodedURL(image.source, mimeType: image.mimeType)),
              "detail": .string(image.detail.rawValue),
            ]),
          ]))
      case .audio(let audio):
        guard case .data(let data) = audio.source else {
          throw OpenAICompatibleProviderError.unsupportedContent(
            "OpenAI-compatible audio input requires inline data.")
        }
        let format = audio.mimeType.split(separator: "/").last.map(String.init) ?? "wav"
        values.append(
          .object([
            "type": .string("input_audio"),
            "input_audio": .object([
              "data": .string(data.base64EncodedString()),
              "format": .string(format),
            ]),
          ]))
      case .file(let file):
        if let text = file.text {
          values.append(
            .object([
              "type": .string("text"),
              "text": .string("<file name=\"\(file.name)\">\n\(text)\n</file>"),
            ]))
        } else {
          throw OpenAICompatibleProviderError.unsupportedContent(
            "Binary file '\(file.name)' is not supported by Chat Completions.")
        }
      case .resource(let resource):
        if let text = resource.text {
          values.append(
            .object([
              "type": .string("text"),
              "text": .string("<resource uri=\"\(resource.uri)\">\n\(text)\n</resource>"),
            ]))
        } else {
          throw OpenAICompatibleProviderError.unsupportedContent(
            "Binary resource '\(resource.uri)' is not supported by Chat Completions.")
        }
      }
    }
    return .array(values)
  }

  private func encodedURL(_ source: BinarySource, mimeType: String) throws -> String {
    switch source {
    case .url(let url): return url.absoluteString
    case .data(let data): return "data:\(mimeType);base64,\(data.base64EncodedString())"
    }
  }

  private func openAITool(_ definition: ToolDefinition, resolver: ToolNameResolver) -> JSONValue {
    .object([
      "type": .string("function"),
      "function": .object([
        "name": .string(resolver.providerName(for: definition.name)),
        "description": .string(definition.description),
        "parameters": definition.inputSchema,
      ]),
    ])
  }

  private func openAIToolChoice(_ choice: ToolChoice, resolver: ToolNameResolver) -> JSONValue {
    switch choice {
    case .automatic: .string("auto")
    case .none: .string("none")
    case .required: .string("required")
    case .tool(let name):
      .object([
        "type": .string("function"),
        "function": .object(["name": .string(resolver.providerName(for: name))]),
      ])
    }
  }

  private func openAIResponseFormat(_ format: ResponseFormat) -> JSONValue? {
    switch format {
    case .text: nil
    case .jsonObject: .object(["type": .string("json_object")])
    case .jsonSchema(let name, let schema, let strict):
      .object([
        "type": .string("json_schema"),
        "json_schema": .object([
          "name": .string(name),
          "schema": schema,
          "strict": .bool(strict),
        ]),
      ])
    }
  }

  private func agentMessage(
    from payload: [String: JSONValue],
    resolver: ToolNameResolver
  ) throws -> AgentMessage {
    let text = decodedText(payload["content"] ?? payload["text"])
    let reasoning = decodedReasoning(payload)
    var stream = ReasoningStream()
    _ = stream.appendReasoning(reasoning)
    _ = stream.append(text)
    _ = stream.flush()
    var parts = stream.parts
    for (index, raw) in (payload["tool_calls"]?.arrayValue ?? []).enumerated() {
      guard let object = raw.objectValue else { continue }
      let function = object["function"]?.objectValue ?? [:]
      let providerName = function["name"]?.stringValue ?? ""
      let rawArguments = function["arguments"]?.stringValue ?? "{}"
      let arguments = try decodeToolArguments(rawArguments, tool: providerName)
      let canonicalName = resolver.canonicalName(for: providerName) ?? providerName
      guard !canonicalName.isEmpty else {
        throw OpenAICompatibleProviderError.invalidResponse(
          "Provider returned a tool call with an empty name. Arguments: \(rawArguments)")
      }
      let call = ToolCall(
        id: object["id"]?.stringValue ?? "call_\(index)",
        name: canonicalName,
        arguments: arguments)
      parts.append(.toolCall(call))
    }
    return AgentMessage(role: .assistant, content: parts)
  }

  private func decodedReasoning(_ payload: [String: JSONValue]) -> String {
    for key in ["reasoning_content", "reasoning", "thinking"] {
      if let value = payload[key]?.stringValue, !value.isEmpty { return value }
    }
    return (payload["reasoning_details"]?.arrayValue ?? []).compactMap {
      $0.objectValue?["text"]?.stringValue ?? $0.objectValue?["summary"]?.stringValue
    }.joined()
  }

  private func decodedText(_ value: JSONValue?) -> String {
    if let string = value?.stringValue { return string }
    return (value?.arrayValue ?? []).compactMap { part -> String? in
      guard let object = part.objectValue else { return nil }
      return object["text"]?.stringValue
        ?? object["content"]?.stringValue
        ?? object["value"]?.stringValue
    }.joined()
  }

  private func decodeRoot(_ data: Data) throws -> [String: JSONValue] {
    do {
      let root = try JSONDecoder().decode(JSONValue.self, from: data)
      guard let object = root.objectValue else {
        throw OpenAICompatibleProviderError.invalidResponse("Expected a JSON object.")
      }
      return object
    } catch let error as OpenAICompatibleProviderError {
      throw error
    } catch {
      throw OpenAICompatibleProviderError.invalidResponse(
        "The response was not a supported chat-completions payload.")
    }
  }

  private func decodeToolArguments(_ raw: String, tool: String) throws -> JSONValue {
    guard let data = raw.data(using: .utf8),
      let value = try? JSONDecoder().decode(JSONValue.self, from: data),
      value.objectValue != nil
    else {
      throw OpenAICompatibleProviderError.invalidToolArguments(tool: tool, arguments: raw)
    }
    return value
  }

  private func providerError(
    in root: [String: JSONValue], response: HTTPURLResponse?
  ) -> (any Error)? {
    let envelope = root["error"]?.objectValue ?? root
    let billingCode = [envelope["type"]?.stringValue, envelope["code"]?.stringValue]
      .compactMap { $0 }.first { ProviderPolicyError.billingCodes.contains($0) }
    if response?.statusCode == 402 || billingCode != nil {
      return ProviderPolicyError(
        code: billingCode ?? "payment_required",
        message: envelope["message"]?.stringValue ?? "The provider requires payment.",
        statusCode: response?.statusCode, requestID: response?.value(forHTTPHeaderField: "x-request-id"))
    }
    guard let error = root["error"]?.objectValue else { return nil }
    if error["code"]?.stringValue == "cyber_policy" {
      return ProviderPolicyError(
        code: "cyber_policy",
        message: error["message"]?.stringValue
          ?? "The provider rejected this request under its cybersecurity policy.",
        statusCode: response?.statusCode,
        requestID: response?.value(forHTTPHeaderField: "x-request-id"),
        parameter: error["param"]?.stringValue)
    }
    if error["code"]?.stringValue == "focus_budget_exceeded" {
      let message = error["message"]?.stringValue ?? "The provider's focus budget was exceeded."
      return ProviderPolicyError(
        code: "focus_budget_exceeded", message: message, statusCode: response?.statusCode,
        requestID: response?.value(forHTTPHeaderField: "x-request-id"), parameter: "focus_tokens")
    }
    if error["code"]?.stringValue == "context_length_exceeded" {
      let message = error["message"]?.stringValue ?? "The model's context window is full."
      let diagnostic = OpenAICompatibleProviderError.providerFailure(message)
      return ProviderContextLimitError.recognize(diagnostic)
        ?? ProviderContextLimitError(message: message)
    }
    return error["message"]?.stringValue.map { OpenAICompatibleProviderError.providerFailure($0) }
  }

  private func catalog(_ endpoint: String, afterID: String? = nil) async throws -> [String: JSONValue] {
    var url = try endpointURL(endpoint)
    if let afterID {
      guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
        throw OpenAICompatibleProviderError.invalidBaseURL(url.absoluteString)
      }
      components.queryItems = [URLQueryItem(name: "after_id", value: afterID)]
      guard let pageURL = components.url else {
        throw OpenAICompatibleProviderError.invalidBaseURL(url.absoluteString)
      }
      url = pageURL
    }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.timeoutInterval = min(15, max(1, configuration.requestTimeout))
    applyHeaders(to: &request)
    if endpoint == "models", url.host?.lowercased() == "api.anthropic.com",
      request.value(forHTTPHeaderField: "anthropic-version") == nil
    {
      request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
    }
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    do {
      // Catalogs need a total deadline, independent of inference and HTTP idle timeouts.
      let (data, response) = try await withThrowingTaskGroup(
        of: (Data, URLResponse).self
      ) { group in
        group.addTask { [session, request] in try await session.providerData(for: request) }
        group.addTask { [request] in
          try await Task.sleep(for: .seconds(request.timeoutInterval))
          throw URLError(.timedOut)
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw CancellationError() }
        return result
      }
      try validate(response: response, data: data)
      let root = try decodeRoot(data)
      if let error = providerError(in: root, response: response as? HTTPURLResponse) {
        throw error
      }
      return root
    } catch let error as URLError where error.code == .timedOut {
      throw OpenAICompatibleProviderError.providerFailure(
        "Fetching /\(endpoint) timed out after \(Int(request.timeoutInterval))s. "
          + "Check that the server is ready and the provider base URL is correct.")
    }
  }

  private static func speechAcceptHeader(_ responseFormat: String) -> String {
    switch responseFormat.lowercased() {
    case "aac": "audio/aac"
    case "mp3": "audio/mpeg"
    case "wav": "audio/wav"
    case "opus", "ogg": "audio/ogg"
    case "flac": "audio/flac"
    default: "*/*"
    }
  }

  private func tokenUsage(_ root: [String: JSONValue]) throws -> TokenUsage? {
    guard let usage = root["usage"]?.objectValue else { return nil }
    func count(_ value: JSONValue?) throws -> Int? {
      guard let value, value != .null else { return nil }
      guard let count = value.intValue, count >= 0 else {
        throw OpenAICompatibleProviderError.invalidResponse(
          "Token usage must contain nonnegative integers within the supported range.")
      }
      return count
    }
    let input = try count(usage["prompt_tokens"] ?? usage["input_tokens"]) ?? 0
    let output = try count(usage["completion_tokens"] ?? usage["output_tokens"]) ?? 0
    guard !input.addingReportingOverflow(output).overflow else {
      throw OpenAICompatibleProviderError.invalidResponse("Token usage total exceeds the supported range.")
    }
    let promptDetails = (usage["prompt_tokens_details"] ?? usage["input_tokens_details"])?.objectValue
    let completionDetails = (usage["completion_tokens_details"] ?? usage["output_tokens_details"])?.objectValue
    var result = try TokenUsage(
      inputTokens: input,
      outputTokens: output,
      totalTokens: count(usage["total_tokens"]),
      cachedTokens: count(promptDetails?["cached_tokens"]),
      reasoningTokens: count(completionDetails?["reasoning_tokens"]))
    // A replay can deliver many tokens with no new decode interval.
    if output > 0, let times = root["timings"]?.objectValue,
      let speed = times["predicted_per_second"]?.numberValue, speed.isFinite, speed > 0,
      (times["predicted_n"]?.intValue ?? output) > 0
    {
      result.serverDecodeTokensPerSecond = speed
    }
    return result
  }

  private func validate(response: URLResponse, data: Data) throws {
    guard let http = response as? HTTPURLResponse else {
      throw OpenAICompatibleProviderError.invalidResponse(
        "The provider returned a non-HTTP response.")
    }
    guard (200..<300).contains(http.statusCode) else {
      throw httpError(response: http, data: data)
    }
  }

  private func httpError(response: HTTPURLResponse, data: Data) -> any Error {
    if let root = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue,
      let error = providerError(in: root, response: response)
    {
      if error is ProviderPolicyError || error is ProviderContextLimitError { return error }
      return OpenAICompatibleProviderError.httpError(
        statusCode: response.statusCode, message: error.localizedDescription)
    }
    if response.statusCode == 402 {
      return ProviderPolicyError(
        code: "payment_required", message: "The provider requires payment.", statusCode: 402)
    }
    let body =
      String(data: data, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return OpenAICompatibleProviderError.httpError(
      statusCode: response.statusCode,
      message: body.isEmpty ? "Request failed." : String(body.prefix(1_000)))
  }
}

public enum OpenAICompatibleProviderError: LocalizedError, Equatable, Sendable {
  case invalidBaseURL(String)
  case missingModel
  case emptyResponse
  case invalidResponse(String)
  case providerFailure(String)
  case invalidToolArguments(tool: String, arguments: String)
  case unsupportedContent(String)
  case httpError(statusCode: Int, message: String)

  public var errorDescription: String? {
    switch self {
    case .invalidBaseURL(let value):
      "Invalid OpenAI-compatible base URL: \(value)"
    case .missingModel:
      "Select a model for this endpoint before sending a message."
    case .emptyResponse:
      "The provider returned an empty response."
    case .invalidResponse(let message), .providerFailure(let message),
      .unsupportedContent(let message):
      message
    case .invalidToolArguments(let tool, let arguments):
      "Provider returned invalid JSON arguments for '\(tool)': \(arguments)"
    case .httpError(let statusCode, let message):
      "Provider returned HTTP \(statusCode): \(message)"
    }
  }
}

extension OpenAICompatibleProviderError: ProviderHTTPFailure {
  public var httpStatusCode: Int? {
    guard case .httpError(let status, _) = self else { return nil }
    return status
  }
}

extension OpenAICompatibleProviderError: ProviderToolCallError {
  public var toolCallRepairMessage: String? {
    guard case .invalidToolArguments(let tool, let arguments) = self else { return nil }
    return "Tool call rejected: invalid JSON arguments for \(tool.prefix(100)). "
      + "No tools from that response were executed. Send a corrected call with a JSON object "
      + "matching the tool's schema, or explain the blocker.\n"
      + "Rejected arguments (up to 1000 characters):\n\(arguments.prefix(1_000))"
  }
}

private struct ToolCallAccumulator {
  var id = ""
  var name = ""
  private var fragments: [String] = []

  mutating func append(_ fragment: String) {
    if !fragment.isEmpty { fragments.append(fragment) }
  }

  /// Merges a freshly arrived `arguments` string into whatever the accumulator
  /// already has. OpenAI streams `arguments` as JSON fragments that form a
  /// valid object only when concatenated (`{"text":` then `"hi"}` then `}`).
  /// Some OpenAI-compatible endpoints — notably MiniMax-M3 — instead re-send
  /// the full tool-call JSON in every chunk. Only replace an incomplete buffer
  /// when the snapshot includes that prefix: a standalone object can also be
  /// an ordinary fragment inside a string, array, or nested argument object.
  static func merge(_ existing: String, with fragment: String) -> String {
    if fragment.isEmpty { return existing }
    if existing.isEmpty { return fragment }
    let combined = existing + fragment
    if Self.jsonObject(combined) != nil { return combined }
    if fragment.hasPrefix(existing), Self.jsonObject(fragment) != nil { return fragment }
    if Self.jsonObject(existing) != nil {
      if Self.jsonObject(fragment) != nil { return fragment }
      if existing.hasPrefix(fragment) { return existing }
    }
    return combined
  }

  private static func jsonObject(_ text: String) -> JSONValue? {
    guard let data = text.data(using: .utf8),
      let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
      decoded.objectValue != nil
    else { return nil }
    return decoded
  }

  func toolCall(index: Int, resolver: ToolNameResolver) throws -> ToolCall {
    let raw = fragments.isEmpty ? "{}" : fragments.joined()
    // Valid concatenated deltas always win: even a fragment sharing the
    // current prefix can be a nested object rather than a full snapshot.
    let decoded: JSONValue
    if let object = Self.jsonObject(raw) {
      decoded = object
    } else if fragments.count > 1,
      // A truncated stream without a closing brace cannot contain a complete snapshot.
      raw.utf8.contains(UInt8(ascii: "}")),
      let snapshot = Self.jsonObject(fragments.reduce("", Self.merge))
    {
      decoded = snapshot
    } else {
      throw OpenAICompatibleProviderError.invalidToolArguments(tool: name, arguments: raw)
    }
    let canonicalName = resolver.canonicalName(for: name) ?? name
    guard !canonicalName.isEmpty else {
      throw OpenAICompatibleProviderError.invalidResponse(
        "Provider streamed a tool call with an empty name. Arguments: \(raw)")
    }
    return ToolCall(
      id: id.isEmpty ? "call_\(index)" : id,
      name: canonicalName,
      arguments: decoded)
  }
}

extension ProviderStopReason {
  fileprivate init(_ rawValue: String?) {
    switch rawValue {
    case "stop": self = .stop
    case "length", "max_tokens": self = .length
    case "tool_calls", "function_call": self = .toolCall
    case "content_filter": self = .contentFilter
    case "cancelled": self = .cancelled
    default: self = .unknown
    }
  }
}

/// Only a reply with nothing in it is a repairable turn; an empty HTTP body is
/// still a transport failure.
public struct OpenAICompatibleEmptyReply: ProviderEmptyResponseError, LocalizedError {
  public var finishReason: String? = nil
  public var reasoningCharacters: Int? = nil
  public var usage: TokenUsage? = nil

  public var errorDescription: String? {
    var details: [String] = []
    if let finishReason { details.append("finish_reason: \(finishReason)") }
    if let reasoningCharacters { details.append("reasoning characters: \(reasoningCharacters)") }
    if let usage { details.append("output tokens: \(usage.outputTokens)") }
    return "The provider returned an empty response."
      + (details.isEmpty ? "" : " (\(details.joined(separator: ", ")))")
  }
}
