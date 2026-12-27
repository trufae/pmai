import Foundation
import MaiCore

struct ToolEntry: Identifiable, Sendable {
  let id: String
  let name: String
  let params: String
  let preview: String
  let body: String
  let systemImage: String
  /// Verbatim slice of the message this entry was parsed from, so edits can be
  /// written back into the message without touching the surrounding text.
  let rawBlock: String

  var hasError: Bool { body.hasPrefix("Error:") }

  var copyText: String {
    let header = params.isEmpty ? "\(name) tool:" : "\(name) tool (\(params)):"
    return body.isEmpty ? header : "\(header)\n\(body)"
  }
}

enum ToolCallParser {
  static func parse(_ text: String) -> [ToolEntry] {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }

    var entries: [ToolEntry] = []
    var currentHeader: String? = nil
    var currentRawLines: [String] = []

    func flush() {
      guard let header = currentHeader else { return }
      let body = currentRawLines.dropFirst().joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if let entry = makeEntry(
        index: entries.count,
        header: header,
        body: body,
        rawBlock: currentRawLines.joined(separator: "\n"))
      {
        entries.append(entry)
      }
      currentHeader = nil
      currentRawLines.removeAll()
    }

    for line in trimmed.components(separatedBy: "\n") {
      if isToolHeader(line) {
        flush()
        currentHeader = line.trimmingCharacters(in: .whitespaces)
        currentRawLines.append(line)
      } else if currentHeader != nil {
        currentRawLines.append(line)
      }
    }
    flush()
    return entries
  }

  private static func isToolHeader(_ line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard trimmed.hasSuffix(":") else { return false }
    let stem = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
    guard let toolRange = stem.range(of: " tool", options: [.caseInsensitive]) else {
      return false
    }
    let name = String(stem[..<toolRange.lowerBound]).trimmingCharacters(in: .whitespaces)
    let suffix = String(stem[toolRange.upperBound...]).trimmingCharacters(in: .whitespaces)
    return !name.isEmpty && (suffix.isEmpty || (suffix.hasPrefix("(") && suffix.hasSuffix(")")))
  }

  private static func makeEntry(
    index: Int,
    header: String,
    body: String,
    rawBlock: String
  ) -> ToolEntry? {
    guard let toolRange = header.range(of: " tool", options: [.caseInsensitive]) else {
      return nil
    }
    let name = String(header[..<toolRange.lowerBound])
      .trimmingCharacters(in: .whitespaces)
    let after = String(header[toolRange.upperBound...])
      .trimmingCharacters(in: CharacterSet(charactersIn: " \t:"))
    var params = ""
    if after.hasPrefix("(") && after.hasSuffix(")") {
      params = String(after.dropFirst().dropLast())
    } else if !after.isEmpty {
      params = after
    }
    return ToolEntry(
      id: "\(index):\(header)",
      name: name.isEmpty ? "Tool" : name,
      params: params,
      preview: preview(name: name, params: params),
      body: body,
      systemImage: icon(for: name),
      rawBlock: rawBlock
    )
  }

  private static func preview(name: String, params: String) -> String {
    var name = name
    var input = params
    // Older web tools stored a single labeled value instead of a JSON object.
    if let label = input.range(of: #"^[A-Za-z_][A-Za-z0-9_]*:\s+"#, options: .regularExpression) {
      input.removeSubrange(label)
    }
    var value = try? JSONDecoder().decode(JSONValue.self, from: Data(input.utf8))
    if name == ToolProxy.callName || name == "call_tool",
      let arguments = value?.objectValue, let target = arguments["name"]?.stringValue
    {
      name = target
      value = arguments["arguments"] ?? arguments["parameters"] ?? .object([:])
    }
    let values = (value.map(previewValues) ?? input)
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return name + (values.isEmpty ? "" : " · " + String(values.prefix(120)))
  }

  private static func previewValues(_ value: JSONValue) -> String {
    switch value {
    case .object(let object):
      return object.keys.sorted().compactMap { object[$0].map(previewValues) }
        .filter { !$0.isEmpty }.joined(separator: " ")
    case .array(let array):
      return array.map(previewValues).filter { !$0.isEmpty }.joined(separator: " ")
    default:
      return value.coercedStringValue
    }
  }

  private static func icon(for name: String) -> String {
    if name.lowercased().hasPrefix("github") {
      return "arrow.triangle.branch"
    }
    if AgentProcessTools.isAgentTool(name.lowercased()) {
      return "person.2"
    }
    switch name.lowercased() {
    case "date & time": return "clock"
    case "location": return "location"
    case "weather": return "cloud.sun"
    case "web search": return "magnifyingglass"
    case "todo": return "checklist"
    case "files": return "folder"
    case "clipboard": return "doc.on.clipboard"
    case "alarms": return "alarm"
    case "reminders": return "bell"
    case "webxdc apps": return "square.grid.2x2"
    case "memory": return "brain"
    default: return "wrench.and.screwdriver"
    }
  }
}
