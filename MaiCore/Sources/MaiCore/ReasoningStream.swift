import Foundation

/// Splits inline think tags across arbitrary transport chunks and retains the
/// order of text/reasoning spans. Tags inside fenced code remain literal text.
public struct ReasoningStream: Sendable {
  public private(set) var parts: [ContentPart] = []
  private var pending = ""
  private var thinking = false
  private var codeTicks = 0

  public init() {}

  public mutating func append(_ text: String) -> [ContentPart] {
    var input = pending.isEmpty ? text[...] : (pending + text)[...]
    var output: [ContentPart] = []
    var run = ""
    func part(_ value: String, thinking: Bool) -> ContentPart {
      thinking ? .reasoning(value) : .text(value)
    }
    while let first = input.first {
      if first != "<" && first != "`" {
        let end = input.firstIndex { $0 == "<" || $0 == "`" } ?? input.endIndex
        run += input[..<end]
        input = input[end...]
        continue
      }
      if first == "`" {
        // A run can be split between chunks, including the opening fence.
        guard let end = input.firstIndex(where: { $0 != "`" }) else { break }
        let ticks = input[..<end].count
        run += input[..<end]
        input = input[end...]
        if codeTicks == 0 { codeTicks = ticks } else if codeTicks == ticks { codeTicks = 0 }
        continue
      }
      if codeTicks > 0 {
        run.append(input.removeFirst())
        continue
      }
      let lower = input.prefix(18).lowercased()
      let markers = ["<think>", "</think>", "<|channel>thought\n", "<channel|>"]
      if let marker = markers.first(where: { lower.hasPrefix($0) }) {
        if !run.isEmpty {
          output.append(part(run, thinking: thinking))
          run = ""
        }
        input.removeFirst(marker.count)
        if marker == "</think>" && !thinking {
          // Preserve a template-prefilled closing tag for retrospective rendering.
          run = marker
        } else {
          thinking = marker == "<think>" || marker == "<|channel>thought\n"
        }
      } else if markers.contains(where: { $0.hasPrefix(lower) }) {
        break
      } else {
        run.append(input.removeFirst())
      }
    }
    pending = String(input)
    if !run.isEmpty { output.append(part(run, thinking: thinking)) }
    for part in output { record(part) }
    return output
  }

  public mutating func appendReasoning(_ text: String) -> [ContentPart] {
    guard !text.isEmpty else { return [] }
    var output = flush()
    let part = ContentPart.reasoning(text)
    record(part)
    output.append(part)
    return output
  }

  /// Call at tool boundaries and EOF to release any incomplete literal tag.
  public mutating func flush() -> [ContentPart] {
    defer {
      thinking = false
      codeTicks = 0
    }
    guard !pending.isEmpty else { return [] }
    let part: ContentPart = thinking ? .reasoning(pending) : .text(pending)
    pending = ""
    record(part)
    return [part]
  }

  private mutating func record(_ part: ContentPart) {
    // Remove the tail before appending so its String buffer can grow in place.
    switch (parts.popLast(), part) {
    case (.text(var previous), .text(let delta)):
      previous += delta
      parts.append(.text(previous))
    case (.reasoning(var previous), .reasoning(let delta)):
      previous += delta
      parts.append(.reasoning(previous))
    case (let previous, _):
      if let previous { parts.append(previous) }
      parts.append(part)
    }
  }

}

/// Adapts ordered provider parts to the tagged text used by collapsed chat views.
public struct ReasoningText: Sendable {
  public private(set) var text = ""
  private var thinking = false
  public init() {}
  public mutating func append(_ part: ContentPart) {
    let value: String
    let isReasoning: Bool
    switch part {
    case .text(let content):
      value = content
      isReasoning = false
    case .reasoning(let content):
      value = content
      isReasoning = true
    default: return
    }
    guard !value.isEmpty else { return }
    if thinking != isReasoning {
      text += isReasoning ? (text.isEmpty ? "" : "\n\n") + "<think>\n" : "\n</think>\n\n"
      thinking = isReasoning
    }
    text += value
  }
  public var rendered: String { text + (thinking ? "\n</think>" : "") }
  public static func render(_ parts: [ContentPart]) -> String {
    var result = Self()
    for part in parts { result.append(part) }
    return result.rendered
  }
}
