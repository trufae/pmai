import Foundation

/// Builds the quoted block a reply starts from, in the shape mail clients use:
/// every line is prefixed with `"> "` so Markdown renders it as a block quote.
/// A width hard-wraps long paragraphs for compact displays. An editable
/// composer can preserve the source's whitespace and wrap it visually.
public enum MarkdownQuote {
  /// Total width of a quoted line, quote marker included.
  public static let defaultLineWidth = 40

  private static let marker = "> "

  public static func quote(_ text: String, lineWidth: Int = defaultLineWidth) -> String {
    makeQuote(text, budget: max(lineWidth, marker.count + 1) - marker.count)
  }

  public static func quotePreservingLines(_ text: String) -> String {
    makeQuote(text, budget: nil)
  }

  private static func makeQuote(_ text: String, budget: Int?) -> String {
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
    var lines: [String] = []
    for paragraph in normalized.components(separatedBy: "\n") {
      let wrappedLines: [String]
      if let budget {
        wrappedLines = wrapped(paragraph, width: budget)
      } else {
        wrappedLines = paragraph.isEmpty ? [] : [paragraph]
      }
      if wrappedLines.isEmpty {
        // A blank source line stays blank inside the quote. The bare ">" keeps
        // the renderer from splitting one block quote into two.
        lines.append(">")
      } else {
        lines.append(contentsOf: wrappedLines.map { marker + $0 })
      }
    }
    return lines.joined(separator: "\n")
  }

  /// Greedy word wrap. A word that cannot fit on a line of its own — a long URL,
  /// mostly — is split across lines, because the width is a hard limit here.
  private static func wrapped(_ paragraph: String, width: Int) -> [String] {
    var lines: [String] = []
    var current = ""
    for word in paragraph.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
      for chunk in chunks(of: String(word), width: width) {
        if current.isEmpty {
          current = chunk
        } else if current.count + 1 + chunk.count <= width {
          current += " " + chunk
        } else {
          lines.append(current)
          current = chunk
        }
      }
    }
    if !current.isEmpty {
      lines.append(current)
    }
    return lines
  }

  private static func chunks(of word: String, width: Int) -> [String] {
    guard word.count > width else { return [word] }
    var chunks: [String] = []
    var index = word.startIndex
    while index < word.endIndex {
      let end = word.index(index, offsetBy: width, limitedBy: word.endIndex) ?? word.endIndex
      chunks.append(String(word[index..<end]))
      index = end
    }
    return chunks
  }
}
