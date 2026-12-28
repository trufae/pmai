import Foundation

/// A host presents one decision at a time. Indices on the wire are zero based.
public struct UserQuestion: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable { case confirm, select, multi, text }
  public struct Option: Codable, Equatable, Sendable {
    public let label: String
    public let description: String?
  }
  public let title: String?
  public let question: String
  public let type: Kind
  public let options: [Option]?
  public let recommended: Int?

  public var choices: [Option] {
    type == .confirm ? [.init(label: "Yes", description: nil), .init(label: "No", description: nil)]
      : options ?? []
  }

  public func validate() throws {
    func valid(_ text: String, _ limit: Int) -> Bool {
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= limit
        && !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    guard valid(question, 1024), title.map({ valid($0, 128) }) ?? true,
      (type == .select || type == .multi ? (2...12).contains(choices.count) : options == nil),
      recommended.map(choices.indices.contains) ?? true,
      Set(choices.map { $0.label.trimmingCharacters(in: .whitespaces).lowercased() }).count == choices.count,
      choices.allSatisfy({ valid($0.label, 128) && ($0.description.map { valid($0, 512) } ?? true) })
    else { throw Invalid("Use short, single-line questions and 2–12 distinct options for select/multi only. recommended is a zero-based index.") }
  }

  public enum Answer: Codable, Equatable, Sendable {
    case selected([Int])
    case text(String)
    case skipped
  }

  public func result(_ answer: Answer) throws -> JSONValue {
    switch answer {
    case .skipped: return .object(["skipped": .bool(true)])
    case .text(let value) where type != .confirm && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
      return .object(["text": .string(value)])
    case .selected(let indices) where !indices.isEmpty && (type == .multi || indices.count == 1)
      && Set(indices).count == indices.count && indices.allSatisfy(choices.indices.contains):
      return .object(["selected": .array(indices.sorted().map { .string(choices[$0].label) })])
    default: throw Invalid("Choose a valid answer or skip this question.")
    }
  }

  struct Invalid: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
  }
}

public struct AskUserTool: AgentTool {
  public typealias Handler = @Sendable (UserQuestion, AgentEventContext) async throws -> UserQuestion.Answer
  private let ask: Handler
  public init(ask: @escaping Handler) { self.ask = ask }
  public static let name = "ask_user"
  public var definition: ToolDefinition { Self.schema }
  public static let schema = ToolDefinition(name: name,
    description: "Ask only for unresolved user decisions. Group 1–5 questions. Never use for permissions.",
    inputSchema: JSONValue(json: [
      "type": "object", "required": ["questions"], "properties": [
        "questions": ["type": "array", "description": "Each: question, type (confirm/select/multi/text), optional title, options [{label,description?}] for select/multi, recommended index (0-based).",
          "items": ["type": "object", "required": ["question", "type"], "properties": [
            "title": ["type": "string"], "question": ["type": "string"],
            "type": ["type": "string", "enum": ["confirm", "select", "multi", "text"]],
            "recommended": ["type": "integer"],
            "options": ["type": "array", "items": ["type": "object", "required": ["label"],
              "properties": ["label": ["type": "string"], "description": ["type": "string"]]]]
          ]]
        ]
      ]
    ] as [String: Any]), annotations: .init(title: "Ask user", readOnly: true, openWorld: false, approval: .automatic))

  static func matches(_ call: ToolCall) -> Bool {
    call.name == name || (call.name == ToolProxy.callName &&
      ToolProxy.requestedToolName(in: call.arguments.objectValue ?? [:]) == name)
  }

  public func call(arguments: JSONValue, context: ToolExecutionContext) async throws -> ToolOutput {
    guard context.run.depth == 0,
      let array = arguments.objectValue?["questions"]?.arrayValue, (1...5).contains(array.count),
      let questions = try? JSONDecoder().decode([UserQuestion].self, from: JSONEncoder().encode(array))
    else { throw UserQuestion.Invalid("Expected 1–5 questions with question and type on an interactive root run.") }
    for question in questions { try question.validate() }
    var answers: [JSONValue] = []
    for question in questions {
      try Task.checkCancellation()
      let answer = try await ask(question, context.run)
      try Task.checkCancellation()
      answers.append(try question.result(answer))
    }
    let result = JSONValue.object(["answers": .array(answers)])
    return ToolOutput(content: [.text(result.compactJSONString)], structuredContent: result)
  }
}

extension UserQuestion {
  public var displayText: String {
    var lines = [title, question].compactMap { $0 }
    for (index, option) in choices.enumerated() {
      lines.append("\(index + 1). " + option.label + (recommended == index ? " (recommended)" : "")
        + (option.description.map { " — " + $0 } ?? ""))
    }
    return lines.joined(separator: "\n")
  }

  /// Numbered text controls are one based. A leading "=" forces a literal reply.
  public func parse(_ input: String) throws -> Answer {
    let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let answer: Answer
    if type == .text || value.hasPrefix("=") {
      answer = .text(value.hasPrefix("=") ? String(value.dropFirst()) : value)
    } else if type == .confirm, ["yes", "y", "no", "n"].contains(value.lowercased()) {
      answer = .selected([value.lowercased().hasPrefix("y") ? 0 : 1])
    } else if value.allSatisfy({ $0.isNumber || $0 == "," || $0.isWhitespace }) {
      answer = .selected(try value.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map {
        guard let n = Int($0), n > 0 else { throw Invalid("Invalid choice number.") }
        return n - 1
      })
    } else if let index = choices.firstIndex(where: { $0.label.lowercased() == value.lowercased() }) {
      answer = .selected([index])
    } else {
      answer = .text(value)
    }
    _ = try result(answer)
    return answer
  }
}
