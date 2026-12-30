import Foundation
import MaiACP

/// A local PTY owned by a tab or split. The reader never owns its UI.
final class LocalShell: @unchecked Sendable {
  // Size changes are serialized by the screen lock.
  private var size: (Int, Int)
  #if os(macOS) || os(Linux) || os(Android)
  static let supported = true
  private let pty: RemotePTY
  private let reader: Task<Void, Never>
  #else
  static let supported = false
  #endif

  init(split: Bool, columns: Int, rows: Int, output: @escaping @Sendable (String) -> Void) throws {
    #if os(macOS) || os(Linux) || os(Android)
    size = (columns, rows)
    let terminal = try RemotePTY(cwd: URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
      columns: columns, rows: rows, presentation: split ? .split : .transcript)
    pty = terminal
    reader = Task.detached {
      var pending = Data()
      do {
        while !Task.isCancelled {
          let chunk = try await terminal.readOutput()
          pending.append(chunk.data)
          // Leave a partial UTF-8 scalar for the next PTY read.
          var end = pending.endIndex
          if chunk.exitCode == nil, let lead = pending.suffix(4).lastIndex(where: { $0 & 0xc0 != 0x80 }) {
            let byte = pending[lead]
            let length = byte >= 0xf0 ? 4 : byte >= 0xe0 ? 3 : byte >= 0xc0 ? 2 : 1
            if end - lead < length { end = lead }
          }
          if end > pending.startIndex {
            output(String(decoding: pending[..<end], as: UTF8.self))
            pending.removeSubrange(..<end)
          }
          if let status = chunk.exitCode {
            output("\n[shell exited: \(status)]\n")
            break
          }
        }
      } catch {
        if !Task.isCancelled { output("\n\(error.localizedDescription)\n") }
      }
      await terminal.stop()
    }
    #else
    throw CocoaError(.featureUnsupported)
    #endif
  }

  func send(_ bytes: Data) throws {
    #if os(macOS) || os(Linux) || os(Android)
    try pty.send(bytes)
    #endif
  }

  func resize(columns: Int, rows: Int) {
    #if os(macOS) || os(Linux) || os(Android)
    guard (columns, rows) != size else { return }
    size = (columns, rows)
    try? pty.resize(columns: columns, rows: rows)
    #endif
  }

  func stop() async {
    #if os(macOS) || os(Linux) || os(Android)
    reader.cancel()
    await reader.value
    #endif
  }

  deinit {
    #if os(macOS) || os(Linux) || os(Android)
    reader.cancel()
    #endif
  }
}
