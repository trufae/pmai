import Foundation
import MaiCore
import MaiMarkdown

/// A view either follows the conversation at the prompt or watches a fixed agent.
enum TerminalViewSource: Equatable {
  case shell(UUID)
  case current
  case conversation(String)
  case conversations
  case sessions
  case forks
  case thinking
  case voice
  case pins
  case log
  case todo
  case globalTodo
  case jobs
  case iconlog
  case tools(String?)
  case diffs
  case history
  case prompt

  var todoScope: AgentTodoScope? {
    switch self {
    case .todo: .local
    case .globalTodo: .global
    default: nil
    }
  }

  var selection: TerminalOutputSelection {
    switch self {
    case .thinking: .thinking
    case .tools(let name): .tools(name)
    case .iconlog: .iconlog
    default: .all
    }
  }
}

enum TerminalOutputSelection: Equatable {
  case all, thinking
  case iconlog
  case tools(String?)
}

struct TerminalMouseEvent {
  enum Action { case press, rightPress, drag, release, scroll(Int, horizontal: Bool) }
  var action: Action
  var column: Int
  var row: Int
}

enum TerminalMouseSelection {
  case tab(REPLTabSelection)
  case agent(REPLAgentSwitch)
  case toggleView(UUID)
  case pickView(UUID, title: String)
}

/// A session tree belongs to one chat tab. Each displayed logical row has a stable focus target.
struct TerminalSessionTree: Equatable {
  struct Row: Equatable {
    let pid: AgentPID?
    let label: String
    let focused: Bool
  }

  let chatID: UUID
  let rows: [Row]

  init(chatID: UUID, title: String, processes: [AgentProcessInfo], focusedPID: AgentPID?) {
    self.chatID = chatID
    func plain(_ value: String) -> String {
      value.components(separatedBy: .controlCharacters).joined(separator: " ")
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    let main = "Main · \(plain(title))"
    var targets: [(pid: AgentPID?, focused: Bool)] = []
    let labels = AgentProcessTree(processes).lines { process in
      let pid = process.depth == 0 ? nil : process.pid
      let focused = pid == focusedPID
      targets.append((pid, focused))
      let state = switch process.state {
      case .running: "running"
      case .completed where pid == nil: "idle"
      default: process.state.shortLabel
      }
      let name = pid.map {
        "#\($0.rawValue) \(plain(process.displayName))" + (process.externalSessionID == nil ? "" : " (ACP)")
      } ?? main
      return "\(focused ? "›" : " ") [\(state)] \(name)"
    }
    let mainFocused = focusedPID == nil
    let mainRow = Row(pid: nil, label: "\(mainFocused ? "›" : " ") [idle] \(main)", focused: mainFocused)
    let fallback = targets.contains(where: { $0.pid == nil }) ? [] : [mainRow]
    rows = fallback + zip(targets, labels).map { Row(pid: $0.0.pid, label: $0.1, focused: $0.0.focused) }
  }

  var text: String { rows.map(\.label).joined(separator: "\n") }
}

/// Input focus is separate from agent focus: inspecting a view never redirects messages.
struct TerminalView {
  var source: TerminalViewSource
  var title: String
  var shell: LocalShell?
  var focused = false
  var preferredHeight: Int?
  var preferredWidth: Int?
  var vertical = false
  var fullscreen = false
  var markdown: MarkdownTerminalRenderer?
  var buffer = TerminalOutputBuffer()
  var messages: [AgentMessage]?
  var todoText: String?
  var text: String?
  var sessions: TerminalSessionTree?
  var jobsOperation: (@Sendable (Int) async -> String)?
  var promptOperation: (@Sendable (String) async throws -> String)?
  var promptReply: (conversation: String, id: String, text: String)?

  /// Snapshots are independent of the conversation transcript.
  mutating func updateText(_ text: String) {
    guard self.text != text else { return }
    self.text = text
    let anchor = source == .diffs || source == .jobs || source == .sessions || source == .forks
      ? buffer.viewportAnchor : buffer.readingAnchor
    var output = TerminalOutputBuffer()
    if source == .prompt {
      output.configureMarkdown(markdown)
      let block = output.appendReply(text)
      output.finishReply(block)
    } else if source == .diffs {
      let styled = TerminalThemeStyle.lineRoles(text, color: nil, diff: true, diffPrefixLength: 0)
        .map { line in
          let markers = [line.foreground, line.background].compactMap { $0?.marker }.joined()
          return markers.isEmpty ? line.text : markers + line.text + "\u{1B}[0m"
        }.joined(separator: "\n")
      output.append(styled)
    } else {
      output.append(text)
    }
    buffer.updateView(from: output, selection: .all)
    if source == .diffs || source == .jobs || source == .prompt || source == .sessions || source == .forks {
      buffer.restoreAnchor(line: anchor?.line ?? 0, glyph: anchor?.glyph ?? 0)
    }
  }

  /// These sources use model messages, rather than rendered terminal output.
  var needsMessages: Bool { source == .pins || source == .log }

  mutating func updateTodo(_ text: String) {
    guard source.todoScope != nil, todoText != text else { return }
    todoText = text
    var output = TerminalOutputBuffer()
    if let markdown {
      output.configureMarkdown(markdown)
      let block = output.appendReply(text)
      output.finishReply(block)
    } else {
      output.append(text)
    }
    buffer.updateView(from: output, selection: .all)
  }

  mutating func updateMessages(_ messages: [AgentMessage]) {
    guard needsMessages, self.messages != messages else { return }
    self.messages = messages
    let text: String
    if source == .pins {
      let pinned = messages.enumerated().filter { $0.element.isPinned }
      text =
        pinned.isEmpty
        ? "No pinned messages. Use /msg pin INDEX or MESSAGE_ID."
        : pinned.map { index, message in
          let body = TranscriptCopy.render(message)
          return
            "[\(index + 1)] 📌 \(message.role.rawValue)\(message.ratingMarker):\n\(body.isEmpty ? "[empty message]" : body)"
        }.joined(separator: "\n\n")
    } else {
      text =
        messages.isEmpty
        ? "No conversation messages yet."
        : messages.map { message in
          let line = TranscriptCopy.render(message).components(separatedBy: .newlines).first ?? ""
          return "\(message.role.rawValue)\(message.ratingMarker): \(line.isEmpty ? "[empty message]" : line)"
        }.joined(separator: "\n")
    }
    var output = TerminalOutputBuffer()
    output.configureMarkdown(markdown)
    if markdown != nil {
      let block = output.appendReply(text)
      output.finishReply(block)
    } else {
      output.append(text)
    }
    buffer.updateView(from: output, selection: .all)
  }

  mutating func configureMarkdown(_ renderer: MarkdownTerminalRenderer?) {
    let enabledChanged = (markdown == nil) != (renderer == nil)
    markdown = renderer
    buffer.configureMarkdown(renderer)
    if enabledChanged, let todoText {
      self.todoText = nil
      updateTodo(todoText)
    }
  }

  /// Leave a separator and at least one row for the main conversation.
  static func height(availableRows: Int, preferredHeight: Int? = nil) -> Int {
    guard availableRows >= 3 else { return 0 }
    return max(1, min(availableRows - 2, preferredHeight ?? (availableRows - 1) / 2))
  }
}

