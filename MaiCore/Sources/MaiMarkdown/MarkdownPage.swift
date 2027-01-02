import Foundation

/// Page paths are relative to the checkout, even when navigating an mdBook in a subfolder.
public struct MarkdownPage: Sendable {
  public struct Heading: Sendable {
    public let title: String
    public let level: Int
    public let line: Int
    public let anchor: String
  }

  public struct Link: Sendable {
    public let title: String
    public let target: Target
    public let line: Int
    public let depth: Int
  }

  public struct Target: Hashable, Sendable {
    public let path: String
    public let anchor: String?

    public init?(_ destination: String, from page: String) {
      guard let url = URLComponents(string: destination), url.scheme == nil, url.host == nil,
        !url.path.contains("\\"), !url.path.contains("\0"), !url.path.contains(":") else { return nil }
      anchor = url.fragment
      if url.path.isEmpty {
        guard anchor != nil else { return nil }
        path = page
        return
      }
      var parts = url.path.hasPrefix("/") ? [] : Array(page.split(separator: "/").dropLast())
      for part in url.path.split(separator: "/") {
        switch part {
        case ".": continue
        case "..": guard parts.popLast() != nil else { return nil }
        default: parts.append(part)
        }
      }
      path = parts.joined(separator: "/")
      guard MarkdownPage.isPage(path) else { return nil }
    }
  }

  public static func isPage(_ path: String) -> Bool {
    let name = (path as NSString).lastPathComponent.lowercased()
    return name == "readme" || ["md", "mdx", "markdown", "mdown"].contains((name as NSString).pathExtension)
  }

  public static func destination(to path: String, from page: String) -> String {
    var source = page.split(separator: "/").dropLast()[...]
    var target = path.split(separator: "/")[...]
    while let first = source.first, first == target.first {
      source = source.dropFirst()
      target = target.dropFirst()
    }
    let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "()#?%:"))
    return String(repeating: "../", count: source.count)
      + (target.joined(separator: "/").addingPercentEncoding(withAllowedCharacters: allowed) ?? path)
  }

  public private(set) var headings: [Heading] = []
  public private(set) var links: [Link] = []

  public init(path: String, text: String) {
    var anchors = MarkdownAnchors()
    var fence: Substring?
    for (offset, raw) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
      let body = raw.drop(while: { $0 == " " || $0 == "\t" })
      if let first = body.first, first == "`" || first == "~" {
        let marker = body.prefix { $0 == first }
        if let open = fence {
          if marker.hasPrefix(open), body[marker.endIndex...].allSatisfy(\.isWhitespace) { fence = nil }
          continue
        } else if marker.count >= 3 { fence = marker; continue }
      }
      guard fence == nil, body.first == "#" || raw.contains("](") else { continue }
      let line = String(raw)
      let depth: Int
      switch MarkdownLineClassifier.classify(line) {
      case .heading(let level, let title):
        let plain = MarkdownInlineParser.plainText(title)
        headings.append(Heading(title: plain, level: level, line: offset + 1, anchor: anchors.next(plain)))
        depth = 0
      case .bullet(let indent, _), .ordered(let indent, _, _): depth = indent
      default: depth = 0
      }
      guard raw.contains("](") else { continue }
      var destination: String?
      var label = ""
      func flush() {
        if let destination, let target = Target(destination, from: path) {
          links.append(Link(title: label.isEmpty ? target.path : label, target: target, line: offset + 1, depth: depth))
        }
        label = ""
      }
      for run in MarkdownInlineParser.runs(from: line) {
        let next = run.style.contains(.image) ? nil : run.destination
        if next != destination { flush(); destination = next }
        if next != nil { label += run.text }
      }
      flush()
    }
  }
}

package struct MarkdownAnchors {
  private var used: Set<String> = []
  private var suffix: [String: Int] = [:]
  package init() {}

  package mutating func next(_ title: String) -> String {
    let base = title.lowercased().filter { $0.isLetter || $0.isNumber || "-_ ".contains($0) }
      .replacingOccurrences(of: " ", with: "-")
    var anchor = base
    while !used.insert(anchor).inserted {
      suffix[base, default: 0] += 1
      anchor = base + "-" + String(suffix[base, default: 0])
    }
    return anchor
  }
}
