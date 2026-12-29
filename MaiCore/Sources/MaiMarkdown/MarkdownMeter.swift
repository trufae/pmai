import Foundation
import MaiMeters

/// Only whole numeric fields are measurements. Leave prose, code, dates,
/// growth rates and unbounded values alone.
enum MarkdownMeter {
  static let progressLabels: Set<String> = [
    "progress", "completed", "completion", "done", "passed", "coverage", "usage",
    "used", "capacity", "memory", "disk", "quota", "storage", "tasks", "tests",
  ]

  static func label(_ text: String) -> String {
    text.trimmingCharacters(in: CharacterSet(charactersIn: "*_ ")).lowercased()
  }

  private static func quantity(_ text: String) -> (Double, String)? {
    let digits = text.prefix { $0 == "." || ($0.isASCII && $0.isNumber) }
    guard let number = Double(digits), number.isFinite else { return nil }
    let unit = text.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
    guard ["", "B", "KB", "MB", "GB", "TB", "KiB", "MiB", "GiB", "TiB", "tokens", "files"].contains(unit)
    else { return nil }
    return (number, unit)
  }

  static func ratio(_ used: String, _ total: String) -> Double? {
    guard let (a, u) = quantity(used), let (b, v) = quantity(total), u == v,
      b > 0, a <= b else { return nil }
    return a / b
  }

  static func fraction(_ text: String, allowRatio: Bool) -> Double? {
    let value = text.trimmingCharacters(in: CharacterSet(charactersIn: "*_ "))
    if value.hasSuffix("%") {
      return ratio(String(value.dropLast()), "100")
    }
    guard allowRatio else { return nil }
    let parts = value.replacingOccurrences(of: " of ", with: "/").components(separatedBy: "/")
    guard parts.count == 2 else { return nil }
    return ratio(parts[0].trimmingCharacters(in: .whitespaces), parts[1].trimmingCharacters(in: .whitespaces))
  }

  static func field(_ text: String, base: MarkdownLineBase) -> Double? {
    let list: Bool
    switch base {
    case .bullet, .ordered: list = true
    case .paragraph: list = false
    default: return nil
    }
    guard !text.contains("`"), !text.contains("\t") else { return nil }
    if text.hasSuffix(" completed") {
      return fraction(String(text.dropLast(" completed".count)), allowRatio: true)
    }
    guard let colon = text.firstIndex(of: ":") else { return nil }
    let name = label(String(text[..<colon]))
    let bounded = progressLabels.contains(name)
    guard bounded || ["cpu", "gpu", "battery"].contains(name)
      || (list && !name.isEmpty && name.split(separator: " ").count <= 4) else { return nil }
    return fraction(String(text[text.index(after: colon)...]), allowRatio: bounded)
  }

  static func columns(_ table: MarkdownTable) -> [Int: [Double]] {
    let headers = table.headers.map(label)
    var result: [Int: [Double]] = [:]
    for (column, header) in headers.enumerated() {
      guard !table.rows.isEmpty, table.rows.allSatisfy({ $0.count == headers.count }) else { break }
      let ratios = progressLabels.contains(header)
      let total = header == "used" ? headers.firstIndex(of: "total") : nil
      let values = table.rows.compactMap { row -> Double? in
        if let total { return ratio(row[column], row[total]) }
        return fraction(row[column], allowRatio: ratios)
      }
      if values.count == table.rows.count { result[column] = values }
    }
    return result
  }
}
