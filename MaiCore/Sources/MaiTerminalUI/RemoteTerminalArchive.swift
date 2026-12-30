import Foundation

/// A JSON header followed by raw PTY bytes. The file length determines the
/// next read offset, even if the app stops partway through appending a chunk.
public struct RemoteTerminalArchive: Sendable {
  static let queue = DispatchQueue(label: "io.github.trufae.mai.terminal-cache", qos: .utility)
  private static let retainedBytes = 1024 * 1024
  private let file: URL
  private let legacyFile: URL

  public struct Cursor: Sendable {
    public let remoteID: String?
    public let offset: Int
    fileprivate let fileLength: Int
    fileprivate let byteCount: Int
  }

  private struct Header: Codable {
    let remoteID: String?
    let startOffset: Int
  }

  private struct Legacy: Decodable {
    let remoteID: String?
    let offset: Int
    let transcript: Data
  }

  public init(id: UUID, directory: URL) {
    file = directory.appendingPathComponent(id.uuidString + ".session")
    legacyFile = file.appendingPathExtension("json")
  }

  public func load() async throws -> (Cursor?, Data) {
    try await Self.onDisk {
      guard FileManager.default.fileExists(atPath: file.path) else {
        guard let data = try? Data(contentsOf: legacyFile),
          let legacy = try? JSONDecoder().decode(Legacy.self, from: data), legacy.offset >= legacy.transcript.count
        else { return (nil, Data()) }
        let cursor = try replace(remoteID: legacy.remoteID, offset: legacy.offset, bytes: legacy.transcript)
        try? FileManager.default.removeItem(at: legacyFile)
        return (cursor, legacy.transcript)
      }
      let data = try Data(contentsOf: file)
      guard let newline = data.firstIndex(of: 10) else { throw CocoaError(.fileReadCorruptFile) }
      let header = try JSONDecoder().decode(Header.self, from: data.prefix(upTo: newline))
      let bytes = data.suffix(from: newline + 1)
      let (offset, overflow) = header.startOffset.addingReportingOverflow(bytes.count)
      guard !overflow, header.startOffset >= 0 else { throw CocoaError(.fileReadCorruptFile) }
      return (Cursor(remoteID: header.remoteID, offset: offset, fileLength: data.count, byteCount: bytes.count), bytes)
    }
  }

  public func begin(remoteID: String) async throws -> Cursor {
    try await Self.onDisk { try replace(remoteID: remoteID, offset: 0, bytes: Data()) }
  }

  public func append(_ bytes: Data, after cursor: Cursor) async throws -> Cursor {
    guard !bytes.isEmpty else { return cursor }
    return try await Self.onDisk {
      let output = try FileHandle(forUpdating: file)
      defer { try? output.close() }
      guard try output.seekToEnd() == UInt64(cursor.fileLength) else {
        throw CocoaError(.fileWriteUnknown)
      }
      let offset = cursor.offset + bytes.count
      let byteCount = cursor.byteCount + bytes.count
      if byteCount > 2 * Self.retainedBytes {
        let tailCount = min(cursor.byteCount, max(0, Self.retainedBytes - bytes.count))
        try output.seek(toOffset: UInt64(cursor.fileLength - tailCount))
        var tail = try output.read(upToCount: tailCount) ?? Data()
        guard tail.count == tailCount else { throw CocoaError(.fileReadCorruptFile) }
        tail.append(bytes.suffix(Self.retainedBytes))
        if let newline = tail.firstIndex(of: 10) { tail.removeSubrange(...newline) }
        return try replace(remoteID: cursor.remoteID, offset: offset, bytes: tail)
      }
      do { try output.write(contentsOf: bytes) } catch {
        try? output.truncate(atOffset: UInt64(cursor.fileLength))
        throw error
      }
      return Cursor(remoteID: cursor.remoteID, offset: offset,
        fileLength: cursor.fileLength + bytes.count, byteCount: byteCount)
    }
  }

  public func remove() async throws {
    try await Self.onDisk {
      for url in [legacyFile, file] where FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.removeItem(at: url)
      }
    }
  }

  private func replace(remoteID: String?, offset: Int, bytes: Data) throws -> Cursor {
    var data = try JSONEncoder().encode(Header(remoteID: remoteID, startOffset: offset - bytes.count))
    data.append(10)
    data.append(bytes)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: file, options: .atomic)
    return Cursor(remoteID: remoteID, offset: offset, fileLength: data.count, byteCount: bytes.count)
  }

  static func onDisk<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      queue.async { continuation.resume(with: Result(catching: operation)) }
    }
  }
}
