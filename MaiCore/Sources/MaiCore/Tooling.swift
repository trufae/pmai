import Foundation

public enum ToolApprovalRequirement: String, Codable, Equatable, Sendable {
  case automatic
  case confirm
  case dangerous
}

/// How useful a tool's complete result is to the person following a run.
public enum ToolResultImportance: String, Codable, Sendable {
  case normal
  case important
}

public struct ToolAnnotations: Codable, Equatable, Sendable {
  public var title: String?
  public var readOnly: Bool
  public var destructive: Bool
  public var idempotent: Bool
  public var openWorld: Bool
  /// The host omits and refuses this tool while internet access is disabled.
  public var requiresInternet: Bool
  /// An asynchronous tool call: the run starts it and goes on to the next
  /// call of the same reply instead of waiting for it, so every concurrent
  /// call a reply makes runs at once — `subagent_start` above all, so several
  /// children started in one reply work side by side. Results still join the
  /// transcript in call order. A tool that writes what a later call reads
  /// stays sequential, which is the default.
  public var concurrent: Bool
  public var approval: ToolApprovalRequirement
  /// Important results remain complete when the terminal uses `relevant` output.
  public var resultImportance: ToolResultImportance

  public init(
    title: String? = nil,
    readOnly: Bool = false,
    destructive: Bool = false,
    idempotent: Bool = false,
    openWorld: Bool = true,
    concurrent: Bool = false,
    approval: ToolApprovalRequirement = .confirm,
    resultImportance: ToolResultImportance = .normal,
    requiresInternet: Bool = false
  ) {
    self.title = title
    self.readOnly = readOnly
    self.destructive = destructive
    self.idempotent = idempotent
    self.openWorld = openWorld
    self.requiresInternet = requiresInternet
    self.concurrent = concurrent
    self.approval = approval
    self.resultImportance = resultImportance
  }

  private enum CodingKeys: String, CodingKey {
    case title, readOnly, destructive, idempotent, openWorld, concurrent, approval, resultImportance
    case requiresInternet
  }

  /// Every key is optional on the way in, so annotations written before
  /// newer annotations existed — plugin manifests, saved tool catalogs — decode.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      title: try container.decodeIfPresent(String.self, forKey: .title),
      readOnly: try container.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false,
      destructive: try container.decodeIfPresent(Bool.self, forKey: .destructive) ?? false,
      idempotent: try container.decodeIfPresent(Bool.self, forKey: .idempotent) ?? false,
      openWorld: try container.decodeIfPresent(Bool.self, forKey: .openWorld) ?? true,
      concurrent: try container.decodeIfPresent(Bool.self, forKey: .concurrent) ?? false,
      approval: try container.decodeIfPresent(ToolApprovalRequirement.self, forKey: .approval)
        ?? .confirm,
      resultImportance: try container.decodeIfPresent(
        ToolResultImportance.self, forKey: .resultImportance)
        ?? .normal,
      requiresInternet: try container.decodeIfPresent(Bool.self, forKey: .requiresInternet) ?? false
    )
  }
}

/// A compact, presentation-friendly view of one object-schema property.
///
/// Hosts that already have a full JSON Schema should use `ToolDefinition.inputSchema`.
/// This type exists for tools, configuration files, and UIs that define the common
/// flat object-schema shape.
public struct ToolParameterDef: Codable, Equatable, Sendable {
  public var name: String
  public var type: String
  public var description: String
  public var required: Bool

  public init(name: String, type: String, description: String, required: Bool) {
    self.name = name
    self.type = type
    self.description = description
    self.required = required
  }
}

public struct ToolDefinition: Codable, Equatable, Identifiable, Sendable {
  public var name: String
  public var providerName: String?
  public var description: String
  public var inputSchema: JSONValue
  public var annotations: ToolAnnotations

  public var id: String { name }

  public init(
    name: String,
    providerName: String? = nil,
    description: String,
    inputSchema: JSONValue = .object(["type": .string("object")]),
    annotations: ToolAnnotations = .init()
  ) {
    self.name = name
    self.providerName = providerName
    self.description = description
    self.inputSchema = inputSchema
    self.annotations = annotations
  }

  /// Convenience initializer for hosts that describe tools as a flat parameter list.
  /// A non-empty raw schema takes precedence and preserves nested JSON Schema features.
  public init(
    name: String,
    description: String,
    parameters: [ToolParameterDef],
    inputSchemaJSON: String = "",
    annotations: ToolAnnotations = .init()
  ) {
    let rawSchema = inputSchemaJSON.data(using: .utf8).flatMap {
      try? JSONDecoder().decode(JSONValue.self, from: $0)
    }
    let schema = rawSchema?.objectValue == nil ? Self.schema(for: parameters) : rawSchema
    self.init(
      name: name,
      description: description,
      inputSchema: schema ?? .object([:]),
      annotations: annotations)
  }

  /// The flat properties exposed by this tool's object schema.
  public var parameters: [ToolParameterDef] {
    guard let schema = inputSchema.objectValue,
      let properties = schema["properties"]?.objectValue
    else { return [] }
    let required = Set(schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
    return properties.keys.sorted().map { name in
      let property = properties[name]?.objectValue ?? [:]
      return ToolParameterDef(
        name: name,
        type: property["type"]?.stringValue ?? "string",
        description: property["description"]?.stringValue ?? "",
        required: required.contains(name))
    }
  }

  /// A compact JSON representation for APIs that accept raw JSON Schema strings.
  public var inputSchemaJSON: String { inputSchema.compactJSONString }

  private static func schema(for parameters: [ToolParameterDef]) -> JSONValue {
    .object([
      "type": .string("object"),
      "properties": .object(
        Dictionary(
          uniqueKeysWithValues: parameters.map { parameter in
            (
              parameter.name,
              .object([
                "type": .string(parameter.type),
                "description": .string(parameter.description),
              ])
            )
          })),
      "required": .array(parameters.filter(\.required).map { .string($0.name) }),
    ])
  }
}

public struct ToolExecutionContext: Codable, Equatable, Sendable {
  public var run: AgentEventContext
  public var modelTurn: Int
  /// Suggested default for paged tools. Explicit page sizes still take precedence.
  public var suggestedOutputBytes: Int?
  /// Agent override for the shell tool's default timeout, in seconds.
  public var runTimeoutSeconds: Int?

  public init(
    run: AgentEventContext, modelTurn: Int, suggestedOutputBytes: Int? = nil,
    runTimeoutSeconds: Int? = nil
  ) {
    self.run = run
    self.modelTurn = modelTurn
    self.suggestedOutputBytes = suggestedOutputBytes
    self.runTimeoutSeconds = runTimeoutSeconds
  }

  /// Share half the remaining compaction budget across this turn's tools.
  /// This is a sizing hint, not a tokenizer or a provider context-window guarantee.
  public static func suggestedOutputBytes(contextTokens: Int, usedTokens: Int, toolCalls: Int) -> Int? {
    guard contextTokens > 0 else { return nil }
    let remaining = max(0, contextTokens - max(0, usedTokens))
    let share = remaining / max(1, toolCalls) / 2
    return max(1024, min(8000, share) * 4)
  }
}

public protocol AgentTool: Sendable {
  func approvalEnvironment(arguments: JSONValue) throws -> ToolApprovalEnvironment
  var definition: ToolDefinition { get }
  /// Whether a host with its own status screen should offer the tool to the
  /// model. A host that already shows limits hides it.
  var isHostTool: Bool { get }

  func call(
    arguments: JSONValue,
    context: ToolExecutionContext
  ) async throws -> ToolOutput
}

public struct ToolOutput: Codable, Equatable, Sendable {
  public var content: [ContentPart]
  public var structuredContent: JSONValue?
  public var isError: Bool

  public init(
    content: [ContentPart],
    structuredContent: JSONValue? = nil,
    isError: Bool = false
  ) {
    self.content = content
    self.structuredContent = structuredContent
    self.isError = isError
  }

  public init(text: String, isError: Bool = false) {
    self.init(content: [.text(text)], isError: isError)
  }

  public var text: String {
    content.compactMap(\.textValue).joined(separator: "\n")
  }
}

/// Readable tool arguments with path-like ones first. Multiline values are
/// folded by default; terminal surfaces clip complete previews to their width.
package enum ToolCallPreview {
  package enum Role { case name, parameter, value }

  /// Arguments shown first, and shown bare when they are the only one.
  static let leadingKeys = ["path", "name", "query", "command", "script", "keywords", "task"]
  package static func render(
    _ call: ToolCall, display: ToolCallDisplay = .truncate, maxLength: Int = .max
  ) -> String {
    let line = parts(call, display: display).map(\.text).joined()
    guard display == .truncate, line.count > max(1, maxLength) else { return line }
    return String(line.prefix(max(1, maxLength))) + "…"
  }

  /// Keep argument boundaries available to terminal styling, including bare values.
  package static func parts(_ call: ToolCall, display: ToolCallDisplay)
    -> [(text: String, role: Role)]
  {
    let arguments = call.arguments.objectValue ?? ["input": call.arguments]
    let purpose = call.purpose.map { ToolResultPreview.safeLine($0, maximumLength: 160) }
      .flatMap { AgentTooling.firstNonEmpty($0) }
    let heading: String
    if let progress = call.progress {
      heading = [progress.label, call.name, purpose].compactMap { $0 }.joined(separator: " · ")
    } else {
      heading = purpose.map { "\($0) · \(call.name)" } ?? call.name
    }
    var parts: [(text: String, role: Role)] = [("→ \(heading)", .name)]
    let ordered = arguments.keys.sorted { a, b in
      let ia = leadingKeys.firstIndex(of: a) ?? leadingKeys.count
      let ib = leadingKeys.firstIndex(of: b) ?? leadingKeys.count
      return ia == ib ? a < b : ia < ib
    }
    for key in ordered {
      let value = summary(of: arguments[key] ?? .null, display: display)
      let bare = arguments.count == 1 && leadingKeys.contains(key)
      parts.append((" ", .name))
      if !bare { parts.append(("\(key)=", .parameter)) }
      parts.append((value, .value))
    }
    return parts.map { part in
      let lines = display == .truncate ? [part.text] : part.text.components(separatedBy: "\n")
      let safe = lines.map { ToolResultPreview.safeLine($0, maximumLength: .max) }
        .joined(separator: "\n  ")
      return (safe, part.role)
    }
  }

  static func summary(of value: JSONValue, display: ToolCallDisplay) -> String {
    guard case .string(let text) = value else { return value.compactJSONString }
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    let count: Int
    switch display {
    case .truncate: count = 1
    case .lines(let limit): count = max(1, limit)
    }
    let selected = lines.prefix(count).joined(separator: "\n")
    let quoted = selected.isEmpty || selected.contains(" ") || selected.contains("=") || selected.contains("\n")
    var shown = quoted ? "\"\(selected)\"" : selected
    if lines.count > count { shown += " (+\(lines.count - count) lines)" }
    return shown
  }
}

/// The result as the person wants to read it: the text itself, first line
/// after `←`, the rest indented, cut at `maxLines`. No heading line, because
/// the result is the point; `← done` only when nothing is to be shown.
package enum ToolResultPreview {
  package static func render(
    _ result: ToolResult, display: ToolResultDisplay, maxLineLength: Int = .max
  ) -> String {
    guard display != .icons else { return "" }
    let lines = lineLimit(result, display: display)
    return render(result, maxLines: lines, maxLineLength: maxLineLength)
  }

  /// Rows a display shows: a negative count means the whole result.
  static func lineLimit(_ result: ToolResult, display: ToolResultDisplay) -> Int {
    switch display {
    case .all: return -1
    case .relevant: return result.isError || result.importance == .important ? -1 : 3
    case .icons: return 0
    case .lines(let count): return max(0, count)
    }
  }

  /// A bounded preview occupies one screen row per shown line, so its rows are
  /// clipped to the terminal width. Complete output keeps wrapping, because a
  /// clipped line could not be read anywhere else.
  package static func clipsToWidth(_ result: ToolResult, display: ToolResultDisplay) -> Bool {
    display != .icons && lineLimit(result, display: display) >= 0
  }

  package static func render(
    _ result: ToolResult,
    maxLines: Int,
    maxLineLength: Int = .max
  ) -> String {
    // `maxLineLength` is measured in terminal cells, so wide characters and
    // emoji cannot push one preview row onto extra screen rows. Complete output
    // ignores it and wraps instead, so no text becomes unreachable.
    let maxLineLength = maxLines < 0 ? .max : maxLineLength
    let compactHeading = result.isError ? "← error" : "← done"
    guard maxLines != 0 else { return compactHeading }
    var text = result.text
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      let structured = result.structuredContent
    {
      text = structured.compactJSONString
    }
    text = text.trimmingCharacters(in: .newlines)
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return result.isError ? compactHeading : "← (no output)"
    }
    let lines = text.components(separatedBy: .newlines)
    let shownCount = maxLines < 0 ? lines.count : min(lines.count, maxLines)
    let budget = max(1, maxLineLength)
    var output: [String] = []
    for (index, line) in lines.prefix(shownCount).enumerated() {
      let marker = index == 0 ? "← " : "  "
      let available = budget - Self.cellWidth(of: marker)
      let safe = safeLine(line, maximumLength: max(1, available))
      output.append(marker + safe)
    }
    if lines.count > shownCount {
      let remaining = lines.count - shownCount
      let spelled = "  … \(remaining) more line\(remaining == 1 ? "" : "s")"
      let short = "  …+\(remaining)"
      // The summary row must fit too, or it would wrap where the preview does not.
      output.append(
        cellWidth(of: spelled) <= budget ? spelled
          : cellWidth(of: short) <= budget ? short
          : safeLine(spelled, maximumLength: budget))
    }
    return output.joined(separator: "\n")
  }

  /// Clip a preview line to `maximumLength` terminal cells, keeping one cell
  /// free for the ellipsis. Wide characters are never cut in half.
  static func safeLine(_ line: String, maximumLength: Int) -> String {
    let sanitized = line.unicodeScalars.map { scalar -> String in
      if scalar.value == 9 { return "  " }
      return CharacterSet.controlCharacters.contains(scalar) ? " " : String(scalar)
    }.joined()
    guard cellWidth(of: sanitized) > maximumLength else { return sanitized }
    var used = 0
    var visible = ""
    for character in sanitized {
      let cells = cellWidth(of: String(character))
      guard used + cells < maximumLength else { break }
      visible.append(character)
      used += cells
    }
    return visible + "…"
  }

  /// Terminal columns a string occupies: wide and emoji characters take two,
  /// combining marks none.
  static func cellWidth(of value: String) -> Int {
    value.reduce(into: 0) { width, character in
      let scalars = character.unicodeScalars
      if scalars.allSatisfy({
        switch $0.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format: true
        default: false
        }
      }) {
        return
      }
      let emojiPresentation =
        scalars.contains { $0.properties.isEmojiPresentation }
        || (scalars.contains { $0.value == 0xFE0F } && scalars.contains { $0.properties.isEmoji })
      width += emojiPresentation || scalars.contains { isWide($0.value) } ? 2 : 1
    }
  }

  private static func isWide(_ value: UInt32) -> Bool {
    switch value {
    case 0x1100...0x115F, 0x2329...0x232A, 0x2E80...0xA4CF, 0xAC00...0xD7A3,
      0xF900...0xFAFF, 0xFE10...0xFE19, 0xFE30...0xFE6F, 0xFF00...0xFF60,
      0xFFE0...0xFFE6, 0x1F200...0x1F251, 0x20000...0x3FFFD:
      true
    default:
      false
    }
  }
}

extension AgentTool {
  public func approvalEnvironment(arguments: JSONValue) throws -> ToolApprovalEnvironment {
    .current
  }

  public var isHostTool: Bool { false }
}

public struct ClosureTool: AgentTool {
  public let definition: ToolDefinition
  private let operation: @Sendable (JSONValue, ToolExecutionContext) async throws -> ToolOutput

  public init(
    definition: ToolDefinition,
    operation: @escaping @Sendable (JSONValue, ToolExecutionContext) async throws -> ToolOutput
  ) {
    self.definition = definition
    self.operation = operation
  }

  public func call(
    arguments: JSONValue,
    context: ToolExecutionContext
  ) async throws -> ToolOutput {
    try await operation(arguments, context)
  }
}

public struct ApprovalRequest: Equatable, Sendable {
  public var run: AgentEventContext
  public var tool: ToolDefinition
  public var call: ToolCall
  public var runLimitSummary: String?

  public init(run: AgentEventContext, tool: ToolDefinition, call: ToolCall, runLimitSummary: String? = nil) {
    self.run = run
    self.tool = tool
    self.call = call
    self.runLimitSummary = runLimitSummary
  }
}

public enum ApprovalDecision: Equatable, Sendable {
  case approve(arguments: JSONValue)
  case deny(reason: String)
  case cancelRun
}

public protocol ApprovalHandler: Sendable {
  func toolApprovalMode() async -> ToolApprovalMode?
  /// Lets hosts override approval for a concrete tool without changing the default.
  func toolApprovalMode(for tool: ToolDefinition) async -> ToolApprovalMode?
  func decide(_ request: ApprovalRequest) async throws -> ApprovalDecision
  func decideCompaction(_ request: AutocompactionRequest) async throws -> AutocompactionDecision
}

extension ApprovalHandler {
  /// Nil preserves annotation-based behavior for existing host integrations.
  public func toolApprovalMode() async -> ToolApprovalMode? { nil }
  public func toolApprovalMode(for tool: ToolDefinition) async -> ToolApprovalMode? {
    await toolApprovalMode()
  }
  /// Hosts without an interactive surface retain their configured automatic policy.
  public func decideCompaction(_ request: AutocompactionRequest) async throws -> AutocompactionDecision {
    .compact
  }
}

public struct DenyInteractiveApprovals: ApprovalHandler {
  public init() {}

  public func decide(_ request: ApprovalRequest) async throws -> ApprovalDecision {
    .deny(reason: "No approval handler is configured for '\(request.tool.name)'.")
  }
}

public struct AllowAllApprovals: ApprovalHandler {
  public init() {}

  public func decide(_ request: ApprovalRequest) async throws -> ApprovalDecision {
    .approve(arguments: request.call.arguments)
  }
}

public enum AgentToolError: LocalizedError, Equatable, Sendable {
  case invalidName
  case duplicateName(String)
  case unavailable(String)
  case invalidArguments(tool: String, reason: String)
  case executionFailed(tool: String, reason: String)

  public var errorDescription: String? {
    switch self {
    case .invalidName:
      "Tool names cannot be empty."
    case .duplicateName(let name):
      "Tool '\(name)' is already registered."
    case .unavailable(let name):
      "Tool '\(name)' is not registered."
    case .invalidArguments(let tool, let reason):
      "Invalid arguments for '\(tool)': \(reason)"
    case .executionFailed(let tool, let reason):
      "Tool '\(tool)' failed: \(reason)"
    }
  }
}

enum ToolSchemaValidator {
  /// Some native providers return a display-style `script="..."` as a JSON
  /// key (with an empty value), or as the value of an empty key. Repair only
  /// explicit, schema-known assignments, before validation and approval.
  static func repairArgumentKeys(_ value: JSONValue, definition: ToolDefinition) -> JSONValue {
    guard let arguments = value.objectValue,
      let schema = definition.inputSchema.objectValue,
      schema["additionalProperties"] == .bool(false),
      let properties = schema["properties"]?.objectValue,
      properties[""] == nil
    else { return value }
    var result = arguments
    // Native providers sometimes serialize an array/object one extra time.
    // Decode only structured schema fields, never strings such as scripts.
    for (key, value) in arguments {
      guard let property = properties[key],
        let type = property.objectValue?["type"]?.stringValue,
        type == "array" || type == "object", let string = value.stringValue,
        let decoded = try? JSONDecoder().decode(JSONValue.self, from: Data(string.utf8)),
        validate(decoded, schema: property, path: key) == nil
      else { continue }
      result[key] = decoded
    }
    for (key, value) in arguments where properties[key] == nil {
      if key.isEmpty, value == .string("") {
        result.removeValue(forKey: key)
        continue
      }
      let source = key.isEmpty ? value.stringValue : (value == .string("") ? key : nil)
      guard let source,
        let assignment = quotedAssignment(source, properties: properties, tool: definition.name)
      else { continue }
      let fields: [String: JSONValue]
      if properties[assignment.name]?.objectValue?["type"] == .string("string") {
        fields = [assignment.name: .string(assignment.value)]
      } else if let decoded = try? JSONDecoder().decode(
        JSONValue.self, from: Data(assignment.value.utf8))
      {
        if let property = properties[assignment.name],
          validate(decoded, schema: property, path: assignment.name) == nil
        {
          fields = [assignment.name: decoded]
        } else if ["args", "arguments", "parameters", "params", "input"].contains(assignment.name),
          let object = decoded.objectValue, !object.isEmpty,
          object.keys.allSatisfy({ properties[$0] != nil })
        {
          fields = object
        } else {
          continue
        }
      } else {
        continue
      }
      // Never choose between competing values, even when they look equal.
      guard fields.keys.allSatisfy({ result[$0] == nil }) else { return .object(arguments) }
      result.removeValue(forKey: key)
      result.merge(fields) { existing, _ in existing }
    }
    return .object(result)
  }

  private static func quotedAssignment(
    _ source: String, properties: [String: JSONValue], tool: String
  ) -> (name: String, value: String)? {
    guard let equals = source.firstIndex(of: "=") else { return nil }
    let name = source[..<equals].trimmingCharacters(in: .whitespacesAndNewlines)
    let literal = source[source.index(after: equals)...]
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty,
      name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
      literal.count >= 2, let quote = literal.first, quote == "\"" || quote == "'",
      literal.last == quote
    else { return nil }
    let body = literal.dropFirst().dropLast()
    // Shell quotes belong to the script itself; they are not escaping for
    // this display-style wrapper. A quoted heredoc routinely contains both
    // kinds of quotes, including unescaped nested double quotes.
    if tool == "run_shell", name == "script" || name == "command" {
      let fields = properties.keys.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
      let anotherAssignment = #"["'][ \t]+(?:\#(fields))[ \t]*="#
      guard body.range(of: anotherAssignment, options: .regularExpression) == nil else { return nil }
      return (name, String(body))
    }
    if let type = properties[name]?.objectValue?["type"]?.stringValue,
      type == "array" || type == "object",
      let decoded = try? JSONDecoder().decode(JSONValue.self, from: Data(body.utf8)),
      matches(decoded, type: type)
    {
      return (name, String(body))
    }
    var escaped = false
    for character in body {
      if escaped {
        escaped = false
      } else if character == "\\" {
        escaped = true
      } else if character == quote {
        // Multiple assignments or mismatched quoting are ambiguous.
        return nil
      }
    }
    guard !escaped else { return nil }
    // This is an already decoded JSON key/value, not shell input or another
    // JSON string. Keep backslashes, newlines and heredoc indentation verbatim.
    return (name, String(body))
  }

  /// Coerce unambiguous boolean spellings without dropping invalid or unknown fields.
  static func coerceBooleans(_ value: JSONValue, schema: JSONValue) -> JSONValue {
    guard let schema = schema.objectValue else { return value }
    if schema["type"]?.stringValue == "boolean", let bool = value.coercedBoolValue {
      return .bool(bool)
    }
    if let object = value.objectValue, let properties = schema["properties"]?.objectValue {
      return .object(object.reduce(into: [:]) { result, entry in
        result[entry.key] = properties[entry.key].map {
          coerceBooleans(entry.value, schema: $0)
        } ?? entry.value
      })
    }
    if let array = value.arrayValue, let items = schema["items"] {
      return .array(array.map { coerceBooleans($0, schema: items) })
    }
    return value
  }

  static func validate(arguments: JSONValue, definition: ToolDefinition) -> String? {
    guard arguments.objectValue != nil else { return "arguments must be a JSON object" }
    return validate(arguments, schema: definition.inputSchema, path: "arguments")
  }

  private static func validate(_ value: JSONValue, schema: JSONValue, path: String) -> String? {
    guard let schema = schema.objectValue else { return nil }
    if let allowed = schema["enum"]?.arrayValue, !allowed.contains(value) {
      return "\(path) must be one of the schema's allowed values"
    }
    if let expected = schema["type"]?.stringValue, !matches(value, type: expected) {
      return "\(path) must be \(expected)"
    }
    if let object = value.objectValue {
      let required = schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
      let properties = schema["properties"]?.objectValue ?? [:]
      // Naming what arrived and what the tool takes lets a model fix the
      // call on its next try instead of guessing at field names.
      let accepted = properties.keys.sorted().map { required.contains($0) ? "\($0) (required)" : $0 }
      let received = diagnosticFields(object.keys.sorted())
      let shape =
        path == "arguments"
        ? (received.isEmpty ? ". No fields were given" : ". Received: \(received)")
          + (accepted.isEmpty ? "" : ". Accepted fields: \(accepted.joined(separator: ", "))")
        : ""
      let missing = required.filter { object[$0] == nil }
      if !missing.isEmpty {
        return
          "missing required field\(missing.count == 1 ? "" : "s"): \(missing.joined(separator: ", "))"
          + shape
      }
      if schema["additionalProperties"]?.boolValue == false {
        let unknown = object.keys.filter { properties[$0] == nil }.sorted()
        if !unknown.isEmpty {
          return
            "unknown field\(unknown.count == 1 ? "" : "s"): \(diagnosticFields(unknown))"
            + shape
            + (unknown.contains { $0.isEmpty || $0.contains("=") || $0.contains("<") }
              ? ". Use exact field names as JSON keys and put their contents in the values; do not include XML tags or key=\"value\" syntax in keys"
              : "")
        }
      }
      for (name, propertySchema) in properties {
        if let property = object[name],
          let error = validate(property, schema: propertySchema, path: "\(path).\(name)")
        {
          return error
        }
      }
    }
    if let array = value.arrayValue, let itemSchema = schema["items"] {
      for (index, item) in array.enumerated() {
        if let error = validate(item, schema: itemSchema, path: "\(path)[\(index)]") {
          return error
        }
      }
    }
    return nil
  }

  /// Malformed keys can contain whole scripts and prose. Echoing them twice
  /// inflated each retry's context by thousands of characters in real logs.
  private static func diagnosticFields(_ names: [String]) -> String {
    var fields = names.prefix(8).map { name in
      if name.isEmpty { return "\"\"" }
      let preview = name.prefix(120).replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\t", with: "\\t")
      return preview + (name.count > 120 ? "… (\(name.count) characters)" : "")
    }
    if names.count > 8 { fields.append("… and \(names.count - 8) more fields") }
    return fields.joined(separator: ", ")
  }

  private static func matches(_ value: JSONValue, type: String) -> Bool {
    switch (type, value) {
    case ("object", .object), ("array", .array), ("string", .string),
      ("integer", .integer), ("number", .integer), ("number", .number),
      ("boolean", .bool), ("null", .null):
      true
    default:
      false
    }
  }
}
