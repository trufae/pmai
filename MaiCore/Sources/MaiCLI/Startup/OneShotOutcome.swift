import Foundation
import MaiCore

extension MaiCLI.OneShotSubmission {
  func outcome(
    messages: [AgentMessage], process: AgentPID?, diagnostics: [AgentDiagnosticRecord],
    commands: [AgentCommandRecord]
  ) -> JSONValue {
    let result: AgentResult? = if case .finished(let result) = self { result } else { nil }
    func belongsToRun(_ context: AgentEventContext) -> Bool {
      if let result { return context.runID == result.runID }
      return process != nil && context.pid == process
    }
    let lastReply = diagnostics.last {
      belongsToRun($0.context) && $0.kind == "model.response"
        && ($0.purpose == "conversation" || $0.purpose == "tool-selection")
    }
    let answerDelivered = result.map {
      $0.interruption == nil && $0.stopReason != .length && $0.stopReason != .contentFilter
        && $0.stopReason != .cancelled && $0.response.toolCalls.isEmpty
        && !$0.response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    } ?? false
    let stop: String
    switch self {
    case .notStarted: stop = "not_started"
    case .cancelled: stop = "cancelled"
    case .error: stop = "error"
    case .finished(let result):
      switch result.interruption {
      case .modelTurns: stop = "model_turn_limit"
      case .toolCalls: stop = "tool_call_limit"
      case .totalTokens: stop = "total_token_limit"
      case .time: stop = "time_limit"
      case nil: stop = answerDelivered ? "answered" : "no_final_answer"
      }
    }

    var names: [String: String] = [:]
    var tools: [JSONValue] = []
    for message in messages {
      for call in message.toolCalls {
        let target = call.name == ToolProxy.callName ? call.arguments.objectValue?["name"]?.stringValue : nil
        names[call.id] = target ?? call.name
      }
      for tool in message.toolResults {
        let name = names.removeValue(forKey: tool.callID)
        let fields = tool.structuredContent?.objectValue
        var effect: [String: JSONValue] = [
          "call_id": .string(tool.callID), "name": name.map(JSONValue.string) ?? .null,
          "is_error": .bool(tool.isError),
        ]
        if name?.hasPrefix("files_") == true, let changed = fields?["changed"]?.boolValue {
          effect["changed"] = .bool(changed)
          effect["changed_paths"] = fields?["changed_paths"]
            ?? .array(changed ? [fields?["path"]].compactMap { $0 } : [])
        }
        tools.append(.object(effect))
      }
    }
    let commandEffects = commands.filter { belongsToRun($0.run) }.map { command in
      JSONValue.object([
        "call_id": .string(command.callID), "tool": .string(command.tool),
        "state": .string(command.state.rawValue),
        "exit_code": command.exitCode.map { .integer(Int($0)) } ?? .null,
      ])
    }
    return .object([
      "version": .integer(1), "answer_delivered": .bool(answerDelivered),
      "last_provider_stop": lastReply?.value.objectValue?["stopReason"] ?? .null,
      "client_stop": .string(stop), "interruption": result?.interruption.map { .string($0.summary) } ?? .null,
      "model_turns": result.map { .integer($0.modelTurns) } ?? .null,
      "tool_calls": result.map { .integer($0.toolCalls) } ?? .null,
      "tool_results": .array(tools), "commands": .array(commandEffects),
    ])
  }
}
