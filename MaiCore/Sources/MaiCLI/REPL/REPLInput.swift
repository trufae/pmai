import Foundation
import MaiCore

/// What the REPL loop reacts to. Lines come from the input thread; the rest
/// from turns ending, tools asking for approval, and the process table.
enum REPLVoiceControl: Sendable { case toggleCapture, interrupt, discard }

enum REPLEvent: Sendable {
  case remoteInput(RemoteREPLInput)
  case remotePairing(RemoteHostingRequest)
  /// Buffered submissions may already have released the reader while a
  /// foreground command waited. Replaying them must not open a second prompt.
  case line(String, heredoc: Bool, promptID: String?, pasted: IndexSet = [], inputReleased: Bool = false,
    deferredEcho: Bool = false)
  case editInput(String, command: String? = nil, inputReleased: Bool = false)
  case foregroundFinished(UUID)
  case appQuestion(String, AsyncThrowingStream<String, any Error>.Continuation)
  case readerParked
  /// A non-nil ID means the signal/input path already cancelled that exact
  /// operation. `endedInput` distinguishes a raw Ctrl+C byte from SIGINT.
  case interrupt(REPLInterruptID?, endedInput: Bool)
  case endOfFile
  case exitDeadline
  case turnFinished(AgentPID, Result<AgentResult, any Error>)
  case summaryFinished(UUID, [AgentMessage]?)
  case question(UserQuestion, AgentEventContext, REPLReply<UserQuestion.Answer>)
  case questionFinished(REPLReply<UserQuestion.Answer>)
  case approval(ApprovalRequest, REPLApprovalReply)
  case approvalFinished(REPLApprovalReply)
  case compaction(AutocompactionRequest, REPLCompactionReply)
  case compactionFinished(REPLCompactionReply)
  case supervisor
  case voiceControl(REPLVoiceControl)
  case voiceTranscript(UUID, UUID, String)
  case voiceInterrupt(UUID)
  case voiceStatus(UUID, String?)
  case historyPage(TerminalHistoryPage)
  case switchAgent(REPLAgentSwitch, reply: @Sendable () -> Void)
  case switchTab(REPLTabSelection, reply: @Sendable () -> Void)
  case viewCommand(String, tab: UUID, reply: @Sendable () -> Void)
}

/// Progress is a wake-up, not a queue of workspace saves. Keep completion
/// notices separately so a later progress update cannot hide a finished run.
final class REPLSupervisorUpdates: @unchecked Sendable {
  struct Batch {
    var finished: [UUID: AgentProcessInfo] = [:]
    var hasChildren = false
    var needsAttention = false
    var changedPIDs: Set<AgentPID> = []
    var archived: Set<AgentPID> = []
    var removed: Set<AgentPID> = []
  }

  private let lock = NSLock()
  private var batch = Batch()
  private var scheduled = false

  /// Only the first update schedules a wake-up; typed lines keep their place.
  func insert(_ event: AgentSupervisorEvent) -> Bool {
    lock.withLock {
      let wakes = !scheduled
      scheduled = true
      if case .removed(let pid) = event {
        batch.removed.insert(pid)
        return wakes
      }
      let info: AgentProcessInfo
      switch event {
      case .started(let value), .changed(let value): info = value
      case .attention(let value):
        info = value
        batch.needsAttention = true
      case .finished(let value):
        info = value
        batch.finished[value.runID] = value
      case .archived(let value):
        info = value
        batch.archived.insert(value.pid)
      case .removed: return wakes
      }
      batch.hasChildren = batch.hasChildren || info.depth > 0
      batch.changedPIDs.insert(info.pid)
      return wakes
    }
  }

  func take() -> Batch {
    lock.withLock {
      defer { batch = Batch(); scheduled = false }
      return batch
    }
  }
}

struct REPLInterruptID: Equatable, Hashable, Sendable {
  let rawValue: UInt
}

/// Answers one approval a tool call is waiting on, exactly once.
typealias REPLApprovalReply = REPLReply<ApprovalDecision>
typealias REPLCompactionReply = REPLReply<AutocompactionDecision>

final class REPLReply<Decision: Sendable>: Sendable {
  let id = UUID()
  private let continuation: AsyncThrowingStream<Decision, any Error>.Continuation

  init(_ continuation: AsyncThrowingStream<Decision, any Error>.Continuation) {
    self.continuation = continuation
  }

  func resume(with decision: Decision) {
    continuation.yield(decision)
    continuation.finish()
  }

  func fail(_ error: any Error) {
    continuation.finish(throwing: error)
  }
}

/// Reads lines on a thread of its own, so the loop stays free to print while
/// a person types, and waits for the loop's go-ahead before each line: the
/// prompt then reflects what the loop knows, and nothing reads stdin while an
/// editor has the terminal.
final class REPLInputReader: @unchecked Sendable {
  struct Prompt: Sendable {
    var presentation: TerminalPrompt
    var completions: [String]
    var additionalCompletions: (@Sendable (String) -> [String])? = nil
    /// The line drawn above the prompt on a classic terminal; nil on the
    /// persistent screen, whose status row the loop keeps by itself.
    var separator: String?
  }

  private let editor: TerminalLineEditor
  private let continuation: AsyncStream<REPLEvent>.Continuation
  private let interrupt: @Sendable () -> Void
  private let gate = DispatchSemaphore(value: 0)
  private let lock = NSLock()
  private var next = Prompt(presentation: TerminalPrompt(text: "> "), completions: [], separator: nil)
  private var nextDialog: (@Sendable (TerminalLineEditor, @escaping () -> Bool) -> Void)?
  private var dialogCancelled = false
  private var stopped = false

  init(
    editor: TerminalLineEditor,
    continuation: AsyncStream<REPLEvent>.Continuation,
    interrupt: @escaping @Sendable () -> Void
  ) {
    self.editor = editor
    self.continuation = continuation
    self.interrupt = interrupt
  }

  func start() {
    let thread = Thread { [self] in run() }
    thread.name = "pmai-input"
    thread.start()
  }

  /// Lets the thread read one more line with this prompt.
  func resume(with prompt: Prompt? = nil) {
    if let prompt {
      update(prompt.presentation)
      lock.withLock { next = prompt }
    }
    gate.signal()
  }

  /// Changes an already open prompt without releasing another reader.
  func update(_ prompt: TerminalPrompt) {
    editor.updatePrompt(prompt)
  }

  func stop() {
    lock.withLock { stopped = true }
    gate.signal()
  }

  /// A dialog borrows a read from the input thread and leaves the line prompt parked.
  func present<Result: Sendable>(
    interrupts: TerminalInterruptHandler,
    read: @escaping @Sendable (TerminalLineEditor, @escaping () -> Bool) -> Result?
  ) async -> Result? {
    lock.withLock { dialogCancelled = false }
    let registration = interrupts.activate(reports: false) { [self] in
      lock.withLock { dialogCancelled = true }
    }
    let result: Result? = await withCheckedContinuation { reply in
      lock.withLock {
        nextDialog = { editor, cancelled in reply.resume(returning: read(editor, cancelled)) }
      }
      gate.signal()
    }
    return interrupts.deactivate(registration) ? nil : result
  }

  private func waitForPrompt() -> Prompt? {
    while true {
      gate.wait()
      let (prompt, dialog, done) = lock.withLock {
        defer { nextDialog = nil }
        return (next, nextDialog, stopped)
      }
      if let dialog {
        dialog(editor) { [self] in lock.withLock { dialogCancelled || stopped } }
      }
      if done { return nil }
      if dialog == nil { return prompt }
    }
  }

  private func run() {
    while let prompt = waitForPrompt() {
      guard
        let line = editor.readLine(
          prompt: prompt.presentation.text, completions: prompt.completions,
          additionalCompletions: prompt.additionalCompletions, separator: prompt.separator,
          acceptEmptyInput: false, tracksPromptUpdates: true,
          defersMessageEcho: {
            !$0.hasPrefix("<<") && (!$0.hasPrefix("/") || MaiCLI.isQueuePush($0))
          })
      else {
        continuation.yield(.endOfFile)
        return
      }
      if editor.wasInterrupted {
        interrupt()
        continue
      }
      if editor.wasParked {
        continuation.yield(.readerParked)
        continue
      }
      if editor.wantsExternalEditor {
        continuation.yield(.editInput(line))
        continue
      }
      let promptID = editor.submittedPromptID
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if editor.submittedShellInput {
        continuation.yield(.line(line, heredoc: false, promptID: promptID, deferredEcho: editor.deferredMessageEcho))
        continue
      }
      if promptID == nil, trimmed.hasPrefix("<<!") {
        let command = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
        continuation.yield(.editInput("", command: command.isEmpty ? nil : command))
        continue
      }
      guard promptID == nil, let delimiter = Self.heredocDelimiter(in: line) else {
        continuation.yield(.line(
          line, heredoc: false, promptID: promptID, pasted: editor.submittedPasteBytes,
          deferredEcho: editor.deferredMessageEcho))
        continue
      }
      var lines: [String] = []
      while true {
        guard let more = editor.readLine(
          prompt: "...> ", completions: [], rememberInput: false,
          tracksPromptUpdates: true, continuationPrompt: "...> ")
        else {
          continuation.yield(.endOfFile)
          return
        }
        if editor.wasInterrupted {
          interrupt()
          if editor.submittedPromptID != nil {
            guard waitForPrompt() != nil else { return }
            continue
          }
          break
        }
        if editor.wasParked {
          continuation.yield(.readerParked)
          guard waitForPrompt() != nil else { return }
          continue
        }
        if let promptID = editor.submittedPromptID {
          // Answer the modal through the event loop, retaining the heredoc
          // and its current line until the normal prompt resumes.
          continuation.yield(.line(more, heredoc: false, promptID: promptID, pasted: editor.submittedPasteBytes))
          guard waitForPrompt() != nil else { return }
          continue
        }
        if more == delimiter {
          continuation.yield(.line(lines.joined(separator: "\n"), heredoc: true, promptID: nil))
          break
        }
        lines.append(more)
      }
    }
  }

  /// `<<WORD` starts a multiline message that ends at WORD on a line of its own.
  static func heredocDelimiter(in input: String) -> String? {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("<<") else { return nil }
    let delimiter = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
    guard !delimiter.isEmpty, !delimiter.contains(where: \.isWhitespace) else { return nil }
    return delimiter
  }
}
