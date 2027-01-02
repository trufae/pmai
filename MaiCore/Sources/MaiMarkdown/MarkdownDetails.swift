import Foundation

/// A GitHub-style disclosure. Keep the body as Markdown so each client can
/// use its normal renderer, including for nested disclosures and code.
public struct MarkdownDetails: Equatable, Sendable {
  public let summary: String
  public let open: Bool
  public let body: String

  public enum Part: Equatable, Sendable {
    case markdown(String)
    case details(MarkdownDetails)
  }

  package static func mayContainDetails(_ source: String) -> Bool {
    source.utf8.contains(0x3C) && source.range(of: "<details", options: .caseInsensitive) != nil
  }

  /// Return nil for ordinary Markdown and incomplete streaming input.
  public static func split(_ source: String) -> [Part]? {
    guard mayContainDetails(source) else { return nil }
    let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    var parts: [Part] = []
    var start = 0, depth = 0
    var opening = 0
    var tagRange = source.startIndex..<source.startIndex
    var fence: Character?
    var fenceLength = 0

    func flush(_ end: Int) {
      if start < end { parts.append(.markdown(lines[start..<end].joined(separator: "\n"))) }
    }

    for (index, line) in lines.enumerated() {
      let trimmed = line.drop(while: \.isWhitespace)
      if let marker = trimmed.first, marker == "`" || marker == "~" {
        let run = trimmed.prefix(while: { $0 == marker }).count
        if let current = fence {
          if marker == current, run >= fenceLength, trimmed.dropFirst(run).allSatisfy(\.isWhitespace) {
            fence = nil
          }
        } else if run >= 3 {
          fence = marker
          fenceLength = run
        }
        continue
      }
      guard fence == nil, !trimmed.isEmpty else { continue }
      var rest = trimmed
      if rest.first == "<", let tag = rest.range(of: #"(?i)^<details(?:\s[^>]*)?>"#, options: .regularExpression) {
        rest = rest[tag.upperBound...]
        if depth == 0 {
          opening = index
          tagRange = tag
        }
        depth += 1
        // Each nested block must start on its own line so the depth bound
        // also applies when clients parse the body lazily.
        if depth > 32 || rest.range(of: "<details", options: .caseInsensitive) != nil { return nil }
      }
      guard depth > 0, rest.contains("<"),
        let close = rest.range(of: #"(?i)</details\s*>\s*$"#, options: .regularExpression)
      else { continue }
      depth -= 1
      guard depth == 0 else { continue }
      flush(opening)
      let body = source[tagRange.upperBound..<close.lowerBound]
      parts.append(.details(section(tag: source[tagRange], content: body)))
      start = index + 1
    }
    guard !parts.isEmpty else { return nil }
    flush(lines.count)
    return parts
  }

  private static func section(tag: Substring, content: Substring) -> Self {
    var body = content
    var summary = "Details"
    if let start = body.range(of: #"(?i)^\s*<summary(?:\s[^>]*)?>"#, options: .regularExpression),
      let end = body[start.upperBound...].range(of: #"(?i)</summary\s*>"#, options: .regularExpression)
    {
      let label = body[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
      if !label.isEmpty { summary = label }
      body = body[end.upperBound...]
    }
    let open = tag.range(of: #"(?i)\sopen(?=[\s=>])"#, options: .regularExpression) != nil
    return Self(summary: summary, open: open, body: body.trimmingCharacters(in: .newlines)
      .replacingOccurrences(of: "\r\n", with: "\n"))
  }
}
