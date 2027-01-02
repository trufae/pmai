import Foundation

public struct ProviderID: RawRepresentable, Codable, Hashable, Sendable,
  ExpressibleByStringLiteral, CustomStringConvertible
{
  public let rawValue: String

  public init(rawValue: String) { self.rawValue = rawValue }
  public init(_ rawValue: String) { self.init(rawValue: rawValue) }
  public init(stringLiteral value: String) { self.init(value) }
  public var description: String { rawValue }

  public static let hello: ProviderID = "hello"
  public static let openAI: ProviderID = "openai"
}

public struct ProviderCapabilities: OptionSet, Codable, Hashable, Sendable {
  public let rawValue: UInt

  public init(rawValue: UInt) { self.rawValue = rawValue }

  public static let streaming = ProviderCapabilities(rawValue: 1 << 0)
  public static let nativeToolCalling = ProviderCapabilities(rawValue: 1 << 1)
  public static let imageInput = ProviderCapabilities(rawValue: 1 << 2)
  public static let reasoning = ProviderCapabilities(rawValue: 1 << 3)
  public static let structuredOutput = ProviderCapabilities(rawValue: 1 << 4)
  public static let audioInput = ProviderCapabilities(rawValue: 1 << 5)
  public static let fileInput = ProviderCapabilities(rawValue: 1 << 6)
  /// Classifies the next tool; cannot generate chat text or arbitrary arguments.
  public static let toolDecision = ProviderCapabilities(rawValue: 1 << 7)
  /// Prefer discovery over inherited direct schemas when the host enables the tool proxy.
  public static let compactToolCatalog = ProviderCapabilities(rawValue: 1 << 8)
  public static let audioOutput = ProviderCapabilities(rawValue: 1 << 9)
  /// Runs tools internally and returns a completed agent turn. Hosts delegate
  /// the tool loop and surface its completed answer directly.
  public static let managedToolLoop = ProviderCapabilities(rawValue: 1 << 10)
  /// Can summarize on a separate provider connection while a turn is active.
  public static let backgroundCompaction = ProviderCapabilities(rawValue: 1 << 11)
  /// Accepts an independent token budget for reasoning.
  public static let thinkingBudget = ProviderCapabilities(rawValue: 1 << 12)
  /// Can classify effort by itself or alongside a tool decision.
  package static let effortDecision = ProviderCapabilities(rawValue: 1 << 13)
  /// Dedicated speech endpoints, independent of chat audio modalities.
  public static let transcription = ProviderCapabilities(rawValue: 1 << 14)
  public static let speechSynthesis = ProviderCapabilities(rawValue: 1 << 15)
}

public struct ProviderDescriptor: Codable, Equatable, Sendable {
  public var id: ProviderID
  public var displayName: String
  public var capabilities: ProviderCapabilities
  public var defaultModel: String?

  public init(
    id: ProviderID,
    displayName: String,
    capabilities: ProviderCapabilities = [],
    defaultModel: String? = nil
  ) {
    self.id = id
    self.displayName = displayName
    self.capabilities = capabilities
    self.defaultModel = defaultModel
  }
}

public struct ModelDescriptor: Codable, Equatable, Identifiable, Sendable {
  public var id: String
  public var displayName: String
  public var ownedBy: String?
  public var capabilities: ProviderCapabilities
  /// Modalities explicitly declared by the model catalog. Nil means unknown.
  public var inputModalities: Set<String>?
  public var outputModalities: Set<String>?
  public var contextWindow: Int?
  public var voices: [String]?
  public var pricing: ModelPricing?

  public init(
    id: String,
    displayName: String? = nil,
    ownedBy: String? = nil,
    capabilities: ProviderCapabilities = [],
    inputModalities: Set<String>? = nil,
    outputModalities: Set<String>? = nil,
    contextWindow: Int? = nil,
    voices: [String]? = nil,
    pricing: ModelPricing? = nil
  ) {
    self.id = id
    self.displayName = displayName ?? id
    self.ownedBy = ownedBy
    self.capabilities = capabilities
    self.inputModalities = inputModalities
    self.outputModalities = outputModalities
    self.contextWindow = contextWindow
    self.voices = voices
    self.pricing = pricing
  }

  private enum CodingKeys: String, CodingKey {
    case id, displayName, ownedBy, capabilities, inputModalities, outputModalities, contextWindow, voices, pricing
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let id = try container.decode(String.self, forKey: .id)
    self.init(
      id: id,
      displayName: try container.decodeIfPresent(String.self, forKey: .displayName),
      ownedBy: try container.decodeIfPresent(String.self, forKey: .ownedBy),
      capabilities: try container.decodeIfPresent(
        ProviderCapabilities.self, forKey: .capabilities) ?? [],
      inputModalities: try container.decodeIfPresent(
        Set<String>.self, forKey: .inputModalities),
      outputModalities: try container.decodeIfPresent(Set<String>.self, forKey: .outputModalities),
      contextWindow: try container.decodeIfPresent(Int.self, forKey: .contextWindow),
      voices: try container.decodeIfPresent([String].self, forKey: .voices),
      pricing: try container.decodeIfPresent(ModelPricing.self, forKey: .pricing))
  }
}

public enum JSONValue: Codable, Equatable, Sendable {
  case object([String: JSONValue])
  case array([JSONValue])
  case string(String)
  case integer(Int)
  case number(Double)
  case bool(Bool)
  case null

  public init(json: Any) {
    guard
      let data = try? JSONSerialization.data(withJSONObject: json, options: [.fragmentsAllowed]),
      let value = try? JSONDecoder().decode(JSONValue.self, from: data)
    else {
      self = .null
      return
    }
    self = value
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Int.self) {
      self = .integer(value)
    } else if let value = try? container.decode(Double.self) {
      self = .number(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([String: JSONValue].self) {
      self = .object(value)
    } else if let value = try? container.decode([JSONValue].self) {
      self = .array(value)
    } else {
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription: "Unsupported JSON value.")
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .object(let value): try container.encode(value)
    case .array(let value): try container.encode(value)
    case .string(let value): try container.encode(value)
    case .integer(let value): try container.encode(value)
    case .number(let value): try container.encode(value)
    case .bool(let value): try container.encode(value)
    case .null: try container.encodeNil()
    }
  }

  public static func object(_ pairs: (String, JSONValue)...) -> JSONValue {
    .object(Dictionary(uniqueKeysWithValues: pairs))
  }

  public var objectValue: [String: JSONValue]? {
    guard case .object(let value) = self else { return nil }
    return value
  }

  public var stringValue: String? {
    guard case .string(let value) = self else { return nil }
    return value
  }

  public var arrayValue: [JSONValue]? {
    guard case .array(let value) = self else { return nil }
    return value
  }

  public var intValue: Int? {
    switch self {
    case .integer(let value): value
    case .number(let value): Int(exactly: value)
    default: nil
    }
  }

  public var boolValue: Bool? {
    guard case .bool(let value) = self else { return nil }
    return value
  }

  public var numberValue: Double? {
    switch self {
    case .integer(let value): Double(value)
    case .number(let value): value
    default: nil
    }
  }

  public var coercedStringValue: String {
    switch self {
    case .string(let value): value
    case .integer(let value): String(value)
    case .number(let value): String(value)
    case .bool(let value): value ? "true" : "false"
    case .object, .array: compactJSONString
    case .null: ""
    }
  }

  public var coercedNumberValue: Double? {
    numberValue
      ?? stringValue.flatMap {
        Double($0.trimmingCharacters(in: .whitespacesAndNewlines))
      }
  }

  public var coercedBoolValue: Bool? {
    if let boolValue { return boolValue }
    if intValue == 0 { return false }
    if intValue == 1 { return true }
    switch stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "true", "1", "yes", "on": return true
    case "false", "0", "no", "off": return false
    default: return nil
    }
  }

  public var jsonObject: Any {
    switch self {
    case .object(let value): value.mapValues(\.jsonObject)
    case .array(let value): value.map(\.jsonObject)
    case .string(let value): value
    case .integer(let value): value
    case .number(let value): value
    case .bool(let value): value
    case .null: NSNull()
    }
  }

  /// Keys are sorted so the same value renders the same way every time: a
  /// tool result that reaches the model through this text must not change
  /// between requests, or the server's prompt cache misses from that message on.
  public var compactJSONString: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(self),
      let string = String(data: data, encoding: .utf8)
    else { return "null" }
    return string
  }
}

public enum AgentRole: String, Codable, Sendable {
  case system
  case developer
  case user
  case assistant
  case tool
}

public enum ImageDetail: String, Codable, Sendable {
  case automatic = "auto"
  case low
  case high
}

public enum BinarySource: Codable, Equatable, Sendable {
  case data(Data)
  case url(URL)
}

public struct ImageContent: Codable, Equatable, Sendable {
  public var source: BinarySource
  public var mimeType: String
  public var name: String?
  public var width: Int?
  public var height: Int?
  public var detail: ImageDetail

  public init(
    source: BinarySource,
    mimeType: String,
    name: String? = nil,
    width: Int? = nil,
    height: Int? = nil,
    detail: ImageDetail = .automatic
  ) {
    self.source = source
    self.mimeType = mimeType
    self.name = name
    self.width = width
    self.height = height
    self.detail = detail
  }
}

public struct FileContent: Codable, Equatable, Sendable {
  public var source: BinarySource?
  public var text: String?
  public var mimeType: String
  public var name: String

  public init(
    name: String,
    mimeType: String,
    source: BinarySource? = nil,
    text: String? = nil
  ) {
    self.source = source
    self.text = text
    self.mimeType = mimeType
    self.name = name
  }
}

public struct AudioContent: Codable, Equatable, Sendable {
  public var source: BinarySource
  public var mimeType: String
  public var name: String?

  public init(source: BinarySource, mimeType: String, name: String? = nil) {
    self.source = source
    self.mimeType = mimeType
    self.name = name
  }
}

public struct ResourceContent: Codable, Equatable, Sendable {
  public var uri: String
  public var name: String?
  public var mimeType: String?
  public var text: String?
  public var blob: Data?

  public init(
    uri: String,
    name: String? = nil,
    mimeType: String? = nil,
    text: String? = nil,
    blob: Data? = nil
  ) {
    self.uri = uri
    self.name = name
    self.mimeType = mimeType
    self.text = text
    self.blob = blob
  }
}

public struct ToolCall: Codable, Equatable, Identifiable, Sendable {
  public var id: String
  public var name: String
  public var arguments: JSONValue
  /// A short, model-supplied explanation for display.
  public var purpose: String?
  public var progress: ToolCallProgress?

  public init(
    id: String, name: String, arguments: JSONValue, purpose: String? = nil,
    progress: ToolCallProgress? = nil
  ) {
    self.id = id
    self.name = name
    self.arguments = arguments
    self.purpose = purpose
    self.progress = progress
  }

  public var activityLabel: String? { ToolCallProgress.activityLabel(progress, purpose: purpose) }
  package var displayPurpose: String? { ToolCallProgress.activityLabel(nil, purpose: purpose) }
}

public struct ToolCallProgress: Codable, Equatable, Sendable {
  public var toolCall: Int
  public var modelTurn: Int
  /// Live display only. Keep the run's generation rate out of saved tool calls.
  package var modelSpeed: String?

  private enum CodingKeys: String, CodingKey { case toolCall, modelTurn }

  public init(toolCall: Int, modelTurn: Int) {
    self.toolCall = toolCall
    self.modelTurn = modelTurn
  }

  public var label: String { "Tool \(toolCall) · Loop \(modelTurn)" }

  public static func activityLabel(_ progress: Self?, purpose: String?) -> String? {
    let purpose = purpose.map { ToolResultPreview.safeLine($0, maximumLength: 160) }
      .flatMap { AgentTooling.firstNonEmpty($0) }
    let parts = [progress?.label, purpose].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }
}

public struct ToolResult: Codable, Equatable, Sendable {
  public var callID: String
  public var content: [ContentPart]
  public var structuredContent: JSONValue?
  public var isError: Bool
  /// Copied from the tool definition for result display; does not change model input.
  public var importance: ToolResultImportance

  public init(
    callID: String,
    content: [ContentPart],
    structuredContent: JSONValue? = nil,
    isError: Bool = false,
    importance: ToolResultImportance = .normal
  ) {
    self.callID = callID
    self.content = content
    self.structuredContent = structuredContent
    self.isError = isError
    self.importance = importance
  }

  public init(
    callID: String, text: String, isError: Bool = false,
    importance: ToolResultImportance = .normal
  ) {
    self.init(callID: callID, content: [.text(text)], isError: isError, importance: importance)
  }

  private enum CodingKeys: String, CodingKey {
    case callID, content, structuredContent, isError, importance
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      callID: try container.decode(String.self, forKey: .callID),
      content: try container.decode([ContentPart].self, forKey: .content),
      structuredContent: try container.decodeIfPresent(JSONValue.self, forKey: .structuredContent),
      isError: try container.decode(Bool.self, forKey: .isError),
      importance: try container.decodeIfPresent(ToolResultImportance.self, forKey: .importance)
        ?? .normal)
  }

  public var text: String {
    content.compactMap(\.textValue).joined(separator: "\n")
  }
}

public enum ContentPart: Codable, Equatable, Sendable {
  case text(String)
  case image(ImageContent)
  case file(FileContent)
  case audio(AudioContent)
  case resource(ResourceContent)
  case reasoning(String)
  case toolCall(ToolCall)
  case toolResult(ToolResult)

  public var textValue: String? {
    switch self {
    case .text(let value), .reasoning(let value): value
    case .file(let value): value.text
    case .resource(let value): value.text
    case .toolResult(let value): value.text
    case .image, .audio, .toolCall: nil
    }
  }
}

public enum MessageRating: String, Codable, Sendable {
  case good, bad

  public var emoji: String { self == .good ? "👍" : "👎" }
}

public struct StoredChatCompletion: Codable, Equatable, Sendable {
  public let id: String
  public let provider: ProviderID
  public let endpoint: URL
  public let sessionID: String

  public init(id: String, provider: ProviderID, endpoint: URL, sessionID: String) {
    self.id = id
    self.provider = provider
    self.endpoint = endpoint
    self.sessionID = sessionID
  }
}

public struct AgentMessage: Codable, Equatable, PinnableMessage, Sendable {
  public var id: String
  public var role: AgentRole
  public var content: [ContentPart]
  public var isPinned: Bool = false
  /// Opaque protocol items that must accompany a replayed assistant turn.
  /// Providers own their keys; hosts persist them with the message.
  public var providerState: [String: JSONValue]? = nil
  var autoModelSelection: AutoModelSelection? = nil
  var autoEffortSelection: AutoEffortSelection? = nil
  public var context: AgentMessageContext? = nil
  public var rating: MessageRating? = nil
  public var storedCompletion: StoredChatCompletion? = nil
  public var replyMetrics: ReplyMetrics?
  /// The visible part of a reply after an interrupted turn.
  public var isPartialReply = false

  public init(
    id: String = UUID().uuidString,
    role: AgentRole,
    content: [ContentPart],
    isPinned: Bool = false
  ) {
    self.id = id
    self.role = role
    self.content = content
    self.isPinned = isPinned
  }

  private enum CodingKeys: String, CodingKey {
    case id, role, content, providerState, isPinned, context, rating, storedCompletion
    case isPartialReply, autoModelSelection, autoEffortSelection, replyMetrics
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    role = try container.decode(AgentRole.self, forKey: .role)
    content = try container.decode([ContentPart].self, forKey: .content)
    providerState = try container.decodeIfPresent([String: JSONValue].self, forKey: .providerState)
    context = try container.decodeIfPresent(AgentMessageContext.self, forKey: .context)
    rating = try container.decodeIfPresent(MessageRating.self, forKey: .rating)
    storedCompletion = try container.decodeIfPresent(StoredChatCompletion.self, forKey: .storedCompletion)
    replyMetrics = try container.decodeIfPresent(ReplyMetrics.self, forKey: .replyMetrics)
    autoEffortSelection = try container.decodeIfPresent(AutoEffortSelection.self, forKey: .autoEffortSelection)
    autoModelSelection = try container.decodeIfPresent(AutoModelSelection.self, forKey: .autoModelSelection)
    isPartialReply = try container.decodeIfPresent(Bool.self, forKey: .isPartialReply) ?? false
    isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(role, forKey: .role)
    try container.encode(content, forKey: .content)
    try container.encodeIfPresent(providerState, forKey: .providerState)
    try container.encodeIfPresent(context, forKey: .context)
    try container.encodeIfPresent(rating, forKey: .rating)
    try container.encodeIfPresent(storedCompletion, forKey: .storedCompletion)
    try container.encodeIfPresent(replyMetrics, forKey: .replyMetrics)
    try container.encodeIfPresent(autoEffortSelection, forKey: .autoEffortSelection)
    try container.encodeIfPresent(autoModelSelection, forKey: .autoModelSelection)
    if isPartialReply { try container.encode(true, forKey: .isPartialReply) }
    if isPinned { try container.encode(true, forKey: .isPinned) }
  }

  public init(id: String = UUID().uuidString, role: AgentRole, content: String) {
    self.init(id: id, role: role, content: [.text(content)])
  }

  public static func system(_ content: String) -> AgentMessage {
    AgentMessage(role: .system, content: content)
  }

  public static func developer(_ content: String) -> AgentMessage {
    AgentMessage(role: .developer, content: content)
  }

  public static func user(_ content: String) -> AgentMessage {
    AgentMessage(role: .user, content: content)
  }

  public static func assistant(_ content: String) -> AgentMessage {
    AgentMessage(role: .assistant, content: content)
  }

  public var text: String {
    content.compactMap { part -> String? in
      switch part {
      case .text(let value): value
      case .file(let value): value.text
      case .resource(let value): value.text
      default: nil
      }
    }.joined(separator: "\n")
  }

  public var reasoning: String {
    content.compactMap { part in
      guard case .reasoning(let value) = part else { return nil }
      return value
    }.joined()
  }

  public var imageInputCount: Int {
    content.reduce(0) { count, part in
      if case .image = part { count + 1 } else { count }
    }
  }

  public var toolCalls: [ToolCall] {
    content.compactMap { part in
      guard case .toolCall(let value) = part else { return nil }
      return value
    }
  }

  public var toolResults: [ToolResult] {
    content.compactMap { part in
      guard case .toolResult(let value) = part else { return nil }
      return value
    }
  }

  public mutating func appendText(_ text: String) {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return }
    if let index = content.firstIndex(where: { if case .text = $0 { true } else { false } }),
      case .text(let existing) = content[index]
    {
      content[index] = .text(existing.isEmpty ? value : "\(existing)\n\n\(value)")
    } else {
      content.insert(.text(value), at: 0)
    }
  }
}

public struct TokenUsage: Codable, Equatable, Sendable {
  public var inputTokens: Int
  public var outputTokens: Int
  public var totalTokens: Int
  public var cachedTokens: Int?
  public var reasoningTokens: Int?
  /// Backend decode only. This may exclude prompt processing and replay.
  public var serverDecodeTokensPerSecond: Double?
  /// True when the numbers were estimated from text length because the
  /// provider reported no usage. Hosts show such counts with a `~`.
  public var isEstimated: Bool

  public init(
    inputTokens: Int,
    outputTokens: Int,
    totalTokens: Int? = nil,
    cachedTokens: Int? = nil,
    reasoningTokens: Int? = nil,
    isEstimated: Bool = false
  ) {
    self.inputTokens = inputTokens
    self.outputTokens = outputTokens
    self.totalTokens = totalTokens ?? inputTokens + outputTokens
    self.cachedTokens = cachedTokens
    self.reasoningTokens = reasoningTokens
    self.isEstimated = isEstimated
  }

  /// Usage guessed from text length, for a call whose provider reported none.
  public static func estimated(inputTokens: Int, outputTokens: Int) -> TokenUsage {
    TokenUsage(inputTokens: inputTokens, outputTokens: outputTokens, isEstimated: true)
  }

  private enum CodingKeys: String, CodingKey {
    case inputTokens, outputTokens, totalTokens, cachedTokens, reasoningTokens, isEstimated
    case serverDecodeTokensPerSecond
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      inputTokens: try container.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0,
      outputTokens: try container.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0,
      totalTokens: try container.decodeIfPresent(Int.self, forKey: .totalTokens),
      cachedTokens: try container.decodeIfPresent(Int.self, forKey: .cachedTokens),
      reasoningTokens: try container.decodeIfPresent(Int.self, forKey: .reasoningTokens),
      isEstimated: try container.decodeIfPresent(Bool.self, forKey: .isEstimated) ?? false)
    serverDecodeTokensPerSecond = try container.decodeIfPresent(Double.self, forKey: .serverDecodeTokensPerSecond)
  }
}

public struct ToolCallDelta: Codable, Equatable, Sendable {
  public var index: Int
  public var id: String?
  public var name: String?
  public var argumentsFragment: String

  public init(index: Int, id: String? = nil, name: String? = nil, argumentsFragment: String = "") {
    self.index = index
    self.id = id
    self.name = name
    self.argumentsFragment = argumentsFragment
  }
}

public enum ProviderEvent: Codable, Equatable, Sendable {
  case textDelta(String)
  case reasoningDelta(String)
  case toolCallDelta(ToolCallDelta)
  /// Activity already executed by an agent provider; never execute it again.
  case toolStarted(ToolCall)
  /// Updated metadata or complete arguments for an already running remote tool.
  case toolUpdated(ToolCall)
  case toolFinished(ToolResult)
  /// The call's token usage, sent once per call when the provider reports
  /// it — after the last delta of a stream — so a host may add these up.
  case usage(TokenUsage)
  /// Current context occupancy; replaces the previous snapshot.
  case contextUsage(ContextUsage)
}

public enum ProviderStopReason: String, Codable, Sendable {
  case stop
  case length
  case toolCall
  case contentFilter
  case cancelled
  case unknown
}

public enum ToolChoice: Codable, Equatable, Sendable {
  case automatic
  case none
  case required
  case tool(String)

  public init(from decoder: Decoder) throws {
    let value = try JSONValue(from: decoder)
    if let string = value.stringValue {
      switch string {
      case "auto", "automatic": self = .automatic
      case "none": self = .none
      case "required": self = .required
      default:
        throw DecodingError.dataCorrupted(
          .init(
            codingPath: decoder.codingPath, debugDescription: "Unknown tool choice '\(string)'."))
      }
      return
    }
    if let name = value.objectValue?["tool"]?.stringValue {
      self = .tool(name)
      return
    }
    throw DecodingError.dataCorrupted(
      .init(codingPath: decoder.codingPath, debugDescription: "Invalid tool choice."))
  }

  public func encode(to encoder: Encoder) throws {
    switch self {
    case .automatic: try JSONValue.string("auto").encode(to: encoder)
    case .none: try JSONValue.string("none").encode(to: encoder)
    case .required: try JSONValue.string("required").encode(to: encoder)
    case .tool(let name): try JSONValue.object(["tool": .string(name)]).encode(to: encoder)
    }
  }
}

public enum ToolCallingStrategy: String, Codable, Equatable, Sendable {
  case off
  case automatic
  case native
  case text
  case xml
  case json
}

public enum ResponseFormat: Codable, Equatable, Sendable {
  case text
  case jsonObject
  case jsonSchema(name: String, schema: JSONValue, strict: Bool)

  public init(from decoder: Decoder) throws {
    let value = try JSONValue(from: decoder)
    if let string = value.stringValue {
      switch string {
      case "text": self = .text
      case "json", "jsonObject": self = .jsonObject
      default:
        throw DecodingError.dataCorrupted(
          .init(codingPath: decoder.codingPath, debugDescription: "Unknown response format."))
      }
      return
    }
    guard let object = value.objectValue,
      object["type"]?.stringValue == "jsonSchema",
      let name = object["name"]?.stringValue,
      let schema = object["schema"]
    else {
      throw DecodingError.dataCorrupted(
        .init(codingPath: decoder.codingPath, debugDescription: "Invalid response format."))
    }
    self = .jsonSchema(name: name, schema: schema, strict: object["strict"]?.boolValue ?? true)
  }

  public func encode(to encoder: Encoder) throws {
    switch self {
    case .text:
      try JSONValue.string("text").encode(to: encoder)
    case .jsonObject:
      try JSONValue.string("jsonObject").encode(to: encoder)
    case .jsonSchema(let name, let schema, let strict):
      try JSONValue.object([
        "type": .string("jsonSchema"),
        "name": .string(name),
        "schema": schema,
        "strict": .bool(strict),
      ]).encode(to: encoder)
    }
  }
}

public struct GenerationOptions: Codable, Equatable, Sendable {
  public var temperature: Double?
  public var maxOutputTokens: Int?
  /// Total model context, including its reply. Harness-only; never sent as an API option.
  public var contextWindowTokens: Int?
  /// Local harness option. A missing value keeps ordinary tool output.
  public var indexedSources: Bool?
  /// A `ReasoningEffort` name (`automatic`, `disabled`, `minimal` … `max`), which the runtime turns into a
  /// system prompt section and a provider into the fields its API family
  /// understands; or a provider's own value, sent as `reasoning_effort` as it
  /// is.
  public var reasoningEffort: String?
  /// Optional selector for automatic effort. "local" uses no inference.
  public var effortModel: String?
  /// Optional reasoning token limit. Zero requests thinking off.
  public var thinkingBudget: Int?
  /// Extra guidance for the system prompt that goes with the effort, as
  /// `/set effort LEVEL TEXT` sets it.
  public var reasoningGuidance: String?
  public var includeStreamUsage: Bool
  public var additional: [String: JSONValue]

  public init(
    temperature: Double? = nil,
    maxOutputTokens: Int? = nil,
    contextWindowTokens: Int? = nil,
    indexedSources: Bool? = nil,
    reasoningEffort: String? = nil,
    effortModel: String? = nil,
    thinkingBudget: Int? = nil,
    reasoningGuidance: String? = nil,
    includeStreamUsage: Bool = true,
    additional: [String: JSONValue] = [:]
  ) {
    self.temperature = temperature
    self.maxOutputTokens = maxOutputTokens
    self.indexedSources = indexedSources
    self.contextWindowTokens = contextWindowTokens.flatMap { $0 > 0 ? $0 : nil }
    self.reasoningEffort = reasoningEffort
    self.effortModel = effortModel
    self.thinkingBudget = thinkingBudget.flatMap { $0 >= 0 ? $0 : nil }
    self.reasoningGuidance = reasoningGuidance
    self.includeStreamUsage = includeStreamUsage
    self.additional = additional
  }

  private enum CodingKeys: String, CodingKey {
    case temperature, maxOutputTokens, contextWindowTokens, indexedSources, reasoningEffort, effortModel,
      thinkingBudget, reasoningGuidance, includeStreamUsage
    case additional
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      temperature: try container.decodeIfPresent(Double.self, forKey: .temperature),
      maxOutputTokens: try container.decodeIfPresent(Int.self, forKey: .maxOutputTokens),
      contextWindowTokens: try container.decodeIfPresent(Int.self, forKey: .contextWindowTokens),
      indexedSources: try container.decodeIfPresent(Bool.self, forKey: .indexedSources),
      reasoningEffort: try container.decodeIfPresent(String.self, forKey: .reasoningEffort),
      effortModel: try container.decodeIfPresent(String.self, forKey: .effortModel),
      thinkingBudget: try container.decodeIfPresent(Int.self, forKey: .thinkingBudget),
      reasoningGuidance: try container.decodeIfPresent(String.self, forKey: .reasoningGuidance),
      includeStreamUsage: try container.decodeIfPresent(Bool.self, forKey: .includeStreamUsage)
        ?? true,
      additional: try container.decodeIfPresent(
        [String: JSONValue].self,
        forKey: .additional) ?? [:])
  }
}

public struct ProviderRequest: Codable, Sendable {
  public var approvalReview: ToolApprovalReview? = nil
  package var selectsEffort: Bool?
  public var model: String
  public var messages: [AgentMessage]
  public var tools: [ToolDefinition]
  public var toolChoice: ToolChoice
  public var responseFormat: ResponseFormat
  public var options: GenerationOptions
  public var stream: Bool
  /// The session of the chat this request belongs to (see `ChatSession`), for
  /// transports whose headers carry it (`{{session}}` in a configured
  /// header). Nil for a request outside any chat, such as a one-shot prompt.
  public var sessionID: String?

  public init(
    model: String,
    messages: [AgentMessage],
    tools: [ToolDefinition] = [],
    toolChoice: ToolChoice = .automatic,
    responseFormat: ResponseFormat = .text,
    options: GenerationOptions = .init(),
    stream: Bool = true,
    sessionID: String? = nil
  ) {
    self.model = model
    self.messages = messages
    self.tools = tools
    self.toolChoice = toolChoice
    self.responseFormat = responseFormat
    self.options = options
    self.stream = stream
    self.sessionID = sessionID
  }
}

public struct ProviderResponse: Codable, Equatable, Sendable {
  public var completionID: String?
  public var contextUsage: ContextUsage?
  public var message: AgentMessage
  public var usage: TokenUsage?
  public var stopReason: ProviderStopReason
  public var toolDecision: ToolChoice?
  package var selectedEffort: ReasoningEffort?

  public init(
    message: AgentMessage,
    usage: TokenUsage? = nil,
    stopReason: ProviderStopReason = .unknown,
    toolDecision: ToolChoice? = nil,
    contextUsage: ContextUsage? = nil,
    completionID: String? = nil
  ) {
    self.completionID = completionID
    self.message = message
    self.usage = usage
    self.stopReason = stopReason
    self.toolDecision = toolDecision
    self.contextUsage = contextUsage
  }

  public var reasoning: String { message.reasoning }
}

/// How much one run may do. Reaching a limit is not an error: the run stops
/// at its next turn boundary with `AgentResult.interruption` set and a
/// transcript a host can continue from, so a long task is paused, not lost.
public struct AgentRunLimits: Codable, Equatable, Sendable {
  public static let defaultMaxToolCalls = 0
  public static let defaultMaxModelTurns = 0

  /// Model turns allowed per run. Zero leaves the turn count unlimited.
  public var maxModelTurns: Int
  /// Tool calls allowed per prompt. Zero leaves the tool count unlimited.
  public var maxToolCalls: Int
  /// Children that may run at once per parent process. Excess children wait
  /// in the `queued` state for a slot instead of being refused.
  public var maxSubagents: Int
  public var maxSubagentDepth: Int
  public var maxTotalTokens: Int?
  /// Wall-clock seconds the whole run, children included, may take. Nil
  /// leaves it open-ended.
  public var maxSeconds: Int?
  /// Default seconds per captured shell call. Nil uses the tool-source setting.
  public var runTimeoutSeconds: Int?

  public init(
    maxModelTurns: Int = defaultMaxModelTurns,
    maxToolCalls: Int = defaultMaxToolCalls,
    maxSubagents: Int = 5,
    maxSubagentDepth: Int = 5,
    maxTotalTokens: Int? = nil,
    maxSeconds: Int? = nil,
    runTimeoutSeconds: Int? = nil
  ) {
    self.maxModelTurns = max(0, maxModelTurns)
    self.maxToolCalls = max(0, maxToolCalls)
    self.maxSubagents = max(0, maxSubagents)
    self.maxSubagentDepth = max(0, maxSubagentDepth)
    self.maxTotalTokens = maxTotalTokens.map { max(1, $0) }
    self.maxSeconds = maxSeconds.flatMap { $0 > 0 ? $0 : nil }
    self.runTimeoutSeconds = runTimeoutSeconds.map { max(1, $0) }
  }

  public func remainingToolCalls(used: Int) -> Int {
    maxToolCalls == 0 ? Int.max : max(0, maxToolCalls - used)
  }

  func allowsModelTurn(used: Int) -> Bool {
    maxModelTurns == 0 || used < maxModelTurns
  }

  private enum CodingKeys: String, CodingKey {
    case maxModelTurns, maxToolCalls, maxSubagents, maxSubagentDepth, maxTotalTokens, maxSeconds
    case runTimeoutSeconds
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      maxModelTurns: try container.decodeIfPresent(Int.self, forKey: .maxModelTurns)
        ?? Self.defaultMaxModelTurns,
      maxToolCalls: try container.decodeIfPresent(Int.self, forKey: .maxToolCalls)
        ?? Self.defaultMaxToolCalls,
      maxSubagents: try container.decodeIfPresent(Int.self, forKey: .maxSubagents) ?? 5,
      maxSubagentDepth: try container.decodeIfPresent(Int.self, forKey: .maxSubagentDepth) ?? 5,
      maxTotalTokens: try container.decodeIfPresent(Int.self, forKey: .maxTotalTokens),
      maxSeconds: try container.decodeIfPresent(Int.self, forKey: .maxSeconds),
      runTimeoutSeconds: try container.decodeIfPresent(Int.self, forKey: .runTimeoutSeconds))
  }
}

/// What to do when a model call fails for a reason that is not the run's own
/// doing — a dropped connection, a 5xx, a rate limit. The call is repeated
/// after `delaySeconds`, up to `attempts` more times, before the run fails.
public struct AgentRetryPolicy: Codable, Equatable, Sendable {
  public static let defaultAttempts = 2
  public static let defaultDelaySeconds = 5.0

  /// Extra tries after the first failure. Zero fails on the first error.
  public var attempts: Int
  public var delaySeconds: Double

  public init(attempts: Int = defaultAttempts, delaySeconds: Double = defaultDelaySeconds) {
    self.attempts = max(0, attempts)
    self.delaySeconds = max(0, delaySeconds)
  }

  /// Never retry, for callers that want the first error immediately.
  public static let none = AgentRetryPolicy(attempts: 0, delaySeconds: 0)

  private enum CodingKeys: String, CodingKey { case attempts, delaySeconds }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      attempts: try container.decodeIfPresent(Int.self, forKey: .attempts) ?? Self.defaultAttempts,
      delaySeconds: try container.decodeIfPresent(Double.self, forKey: .delaySeconds)
        ?? Self.defaultDelaySeconds)
  }
}

/// Context strategy. Cache mode preserves the retained prefix and can drop
/// dispensable suffix messages. Size prunes earlier reads; smart, tools and
/// adaptive (the default) build disposable summaries while retaining saved history.
/// Rolling builds a bounded working view without waiting for a model summary.
public enum AgentContextMode: String, CaseIterable, Codable, Equatable, Sendable {
  case cache
  case size
  case smart
  case tools
  case adaptive
  case rolling
  case inline
  case toolLoop = "tool-loop"
  case toolLoopSummary = "tool-loop-summary"

  var focusesToolLoops: Bool { self == .toolLoop || self == .toolLoopSummary }

  var usesWorkingContext: Bool {
    self == .smart || self == .adaptive || self == .rolling || self == .inline || focusesToolLoops
  }
}

public struct AgentAutocompact: Codable, Equatable, Sendable {
  /// Automatic compaction threshold for an agent that does not set one.
  public static let defaultTokens = 65_536

  /// Estimated tokens at which the host asks whether to prune tool output,
  /// summarize, keep context, or stop. Defaults to 64k tokens; zero disables
  /// this prompt. Automatic file-read pruning in `context: size` is independent.
  public var tokens: Int
  /// Recent exchanges retained verbatim during summarization. Nil reserves
  /// a quarter of the trigger, capped at 8k tokens; zero keeps only the newest
  /// exchange. The latest user request is always kept.
  public var preserveRecentTokens: Int?
  /// Prepare an adaptive working brief concurrently before context pressure.
  public var background: Bool

  public init(
    tokens: Int = AgentAutocompact.defaultTokens, preserveRecentTokens: Int? = nil,
    background: Bool = true
  ) {
    self.tokens = max(0, tokens)
    self.preserveRecentTokens = preserveRecentTokens.map { max(0, $0) }
    self.background = background
  }

  public var isEnabled: Bool { tokens > 0 }
  public var recentTokenBudget: Int { preserveRecentTokens ?? min(8_000, tokens / 4) }

  private enum CodingKeys: String, CodingKey { case tokens, preserveRecentTokens, background }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      tokens: try container.decodeIfPresent(Int.self, forKey: .tokens)
        ?? AgentAutocompact.defaultTokens,
      preserveRecentTokens: try container.decodeIfPresent(Int.self, forKey: .preserveRecentTokens),
      background: try container.decodeIfPresent(Bool.self, forKey: .background) ?? true)
  }
}

/// Why a run stopped before the model gave a final answer. The transcript in
/// the result ends at a turn boundary — a user message or the results of the
/// last tool calls — so running it again picks the task up where it paused.
public enum AgentRunInterruption: Equatable, Sendable {
  /// `limits.maxModelTurns` was reached.
  case modelTurns(limit: Int)
  /// `limits.maxToolCalls` was reached in a host that pauses for a decision.
  case toolCalls(limit: Int)
  /// `limits.maxTotalTokens` was reached.
  case totalTokens(limit: Int)
  /// `limits.maxSeconds` passed.
  case time(limitSeconds: Int)

  /// `model turn limit (50) reached`
  public var summary: String {
    switch self {
    case .modelTurns(let limit): "model turn limit (\(limit)) reached"
    case .toolCalls(let limit): "tool call limit (\(limit)) reached"
    case .totalTokens(let limit): "token budget (\(limit)) spent"
    case .time(let seconds): "time limit (\(ModelUsageFormat.duration(Double(seconds)))) reached"
    }
  }

  /// The `/set` key a person would raise to get further in one go.
  public var settingKey: String {
    switch self {
    case .modelTurns: "limits.maxModelTurns"
    case .toolCalls: "limits.maxToolCalls"
    case .totalTokens: "limits.maxTotalTokens"
    case .time: "limits.maxSeconds"
    }
  }

  public var doubledLimit: Int {
    let limit: Int
    switch self {
    case .modelTurns(let value), .toolCalls(let value), .totalTokens(let value), .time(let value):
      limit = value
    }
    return limit > Int.max / 2 ? Int.max : limit * 2
  }

  public func extend(_ limits: inout AgentRunLimits) {
    switch self {
    case .modelTurns: limits.maxModelTurns = doubledLimit
    case .toolCalls: limits.maxToolCalls = doubledLimit
    case .totalTokens: limits.maxTotalTokens = doubledLimit
    case .time: limits.maxSeconds = doubledLimit
    }
  }

  public func disable(_ limits: inout AgentRunLimits) {
    switch self {
    case .modelTurns: limits.maxModelTurns = 0
    case .toolCalls: limits.maxToolCalls = 0
    case .totalTokens: limits.maxTotalTokens = nil
    case .time: limits.maxSeconds = nil
    }
  }

  /// A turn budget is a checkpoint: continuing costs nothing but another
  /// budget. Time and token caps are what a person set to stop the spend,
  /// so a host should not continue past them on its own.
  public var isCheckpoint: Bool {
    if case .modelTurns = self { return true }
    return false
  }
}

public struct AgentDefinition: Codable, Equatable, Identifiable, Sendable {
  public var id: String
  public var displayName: String
  /// What this agent is for, in one line. People read it when picking a setup;
  /// a delegating model reads it to choose an agent for a task, so write it as
  /// a capability ("reads code and finds definitions"), not as a label.
  public var description: String
  /// Disabled agents stay in the file but are hidden from pickers and are never
  /// offered as subagents, so a setup can be parked without deleting it.
  public var isEnabled: Bool
  public var instructions: String
  /// Name of the reusable system prompt that supplies `instructions`.
  public var systemPrompt: String?
  /// Nil enables runtime context; false keeps the configured system prompt alone.
  public var systemContext: Bool?
  public var autoModelMode: AutoModelMode?
  public var provider: ProviderID
  public var model: String
  public var toolNames: Set<String>
  public var toolGroupNames: Set<String>
  public var subagentNames: Set<String>
  public var stream: Bool
  public var limits: AgentRunLimits
  public var toolChoice: ToolChoice
  public var responseFormat: ResponseFormat
  public var options: GenerationOptions
  public var toolCallingStrategy: ToolCallingStrategy
  public var useToolProxy: Bool
  public var useSystemOne: Bool
  /// With the proxy on, the tools still offered natively; nil means
  /// `ToolProxy.defaultExposedNames`, an empty set hides them all.
  public var proxyExposedTools: Set<String>?
  public var toolPolicy: AgentToolPolicy
  /// Whether this agent runs its tools itself or delegates them to a child.
  public var toolDelegation: AgentToolDelegation
  /// How failed model calls are repeated before the run gives up.
  public var retry: AgentRetryPolicy
  /// When the runtime summarizes the older part of a conversation by itself.
  public var autocompact: AgentAutocompact
  /// Keep messages as sent (cache), prune old file bodies (size), or prepare
  /// a fresh working context (smart), or summarize only old tool results (tools).
  public var context: AgentContextMode

  public init(
    id: String,
    displayName: String? = nil,
    description: String = "",
    isEnabled: Bool = true,
    instructions: String = SystemPrompt.defaultInstructions,
    systemPrompt: String? = nil,
    systemContext: Bool? = nil,
    autoModelMode: AutoModelMode? = nil,
    provider: ProviderID,
    model: String,
    toolNames: Set<String> = [],
    toolGroupNames: Set<String> = [],
    subagentNames: Set<String> = [],
    stream: Bool = true,
    limits: AgentRunLimits = .init(),
    toolChoice: ToolChoice = .automatic,
    responseFormat: ResponseFormat = .text,
    options: GenerationOptions = .init(),
    toolCallingStrategy: ToolCallingStrategy = .automatic,
    useToolProxy: Bool = true,
    useSystemOne: Bool = false,
    proxyExposedTools: Set<String>? = nil,
    toolPolicy: AgentToolPolicy = .init(),
    toolDelegation: AgentToolDelegation = .inline,
    retry: AgentRetryPolicy = .init(),
    autocompact: AgentAutocompact = .init(),
    context: AgentContextMode = .adaptive
  ) {
    self.id = id
    self.displayName = displayName ?? id
    self.description = description.trimmingCharacters(in: .whitespacesAndNewlines)
    self.isEnabled = isEnabled
    self.instructions = instructions
    self.systemPrompt = systemPrompt
    self.systemContext = systemContext
    self.autoModelMode = autoModelMode
    self.provider = provider
    self.model = model
    self.toolNames = toolNames
    self.toolGroupNames = toolGroupNames
    self.subagentNames = subagentNames
    self.stream = stream
    self.limits = limits
    self.toolChoice = toolChoice
    self.responseFormat = responseFormat
    self.options = options
    self.toolCallingStrategy = toolCallingStrategy
    self.useToolProxy = useToolProxy
    self.useSystemOne = useSystemOne
    self.proxyExposedTools = proxyExposedTools
    self.toolPolicy = toolPolicy
    self.toolDelegation = toolDelegation
    self.retry = retry
    self.autocompact = autocompact
    self.context = context
  }

  private enum CodingKeys: String, CodingKey {
    case id, displayName, instructions, systemPrompt, systemContext, provider, model, toolNames,
      toolGroupNames, subagentNames, stream, limits
    case toolChoice, responseFormat, options, toolCallingStrategy, useToolProxy, useSystemOne,
      proxyExposedTools, toolPolicy,
      toolDelegation
    case description
    case isEnabled = "enabled"
    case retry, autocompact, context, autoModelMode
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let id = try container.decode(String.self, forKey: .id)
    self.init(
      id: id,
      displayName: try container.decodeIfPresent(String.self, forKey: .displayName),
      description: try container.decodeIfPresent(String.self, forKey: .description) ?? "",
      isEnabled: try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true,
      instructions: try container.decodeIfPresent(String.self, forKey: .instructions)
        ?? SystemPrompt.defaultInstructions,
      systemPrompt: try container.decodeIfPresent(String.self, forKey: .systemPrompt),
      systemContext: try container.decodeIfPresent(Bool.self, forKey: .systemContext),
      autoModelMode: try container.decodeIfPresent(AutoModelMode.self, forKey: .autoModelMode),
      provider: try container.decode(ProviderID.self, forKey: .provider),
      model: try container.decodeIfPresent(String.self, forKey: .model) ?? "",
      toolNames: try container.decodeIfPresent(Set<String>.self, forKey: .toolNames) ?? [],
      toolGroupNames: try container.decodeIfPresent(Set<String>.self, forKey: .toolGroupNames)
        ?? [],
      subagentNames: try container.decodeIfPresent(Set<String>.self, forKey: .subagentNames) ?? [],
      stream: try container.decodeIfPresent(Bool.self, forKey: .stream) ?? true,
      limits: try container.decodeIfPresent(AgentRunLimits.self, forKey: .limits) ?? .init(),
      toolChoice: try container.decodeIfPresent(ToolChoice.self, forKey: .toolChoice) ?? .automatic,
      responseFormat: try container.decodeIfPresent(ResponseFormat.self, forKey: .responseFormat)
        ?? .text,
      options: try container.decodeIfPresent(GenerationOptions.self, forKey: .options) ?? .init(),
      toolCallingStrategy: try container.decodeIfPresent(
        ToolCallingStrategy.self,
        forKey: .toolCallingStrategy) ?? .automatic,
      useToolProxy: try container.decodeIfPresent(Bool.self, forKey: .useToolProxy) ?? true,
      useSystemOne: try container.decodeIfPresent(Bool.self, forKey: .useSystemOne) ?? false,
      proxyExposedTools: try container.decodeIfPresent(
        Set<String>.self, forKey: .proxyExposedTools),
      toolPolicy: try container.decodeIfPresent(AgentToolPolicy.self, forKey: .toolPolicy) ?? .init(),
      toolDelegation: try container.decodeIfPresent(
        AgentToolDelegation.self,
        forKey: .toolDelegation) ?? .inline,
      retry: try container.decodeIfPresent(AgentRetryPolicy.self, forKey: .retry) ?? .init(),
      autocompact: try container.decodeIfPresent(AgentAutocompact.self, forKey: .autocompact)
        ?? .init(),
      context: try container.decodeIfPresent(AgentContextMode.self, forKey: .context) ?? .adaptive)
  }
}

public struct AgentRequest: Codable, Equatable, Sendable {
  /// Only the coordinator carries this; delegated tasks have their own brief.
  public var goal: AgentGoal? = nil
  /// Role guidance follows the worker's current inference effort, including
  /// live model changes and task-model routing. Nil preserves older requests.
  var isGoalWorker: Bool? = nil
  /// A child's explicit narrowing caps every group and policy override.
  var restrictedToolNames: Set<String>? = nil
  /// Inbox entries held for a later run. New messages still steer this run.
  public var ignoredQueuedMessageIDs: Set<UUID> = []
  public var autoModelMode: AutoModelMode? = nil
  public var autoModelSettings: AutoModelSettings? = nil
  public var agentID: String
  public var provider: ProviderID
  public var model: String
  public var messages: [AgentMessage]
  /// Nil enables runtime context, preserving older saved requests.
  public var systemContext: Bool?
  public var toolNames: Set<String>
  /// Nil keeps source compatibility for callers that construct requests
  /// directly. Hosts set this from the agent profile so runtime-native tool
  /// groups can enforce the same permissions as registered tools.
  public var toolGroupNames: Set<String>?
  public var subagentNames: Set<String>
  public var toolChoice: ToolChoice
  public var responseFormat: ResponseFormat
  public var options: GenerationOptions
  public var limits: AgentRunLimits
  public var stream: Bool
  public var toolCallingStrategy: ToolCallingStrategy
  /// Raw requests keep native SDK behavior; hosts pass the profile's hybrid default.
  public var useToolProxy: Bool
  public var useSystemOne: Bool
  public var proxyExposedTools: Set<String>?
  public var toolPolicy: AgentToolPolicy
  public var toolDelegation: AgentToolDelegation
  public var retry: AgentRetryPolicy
  public var autocompact: AgentAutocompact
  public var context: AgentContextMode
  /// The session of the chat this run belongs to (see `ChatSession`). Every
  /// provider call the run makes, and every child it starts, carries it, so a
  /// header configured with `{{session}}` sends one value for the whole chat.
  public var sessionID: String?

  public init(
    agentID: String = "main",
    provider: ProviderID,
    model: String = "",
    messages: [AgentMessage],
    systemContext: Bool? = nil,
    toolNames: Set<String> = [],
    toolGroupNames: Set<String>? = nil,
    subagentNames: Set<String> = [],
    toolChoice: ToolChoice = .automatic,
    responseFormat: ResponseFormat = .text,
    options: GenerationOptions = .init(),
    limits: AgentRunLimits = .init(),
    stream: Bool = true,
    toolCallingStrategy: ToolCallingStrategy = .automatic,
    useToolProxy: Bool = false,
    useSystemOne: Bool = false,
    proxyExposedTools: Set<String>? = nil,
    toolPolicy: AgentToolPolicy = .init(),
    toolDelegation: AgentToolDelegation = .inline,
    retry: AgentRetryPolicy = .init(),
    autocompact: AgentAutocompact = .init(),
    context: AgentContextMode = .adaptive,
    sessionID: String? = nil
  ) {
    self.agentID = agentID
    self.provider = provider
    self.model = model
    self.messages = messages
    self.systemContext = systemContext
    self.toolNames = toolNames
    self.toolGroupNames = toolGroupNames
    self.subagentNames = subagentNames
    self.toolChoice = toolChoice
    self.responseFormat = responseFormat
    self.options = options
    self.limits = limits
    self.stream = stream
    self.toolCallingStrategy = toolCallingStrategy
    self.useToolProxy = useToolProxy
    self.useSystemOne = useSystemOne
    self.proxyExposedTools = proxyExposedTools
    self.toolPolicy = toolPolicy
    self.toolDelegation = toolDelegation
    self.retry = retry
    self.autocompact = autocompact
    self.context = context
    self.sessionID = sessionID
  }
}

public struct AgentResult: Equatable, Sendable {
  public var goal: AgentGoal? = nil
  /// The model used and why automatic routing picked it, for host presentation.
  public internal(set) var autoModelNotice: String? = nil
  /// Automatic effort levels used during this run, separate from the saved policy.
  public internal(set) var autoEffortNotice: String? = nil
  public var runID: UUID
  public var agentID: String
  public var provider: ProviderID
  public var response: AgentMessage
  public var transcript: [AgentMessage]
  public var usage: TokenUsage?
  /// Combined measurements of this run's response calls. Generation timing
  /// excludes tool execution and child runs; speed uses received answer text.
  public var modelStats: ModelCallStats?
  public var stopReason: ProviderStopReason
  public var modelTurns: Int
  public var toolCalls: Int
  /// Set when a run limit stopped the run before the model answered. The
  /// transcript is complete up to that point and can be run again to go on.
  public var interruption: AgentRunInterruption?

  public init(
    runID: UUID,
    agentID: String,
    provider: ProviderID,
    response: AgentMessage,
    transcript: [AgentMessage],
    usage: TokenUsage?,
    stopReason: ProviderStopReason,
    modelTurns: Int,
    toolCalls: Int,
    interruption: AgentRunInterruption? = nil,
    modelStats: ModelCallStats? = nil
  ) {
    self.runID = runID
    self.agentID = agentID
    self.provider = provider
    self.response = response
    self.transcript = transcript
    self.usage = usage
    self.modelStats = modelStats
    self.stopReason = stopReason
    self.modelTurns = modelTurns
    self.toolCalls = toolCalls
    self.interruption = interruption
  }

  public var reasoning: String { response.reasoning }

  /// True when the model gave its final answer; false when a limit paused it.
  public var isComplete: Bool { interruption == nil }
}

public struct AgentEventContext: Codable, Equatable, Sendable {
  public var runID: UUID
  public var parentRunID: UUID?
  public var agentID: String
  public var depth: Int
  /// The supervisor's short identifier for this run, so hosts can tie an event
  /// to the row `/job` shows. Nil for runs started outside a supervisor.
  public var pid: AgentPID?

  public init(
    runID: UUID,
    parentRunID: UUID?,
    agentID: String,
    depth: Int,
    pid: AgentPID? = nil
  ) {
    self.runID = runID
    self.parentRunID = parentRunID
    self.agentID = agentID
    self.depth = depth
    self.pid = pid
  }
}

public enum AgentEvent: Equatable, Sendable {
  case started(AgentEventContext, ProviderDescriptor)
  /// Advisory information that does not interrupt the run or enter its transcript.
  case warning(AgentEventContext, String)
  case modelStarted(AgentEventContext, turn: Int)
  case provider(AgentEventContext, ProviderEvent)
  case approvalRequested(AgentEventContext, ApprovalRequest)
  case approvalDecided(AgentEventContext, ApprovalDecision)
  case toolStarted(AgentEventContext, ToolCall)
  case toolUpdated(AgentEventContext, ToolCall)
  case toolFinished(AgentEventContext, ToolResult)
  case childStarted(AgentEventContext, child: AgentEventContext)
  /// A child was registered but every subagent slot is taken; it starts on
  /// its own, and reports `childStarted`, when a sibling ends.
  case childQueued(AgentEventContext, child: AgentEventContext)
  case childFinished(AgentEventContext, child: AgentResult)
  /// A message a person queued for this process was appended to its
  /// transcript, between two model turns of a run that was already going.
  case userMessage(AgentEventContext, AgentMessage)
  /// The process edited its own transcript with the context tools before a
  /// model turn; the report says what changed.
  case transcriptEdited(AgentEventContext, AgentTranscriptEditReport)
  /// A model call failed and will be repeated after `delaySeconds`; `attempt`
  /// counts from one up to `limit`.
  case retrying(AgentEventContext, attempt: Int, limit: Int, delaySeconds: Double, error: String)
  /// The conversation is estimated to hold this many tokens, which is past
  /// the agent's autocompact threshold, so a summary is being written. The
  /// outcome arrives as `transcriptEdited` or `compactionFailed`.
  case compactionStarted(AgentEventContext, estimatedTokens: Int)
  /// The summary could not be produced; the run goes on with the transcript
  /// it had.
  case compactionFailed(AgentEventContext, String)
  /// The run ended. `AgentResult.interruption` says whether it answered or a
  /// limit paused it.
  case finished(AgentEventContext, AgentResult)
}

public typealias ProviderEventHandler = @Sendable (ProviderEvent) async -> Void
public typealias AgentEventHandler = @Sendable (AgentEvent) async -> Void
