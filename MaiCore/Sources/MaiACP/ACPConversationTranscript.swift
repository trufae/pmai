import Foundation
import MaiCore

/// A cached, presentation-independent message received over ACP. Local IDs stay
/// stable when a host replaces streamed chunks with its authoritative snapshot.
public struct ACPConversationMessage: Codable, Identifiable, Equatable, Sendable {
  public var id: UUID
  public var role: String
  public var text: String
  public var toolID: String?
  public var status: String?
  public var toolName: String?
  public var toolInput: JSONValue?
  public var createdAt: Date?
  public var remoteID: String?
  public var toolTiming: ToolRunTiming?
  public var toolActivity: String?
  public var isPinned: Bool
  public var rating: MessageRating?
  public var hasToolCalls: Bool
  public var replyMetrics: ReplyMetrics?

  public init(
    id: UUID = UUID(), role: String, text: String, toolID: String? = nil,
    status: String? = nil, toolName: String? = nil, toolInput: JSONValue? = nil,
    createdAt: Date? = Date(), remoteID: String? = nil, toolTiming: ToolRunTiming? = nil,
    toolActivity: String? = nil, isPinned: Bool = false, rating: MessageRating? = nil,
    hasToolCalls: Bool = false, replyMetrics: ReplyMetrics? = nil
  ) {
    self.id = id
    self.role = role
    self.text = text
    self.toolID = toolID
    self.status = status
    self.toolName = toolName
    self.toolInput = toolInput
    self.createdAt = createdAt
    self.remoteID = remoteID
    self.toolTiming = toolTiming
    self.toolActivity = toolActivity
    self.isPinned = isPinned
    self.rating = rating
    self.hasToolCalls = hasToolCalls
    self.replyMetrics = replyMetrics
  }

  private enum CodingKeys: String, CodingKey {
    case id, role, text, toolID, status, toolName, toolInput, createdAt, remoteID, toolTiming, toolActivity, isPinned
    case rating, hasToolCalls, replyMetrics
  }

  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    // Early mobile caches used host message IDs as local IDs.
    id = try values.decodeIfPresent(String.self, forKey: .id).flatMap(UUID.init(uuidString:)) ?? UUID()
    role = try values.decode(String.self, forKey: .role)
    text = try values.decode(String.self, forKey: .text)
    toolID = try values.decodeIfPresent(String.self, forKey: .toolID)
    status = try values.decodeIfPresent(String.self, forKey: .status)
    toolName = try values.decodeIfPresent(String.self, forKey: .toolName)
    toolInput = try values.decodeIfPresent(JSONValue.self, forKey: .toolInput)
    createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt)
    remoteID = try values.decodeIfPresent(String.self, forKey: .remoteID)
    toolTiming = try values.decodeIfPresent(ToolRunTiming.self, forKey: .toolTiming)
    toolActivity = try values.decodeIfPresent(String.self, forKey: .toolActivity)
    rating = try values.decodeIfPresent(MessageRating.self, forKey: .rating)
    replyMetrics = try values.decodeIfPresent(ReplyMetrics.self, forKey: .replyMetrics)
    hasToolCalls = try values.decodeIfPresent(Bool.self, forKey: .hasToolCalls) ?? false
    isPinned = try values.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
  }
}

public enum ACPConversationTranscript {
  /// Presents persisted pmai messages before a live session is available.
  public static func saved(_ transcript: [AgentMessage]) -> [ACPConversationMessage] {
    var messages: [ACPConversationMessage] = []
    apply(snapshot(transcript), to: &messages)
    return messages
  }

  public static func snapshot(
    _ transcript: [AgentMessage], toolInputs: [String: JSONValue] = [:],
    timings: [String: ToolRunTiming] = [:], activities: [String: String] = [:],
    live: [ACPConversationMessage] = []
  ) -> JSONValue {
    var messages: [JSONValue] = []
    var calls: [String: ToolCall] = [:]
    for message in transcript {
      for call in message.toolCalls { calls[call.id] = call }
      if message.role == .tool {
        for result in message.toolResults {
          let call = calls[result.callID]
          messages.append(.object([
            "remoteID": .string(message.id + "/" + result.callID), "role": .string("tool"),
            "toolID": .string(result.callID), "toolName": .string(call?.name ?? "Tool"),
            "toolInput": toolInputs[result.callID] ?? call?.arguments ?? .null,
            "status": .string(result.isError ? "failed" : "completed"), "text": .string(result.text),
            "_pmaiTiming": timingJSON(timings[result.callID]),
            "_pmaiToolActivity": (activities[result.callID] ?? call?.activityLabel).map(JSONValue.string) ?? .null,
          ]))
        }
      } else if message.role == .user || message.role == .assistant {
        if !message.reasoning.isEmpty, message.role == .assistant {
          messages.append(.object([
            "remoteID": .string(message.id + "/thought"), "role": .string("thought"),
            "text": .string(message.reasoning),
          ]))
        }
        if !message.text.isEmpty {
          var entry: [String: JSONValue] = [
            "remoteID": .string(message.id), "role": .string(message.role.rawValue),
            "text": .string(message.text), "pinned": .bool(message.isPinned),
            "rating": message.rating.map { .string($0.rawValue) } ?? .null,
            "hasToolCalls": .bool(!message.toolCalls.isEmpty),
          ]
          if let metrics = message.replyMetrics {
            entry["_pmaiReplyMetrics"] = .object([
              "elapsedSeconds": .number(metrics.elapsedSeconds),
              "tokensPerSecond": metrics.tokensPerSecond.map(JSONValue.number) ?? .null,
              "tokensEstimated": .bool(metrics.tokensEstimated),
            ])
          }
          messages.append(.object(entry))
        }
      }
    }
    messages += live.map { message in
      .object([
        "remoteID": .string(message.remoteID ?? message.id.uuidString), "role": .string(message.role),
        "text": .string(message.text), "toolID": message.toolID.map(JSONValue.string) ?? .null,
        "toolName": message.toolName.map(JSONValue.string) ?? .null, "toolInput": message.toolInput ?? .null,
        "status": message.status.map(JSONValue.string) ?? .null, "_pmaiTiming": timingJSON(message.toolTiming),
        "_pmaiToolActivity": message.toolActivity.map(JSONValue.string) ?? .null,
      ])
    }
    return .object(["sessionUpdate": .string("_pmai/message_snapshot"), "messages": .array(messages)])
  }

  /// Reduces standard ACP transcript events and pmai snapshots. Connection state,
  /// permissions, persistence, and rendering belong to the caller.
  public static func apply(_ update: JSONValue, to messages: inout [ACPConversationMessage]) {
    guard let object = update.objectValue, let kind = object["sessionUpdate"]?.stringValue else { return }
    switch kind {
    case "_pmai/message_snapshot":
      let previous = Dictionary(messages.compactMap { message in
        message.remoteID.map { ($0, (id: message.id, metrics: message.replyMetrics)) }
      }, uniquingKeysWith: { first, _ in first })
      let tools = Dictionary(messages.compactMap { message in
        message.toolID.map { ($0, message.id) }
      }, uniquingKeysWith: { first, _ in first })
      let snapshot: [ACPConversationMessage] = (object["messages"]?.arrayValue ?? []).compactMap { value in
        guard let fields = value.objectValue, let remoteID = fields["remoteID"]?.stringValue,
          let role = fields["role"]?.stringValue, let text = fields["text"]?.stringValue else { return nil }
        return ACPConversationMessage(
          id: previous[remoteID]?.id ?? fields["toolID"]?.stringValue.flatMap { tools[$0] } ?? UUID(),
          role: role, text: text,
          toolID: fields["toolID"]?.stringValue, status: fields["status"]?.stringValue,
          toolName: fields["toolName"]?.stringValue, toolInput: fields["toolInput"],
          createdAt: fields["created"]?.numberValue.map { Date(timeIntervalSince1970: $0 / 1000) },
          remoteID: remoteID, toolTiming: timing(from: fields["_pmaiTiming"]),
          toolActivity: fields["_pmaiToolActivity"]?.stringValue, isPinned: fields["pinned"]?.boolValue == true,
          rating: fields["rating"]?.stringValue.flatMap(MessageRating.init(rawValue:)),
          hasToolCalls: fields["hasToolCalls"]?.boolValue == true,
          replyMetrics: replyMetrics(from: fields["_pmaiReplyMetrics"]) ?? previous[remoteID]?.metrics)
      }
      if object["preserveHistory"]?.boolValue == true {
        // OpenCode's active context can omit earlier messages or content parts.
        // Keep confirmed cached history; replace optimistic local rows with the
        // server's identified messages so submitted prompts aren't duplicated.
        messages.removeAll { $0.remoteID == nil }
        var indices = Dictionary(messages.enumerated().compactMap { index, message in
          message.remoteID.map { ($0, index) }
        }, uniquingKeysWith: { first, _ in first })
        for message in snapshot {
          guard let remoteID = message.remoteID else { continue }
          if let index = indices[remoteID] {
            messages[index] = message
          } else {
            indices[remoteID] = messages.count
            messages.append(message)
          }
        }
      } else {
        messages = snapshot
      }
    case "user_message_chunk", "agent_message_chunk", "agent_thought_chunk":
      let role = kind == "user_message_chunk" ? "user" : kind == "agent_message_chunk" ? "assistant" : "thought"
      let text = ACP.ContentBlock.text(from: object["content"])
      guard !text.isEmpty else { return }
      if role == "user", let id = object["messageId"]?.stringValue {
        if !messages.contains(where: { $0.remoteID == id }) {
          messages.append(.init(role: role, text: text, remoteID: id))
        }
        return
      }
      if let last = messages.indices.last, messages[last].role == role {
        // Old hosts can echo a complete prompt without a message ID on resume.
        if role == "user", messages[last].text == text { return }
        messages[last].text += text
      } else { messages.append(.init(role: role, text: text)) }
    case "tool_call", "tool_call_update":
      guard let id = object["toolCallId"]?.stringValue else { return }
      let content = ACP.ContentBlock.text(from: object["content"])
      if let index = messages.firstIndex(where: { $0.toolID == id }) {
        if !content.isEmpty { messages[index].text += "\n" + content }
        if let status = object["status"]?.stringValue { messages[index].status = status }
        if let name = object["name"]?.stringValue ?? object["title"]?.stringValue {
          messages[index].toolName = name
        }
        if let input = object["rawInput"] { messages[index].toolInput = input }
        if let timing = timing(from: object["_pmaiTiming"]) { messages[index].toolTiming = timing }
        if let activity = object["_pmaiToolActivity"] { messages[index].toolActivity = activity.stringValue }
      } else {
        messages.append(.init(role: "tool",
          text: [object["title"]?.stringValue ?? "Tool", content].filter { !$0.isEmpty }.joined(separator: "\n"),
          toolID: id, status: object["status"]?.stringValue,
          toolName: object["name"]?.stringValue ?? object["title"]?.stringValue,
          toolInput: object["rawInput"], toolTiming: timing(from: object["_pmaiTiming"]),
          toolActivity: object["_pmaiToolActivity"]?.stringValue))
      }
    case "plan":
      let text = (object["entries"]?.arrayValue ?? []).compactMap {
        $0.objectValue?["content"]?.stringValue
      }.joined(separator: "\n")
      if !text.isEmpty { messages.append(.init(role: "plan", text: text)) }
    default: break
    }
  }

  private static func replyMetrics(from value: JSONValue?) -> ReplyMetrics? {
    guard let fields = value?.objectValue, let elapsed = fields["elapsedSeconds"]?.numberValue,
      elapsed.isFinite, elapsed >= 0 else { return nil }
    let speed = fields["tokensPerSecond"]?.numberValue.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    return ReplyMetrics(elapsedSeconds: elapsed, tokensPerSecond: speed,
      tokensEstimated: fields["tokensEstimated"]?.boolValue == true)
  }

  public static func timingJSON(_ timing: ToolRunTiming?) -> JSONValue {
    guard let timing else { return .null }
    return .object([
      "start": .number(timing.startedAt.timeIntervalSince1970),
      "end": timing.finishedAt.map { .number($0.timeIntervalSince1970) } ?? .null,
    ])
  }

  private static func timing(from value: JSONValue?) -> ToolRunTiming? {
    guard let fields = value?.objectValue, let start = fields["start"]?.numberValue,
      start.isFinite, start >= 0 else { return nil }
    let end = fields["end"]?.numberValue
    if let end, !end.isFinite || end < start { return nil }
    return .init(startedAt: Date(timeIntervalSince1970: start),
      finishedAt: end.map { Date(timeIntervalSince1970: $0) })
  }

  public static func toolUpdate(
    _ call: ToolCall, kind: ACP.Update, timing: ToolRunTiming?
  ) -> JSONValue {
    .object([
      "sessionUpdate": .string(kind.rawValue), "toolCallId": .string(call.id),
      "title": .string(call.name), "name": .string(call.name),
      "rawInput": call.arguments, "status": .string("in_progress"),
      "_pmaiTiming": timingJSON(timing),
      "_pmaiToolActivity": call.activityLabel.map(JSONValue.string) ?? .null,
    ])
  }

  public static func toolFinished(_ result: ToolResult, timing: ToolRunTiming?) -> JSONValue {
    .object([
      "sessionUpdate": .string(ACP.Update.toolCallUpdate.rawValue),
      "toolCallId": .string(result.callID),
      "status": .string(result.isError ? "failed" : "completed"),
      "_pmaiTiming": timingJSON(timing),
      "content": .array([
        .object(["type": .string("content"), "content": ACP.ContentBlock.text(result.text).json]),
      ]),
    ])
  }
}
