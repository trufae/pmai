import Foundation
import struct MaiMarkdown.MarkdownDetails
import struct MaiMarkdown.MarkdownTable
import SwiftUI

struct MarkdownBlock: Identifiable {
  enum Kind {
    case heading(level: Int, text: String)
    case text(String)
    case blockquote(String)
    case horizontalRule
    case details(MarkdownDetails)
    case code(language: String, code: String)
    case mermaid(String)
    case table(headers: [String], rows: [[String]], alignments: [TextAlignment])
    case taskList(items: [TaskListItem])
    case bulletList(items: [String])
    case orderedList(items: [OrderedListItem])
    case footnotes(items: [(key: String, text: String)])
  }

  let id: Int
  var kind: Kind

  init(id: Int = 0, kind: Kind) {
    self.id = id
    self.kind = kind
  }
}

extension MarkdownBlock {
  var isVisiblyEmpty: Bool {
    switch kind {
    case .text(let value), .blockquote(let value):
      return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .heading(_, let text):
      return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .code(_, let code):
      return code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .mermaid(let source):
      return source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .table(let headers, let rows, _):
      return headers.isEmpty && rows.isEmpty
    case .taskList(let items):
      return items.isEmpty
    case .bulletList(let items):
      return items.isEmpty
    case .orderedList(let items):
      return items.isEmpty
    case .footnotes(let items):
      return items.isEmpty
    case .horizontalRule, .details:
      return false
    }
  }
}

enum MarkdownParser {
  static func blocks(from text: String, idOffset: Int = 0) -> [MarkdownBlock] {
    if let parts = MarkdownDetails.split(text) {
      var result: [MarkdownBlock] = []
      for part in parts {
        let id = idOffset + result.count
        switch part {
        case .markdown(let source):
          if source.contains(where: { !$0.isWhitespace }) {
            result += blocks(from: source, idOffset: id)
          }
        case .details(let details):
          result.append(MarkdownBlock(id: id, kind: .details(details)))
        }
      }
      return result
    }
    let lines = text.components(separatedBy: .newlines)
    var blocks: [MarkdownBlock] = []
    var textBuffer: [String] = []
    var codeBuffer: [String] = []
    var language = ""
    var inCode = false
    var index = 0

    func appendBlock(_ kind: MarkdownBlock.Kind) {
      blocks.append(MarkdownBlock(id: idOffset + blocks.count, kind: kind))
    }

    func flushText() {
      let value = textBuffer.joined(separator: "\n").trimmingCharacters(in: .newlines)
      if !value.isEmpty {
        appendBlock(.text(value))
      }
      textBuffer.removeAll()
    }

    func flushCode(fenceClosed: Bool) {
      let code = codeBuffer.joined(separator: "\n")
      if !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        if fenceClosed, MarkdownMermaidRenderer.isMermaidLanguage(language) {
          appendBlock(.mermaid(code))
        } else {
          appendBlock(.code(language: language, code: code))
        }
      }
      codeBuffer.removeAll()
      language = ""
    }

    func collectItems<T>(
      first: T,
      after index: Int,
      parse: (String) -> T?
    ) -> (items: [T], nextIndex: Int) {
      var items: [T] = [first]
      var cursor = index + 1
      while cursor < lines.count {
        guard let item = parse(lines[cursor]) else { break }
        items.append(item)
        cursor += 1
      }
      return (items, cursor)
    }

    func parseTrimmed<T>(_ line: String, with parser: (String) -> T?) -> T? {
      parser(line.trimmingCharacters(in: .whitespaces))
    }

    while index < lines.count {
      let line = lines[index]
      let trimmed = line.trimmingCharacters(in: .whitespaces)

      if trimmed.hasPrefix("```") {
        if inCode {
          flushCode(fenceClosed: true)
          inCode = false
        } else {
          flushText()
          language = String(trimmed.dropFirst(3))
          inCode = true
        }
        index += 1
        continue
      }

      if inCode {
        codeBuffer.append(line)
        index += 1
        continue
      }

      if let firstLine = blockquoteLine(line) {
        flushText()
        let block = collectItems(first: firstLine, after: index, parse: blockquoteLine)
        appendBlock(.blockquote(block.items.joined(separator: "\n")))
        index = block.nextIndex
        continue
      }

      if let heading = heading(trimmed) {
        flushText()
        appendBlock(.heading(level: heading.level, text: heading.text))
        index += 1
        continue
      }

      if isHorizontalRule(trimmed) {
        flushText()
        appendBlock(.horizontalRule)
        index += 1
        continue
      }

      if let firstItem = taskListItem(trimmed) {
        flushText()
        let block = collectItems(first: firstItem, after: index) {
          parseTrimmed($0, with: taskListItem)
        }
        appendBlock(.taskList(items: block.items))
        index = block.nextIndex
        continue
      }

      if let firstItem = orderedListItem(trimmed) {
        flushText()
        let block = collectItems(first: firstItem, after: index) {
          parseTrimmed($0, with: orderedListItem)
        }
        appendBlock(.orderedList(items: block.items))
        index = block.nextIndex
        continue
      }

      if let firstItem = bulletListItem(trimmed) {
        flushText()
        let block = collectItems(first: firstItem, after: index) {
          parseTrimmed($0, with: bulletListItem)
        }
        appendBlock(.bulletList(items: block.items))
        index = block.nextIndex
        continue
      }

      if let firstItem = footnoteDefinition(trimmed) {
        flushText()
        let block = collectItems(first: firstItem, after: index) {
          parseTrimmed($0, with: footnoteDefinition)
        }
        appendBlock(.footnotes(items: block.items))
        index = block.nextIndex
        continue
      }

      if let table = MarkdownTable.parse(lines, startingAt: index, chat: true) {
        flushText()
        let alignments: [TextAlignment] = table.alignments.map {
          switch $0 {
          case .leading: .leading
          case .center: .center
          case .trailing: .trailing
          @unknown default: .leading
          }
        }
        appendBlock(.table(headers: table.headers, rows: table.rows, alignments: alignments))
        index += 2 + table.rows.count
        continue
      }

      textBuffer.append(line)
      index += 1
    }
    if inCode {
      flushCode(fenceClosed: false)
    }
    flushText()
    return blocks.isEmpty ? [MarkdownBlock(id: idOffset, kind: .text(text))] : blocks
  }

  private static func footnoteDefinition(_ trimmed: String) -> (key: String, text: String)? {
    guard trimmed.hasPrefix("[^") else { return nil }
    guard let closeBracket = trimmed.firstIndex(of: "]") else { return nil }
    let afterClose = trimmed.index(after: closeBracket)
    guard afterClose < trimmed.endIndex, trimmed[afterClose] == ":" else { return nil }
    let key = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<closeBracket])
    guard !key.isEmpty else { return nil }
    var textStart = trimmed.index(after: afterClose)
    if textStart < trimmed.endIndex, trimmed[textStart] == " " {
      textStart = trimmed.index(after: textStart)
    }
    return (key: key, text: String(trimmed[textStart...]))
  }

  private static func blockquoteLine(_ line: String) -> String? {
    var text = line.drop(while: { $0 == " " || $0 == "\t" })
    guard text.first == ">" else { return nil }
    text = text.dropFirst()
    if text.first == " " {
      text = text.dropFirst()
    }
    return String(text)
  }

  private static func heading(_ trimmed: String) -> (level: Int, text: String)? {
    guard trimmed.hasPrefix("#") else { return nil }
    let level = trimmed.prefix(while: { $0 == "#" }).count
    guard (1...6).contains(level), trimmed.count > level else { return nil }
    let separatorIndex = trimmed.index(trimmed.startIndex, offsetBy: level)
    guard trimmed[separatorIndex] == " " else { return nil }
    let text = trimmed[trimmed.index(after: separatorIndex)...]
      .trimmingCharacters(in: .whitespaces)
    return text.isEmpty ? nil : (level, text)
  }

  static func isHorizontalRule(_ trimmed: String) -> Bool {
    guard trimmed.count >= 3, let first = trimmed.first,
      first == "-" || first == "_" || first == "*"
    else { return false }
    return trimmed.allSatisfy { $0 == first }
  }

  private static func taskListItem(_ trimmed: String) -> TaskListItem? {
    let bulletMarkers: [Character] = ["-", "*", "+"]
    guard let first = trimmed.first, bulletMarkers.contains(first) else { return nil }
    var rest = trimmed.dropFirst()
    guard rest.first == " " else { return nil }
    rest = rest.drop(while: { $0 == " " })
    guard rest.first == "[", rest.count >= 3 else { return nil }
    let mark = rest[rest.index(after: rest.startIndex)]
    let closeIndex = rest.index(rest.startIndex, offsetBy: 2)
    guard rest[closeIndex] == "]" else { return nil }
    let checked: Bool
    switch mark {
    case " ": checked = false
    case "x", "X": checked = true
    default: return nil
    }
    var text = rest.dropFirst(3)
    if let space = text.first, space != " " && !text.isEmpty { return nil }
    text = text.drop(while: { $0 == " " })
    return TaskListItem(text: String(text), checked: checked)
  }

  private static func bulletListItem(_ trimmed: String) -> String? {
    let bulletMarkers: [Character] = ["-", "*", "+"]
    guard let first = trimmed.first, bulletMarkers.contains(first) else { return nil }
    var rest = trimmed.dropFirst()
    guard rest.first == " " else { return nil }
    rest = rest.drop(while: { $0 == " " })
    guard !rest.isEmpty else { return nil }
    return String(rest)
  }

  static func orderedListItem(_ trimmed: String) -> OrderedListItem? {
    var cursor = trimmed.startIndex
    var digits = ""
    while cursor < trimmed.endIndex, trimmed[cursor].isNumber, digits.count < 9 {
      digits.append(trimmed[cursor])
      cursor = trimmed.index(after: cursor)
    }
    guard !digits.isEmpty, cursor < trimmed.endIndex else { return nil }
    let delimiter = trimmed[cursor]
    guard delimiter == "." || delimiter == ")" else { return nil }
    cursor = trimmed.index(after: cursor)
    guard cursor < trimmed.endIndex, trimmed[cursor].isWhitespace else { return nil }
    let text = trimmed[cursor...].drop(while: \.isWhitespace)
    guard !text.isEmpty, let number = Int(digits) else { return nil }
    return OrderedListItem(number: number, delimiter: String(delimiter), text: String(text))
  }
}
