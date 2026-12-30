import Foundation

/// Only offsets stay in memory. Long, unterminated lines are split at UTF-8 boundaries.
public struct JobLog: Sendable {
  private let bytes: Data
  private let starts: [Int]
  public var count: Int { starts.count }

  public init(file: URL) throws {
    let data = try Data(contentsOf: file, options: .alwaysMapped)
    bytes = data
    starts = try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Int] in
      var offsets: [Int] = []
      var start = 0
      while start < raw.count {
        if offsets.count % 4096 == 0 { try Task.checkCancellation() }
        offsets.append(start)
        let base = raw.baseAddress!.advanced(by: start)
        let size = min(raw.count - start, 2048)
        if let newline = memchr(base, 10, size) {
          start += base.distance(to: newline) + 1
        } else {
          start += size
          while start < raw.count && raw[start] & 0xc0 == 0x80 && start - offsets.last! < size + 3 { start += 1 }
        }
      }
      return offsets
    }
  }

  private func range(_ row: Int) -> Range<Int> {
    starts[row]..<(row + 1 == count ? bytes.count : starts[row + 1])
  }

  public func line(_ row: Int) -> String {
    var part = bytes[range(row)]
    if part.last == 10 { part = part.dropLast() }
    if part.last == 13 { part = part.dropLast() }
    return String(decoding: part, as: UTF8.self)
  }

  /// Matches are row indices, never a second copy of the log.
  public func matches(_ text: String) throws -> [Int] {
    guard !text.isEmpty else { return [] }
    let needle = Array(text.utf8)
    if !needle.allSatisfy({ $0 < 128 }) {
      return try starts.indices.filter { row in
        if row % 1024 == 0 { try Task.checkCancellation() }
        return line(row).range(of: text, options: [.literal, .caseInsensitive]) != nil
      }
    }
    // Scan ASCII directly in the mapping. Skip non-candidates using the final byte.
    func fold(_ value: UInt8) -> UInt8 { (65...90).contains(value) ? value + 32 : value }
    let pattern = needle.map(fold)
    var skip = Array(repeating: pattern.count, count: 256)
    for i in pattern.indices.dropLast() { skip[Int(pattern[i])] = pattern.count - i - 1 }
    return try bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Int] in
      var hits: [Int] = []
      for row in starts.indices {
        if row % 1024 == 0 { try Task.checkCancellation() }
        let bounds = range(row)
        var pos = bounds.lowerBound
        while pos <= bounds.upperBound - pattern.count {
          let last = fold(raw[pos + pattern.count - 1])
          if last == pattern.last && pattern.indices.dropLast().allSatisfy({ fold(raw[pos + $0]) == pattern[$0] }) {
            hits.append(row)
            break
          }
          pos += skip[Int(last)]
        }
      }
      return hits
    }
  }
}
