import Foundation

extension AgentCommandRecord {
  /// Older chats kept the call and structured result, but no launch timestamp
  /// or OS PID. Preserve the available evidence without inventing either.
  static func recovering(
    messages: [AgentMessage], sessionID: String, run: AgentEventContext
  ) -> [AgentCommandRecord] {
    var records: [AgentCommandRecord] = []
    for index in messages.indices where messages[index].role == .assistant {
      let calls = messages[index].toolCalls
      guard !calls.isEmpty else { continue }
      // An interrupted turn may have no result, and later turns can reuse the same ID.
      var results: [String: ToolResult] = [:]
      for message in messages[(index + 1)...] {
        guard message.role == .tool else { break }
        for result in message.toolResults { results[result.callID] = result }
      }
      for call in calls {
        let result = results.removeValue(forKey: call.id)
        if let record = recovering(call: call, result: result, sessionID: sessionID, run: run) {
          records.append(record)
        }
      }
    }
    return records
  }

  private static func recovering(
    call: ToolCall, result: ToolResult?, sessionID: String, run: AgentEventContext
  ) -> AgentCommandRecord? {
    var name = call.name
    var arguments = call.arguments.objectValue ?? [:]
    if name == ToolProxy.callName {
      name = arguments["name"]?.stringValue ?? ""
      arguments = arguments["arguments"]?.objectValue ?? [:]
    }
    guard name.hasPrefix("run_") else { return nil }
    var args = arguments["args"]?.arrayValue?.map { $0.stringValue ?? $0.compactJSONString } ?? []
    let command: String
    if let script = arguments["script"]?.stringValue, !script.isEmpty {
      command = script
    } else if let script = arguments["command"]?.stringValue, !script.isEmpty {
      command = script
    } else if let lines = arguments["commands"]?.arrayValue?.compactMap(\.stringValue),
      !lines.isEmpty
    {
      command = lines.joined(separator: "\n")
    } else if !args.isEmpty {
      command = args.removeFirst()
    } else {
      return nil
    }
    let metadata = result?.structuredContent?.objectValue ?? [:]
    // Rejected/invalid calls never launched a process.
    guard result == nil || metadata["exitCode"] != nil || metadata["durationMs"] != nil else {
      return nil
    }
    let exit = metadata["exitCode"]?.intValue.flatMap(Int32.init(exactly:))
    let pid = metadata["pid"]?.intValue.flatMap(Int32.init(exactly:))
    return AgentCommandRecord(
      id: UUID(), sessionID: sessionID, run: run, callID: call.id, tool: name,
      pid: pid.flatMap { $0 > 0 ? $0 : nil }, command: command, arguments: args,
      cwd: metadata["cwd"]?.stringValue ?? arguments["cwd"]?.stringValue ?? "—",
      durationMs: metadata["durationMs"]?.intValue.map { max(0, $0) }, exitCode: exit,
      state: result == nil
        ? .interrupted : metadata["timedOut"]?.boolValue == true ? .timedOut : .exited)
  }
}
