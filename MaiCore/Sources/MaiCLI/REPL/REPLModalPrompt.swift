import Foundation
import MaiACP
import MaiCore

/// A stable identity separates a question's input from chat drafts and other questions.
struct TerminalPrompt: Equatable, Sendable {
  var text: String
  var conversationID: String? = nil
  var historyScope: String? = nil
  var id: String? = nil
  var choices: [String] = []
  var submitOnChoice = false
  var hasMultipleTabs = false
  var shell = false
  var decision: UserQuestion?

  var isModal: Bool { id != nil }
}

/// The same active modal supplies the editor, pinned question, status row, and input routing.
enum REPLModalPrompt {
  case decision(UserQuestion, id: UUID)
  case approval(ApprovalRequest, id: UUID, editing: Bool)
  case compaction(AutocompactionRequest, id: UUID)
  case queue
  case limit(AgentRunInterruption, id: UUID)
  case chop(id: String)
  case reset(id: UUID)
  case rewind(id: UUID, hasPins: Bool)

  static let remoteRunLimitHelp = "continue turns off this limit for this chat · stop keeps the work so far"

  static func approvalHelp(_ request: ApprovalRequest) -> String {
    request.tool.name == "files_path_access"
      ? "y (yes, this access) · a (always yolo, saved for project) · s (yolo, this session) · n (no) · c (cancel run); /path allow PATH grants ongoing access"
      : "y (yes) · a (always yolo, saved for project) · s (yolo, this session) · t (yolo, this tool, saved for project) · n (no) · e (edit arguments) · c (cancel run); a/s include path approvals"
  }

  var input: TerminalPrompt {
    switch self {
    case .decision(let question, let id):
      let choices = question.choices.indices.map { String($0 + 1) }
      let hint = question.type == .multi ? "numbers (1,3) or text" : question.type == .confirm ? "yes/no" : "answer"
      return TerminalPrompt(text: hint + "> ", id: "decision-\(id)", choices: choices, decision: question)
    case .approval(let request, let id, let editing):
      if request.runLimitSummary != nil {
        let choices = ["continue", "stop"]
        return TerminalPrompt(text: "limit [\(choices.joined(separator: "/"))]> ", id: "approval-\(id)", choices: choices)
      }
      if editing {
        return TerminalPrompt(text: "json> ", id: "edit-\(id)")
      }
      let choices = request.tool.name == "files_path_access" ? ["y", "a", "s", "n", "c"] : ["y", "a", "s", "t", "n", "e", "c"]
      return TerminalPrompt(text: "approve [\(choices.joined(separator: "/"))]> ", id: "approval-\(id)", choices: choices)
    case .compaction(let request, let id):
      let choices = request.pruning == nil
        ? ["y", "a", "n", "m", "x", "c"]
        : ["p", "y", "a", "n", "m", "x", "c"]
      return TerminalPrompt(text: "compact [\(choices.joined(separator: "/"))]> ", id: "compaction-\(id)", choices: choices)
    case .queue:
      return TerminalPrompt(text: "queue [submit/ignore/clear]> ", id: "queue", choices: ["submit", "ignore", "clear"])
    case .limit(_, let id):
      return TerminalPrompt(text: "limit [continue/stop]> ", id: "limit-\(id)", choices: ["continue", "stop"])
    case .chop(let id):
      return TerminalPrompt(text: "chop [n/b/p/e/d/x/q]> ", id: "chop-\(id)", choices: ["n", "b", "p", "e", "d", "x", "q"])
    case .reset(let id):
      return TerminalPrompt(text: "reset [reset/cancel]> ", id: "reset-\(id)", choices: ["reset", "cancel"])
    case .rewind(let id, let hasPins):
      let choices = hasPins ? ["c", "m", "p", "f"] : ["c", "m", "f"]
      return TerminalPrompt(text: "rewind [\(choices.joined(separator: "/"))]> ", id: "rewind-\(id)",
        choices: choices, submitOnChoice: true)
    }
  }

  var question: String? {
    switch self {
    case .decision(let question, _): return question.displayText
    case .approval(let request, _, let editing):
      if let summary = request.runLimitSummary {
        return "\(request.run.agentID): \(summary). What should happen next?\n" + Self.remoteRunLimitHelp
      }
      let who = request.run.pid.map { "Agent#\($0.rawValue): " } ?? ""
      let purpose = request.call.displayPurpose.map { $0 + "\n" } ?? ""
      return "\(who)Approve \(request.tool.annotations.approval.rawValue) tool '\(request.tool.name)'?\n\(purpose)Arguments: \(request.call.arguments.compactJSONString)\n"
        + (editing ? "Enter the replacement arguments as a JSON object." : Self.approvalHelp(request))
    case .compaction(let request, _):
      let pruning = request.pruning.map { "\nPruning preview: \($0.summary)." } ?? ""
      return "Context limit for \(request.run.agentID): about \(request.estimatedTokens) tokens (threshold \(request.threshold)). What should happen next?\(pruning)\n"
        + (request.pruning == nil ? "" : "p prune tool output · ")
        + "y summarize · a always summarize (yolo) · n keep context · m change model · x clear chat · c stop"
    case .queue:
      return "Submit queued messages before this message, ignore them for this turn, or clear them?\nsubmit · ignore · clear"
    case .limit(let reason, _):
      return "\(reason.summary).\ncontinue turns off this limit and saves the setting · stop keeps the work so far"
    case .chop, .rewind:
      return nil
    case .reset:
      return "Restore all /set options to stock defaults for the current agent, global settings, and this project's approval/debug settings?\nActive voice will stop. Providers, credentials, chats, prompts, and tool selections are kept.\nreset · cancel (Ctrl+C cancels)"
    }
  }

  /// Wrap plain question text without allowing terminal controls into the footer.
  static func questionRows(_ text: String, width: Int, height: Int) -> [String] {
    guard height > 0 else { return [] }
    let plain = text.components(separatedBy: "\n").map {
      $0.components(separatedBy: .controlCharacters).joined(separator: " ")
    }.joined(separator: "\n")
    var buffer = TerminalOutputBuffer()
    buffer.append(plain)
    let rows = buffer.visibleRows(width: max(1, width), height: Int.max)
    guard rows.count > height else { return rows }
    var visible = Array(rows.prefix(height))
    visible[height - 1] = width >= 22 && height > 1
      ? "… full details in chat" : String(visible[height - 1].dropLast()) + "…"
    return visible
  }

  var status: String {
    switch self {
    case .decision: return "WAITING FOR USER · Enter submits · Esc skips · Ctrl+C cancels"
    case .approval(let request, _, let editing):
      if request.runLimitSummary != nil {
        return "RUN LIMIT · \(request.run.agentID) · choose below · Ctrl+C stops"
      }
      let who = request.run.pid.map { " · agent#\($0.rawValue)" } ?? ""
      return "\(editing ? "EDIT ARGUMENTS" : "APPROVAL REQUIRED") · \(request.tool.name)\(who) · \(editing ? "JSON object" : "answer below") · Ctrl+C cancels"
    case .compaction(let request, _):
      return "CONTEXT DECISION · \(request.run.agentID) · answer below · Ctrl+C cancels"
    case .queue:
      return "QUEUED MESSAGES · choose below · Ctrl+C cancels new message"
    case .limit:
      return "RUN LIMIT · choose below · Ctrl+C stops"
    case .chop:
      return "CHAT CHOP · n next · b previous · p pin/unpin · e edit · d delete · x chop after · q / Ctrl+C quit"
    case .reset:
      return "RESET SETTINGS · choose reset or cancel · Ctrl+C cancels"
    case .rewind(_, let hasPins):
      return "REWIND · [c] cancel · [m] lastmsg" + (hasPins ? " · [p] lastpin" : "") + " · [f] firstmsg"
    }
  }
}
