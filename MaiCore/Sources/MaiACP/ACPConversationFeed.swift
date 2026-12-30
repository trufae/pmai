import Foundation
import MaiCore

/// Independent ACP workers share a private checkpoint directory. A viewer
/// holds a shared interest lock, never the session's exclusive writer lease.
struct ACPConversationFeed: Sendable {
  let directory: URL
  let id: String
  var checkpoint: URL { directory.appendingPathComponent(id + ".json") }
  var live: URL { directory.appendingPathComponent(id + ".live") }
  var readers: URL { directory.appendingPathComponent(id + ".readers") }

  struct Tail: Codable {
    let checkpoint: String
    let updates: [JSONValue]
  }

  static func stamp(_ file: URL) -> String {
    guard let values = try? FileManager.default.attributesOfItem(atPath: file.path),
      let date = values[.modificationDate] as? Date else { return "" }
    return "\(date.timeIntervalSince1970)-\(values[.systemFileNumber] ?? 0)-\(values[.size] ?? 0)"
  }

  var hasReaders: Bool {
    guard FileManager.default.fileExists(atPath: readers.path) else { return false }
    do { _ = try MaiFileLock(url: readers, wait: false) }
    catch MaiFileLockError.busy { return true }
    catch { return false }
    return false
  }

  func clear() { try? FileManager.default.removeItem(at: live) }
}

/// Checkpoints replace history, while partial replies replace just the live rows.
/// REPL sessions already supply incremental ACP events.
public struct ACPConversationReader: Sendable {
  public private(set) var checkpoint: String?
  public private(set) var cursor: String?
  public private(set) var running = false
  public private(set) var outcome: String?
  private var savedCount = 0

  public init() {}

  public mutating func apply(_ value: JSONValue, to messages: inout [ACPConversationMessage]) {
    guard let fields = value.objectValue else { return }
    checkpoint = fields["checkpoint"]?.stringValue
    cursor = fields["cursor"]?.stringValue
    if let snapshot = fields["snapshot"] {
      ACPConversationTranscript.apply(snapshot, to: &messages)
      savedCount = messages.count
    }
    if let tail = fields["tail"]?.arrayValue {
      var rows: [ACPConversationMessage] = []
      for update in tail { ACPConversationTranscript.apply(update, to: &rows) }
      let start = min(savedCount, messages.count)
      for index in rows.indices where start + index < messages.count {
        let old = messages[start + index]
        if old.role == rows[index].role && old.toolID == rows[index].toolID { rows[index].id = old.id }
      }
      messages.replaceSubrange(start..., with: rows)
    }
    if let updates = fields["updates"]?.arrayValue {
      for update in updates {
        if let state = update.objectValue, state["sessionUpdate"]?.stringValue == "_pmai/session_state" {
          setState(state)
        } else {
          ACPConversationTranscript.apply(update, to: &messages)
        }
      }
    } else { setState(fields) }
  }

  private mutating func setState(_ fields: [String: JSONValue]) {
    running = fields["running"]?.boolValue == true
    outcome = fields["lastTurn"]?.objectValue?["outcome"]?.stringValue
  }
}
