import Foundation
import MaiCore

#if canImport(Android)
  import Android
#elseif canImport(Musl)
  import Musl
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

/// Completion words and the option currently applied to the input line.
struct CompletionMenu: Equatable {
  var options: [String]
  var selected: Int
}

/// Where a line editor draws. The classic surface owns the rows at the end of
/// a scrolling terminal, the way a shell prompt does; `TerminalScreen` owns
/// rows that stay below the output while agents print.
protocol LineEditorSurface: AnyObject {
  /// Rows the input may take before it scrolls inside its own area.
  func maximumInputRows() -> Int
  /// Draws the whole input area: one styled string per row, cleared first,
  /// with the caret on `caretRow` after `caretColumn` cells.
  func drawInput(rows: [String], caretRow: Int, caretColumn: Int)
  /// The input was accepted: `styled`, which may span lines, stays on screen
  /// as a record and the area is free again.
  func acceptInput(styled: String)
  func acceptUserInput(text: String, styled: String)
  func clearSubmittedInput()
  /// Ctrl+C threw the input away.
  func cancelInput()
  /// Clears the display while keeping the input and terminal layout.
  func clearScreen()
  func dismissSelection()
  func copyTextSelection() -> Bool
  /// Scrolls by wheel events or pages; plain terminal surfaces ignore it.
  func scrollOutput(wheel: Int, pages: Int)
  /// Jumps to the beginning or end of the focused output frame.
  func scrollOutput(toEnd: Bool)
  var viewHasFocus: Bool { get }
  func toggleViewFocus() -> Bool
  func focusPrompt()
  func scrollView(lines: Int)
  func resizeView(lines: Int)
  func toggleViewLayout()
  func toggleViewFullscreen()
  func setViewSearching(_ searching: Bool)
  func closeView()
  func handleMouse(_ event: TerminalMouseEvent, allowViewFocus: Bool) -> TerminalMouseSelection?
  /// Text that belongs with the output, such as completion candidates.
  func emit(_ text: String)
  /// The line drawn above a fresh prompt, or nothing.
  func drawSeparator(styled: String?)
  func bell()
  /// Shows the rotating tab-completion options above the prompt, replacing
  /// the status line, or clears them when `menu` is nil.
  func drawCompletionMenu(_ menu: CompletionMenu?)
  /// Hands the terminal back to the shell for Ctrl+Z and takes it again.
  func suspendProcess()
  /// Keystrokes the surface read from the terminal while it asked it
  /// something, in the order they were typed; the editor consumes them first.
  func pendingInput() -> [UInt8]
}

extension LineEditorSurface {
  func dismissSelection() {}
  func copyTextSelection() -> Bool { false }

  func acceptUserInput(text: String, styled: String) {
    acceptInput(styled: styled)
  }
  func clearSubmittedInput() { acceptInput(styled: "") }
  func scrollOutput(wheel: Int, pages: Int) {}
  func scrollOutput(toEnd: Bool) {}
  var viewHasFocus: Bool { false }
  func toggleViewFocus() -> Bool { false }
  func focusPrompt() {}
  func scrollView(lines: Int) {}
  func resizeView(lines: Int) {}
  func toggleViewLayout() {}
  func toggleViewFullscreen() {}
  func setViewSearching(_ searching: Bool) {}
  func closeView() {}
  func handleMouse(_ event: TerminalMouseEvent, allowViewFocus: Bool) -> TerminalMouseSelection? { nil }
  func pendingInput() -> [UInt8] { [] }
  /// Surfaces with no status row simply do not show the menu.
  func drawCompletionMenu(_ menu: CompletionMenu?) {}
}

/// Terminal modes the editor turns on while it reads: bracketed paste, so a
/// pasted text arrives whole with its newlines instead of as typed lines, and
/// xterm's modifyOtherKeys and kitty's disambiguation, so Shift+Enter is told apart
/// from Enter on terminals that need asking. Terminals without either ignore
/// the sequences.
enum TerminalInputModes {
  static let enable = "\u{1B}[?2004h\u{1B}[>4;2m\u{1B}[>1u"
  static let disable = "\u{1B}[<u\u{1B}[>4;0m\u{1B}[?2004l"
}

/// The surface of a plain scrolling terminal: the input starts on the row the
/// cursor is on and grows downwards, and the editor owns the tty mode while
/// it reads.
private final class ClassicEditorSurface: LineEditorSurface {
  private var cooked: termios
  private var raw: termios
  private let backgroundStyle: String
  /// The row of the input area the caret was left on, which is how far up
  /// the area starts at the next draw.
  private var caretRow = 0
  private var drawnRows = 0
  /// Avoid reprinting the fallback list while Tab cycles through it.
  private var lastMenuKey: String?

  init(cooked: termios, raw: termios, background: String) {
    self.cooked = cooked
    self.raw = raw
    backgroundStyle = TerminalLineEditor.backgroundColorCode(background).map { "\u{1B}[\($0)m" } ?? ""
  }

  func maximumInputRows() -> Int {
    max(1, TerminalLineEditor.terminalRows() - 1)
  }

  func drawInput(rows: [String], caretRow: Int, caretColumn: Int) {
    var out = "\r" + up(self.caretRow) + "\u{1B}[J"
    for (index, row) in rows.enumerated() {
      out += backgroundStyle + "\u{1B}[2K" + row
      if index < rows.count - 1 { out += "\n" }
    }
    out += up(rows.count - 1 - caretRow) + "\r\u{1B}[\(caretColumn + 1)G"
    write(out)
    self.caretRow = caretRow
    drawnRows = rows.count
  }

  func acceptInput(styled: String) {
    write("\r" + up(caretRow) + "\u{1B}[J" + styled + "\n")
    caretRow = 0
    drawnRows = 0
  }

  func cancelInput() {
    acceptInput(styled: "^C")
  }

  func clearScreen() {
    write("\u{1B}[2J\u{1B}[H")
    caretRow = 0
    drawnRows = 0
  }

  func emit(_ text: String) {
    write("\r" + down(max(0, drawnRows - 1 - caretRow)) + "\n" + text)
    caretRow = 0
    drawnRows = 0
  }

  func drawSeparator(styled: String?) {
    guard let styled else { return }
    write("\r\u{1B}[2K" + styled + "\n")
  }

  func bell() {
    write("\u{7}")
  }

  /// The classic surface has no status row; show a plain list once.
  func drawCompletionMenu(_ menu: CompletionMenu?) {
    guard let menu else {
      lastMenuKey = nil
      return
    }
    let key = menu.options.joined(separator: "\u{0}")
    guard key != lastMenuKey else { return }
    lastMenuKey = key
    let options = menu.options.map { $0.isEmpty ? "↵" : $0 }
    emit(options.joined(separator: "  ") + "\n")
  }

  func suspendProcess() {
    // ISIG is disabled while editing so Ctrl+Z arrives as a byte. Restore the
    // shell's terminal mode before stopping, then re-enter raw mode after `fg`.
    // The Windows console has no job control, so Ctrl+Z is simply ignored.
    #if !os(Windows)
      write("\r" + up(caretRow) + "\u{1B}[J^Z\n" + TerminalInputModes.disable)
      caretRow = 0
      drawnRows = 0
      _ = tcsetattr(STDIN_FILENO, TCSADRAIN, &cooked)
      // The input thread can inherit a blocked SIGTSTP. SIGSTOP cannot be
      // blocked, so raw mode is restored only after the shell resumes us.
      _ = raise(SIGSTOP)
      _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
      write(TerminalInputModes.enable)
    #endif
  }

  private func up(_ rows: Int) -> String {
    rows > 0 ? "\u{1B}[\(rows)A" : ""
  }

  private func down(_ rows: Int) -> String {
    rows > 0 ? "\u{1B}[\(rows)B" : ""
  }

  private func write(_ value: String) {
    FileHandle.standardOutput.write(Data(value.utf8))
  }
}

/// Small dependency-free line editor for the REPL. Non-interactive input keeps
/// normal `readLine` behaviour, while terminals gain history, completion, and
/// input spanning several lines: Shift+Enter (Alt+Enter or Ctrl+J where the
/// terminal cannot tell Shift+Enter apart) breaks the line, a paste keeps its
/// newlines, and Enter submits the whole text.
final class TerminalLineEditor {
  let inputGate = TerminalInputGate()
  private struct HistoryEntry: Codable {
    let text: String
    var scope: String? = nil
    var pasted: IndexSet? = nil
  }

  private struct ReverseSearchState {
    var query: [UInt8] = []
    var matchIndex: Int?
    var failed: Bool
  }

  private enum ReverseSearchResult {
    case accepted(line: [UInt8], historyIndex: Int?, cursor: Int)
    case cancelled
    case interrupted
    case submitted([UInt8], historyIndex: Int?)
    case endOfFile
  }

  /// One keystroke, or a pasted block, decoded from the terminal's bytes.
  private enum Key {
    /// An asynchronous prompt change, handled between complete keystrokes.
    case refreshPrompt
    case resize
    /// A plain byte: a control character or the first byte of a character.
    case byte(UInt8)
    /// A whole character the terminal reported through an escape sequence.
    case text([UInt8])
    case up, down, left, right, home, end, delete
    case globalHistory(older: Bool)
    case pageUp, pageDown
    case outputBoundary(toEnd: Bool)
    case backTab
    case switchAgent(REPLAgentSwitch)
    case switchTab(REPLTabSelection)
    case editDraft, help
    case exitREPL
    case mouse(TerminalMouseEvent)
    /// Shift+Enter or Alt+Enter: a line break inside the input.
    case newline
    /// A bracketed paste, as sent.
    case paste([UInt8])
    case escape
    /// A sequence the editor has no use for.
    case ignored
  }

  private let historyURL: URL?
  private var savedHistory: [HistoryEntry]
  private var shellHistory: [HistoryEntry] = []
  private var history: [HistoryEntry] {
    get { activePrompt.shell ? shellHistory : savedHistory }
    set {
      if activePrompt.shell { shellHistory = newValue }
      else { savedHistory = newValue }
    }
  }
  private let maximumHistory = 500
  private var ui = ConfiguredTerminalUI()
  private(set) var wasInterrupted = false
  private(set) var wasParked = false
  private(set) var wantsExternalEditor = false
  var submittedShellInput: Bool { activePrompt.shell }
  private(set) var submittedPromptID: String?
  private(set) var deferredMessageEcho = false
  private(set) var submittedPasteBytes = IndexSet()
  private let promptLock = NSLock()
  private var publishedPrompt: TerminalPrompt?
  private var pendingPrompt: TerminalPrompt?
  private var recoveredInput: String?
  private var parkRequested = false
  private var parkedModalDraft: (id: String?, bytes: [UInt8], cursor: Int, pasted: IndexSet)?
  // Only the input thread touches the active prompt and saved chat draft.
  private var activePrompt = TerminalPrompt(text: "")
  private var tracksPromptUpdates = false
  private var defersMessageEcho: ((String) -> Bool)?
  private var continuationPrompt: String?
  var onVoiceControl: (@Sendable (REPLVoiceControl) -> Void)?
  var onTabSwitch: (@Sendable (REPLTabSelection) -> Void)?
  var onAgentSwitch: (@Sendable (REPLAgentSwitch) -> Void)?
  var onViewCommand: (@Sendable (String, UUID) -> Void)?
  private var conversationDrafts: [String: (bytes: [UInt8], cursor: Int, pasted: IndexSet)] = [:]
  /// A surface that owns the tty for the whole session. While one is
  /// installed the editor neither changes the terminal mode nor draws a
  /// separator; the surface keeps the row and the status line.
  private var persistentSurface: LineEditorSurface?
  /// Where the current `readLine` draws.
  private var surface: LineEditorSurface?
  /// The first of the input's lines shown when there are more than fit.
  private var viewTop = 0
  private var drawnSize = (columns: 0, rows: 0)
  private var dialogCancelled: (() -> Bool)?
  /// Bytes read ahead of the editor, consumed before the terminal is read.
  private var typeahead: [UInt8] = []
  private var pendingKey: Key?
  /// The rotation Tab is walking, and the full matches it came from, kept
  /// while the input still belongs to it.
  private var completionMenu: CompletionMenu?
  private var completionMatches: [String] = []
  private var completionQuery: String?

  init(historyURL: URL? = nil) {
    self.historyURL = historyURL
    savedHistory = Self.loadHistory(from: historyURL)
  }

  func configure(ui: ConfiguredTerminalUI) {
    self.ui = ui
  }

  func install(surface: LineEditorSurface?) {
    persistentSurface = surface
  }

  /// Called while the reader is parked. Recovery becomes an editable normal
  /// draft, never an answer to a modal that arrived in the meantime.
  func recoverInput(_ text: String) {
    promptLock.withLock { recoveredInput = text }
  }

  /// Return the reader to its gate between keystrokes, retaining the draft.
  func requestPark(_ requested: Bool) {
    promptLock.withLock { parkRequested = requested }
  }

  /// Publish from the event loop; the input thread applies it on its next poll.
  func updatePrompt(_ prompt: TerminalPrompt) {
    promptLock.withLock {
      guard prompt != publishedPrompt else { return }
      publishedPrompt = prompt
      pendingPrompt = prompt
    }
  }

  private func takePromptUpdate() -> TerminalPrompt? {
    promptLock.withLock {
      defer { pendingPrompt = nil }
      return pendingPrompt
    }
  }

  /// The input thread runs this over the buffer, including while editing a draft.
  func readPicker(
    _ picker: TerminalListPicker, on screen: TerminalScreen,
    selectionChanged: ((Int?) -> Void)? = nil, cancelled: @escaping () -> Bool
  ) -> TerminalListPicker.Choice? {
    readListDialog(picker, on: screen, selectionChanged: selectionChanged, cancelled: cancelled) {
      .submit($0)
    }?.value
  }

  /// Escape in a child restores the parent's filter, selection, and scroll position.
  func readListDialog<Value>(
    _ picker: TerminalListPicker, on screen: TerminalScreen,
    selectionChanged: ((Int?) -> Void)? = nil, keepsOpen: Bool = false,
    cancelled: @escaping () -> Bool,
    select: (TerminalListPicker.Choice) -> TerminalDialogResult<Value>?
  ) -> TerminalDialogResult<Value>? {
    guard !picker.labels.isEmpty else { return nil }
    return readDialog(.list(picker), on: screen, keepsOpen: keepsOpen, cancelled: cancelled) {
      while let event = handlePicker(on: screen, selectionChanged: selectionChanged, cancelled: cancelled) {
        guard case .submit(let choice) = event else { return .back }
        guard let parent = screen.activePicker else { return nil }
        let result = select(choice)
        guard case .back = result else { return result }
        guard !cancelled(), screen.showDialog(.list(parent)) else { return nil }
      }
      return nil
    }
  }

  private func readDialog<Result>(
    _ dialog: TerminalDialog, on screen: TerminalScreen, keepsOpen: Bool = false,
    cancelled: @escaping () -> Bool,
    read: () -> Result?
  ) -> Result? {
    guard !cancelled(), screen.showDialog(dialog) else { return nil }
    let previousSurface = surface
    let previousCancellation = dialogCancelled
    surface = screen
    dialogCancelled = cancelled
    defer {
      dialogCancelled = previousCancellation
      surface = previousSurface
      if previousCancellation == nil && !keepsOpen { screen.closeDialog() }
    }
    drawnSize = Self.terminalSize()
    return read()
  }

  func readHelp(_ browser: HelpBrowser, on screen: TerminalScreen,
    cancelled: @escaping () -> Bool) -> String? {
    readDialog(.help(browser), on: screen, cancelled: cancelled) {
      while let key = readKey(), !cancelled(), var help = screen.activeHelp {
        switch key {
        case .byte(3), .refreshPrompt, .exitREPL: return nil
        case .byte(26): screen.suspendProcess()
        case .resize:
          drawnSize = Self.terminalSize()
          screen.resizedIfNeeded()
          continue
        case .mouse(let event): screen.helpMouse(event, browser: &help)
        case .byte(9):
          if let command = help.insertion { return command }
        case .up: help.move(-1)
        case .down: help.move(1)
        case .pageUp: help.move(-1, pages: true)
        case .pageDown: help.move(1, pages: true)
        case .home: help.move(-Int.max / 2)
        case .end: help.move(Int.max / 2)
        case .right, .byte(13), .byte(10): help.openSelection()
        case .left, .escape:
          if !help.back() { return nil }
        case .byte(8), .byte(127):
          if help.searching && !help.query.isEmpty { help.search(String(help.query.dropLast())) }
          else if !help.back() { return nil }
        case .byte(21): help.search("")
        default:
          let text: String
          switch key {
          case .byte(let byte) where byte >= 32:
            text = String(decoding: readCharacter(startingWith: byte), as: UTF8.self)
          case .text(let bytes), .paste(let bytes):
            text = String(decoding: bytes, as: UTF8.self).components(separatedBy: .controlCharacters).joined(separator: " ")
          default: continue
          }
          if help.searching { help.search(help.query + text) }
          else {
            switch text {
            case "q": return nil
            case "e" where help.settingKey != nil: return help.insertion
            case "r": if let key = help.settingKey { return "/reset " + key }
            case "v": help.showValues()
            case "/": help.search("")
            case "j": help.move(1)
            case "k": help.move(-1)
            case "g": help.move(-Int.max / 2)
            case "G": help.move(Int.max / 2)
            case "h": if !help.back() { return nil }
            case "l": help.openSelection()
            case "?": help.openSelection(details: true)
            default: continue
            }
          }
        }
        guard screen.showDialog(.help(help)) else { return nil }
      }
      return nil
    }
  }

  private func handlePicker(
    on screen: TerminalScreen, selectionChanged: ((Int?) -> Void)?, cancelled: () -> Bool
  ) -> TerminalDialogResult<TerminalListPicker.Choice>? {
    guard let picker = screen.activePicker else { return nil }
    var filter = picker.filter
    var previous = screen.pickerSelection
    while let key = readKey(), !cancelled() {
      switch key {
      case .byte(47) where filter == nil && !picker.spaceToggles,
           .text([47]) where filter == nil && !picker.spaceToggles:
        filter = ""
        screen.filterPicker("")
      case .byte(32) where picker.spaceToggles, .text([32]) where picker.spaceToggles:
        screen.movePicker(by: screen.pickerSelection == 0 ? 1 : -1)
      case .byte(101) where filter == nil, .text([101]) where filter == nil,
           .byte(5) where filter != nil:
        if let index = screen.activePicker?.editingSelection {
          return .submit(.init(index: index, action: .edit))
        }
      case .byte(100) where filter == nil, .text([100]) where filter == nil,
           .byte(4) where filter != nil:
        if let index = screen.activePicker?.deletingSelection {
          return .submit(.init(index: index, action: .delete))
        }
      case .up,
           .byte(107) where filter == nil,
           .text([107]) where filter == nil:
        screen.movePicker(by: -1)
      case .down,
           .byte(106) where filter == nil,
           .text([106]) where filter == nil:
        screen.movePicker(by: 1)
      case .mouse(let event):
        switch event.action {
        case .press:
          if let selected = screen.selectPickerItem(at: event) {
            if selected != previous { selectionChanged?(selected) }
            return .submit(.init(index: selected, action: .select))
          }
          if case .top = picker.placement, !screen.dialogContains(event) { return .back }
        case .scroll(let direction, horizontal: false): screen.movePicker(by: direction)
        default: break
        }
      case .byte(32) where picker.toggle != nil, .text([32]) where picker.toggle != nil:
        if let selected = screen.pickerSelection { return .submit(.init(index: selected, action: .toggle)) }
      case .byte(13), .byte(10):
        if let selected = screen.pickerSelection { return .submit(.init(index: selected, action: .select)) }
      case .escape: return .back
      case .byte(3), .refreshPrompt, .exitREPL: return nil
      case .byte(26): screen.suspendProcess()
      case .resize:
        drawnSize = Self.terminalSize()
        screen.resizedIfNeeded()
      default:
        guard var query = filter else { continue }
        switch key {
        case .byte(8), .byte(127):
          if !query.isEmpty { query.removeLast() }
        case .byte(21): query = ""
        case .byte(let byte) where byte >= 32:
          query += String(decoding: readCharacter(startingWith: byte), as: UTF8.self)
        case .text(let text): query += String(decoding: text, as: UTF8.self)
        case .paste(let text): query += String(decoding: normalizedPaste(text), as: UTF8.self)
        default: continue
        }
        filter = query
        screen.filterPicker(query)
      }
      let selected = screen.pickerSelection
      if previous != selected {
        previous = selected
        selectionChanged?(selected)
      }
    }
    return nil
  }

  func readDialogValue(
    title: String, initial: String, detail: String? = nil,
    adjust: ((String, Int) -> String?)? = nil, range: ClosedRange<Double>? = nil, on screen: TerminalScreen,
    cancelled: @escaping () -> Bool
  ) -> TerminalDialogResult<String>? {
    let heading = TerminalListPicker.singleLine(title)
    func singleLineBytes(_ text: String) -> [UInt8] {
      Array(text.components(separatedBy: .controlCharacters).joined(separator: " ").utf8)
    }
    var bytes = singleLineBytes(initial)
    var cursor = bytes.count
    func presentation() -> TerminalDialog {
      .value(title: heading, beforeCaret: String(decoding: bytes[..<cursor], as: UTF8.self),
        afterCaret: String(decoding: bytes[cursor...], as: UTF8.self), detail: detail, adjusts: adjust != nil, range: range)
    }
    func insert(_ input: [UInt8]) {
      let newBytes = singleLineBytes(String(decoding: input, as: UTF8.self))
      bytes.insert(contentsOf: newBytes, at: cursor)
      cursor += newBytes.count
    }
    func adjustOrInsert(_ input: [UInt8]) {
      if cursor == bytes.count, let key = input.first, input.count == 1, key == 43 || key == 45,
        let value = adjust?(String(decoding: bytes, as: UTF8.self), key == 43 ? 1 : -1)
      {
        bytes = singleLineBytes(value)
        cursor = bytes.count
      } else {
        insert(input)
      }
    }
    return readDialog(presentation(), on: screen, cancelled: cancelled) {
      while let key = readKey(), !cancelled() {
        switch key {
        case .byte(13), .byte(10): return .submit(String(decoding: bytes, as: UTF8.self))
        case .escape: return .back
        case .byte(3), .refreshPrompt, .exitREPL: return nil
        case .left where range != nil, .down where range != nil:
          if let next = adjust?(String(decoding: bytes, as: UTF8.self), -1) {
            bytes = singleLineBytes(next)
            cursor = bytes.count
          }
        case .right where range != nil, .up where range != nil:
          if let next = adjust?(String(decoding: bytes, as: UTF8.self), 1) {
            bytes = singleLineBytes(next)
            cursor = bytes.count
          }
        case .left, .byte(2): cursor = previousCharacterStart(in: bytes, before: cursor)
        case .right, .byte(6): cursor = nextCharacterEnd(in: bytes, after: cursor)
        case .home, .byte(1): cursor = 0
        case .end, .byte(5): cursor = bytes.count
        case .byte(8), .byte(127):
          let start = previousCharacterStart(in: bytes, before: cursor)
          bytes.removeSubrange(start..<cursor)
          cursor = start
        case .delete: bytes.removeSubrange(cursor..<nextCharacterEnd(in: bytes, after: cursor))
        case .byte(21):
          bytes.removeAll()
          cursor = 0
        case .byte(let byte) where byte >= 32: adjustOrInsert(readCharacter(startingWith: byte))
        case .text(let text): adjustOrInsert(text)
        case .paste(let text): insert(normalizedPaste(text))
        case .byte(26): screen.suspendProcess()
        case .resize:
          drawnSize = Self.terminalSize()
          screen.resizedIfNeeded()
          continue
        default: continue
        }
        guard screen.showDialog(presentation()) else { return nil }
      }
      return nil
    }
  }

  func readLine(
    prompt: String,
    completions: [String],
    additionalCompletions: ((String) -> [String])? = nil,
    separator: String? = nil,
    rememberInput: Bool = true,
    acceptEmptyInput: Bool = true,
    tracksPromptUpdates: Bool = false,
    continuationPrompt: String? = nil,
    defersMessageEcho: ((String) -> Bool)? = nil
  ) -> String? {
    wasInterrupted = false
    wasParked = false
    wantsExternalEditor = false
    submittedPromptID = nil
    deferredMessageEcho = false
    submittedPasteBytes = []
    self.tracksPromptUpdates = tracksPromptUpdates
    self.defersMessageEcho = defersMessageEcho
    self.continuationPrompt = continuationPrompt
    defer { self.tracksPromptUpdates = false }
    activePrompt = tracksPromptUpdates ? promptLock.withLock {
      pendingPrompt = nil
      return publishedPrompt ?? TerminalPrompt(text: prompt)
    } : TerminalPrompt(text: prompt)
    if !activePrompt.isModal, let continuationPrompt { activePrompt.text = continuationPrompt }
    if let persistentSurface {
      surface = persistentSurface
      defer { surface = nil }
      return readInteractive(
        prompt: prompt, completions: completions, additionalCompletions: additionalCompletions,
        separator: nil, rememberInput: rememberInput, acceptEmptyInput: acceptEmptyInput)
    }
    guard isatty(STDIN_FILENO) != 0, isatty(STDOUT_FILENO) != 0 else {
      FileHandle.standardOutput.write(Data(prompt.utf8))
      guard let line = Swift.readLine(strippingNewline: true) else { return nil }
      submittedPromptID = activePrompt.id
      if rememberInput && !activePrompt.isModal { remember(line) }
      return line
    }

    var original = termios()
    guard tcgetattr(STDIN_FILENO, &original) == 0 else {
      FileHandle.standardOutput.write(Data(prompt.utf8))
      guard let line = Swift.readLine(strippingNewline: true) else { return nil }
      submittedPromptID = activePrompt.id
      if rememberInput && !activePrompt.isModal { remember(line) }
      return line
    }
    var raw = original
    raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
    raw.c_iflag &= ~tcflag_t(IXON | ICRNL)
    #if os(Windows)
    WindowsConsole.prepareRawMode(&raw)
    #endif
    guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else { return nil }
    defer { _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &original) }
    FileHandle.standardOutput.write(Data(TerminalInputModes.enable.utf8))
    defer { FileHandle.standardOutput.write(Data(TerminalInputModes.disable.utf8)) }
    surface = ClassicEditorSurface(cooked: original, raw: raw, background: ui.inputBackground)
    defer { surface = nil }
    return readInteractive(
      prompt: prompt, completions: completions, additionalCompletions: additionalCompletions,
      separator: separator, rememberInput: rememberInput, acceptEmptyInput: acceptEmptyInput)
  }

  private func readInteractive(
    prompt: String,
    completions: [String],
    additionalCompletions: ((String) -> [String])?,
    separator: String?,
    rememberInput: Bool,
    acceptEmptyInput: Bool
  ) -> String? {
    var prompt = tracksPromptUpdates ? activePrompt.text : prompt
    var bytes: [UInt8] = []
    var cursor = 0
    var pasted = IndexSet()
    if tracksPromptUpdates, !activePrompt.isModal,
      let saved = conversationDrafts.removeValue(forKey: activePrompt.conversationID ?? "main")
    {
      bytes = saved.bytes
      cursor = saved.cursor
      pasted = saved.pasted
    }
    if tracksPromptUpdates, !activePrompt.isModal {
      let recovered = promptLock.withLock {
        defer { recoveredInput = nil }
        return recoveredInput
      }
      if let recovered {
        bytes = Array(recovered.utf8)
        cursor = bytes.count
        pasted = []
      }
    }
    if let saved = parkedModalDraft {
      parkedModalDraft = nil
      if activePrompt.isModal, activePrompt.id == saved.id {
        bytes = saved.bytes
        cursor = saved.cursor
        pasted = saved.pasted
      }
    }
    var historyIndex: Int?
    var draft: (bytes: [UInt8], cursor: Int, pasted: IndexSet)?
    viewTop = 0
    completionMenu = nil
    completionMatches = []
    completionQuery = nil
    drawSeparator(separator)
    redraw(prompt: prompt, bytes: bytes, cursor: cursor)

    func insert(_ text: [UInt8], fromPaste: Bool = false) {
      guard !text.isEmpty else { return }
      pasted.shift(startingAt: cursor, by: text.count)
      if fromPaste { pasted.insert(integersIn: cursor..<(cursor + text.count)) }
      bytes.insert(contentsOf: text, at: cursor)
      cursor += text.count
      historyIndex = nil
      redraw(prompt: prompt, bytes: bytes, cursor: cursor)
    }

    func remove(_ range: Range<Int>) {
      pasted.remove(integersIn: range)
      pasted.shift(startingAt: range.upperBound, by: -range.count)
      bytes.removeSubrange(range)
    }

    func rememberSubmission(_ line: String, pasted: IndexSet) {
      submittedPasteBytes = pasted
      if rememberInput && !activePrompt.isModal {
        remember(line, pasted: pasted)
      }
    }

    func recallHistory(older: Bool, global: Bool = false) {
      guard !activePrompt.isModal else { return }
      let scope = activePrompt.historyScope
      let matches: (HistoryEntry) -> Bool = { global || scope == nil || $0.scope == scope }
      let next: Int?
      if older {
        guard let previous = history[..<(historyIndex ?? history.count)].lastIndex(where: matches)
        else { return }
        if historyIndex == nil { draft = (bytes, cursor, pasted) }
        next = previous
      } else {
        guard let index = historyIndex else { return }
        next = history[(index + 1)...].firstIndex(where: matches)
      }
      historyIndex = next
      if let next {
        bytes = Array(history[next].text.utf8)
        cursor = bytes.count
        pasted = history[next].pasted ?? []
      } else if let saved = draft {
        (bytes, cursor, pasted) = saved
        draft = nil
      }
      redraw(prompt: prompt, bytes: bytes, cursor: cursor)
    }

    /// Up and Down walk visible input lines first, then the active conversation's history.
    func moveLine(older: Bool) {
      if moveVertically(in: bytes, cursor: &cursor, prompt: prompt, direction: older ? -1 : 1) {
        redraw(prompt: prompt, bytes: bytes, cursor: cursor)
      } else {
        recallHistory(older: older)
      }
    }

    func completeInput(backwards: Bool = false) {
      let previousBytes = bytes
      let query = completionQuery ?? String(decoding: bytes, as: UTF8.self)
      let candidates = activePrompt.isModal && !query.hasPrefix("/")
        ? activePrompt.choices : completions + (additionalCompletions?(query) ?? [])
      complete(
        prompt: prompt, bytes: &bytes, cursor: &cursor, candidates: candidates,
        paths: activePrompt.isModal && !query.hasPrefix("/") ? [] : REPLPathCompletion.candidates(for: query),
        backwards: backwards)
      // Completion replaces one range; retain provenance on its unchanged
      // prefix and suffix, marking only the inserted completion as typed.
      let prefix = zip(previousBytes, bytes).prefix { $0 == $1 }.count
      let suffix = zip(previousBytes.dropFirst(prefix).reversed(), bytes.dropFirst(prefix).reversed())
        .prefix { $0 == $1 }.count
      let replaced = prefix..<(previousBytes.count - suffix)
      pasted.remove(integersIn: replaced)
      pasted.shift(startingAt: replaced.upperBound, by: bytes.count - previousBytes.count)
    }

    var viewSearch: [UInt8]?
    let screen = surface as? TerminalScreen
    var decisionID: String?
    var checked = Set<Int>()
    var row = 0
    var showingDecision = false
    defer { if showingDecision { screen?.closeDialog() } }
    while true {
      if decisionID != activePrompt.id {
        decisionID = activePrompt.id
        checked.removeAll()
        row = 0
      }
      if let question = activePrompt.decision, let screen, screen.isBufferMode {
        if question.type == .text || !bytes.isEmpty {
          showingDecision = screen.showDialog(.value(title: question.question,
            beforeCaret: String(decoding: bytes[..<cursor], as: UTF8.self),
            afterCaret: String(decoding: bytes[cursor...], as: UTF8.self),
            detail: question.title, adjusts: false))
        } else {
          let multi = question.type == .multi
          let labels = question.choices.enumerated().map { index, option in
            let mark = multi ? (checked.contains(index) ? "[x] " : "[ ] ") : ""
            return "\(mark)\(index + 1). \(option.label)" + (index == question.recommended ? " (recommended)" : "")
              + (option.description.map { " — " + $0 } ?? "")
          }
          var picker = TerminalListPicker(title: question.question, labels: labels, selected: row)
          picker.feedback = question.title
          picker.controls = (multi ? "Space/click toggle · " : "") + "Enter submit · Esc skip"
            + (question.type == .confirm ? "" : " · type other")
          showingDecision = screen.showDialog(.list(picker))
        }
      } else if showingDecision {
        screen?.closeDialog()
        showingDecision = false
      }
      guard let key = readKey() else { break }
      if showingDecision, let screen, let question = activePrompt.decision, bytes.isEmpty,
        !question.choices.isEmpty {
        let count = question.choices.count
        func toggle() {
          if !checked.insert(row).inserted { checked.remove(row) }
        }
        switch key {
        case .up, .backTab: row = (row + count - 1) % count; continue
        case .down, .byte(9): row = (row + 1) % count; continue
        case .byte(32), .text([32]):
          if question.type == .multi { toggle() }
          continue
        case .mouse(let event):
          switch event.action {
          case .press:
            guard let index = screen.selectPickerItem(at: event) else { continue }
            row = index
            if question.type == .multi { toggle(); continue }
            submittedPromptID = activePrompt.id
            return String(row + 1)
          case .scroll(let direction, horizontal: false): row = min(count - 1, max(0, row + direction))
          default: break
          }
          continue
        case .byte(13), .byte(10):
          submittedPromptID = activePrompt.id
          return (checked.isEmpty ? [row] : checked.sorted()).map { String($0 + 1) }.joined(separator: ",")
        default: break
        }
      }
      if case .exitREPL = key {
        if viewSearch != nil { surface?.setViewSearching(false) }
        dismissCompletion()
        surface?.acceptInput(styled: "")
        return nil
      }
      if case .resize = key {
        if let viewSearch {
          redraw(prompt: "/", bytes: viewSearch, cursor: viewSearch.count)
        } else {
          redraw(prompt: prompt, bytes: bytes, cursor: cursor)
        }
        continue
      }
      if case .refreshPrompt = key,
        promptLock.withLock({
          guard parkRequested else { return false }
          parkRequested = false
          return true
        })
      {
        if activePrompt.isModal {
          parkedModalDraft = (activePrompt.id, bytes, cursor, pasted)
        } else {
          conversationDrafts[activePrompt.conversationID ?? "main"] = (bytes, cursor, pasted)
        }
        surface?.setViewSearching(false)
        dismissCompletion()
        wasParked = true
        return ""
      }
      if case .outputBoundary(let toEnd) = key {
        surface?.scrollOutput(toEnd: toEnd)
        continue
      }
      if case .escape = key { surface?.dismissSelection() }
      if case .byte(3) = key, surface?.copyTextSelection() == true { continue }
      if var query = viewSearch {
        switch key {
        case .byte(13):
          surface?.setViewSearching(false)
          redraw(prompt: prompt, bytes: bytes, cursor: cursor)
          submittedPromptID = activePrompt.id
          return "/highlight " + String(decoding: query, as: UTF8.self)
        case .byte(3), .byte(7), .escape, .ignored:
          viewSearch = nil
          surface?.setViewSearching(false)
          redraw(prompt: prompt, bytes: bytes, cursor: cursor)
          continue
        case .refreshPrompt, .switchAgent, .switchTab:
          viewSearch = nil
          surface?.setViewSearching(false)
          redraw(prompt: prompt, bytes: bytes, cursor: cursor)
        case .byte(127), .byte(8):
          query.removeSubrange(previousCharacterStart(in: query, before: query.count)..<query.count)
        case .byte(21): query = []
        case .byte(let byte) where byte >= 32:
          query += readCharacter(startingWith: byte)
        case .text(let text): query += text
        case .paste(let text):
          query += normalizedPaste(text).filter { $0 >= 32 && $0 != 127 }
        case .mouse(let event):
          if handleMouse(event) || surface?.viewHasFocus != true {
            viewSearch = nil
            surface?.setViewSearching(false)
            redraw(prompt: prompt, bytes: bytes, cursor: cursor)
          }
          continue
        default: continue
        }
        if viewSearch != nil {
          viewSearch = query
          redraw(prompt: "/", bytes: query, cursor: query.count)
          continue
        }
      }
      if case .mouse(let event) = key {
        _ = handleMouse(event)
        if surface?.viewHasFocus == true { dismissCompletion() }
        continue
      }
      if activePrompt.isModal { surface?.focusPrompt() }
      if !activePrompt.isModal, case .byte(9) = key,
        bytes.isEmpty || surface?.viewHasFocus == true,
        surface?.toggleViewFocus() == true
      {
        dismissCompletion()
        continue
      }
      if let screen = surface as? TerminalScreen, screen.shellHasFocus {
        let input: [UInt8]?
        switch key {
        case .byte(let byte): input = [byte]
        case .text(let bytes), .paste(let bytes): input = bytes
        case .newline: input = [13]
        case .escape: input = [27]
        case .up: input = Array("\u{1B}[A".utf8)
        case .down: input = Array("\u{1B}[B".utf8)
        case .right: input = Array("\u{1B}[C".utf8)
        case .left: input = Array("\u{1B}[D".utf8)
        case .home: input = Array("\u{1B}[H".utf8)
        case .end: input = Array("\u{1B}[F".utf8)
        case .delete: input = Array("\u{1B}[3~".utf8)
        case .backTab: input = [9]
        default: input = nil
        }
        if let input { screen.sendShellKeys(input); continue }
      }
      if surface?.viewHasFocus == true {
        switch key {
        case .byte(32): surface?.toggleViewLayout(); continue
        case .byte(13): surface?.toggleViewFullscreen(); continue
        case .byte(47):
          viewSearch = []
          surface?.setViewSearching(true)
          redraw(prompt: "/", bytes: [], cursor: 0)
          continue
        case .byte(106), .down: surface?.scrollView(lines: 1); continue
        case .byte(107), .up: surface?.scrollView(lines: -1); continue
        case .byte(75), .pageUp: surface?.scrollOutput(wheel: 0, pages: -1); continue
        case .byte(74), .pageDown: surface?.scrollOutput(wheel: 0, pages: 1); continue
        case .byte(6): surface?.scrollOutput(wheel: 0, pages: 1); continue  // Ctrl+F
        case .byte(2): surface?.scrollOutput(wheel: 0, pages: -1); continue  // Ctrl+B
        case .byte(103): surface?.scrollView(lines: Int.min); continue  // g: top
        case .byte(71): surface?.scrollView(lines: Int.max); continue  // G: bottom
        case .byte(118): surface?.resizeView(lines: 1); continue  // v: divider down
        case .byte(86): surface?.resizeView(lines: -1); continue  // V: divider up
        case .byte(113): surface?.closeView(); continue
        case .refreshPrompt, .switchAgent, .switchTab: break
        case .byte(3), .byte(4), .byte(12), .byte(26): surface?.focusPrompt()
        default: continue  // The view is read-only; typing and pastes cannot edit the prompt.
        }
      }
      // Any key but Tab or Shift+Tab closes the rotating completion menu:
      // the next edit starts fresh, and the status row comes back.
      if !isTabKey(key) { dismissCompletion() }
      if activePrompt.decision != nil {
        switch key {
        case .escape:
          submittedPromptID = activePrompt.id
          return "/ask skip"
        case .up, .down:
          if !activePrompt.choices.isEmpty {
            if case .up = key { completeInput(backwards: true) } else { completeInput() }
            continue
          }
        default: break
        }
      }
      if activePrompt.submitOnChoice, bytes.isEmpty {
        let choice: String?
        switch key {
        case .byte(let byte) where byte >= 32 && byte != 127 && byte != 47:
          choice = String(decoding: readCharacter(startingWith: byte), as: UTF8.self).lowercased()
        case .text(let text) where text != [47]:
          choice = String(decoding: text, as: UTF8.self).lowercased()
        default:
          choice = nil
        }
        if let choice {
          guard activePrompt.choices.contains(choice) else { surface?.bell(); continue }
          renderSubmittedLine(prompt: prompt, bytes: Array(choice.utf8))
          submittedPromptID = activePrompt.id
          return choice
        }
      }
      switch key {
      case .refreshPrompt:
        guard var updated = takePromptUpdate() else { continue }
        if !updated.isModal, let continuationPrompt { updated.text = continuationPrompt }
        guard updated != activePrompt else { continue }
        if !updated.isModal, !activePrompt.isModal,
          updated.conversationID != activePrompt.conversationID
        {
          conversationDrafts[activePrompt.conversationID ?? "main"] = (bytes, cursor, pasted)
          let saved = conversationDrafts.removeValue(forKey: updated.conversationID ?? "main")
          bytes = saved?.bytes ?? []
          cursor = saved?.cursor ?? 0
          pasted = saved?.pasted ?? []
          historyIndex = nil
          draft = nil
          viewTop = 0
        }
        if updated.id != activePrompt.id {
          if !activePrompt.isModal {
            conversationDrafts[activePrompt.conversationID ?? "main"] = (bytes, cursor, pasted)
          }
          bytes = []
          cursor = 0
          pasted = []
          if !updated.isModal, let saved = conversationDrafts.removeValue(forKey: updated.conversationID ?? "main") {
            bytes = saved.bytes
            cursor = saved.cursor
            pasted = saved.pasted
          }
          historyIndex = nil
          draft = nil
          viewTop = 0
        }
        activePrompt = updated
        if updated.isModal || !bytes.isEmpty { surface?.focusPrompt() }
        prompt = updated.text
        redraw(prompt: prompt, bytes: bytes, cursor: cursor)
      case .left, .byte(2):  // Ctrl+B
        cursor = previousCharacterStart(in: bytes, before: cursor)
        redraw(prompt: prompt, bytes: bytes, cursor: cursor)
      case .right, .byte(6):  // Ctrl+F
        cursor = nextCharacterEnd(in: bytes, after: cursor)
        redraw(prompt: prompt, bytes: bytes, cursor: cursor)
      case .byte(let byte):
        switch byte {
        case 29:  // Ctrl+] interrupts speech without sending an active recording.
          if tracksPromptUpdates, !activePrompt.isModal { onVoiceControl?(.interrupt) }
        case 0:  // Ctrl+Space toggles voice capture without submitting the text draft.
          if tracksPromptUpdates, !activePrompt.isModal { onVoiceControl?(.toggleCapture) }
        case 1:  // Ctrl+A: start of the line
          cursor = lineStart(in: bytes, at: cursor)
          redraw(prompt: prompt, bytes: bytes, cursor: cursor)
        case 3:  // Ctrl+C
          wasInterrupted = true
          submittedPromptID = activePrompt.id
          surface?.cancelInput()
          return ""
        case 4:  // Ctrl+D
          if bytes.isEmpty {
            surface?.acceptInput(styled: "")
            return nil
          }
        case 5:  // Ctrl+E: end of the line
          cursor = lineEnd(in: bytes, at: cursor)
          redraw(prompt: prompt, bytes: bytes, cursor: cursor)
        case 7:  // Ctrl+G discards voice capture, preserving the typed draft.
          if tracksPromptUpdates, !activePrompt.isModal { onVoiceControl?(.discard) }
        case 9:  // Tab
          completeInput()
        case 10:  // Ctrl+J: a line break, for terminals that send Enter for Shift+Enter
          insert([10])
        case 12:  // Ctrl+L
          surface?.clearScreen()
          drawSeparator(separator)
          redraw(prompt: prompt, bytes: bytes, cursor: cursor)
        case 14:  // Ctrl+N
          moveLine(older: false)
        case 16:  // Ctrl+P
          moveLine(older: true)
        case 18:  // Ctrl+R
          guard !activePrompt.isModal else { surface?.bell(); continue }
          switch reverseSearch(original: bytes, startingAt: historyIndex) {
          case .accepted(let line, let index, let acceptedCursor):
            if historyIndex == nil, index != nil { draft = (bytes, cursor, pasted) }
            if let index { pasted = history[index].pasted ?? [] }
            bytes = line
            cursor = acceptedCursor
            historyIndex = index
            redraw(prompt: prompt, bytes: bytes, cursor: cursor)
          case .cancelled:
            if !hasPromptUpdate { redraw(prompt: prompt, bytes: bytes, cursor: cursor) }
          case .interrupted:
            wasInterrupted = true
            submittedPromptID = activePrompt.id
            surface?.cancelInput()
            return ""
          case .submitted(let line, let index):
            renderSubmittedLine(prompt: prompt, bytes: line)
            let submitted = String(decoding: line, as: UTF8.self)
            submittedPromptID = activePrompt.id
            rememberSubmission(submitted, pasted: index.map { history[$0].pasted ?? [] } ?? pasted)
            return submitted
          case .endOfFile:
            surface?.acceptInput(styled: "")
            return nil
          }
        case 23:  // Ctrl+W
          guard cursor > 0 else { continue }
          let start = previousWordStart(in: bytes, before: cursor)
          remove(start..<cursor)
          cursor = start
          historyIndex = nil
          redraw(prompt: prompt, bytes: bytes, cursor: cursor)
        case 26:  // Ctrl+Z
          surface?.suspendProcess()
          drawSeparator(separator)
          redraw(prompt: prompt, bytes: bytes, cursor: cursor)
        case 13:  // Enter submits the whole input
          if !acceptEmptyInput, !activePrompt.isModal, !activePrompt.shell,
            String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          { continue }
          renderSubmittedLine(prompt: prompt, bytes: bytes)
          let line = String(decoding: bytes, as: UTF8.self)
          submittedPromptID = activePrompt.id
          rememberSubmission(line, pasted: pasted)
          return line
        case 127, 8:
          guard cursor > 0 else { continue }
          let previous = previousCharacterStart(in: bytes, before: cursor)
          remove(previous..<cursor)
          cursor = previous
          redraw(prompt: prompt, bytes: bytes, cursor: cursor)
        default:
          guard byte >= 32 else { continue }
          insert(readCharacter(startingWith: byte))
        }
      case .help:
        guard tracksPromptUpdates, !activePrompt.isModal, continuationPrompt == nil,
          let screen = surface as? TerminalScreen, screen.isBufferMode else { continue }
        let prefix = String(decoding: bytes[..<cursor], as: UTF8.self)
        let context = HelpBrowser.context(prefix, ui: ui)
        if let command = readHelp(context.browser, on: screen, cancelled: { false }) {
          if context.replacePrefix {
            remove(0..<cursor)
            cursor = 0
          }
          insert(Array(command.utf8))
        } else {
          redraw(prompt: prompt, bytes: bytes, cursor: cursor)
        }
      case .editDraft:
        wantsExternalEditor = true
        surface?.acceptInput(styled: "")
        return String(decoding: bytes, as: UTF8.self)
      case .switchTab(let selection):
        handleTabSelection(selection)
      case .switchAgent(let selection):
        guard tracksPromptUpdates, !activePrompt.isModal, let onAgentSwitch else {
          surface?.bell()
          continue
        }
        onAgentSwitch(selection)
      case .text(let character):
        insert(character)
      case .backTab:
        completeInput(backwards: true)
      case .newline:
        insert([10])
      case .paste(let pasted):
        insert(normalizedPaste(pasted), fromPaste: true)
      case .up:
        moveLine(older: true)
      case .down:
        moveLine(older: false)
      case .globalHistory(let older):
        recallHistory(older: older, global: true)
      case .pageUp:
        surface?.scrollOutput(wheel: 0, pages: -1)
      case .pageDown:
        surface?.scrollOutput(wheel: 0, pages: 1)
      case .home:
        cursor = lineStart(in: bytes, at: cursor)
        redraw(prompt: prompt, bytes: bytes, cursor: cursor)
      case .end:
        cursor = lineEnd(in: bytes, at: cursor)
        redraw(prompt: prompt, bytes: bytes, cursor: cursor)
      case .delete:
        guard cursor < bytes.count else { continue }
        let end = nextCharacterEnd(in: bytes, after: cursor)
        remove(cursor..<end)
        redraw(prompt: prompt, bytes: bytes, cursor: cursor)
      case .mouse, .escape, .ignored, .outputBoundary, .resize, .exitREPL:
        continue
      }
    }
    dismissCompletion()
    surface?.acceptInput(styled: "")
    return nil
  }

  // MARK: - Keys

  private func handleTabSelection(_ selection: REPLTabSelection) {
    guard tracksPromptUpdates, let onTabSwitch else { surface?.bell(); return }
    dismissCompletion()
    if case .slot(let number) = selection, let screen = surface as? TerminalScreen {
      switch screen.numberedTabShortcut(number, allowsAgents: !activePrompt.isModal) {
      case .select(let tab): onTabSwitch(tab)
      case .agent(let agent): onAgentSwitch?(agent)
      default: break
      }
    } else {
      onTabSwitch(selection)
    }
  }

  /// Standalone prompts may scroll the screen while the REPL waits for their
  /// answer. Only the REPL reader can navigate chats and agent sessions.
  @discardableResult
  private func handleMouse(_ event: TerminalMouseEvent) -> Bool {
    guard let selection = surface?.handleMouse(event, allowViewFocus: !activePrompt.isModal),
      tracksPromptUpdates else {
      return false
    }
    switch selection {
    case .tab(let tab): onTabSwitch?(tab)
    case .agent(let agent): onAgentSwitch?(agent)
    case .toggleView(let tab):
      dismissCompletion()
      onViewCommand?("toggle", tab)
    case .pickView(let tab, let title):
      guard let screen = surface as? TerminalScreen, let onViewCommand else { return false }
      dismissCompletion()
      let choices = MaiCLI.viewChoices
      let picker = TerminalListPicker(title: "Select a view", labels: choices.map(\.title),
        selected: choices.firstIndex { $0.title == title } ?? 0)
      if let selected = readPicker(picker, on: screen, cancelled: { false }) {
        onViewCommand(choices[selected.index].command, tab)
      }
    }
    return true
  }

  private func readKey() -> Key? {
    let key: Key
    if let pendingKey {
      // Let a close dialog park the prompt before consuming its first key.
      if hasPromptUpdate { return .refreshPrompt }
      self.pendingKey = nil
      key = pendingKey
    } else {
      guard let event = readInput(interruptForPrompt: true) else { return nil }
      guard case .byte(let byte) = event else { return event }
      key = byte == 27 ? readEscapeSequence() : event
    }
    guard tracksPromptUpdates, continuationPrompt == nil else { return key }
    if !activePrompt.isModal, (surface as? TerminalScreen)?.shellHasFocus == true { return key }
    if case .byte(24) = key {  // Ctrl+X
      let close = (surface as? TerminalScreen)?.focusedTabClose
      // Keep Ctrl+X Ctrl+E for the draft editor. Any other key belongs to
      // the close confirmation, including arrows reported as escape sequences.
      if !activePrompt.isModal, let byte = readByte(timeoutMilliseconds: 400) {
        let next: Key = byte == 27 ? readEscapeSequence() : .byte(byte)
        if case .byte(5) = next { return .editDraft }
        pendingKey = next
      }
      return close.map(Key.switchTab) ?? .ignored
    }
    guard onTabSwitch != nil else { return key }
    switch key {
    case .byte(20):  // Ctrl+T
      return .switchTab(.new)
    case .byte(4):  // Ctrl+D
      return activePrompt.hasMultipleTabs ? .switchTab(.close(nil)) : .exitREPL
    default:
      return key
    }
  }

  /// What follows an Escape byte: a CSI or SS3 sequence, Alt+Enter, or
  /// nothing within a moment, which is the Escape key on its own.
  private func readEscapeSequence() -> Key {
    guard let next = readByte(timeoutMilliseconds: 50) else { return .escape }
    switch next {
    case 10, 13:
      return .newline
    case UInt8(ascii: "1")...UInt8(ascii: "9"):
      return .switchAgent(.slot(Int(next - UInt8(ascii: "0"))))
    case UInt8(ascii: "["):
      return readControlSequence()
    case UInt8(ascii: "O"):
      guard let final = readByte() else { return .ignored }
      return cursorKey(final: final) ?? .ignored
    default:
      return .ignored
    }
  }

  /// The parameters and final byte of a CSI sequence, `ESC [` already read.
  private func readControlSequence() -> Key {
    var parameters: [UInt8] = []
    while let byte = readByte() {
      // Legacy X10 mouse reports have three bytes after CSI M. Consume the
      // entire packet even when it is a click that the editor ignores.
      if byte == UInt8(ascii: "M"), parameters.isEmpty {
        guard let button = readByte(), let column = readByte(), let row = readByte() else { return .ignored }
        return mouseKey(
          button: Int(button) - 32, column: Int(column) - 32, row: Int(row) - 32,
          released: false)
      }
      if (0x40...0x7E).contains(byte) {
        return decodeControlSequence(
          parameters: String(decoding: parameters, as: UTF8.self), final: byte)
      }
      guard parameters.count < 64 else { return .ignored }
      parameters.append(byte)
    }
    return .ignored
  }

  private func decodeControlSequence(parameters: String, final: UInt8) -> Key {
    if parameters.hasPrefix("<"), final == UInt8(ascii: "M") || final == UInt8(ascii: "m") {
      let fields = parameters.dropFirst().split(separator: ";")
      guard fields.count == 3, let button = Int(fields[0]),
        let column = Int(fields[1]), let row = Int(fields[2]) else { return .ignored }
      return mouseKey(button: button, column: column, row: row, released: final == UInt8(ascii: "m"))
    }
    let fields = parameters.split(separator: ";", omittingEmptySubsequences: false)
      .map(String.init)
    let modifierFields =
      fields.count > 1 ? fields[1].split(separator: ":", omittingEmptySubsequences: false) : []
    let modifiers = modifierFields.first.flatMap { Int($0) } ?? 1
    let event = modifierFields.count > 1 ? Int(modifierFields[1]) ?? 1 : 1
    if fields.count == 2, fields[1] == "5" {
      if final == UInt8(ascii: "D") { return .switchAgent(.previous) }
      if final == UInt8(ascii: "C") { return .switchAgent(.next) }
    }
    if let key = cursorKey(final: final, shifted: modifiers == 2) {
      return event == 3 ? .ignored : key
    }
    switch final {
    case UInt8(ascii: "Z"):
      return .backTab
    case UInt8(ascii: "~"):
      switch fields.first.flatMap({ Int($0) }) {
      case 1, 7: return .home
      case 4, 8: return .end
      case 3: return .delete
      case 11: return .help
      case 5: return .pageUp
      case 6: return .pageDown
      case 200: return .paste(readPastedBytes())
      case 27:
        // xterm's modifyOtherKeys form: CSI 27 ; modifiers ; key ~
        guard fields.count >= 3, let modifiers = Int(fields[1]), let code = Int(fields[2])
        else { return .ignored }
        return decodeKeyCode(code, shifted: nil, modifiers: modifiers, event: 1)
      default: return .ignored
      }
    case UInt8(ascii: "u"):
      // The kitty keyboard protocol: CSI key[:shifted[:base]] ; modifiers[:event] u
      let keyFields = fields[0].split(separator: ":", omittingEmptySubsequences: false)
      guard let code = keyFields.first.flatMap({ Int($0) }) else { return .ignored }
      let shifted = keyFields.count > 1 ? Int(keyFields[1]) : nil
      return decodeKeyCode(code, shifted: shifted, modifiers: modifiers, event: event)
    default:
      return .ignored
    }
  }

  private func mouseKey(button: Int, column: Int, row: Int, released: Bool) -> Key {
    guard button >= 0, column > 0, row > 0 else { return .ignored }
    switch button & 0xC3 {
    case 64...67:
      let wheel = button & 0xC3
      let action = TerminalMouseEvent.Action.scroll(wheel % 2 == 0 ? -1 : 1, horizontal: wheel >= 66)
      return released ? .ignored : .mouse(TerminalMouseEvent(action: action, column: column, row: row))
    case 0:
      let action: TerminalMouseEvent.Action = released ? .release : (button & 32 != 0 ? .drag : .press)
      return .mouse(TerminalMouseEvent(action: action, column: column, row: row))
    case 2 where !released && button & 32 == 0:
      return .mouse(TerminalMouseEvent(action: .rightPress, column: column, row: row))
    case 3:
      return .mouse(TerminalMouseEvent(action: .release, column: column, row: row))
    default: return .ignored
    }
  }

  private func cursorKey(final: UInt8, shifted: Bool = false) -> Key? {
    switch final {
    case UInt8(ascii: "A"): shifted ? .globalHistory(older: true) : .up
    case UInt8(ascii: "B"): shifted ? .globalHistory(older: false) : .down
    case UInt8(ascii: "C"): .right
    case UInt8(ascii: "D"): .left
    case UInt8(ascii: "P"): .help
    case UInt8(ascii: "H"): .home
    case UInt8(ascii: "F"): .end
    default: nil
    }
  }

  /// A key reported with its modifiers, the way the kitty protocol and
  /// xterm's modifyOtherKeys do, mapped to what the editor knows: modified
  /// Enter breaks the line, Ctrl+letter is its control byte, and a plain
  /// character is text.
  private func decodeKeyCode(_ code: Int, shifted: Int?, modifiers: Int, event: Int) -> Key {
    guard event != 3 else { return .ignored }  // a key release
    // Shift 1, Alt 2, Ctrl 4, Super 8, Hyper 16, Meta 32; lock keys are ignored.
    let held = max(0, modifiers - 1) & 0x3F
    let shift = held & 1 != 0
    let ctrl = held & 4 != 0
    let others = held & ~5 != 0
    if ctrl, !others {
      let character = shift ? shifted ?? code : code
      if character == 60 || (shift && shifted == nil && code == 44) { return .outputBoundary(toEnd: false) }
      if character == 62 || (shift && shifted == nil && code == 46) { return .outputBoundary(toEnd: true) }
    }
    if (49...57).contains(code) {
      if held == 4 { return .switchTab(.slot(code - 48)) }
      if held == 2 { return .switchAgent(.slot(code - 48)) }
    }
    if held == 4 {
      if code == 48 { return event == 1 ? .switchTab(.slot(0)) : .ignored }
      if code == 32 { return .byte(0) }
      if code == 57350 { return .switchAgent(.previous) }
      if code == 57351 || code == 9 { return .switchAgent(.next) }
    }
    if held == 5 {
      switch code {
      case 9: return .switchAgent(.previous)
      case 78, 110: return .globalHistory(older: false)  // Ctrl+Shift+N
      case 80, 112: return .globalHistory(older: true)  // Ctrl+Shift+P
      default: break
      }
    }
    switch code {
    case 13, 57414:  // Enter, keypad Enter
      return held == 0 ? .byte(13) : .newline
    case 27: return held == 0 ? .escape : .ignored
    case 9:
      if held == 1 { return .backTab }
      return held == 0 ? .byte(9) : .ignored
    case 127, 8: return .byte(127)
    case 57364: return .help
    case 57349: return .delete
    case 57350: return .left
    case 57351: return .right
    case 57352: return held == 1 ? .globalHistory(older: true) : .up
    case 57353: return held == 1 ? .globalHistory(older: false) : .down
    case 57354: return .pageUp
    case 57355: return .pageDown
    case 57356: return .home
    case 57357: return .end
    default:
      if ctrl, !others {
        guard (97...122).contains(code) || (65...90).contains(code) else { return .ignored }
        return .byte(UInt8(code & 0x1F))
      }
      guard !ctrl, !others, code >= 32, let scalar = Unicode.Scalar(shift ? shifted ?? code : code)
      else { return .ignored }
      return .text(Array(String(Character(scalar)).utf8))
    }
  }

  /// Everything up to the paste's closing `ESC [ 201 ~`.
  private func readPastedBytes() -> [UInt8] {
    let terminator: [UInt8] = [27, 91, 50, 48, 49, 126]
    var result: [UInt8] = []
    while let byte = readByte() {
      result.append(byte)
      if byte == 126, result.count >= terminator.count,
        result.suffix(terminator.count).elementsEqual(terminator)
      {
        result.removeLast(terminator.count)
        return result
      }
    }
    return result
  }

  /// Pasted text with its line ends as newlines and other control characters
  /// dropped; tabs stay.
  private func normalizedPaste(_ pasted: [UInt8]) -> [UInt8] {
    var result: [UInt8] = []
    result.reserveCapacity(pasted.count)
    var index = 0
    while index < pasted.count {
      let byte = pasted[index]
      index += 1
      switch byte {
      case 13:
        result.append(10)
        if index < pasted.count, pasted[index] == 10 { index += 1 }
      case 9, 10:
        result.append(byte)
      case 0..<32, 127:
        continue
      default:
        result.append(byte)
      }
    }
    return result
  }

  private func reverseSearch(original: [UInt8], startingAt historyIndex: Int?)
    -> ReverseSearchResult
  {
    let initialIndex = historyIndex ?? history.indices.last
    var state = ReverseSearchState(
      matchIndex: initialIndex,
      failed: initialIndex == nil)
    var undoStack: [ReverseSearchState] = []
    redrawReverseSearch(state, original: original)

    func extendQuery(_ character: [UInt8]) {
      undoStack.append(state)
      state.query.append(contentsOf: character)
      if let match = matchingHistoryIndex(
        for: state.query,
        atOrBefore: state.matchIndex ?? history.count - 1)
      {
        state.matchIndex = match
        state.failed = false
      } else {
        state.failed = true
        surface?.bell()
      }
    }

    while let key = readKey() {
      if case .escape = key { surface?.dismissSelection() }
      if case .byte(3) = key, surface?.copyTextSelection() == true { continue }
      let selection = reverseSearchSelection(state, original: original)
      switch key {
      case .refreshPrompt:
        return .cancelled
      case .resize:
        break
      case .byte(let byte):
        switch byte {
        case 1:  // Ctrl+A accepts the match and moves to its beginning.
          return .accepted(line: selection, historyIndex: state.matchIndex, cursor: 0)
        case 2:  // Ctrl+B accepts the match one character from its end, like Left.
          return .accepted(
            line: selection,
            historyIndex: state.matchIndex,
            cursor: previousCharacterStart(in: selection, before: selection.count))
        case 3:  // Ctrl+C cancels the whole input.
          return .interrupted
        case 5, 6:  // Ctrl+E and Ctrl+F accept the match and move to its end.
          return .accepted(
            line: selection,
            historyIndex: state.matchIndex,
            cursor: selection.count)
        case 7:  // Ctrl+G restores the line from before the search.
          return .cancelled
        case 9, 10:  // Tab and Ctrl+J accept the match for editing.
          return .accepted(
            line: selection,
            historyIndex: state.matchIndex,
            cursor: selection.count)
        case 12:  // Ctrl+L keeps the current search.
          surface?.clearScreen()
        case 13:
          return .submitted(selection, historyIndex: state.matchIndex)
        case 18:  // Ctrl+R repeats the search before the current match.
          if let index = state.matchIndex,
            let match = matchingHistoryIndex(for: state.query, atOrBefore: index - 1)
          {
            state.matchIndex = match
            state.failed = false
          } else {
            state.failed = true
            surface?.bell()
          }
        case 127, 8:
          guard let previous = undoStack.popLast() else {
            surface?.bell()
            continue
          }
          state = previous
        default:
          guard byte >= 32 else {
            surface?.bell()
            continue
          }
          extendQuery(readCharacter(startingWith: byte))
        }
      case .text(let character):
        extendQuery(character)
      case .pageUp:
        surface?.scrollOutput(wheel: 0, pages: -1)
      case .pageDown:
        surface?.scrollOutput(wheel: 0, pages: 1)
      case .outputBoundary(let toEnd):
        surface?.scrollOutput(toEnd: toEnd)
      case .mouse(let event):
        if handleMouse(event) || surface?.viewHasFocus == true { return .cancelled }
      case .switchTab(let selection):
        handleTabSelection(selection)
        return .cancelled
      case .exitREPL:
        return .endOfFile
      case .left:  // Any other key accepts the match for editing.
        return .accepted(
          line: selection,
          historyIndex: state.matchIndex,
          cursor: previousCharacterStart(in: selection, before: selection.count))
      case .right, .up, .down, .globalHistory, .home, .end, .delete, .newline, .paste, .backTab,
        .switchAgent, .editDraft, .help, .escape, .ignored:
        return .accepted(
          line: selection,
          historyIndex: state.matchIndex,
          cursor: selection.count)
      }
      redrawReverseSearch(state, original: original)
    }
    return .endOfFile
  }

  private func matchingHistoryIndex(for query: [UInt8], atOrBefore upperBound: Int) -> Int? {
    guard upperBound >= 0, !history.isEmpty else { return nil }
    let needle = String(decoding: query, as: UTF8.self)
    if needle.isEmpty { return min(upperBound, history.count - 1) }
    for index in stride(from: min(upperBound, history.count - 1), through: 0, by: -1) {
      if history[index].text.contains(needle) { return index }
    }
    return nil
  }

  private func reverseSearchSelection(_ state: ReverseSearchState, original: [UInt8]) -> [UInt8] {
    guard let index = state.matchIndex else { return original }
    return Array(history[index].text.utf8)
  }

  private func redrawReverseSearch(_ state: ReverseSearchState, original: [UInt8]) {
    let mode = state.failed ? "failed reverse-i-search" : "reverse-i-search"
    let query = String(decoding: state.query, as: UTF8.self)
    let selection = reverseSearchSelection(state, original: original)
    redraw(
      prompt: "(\(mode))`\(query)': ",
      bytes: selection,
      cursor: selection.count)
  }

  /// Tab and Shift+Tab cycle matches; the menu highlights the applied text.
  private func complete(
    prompt: String,
    bytes: inout [UInt8],
    cursor: inout Int,
    candidates: [String],
    paths: [String] = [],
    backwards: Bool = false
  ) {
    guard cursor == bytes.count, !bytes.contains(10) else {
      dismissCompletion()
      return
    }

    let line = completionQuery ?? String(decoding: bytes, as: UTF8.self)
    // Complete only the current word: arguments become candidates after a
    // separating space, even when a full command line supplied the candidate.
    let matches = Set(candidates.compactMap { candidate -> String? in
      guard candidate.hasPrefix(line) else { return nil }
      let match = line + candidate.dropFirst(line.count).prefix { !$0.isWhitespace }
      return match.last?.isWhitespace == false ? match : nil
    } + paths).sorted()
    if let menu = completionMenu, !completionMatches.isEmpty, matches == completionMatches {
      let step = backwards ? completionMatches.count - 1 : 1
      let applied = (menu.selected + step) % completionMatches.count
      bytes = Array(completionMatches[applied].utf8)
      cursor = bytes.count
      completionMenu = CompletionMenu(
        options: menu.options,
        selected: applied)
      surface?.drawCompletionMenu(completionMenu)
      redraw(prompt: prompt, bytes: bytes, cursor: cursor)
      return
    }

    dismissCompletion()
    guard !matches.isEmpty else {
      surface?.bell()
      return
    }
    if matches.count == 1 {
      let value = matches[0] + (matches[0].hasSuffix(" ") || matches[0].hasSuffix("::")
        || paths.contains(matches[0]) && matches[0].hasSuffix("/") ? "" : " ")
      bytes = Array(value.utf8)
      cursor = bytes.count
      redraw(prompt: prompt, bytes: bytes, cursor: cursor)
      return
    }

    let wordStart = line.lastIndex(where: \.isWhitespace).map { line.index(after: $0) }
      ?? line.startIndex
    let prefixCount = line.distance(from: line.startIndex, to: wordStart)
    completionQuery = line
    completionMatches = matches
    let selected = backwards ? matches.count - 1 : 0
    completionMenu = CompletionMenu(
      options: matches.map { String($0.dropFirst(prefixCount)) },
      selected: selected)
    bytes = Array(matches[selected].utf8)
    cursor = bytes.count
    surface?.drawCompletionMenu(completionMenu)
    redraw(prompt: prompt, bytes: bytes, cursor: cursor)
  }

  /// Closes the rotating menu, leaving what is on the line. The status row
  /// returns to the REPL's own text.
  private func dismissCompletion() {
    guard completionMenu != nil || !completionMatches.isEmpty else { return }
    completionMenu = nil
    completionMatches = []
    completionQuery = nil
    surface?.drawCompletionMenu(nil)
  }

  /// Completion keys keep the current menu and its original query open.
  private func isTabKey(_ key: Key) -> Bool {
    switch key {
    case .byte(9), .backTab: true
    default: false
    }
  }

  // MARK: - Drawing

  private struct InputRow {
    var prompt: String
    var width: Int
    var bytes: Range<Int>
  }

  /// Continuations use the available width, independent of the first prompt.
  /// Single-row mode keeps a compact indicator of the current logical line.
  private func inputLayout(prompt: String, bytes: [UInt8], cursor: Int, columns: Int)
    -> (rows: [InputRow], cursorLine: Int)
  {
    let logicalLines = lineRanges(in: bytes)
    let logicalCursor = logicalLines.firstIndex { cursor <= $0.upperBound } ?? logicalLines.count - 1
    var label = prompt
    if ui.line == .single, logicalLines.count > 1 {
      label = "[\(logicalCursor + 1)/\(logicalLines.count)]> "
      if activePrompt.isModal { label = prompt + label }
    }
    // Keep the last terminal column free to avoid implicit terminal wrapping.
    let lineWidth = max(1, columns - 1)
    let minimumInputWidth = min(12, max(1, lineWidth / 2))
    let visiblePrompt = truncatedPrompt(label, maximumWidth: lineWidth - minimumInputWidth)
    let continuation = truncatedPrompt("> ", maximumWidth: lineWidth - minimumInputWidth)
    var rows: [InputRow] = []
    func append(_ range: Range<Int>) {
      let head = rows.isEmpty || ui.line == .single ? visiblePrompt : continuation
      rows.append(InputRow(prompt: head, width: max(1, lineWidth - displayWidth(head)), bytes: range))
    }
    for line in logicalLines {
      append(line)
      guard ui.line == .multi else { continue }
      var cells = 0
      var wordBoundary: Int?
      var hasWord = false
      let boundaries = characterBoundaries(in: bytes[line])
      var glyph = 0
      while glyph < boundaries.count - 1 {
        let from = boundaries[glyph]
        let text = String(decoding: bytes[from..<boundaries[glyph + 1]], as: UTF8.self)
        let size = displayWidth(text)
        let isSpace = text.allSatisfy(\.isWhitespace)
        let index = rows.count - 1
        if cells + size > rows[index].width, from > rows[index].bytes.lowerBound {
          // Lay the current word out again on the continuation row. Keep
          // whitespace in the byte ranges so editing and submission agree.
          glyph = (isSpace ? nil : wordBoundary) ?? glyph
          let split = boundaries[glyph]
          rows[index].bytes = rows[index].bytes.lowerBound..<split
          append(split..<line.upperBound)
          cells = 0
          wordBoundary = nil
          hasWord = false
          continue
        }
        cells += size
        glyph += 1
        if isSpace {
          if hasWord { wordBoundary = glyph }
        } else {
          hasWord = true
        }
      }
    }
    // A soft boundary belongs to the next row; a hard newline belongs to the
    // row before it.
    let cursorLine = rows.indices.first { index in
      cursor < rows[index].bytes.upperBound || cursor == rows[index].bytes.upperBound
        && (index == rows.count - 1 || rows[index + 1].bytes.lowerBound > cursor)
    } ?? rows.count - 1
    return (rows, cursorLine)
  }

  private func redraw(prompt: String, bytes: [UInt8], cursor: Int) {
    drawnSize = Self.terminalSize()
    let layout = inputLayout(prompt: prompt, bytes: bytes, cursor: cursor, columns: drawnSize.columns)
    let lines = layout.rows
    let cursorLine = layout.cursorLine
    let maximumRows = ui.line == .single ? 1 : max(1, surface?.maximumInputRows() ?? 1)
    if cursorLine < viewTop { viewTop = cursorLine }
    if cursorLine >= viewTop + maximumRows { viewTop = cursorLine - maximumRows + 1 }
    viewTop = max(0, min(viewTop, lines.count - maximumRows))
    let promptStyle = style(
      foreground: activePrompt.isModal ? ui.warningForeground : ui.promptForeground,
      background: ui.inputBackground, bold: activePrompt.isModal)
    let inputStyle = style(foreground: ui.foreground, background: ui.inputBackground, bold: ui.bold)
    let hasInputBackground = Self.colorCode(ui.inputBackground, background: true) != nil
    var rows: [String] = []
    var caretColumn = 0
    for (offset, line) in lines[viewTop..<min(lines.count, viewTop + maximumRows)].enumerated() {
      let isCursorLine = viewTop + offset == cursorLine
      let visibleRange = visibleInputRange(
        in: bytes, line: line.bytes, cursor: isCursorLine ? cursor : line.bytes.lowerBound,
        maximumWidth: line.width)
      let visibleInput = renderable(bytes[visibleRange])
      let paddingWidth = hasInputBackground ? max(0, line.width - displayWidth(visibleInput)) : 0
      let padding = String(repeating: " ", count: paddingWidth)
      let head = promptStyle + line.prompt + resetStyle
      rows.append(head + inputStyle + visibleInput + padding + resetStyle)
      if isCursorLine {
        caretColumn = displayWidth(line.prompt) + displayWidth(bytes[visibleRange.lowerBound..<cursor])
      }
    }
    surface?.drawInput(rows: rows, caretRow: cursorLine - viewTop, caretColumn: caretColumn)
  }

  /// The prompt and text as they appear once accepted, for the surface to
  /// keep; further lines are indented to the prompt.
  func styledLine(prompt: String, text: String) -> String {
    var promptStyle = style(
      foreground: activePrompt.isModal ? ui.warningForeground : ui.promptForeground,
      background: ui.inputBackground, bold: activePrompt.isModal)
    var inputStyle = style(foreground: ui.foreground, background: ui.inputBackground, bold: ui.bold)
    if persistentSurface is TerminalScreen {
      promptStyle += (activePrompt.isModal ? TerminalThemeStyle.warningForeground : .promptForeground).marker
        + TerminalThemeStyle.promptBackground.marker
      inputStyle += TerminalThemeStyle.foreground.marker + TerminalThemeStyle.promptBackground.marker
        + TerminalThemeStyle.bold.marker
    }
    let indent = String(repeating: " ", count: displayWidth(prompt))
    let body = text.split(separator: "\n", omittingEmptySubsequences: false)
      .map { inputStyle + $0 + resetStyle }
      .joined(separator: "\n" + indent)
    return promptStyle + prompt + resetStyle + body
  }

  private func renderSubmittedLine(prompt: String, bytes: [UInt8]) {
    let text = String(decoding: bytes, as: UTF8.self)
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if !activePrompt.isModal, !trimmed.isEmpty {
      if persistentSurface != nil, defersMessageEcho?(trimmed) == true {
        // The REPL decides whether this submission starts a turn or queues.
        deferredMessageEcho = true
        surface?.clearSubmittedInput()
        return
      }
      let environment = ProcessInfo.processInfo.environment
      let colors = environment["NO_COLOR"] == nil && environment["TERM"] != "dumb"
      surface?.acceptUserInput(text: text,
        styled: TerminalOutputBuffer.userMessage(text,
          width: max(1, Self.terminalColumns() - 1), colors: colors ? ui : nil))
    } else {
      surface?.acceptInput(styled: styledLine(prompt: activePrompt.isModal ? prompt : "", text: text))
    }
  }

  private func drawSeparator(_ text: String?) {
    guard persistentSurface == nil,
      let background = Self.colorCode(ui.backgroundLine, background: true)
    else { return }
    let width = max(1, Self.terminalColumns() - 1)
    let content = truncatedPrompt(text.map { " \($0) " } ?? "", maximumWidth: width)
    let padding = String(repeating: " ", count: max(0, width - displayWidth(content)))
    surface?.drawSeparator(
      styled: "\u{1B}[\(background)m" + content + padding + resetStyle)
  }

  private var resetStyle: String { "\u{1B}[0m" }

  private func style(foreground: String, background: String, bold: Bool = false) -> String {
    var codes: [String] = []
    if bold { codes.append("1") }
    if let foreground = Self.colorCode(foreground, background: false) { codes.append(foreground) }
    if let background = Self.colorCode(background, background: true) { codes.append(background) }
    return codes.isEmpty ? "" : "\u{1B}[" + codes.joined(separator: ";") + "m"
  }

  private static func colorCode(_ rawValue: String, background: Bool) -> String? {
    let value = rawValue.lowercased()
    if value.hasPrefix("#"), value.count == 7 {
      let hex = String(value.dropFirst())
      guard hex.allSatisfy(\.isHexDigit), let packed = Int(hex, radix: 16) else { return nil }
      let red = (packed >> 16) & 0xFF
      let green = (packed >> 8) & 0xFF
      let blue = packed & 0xFF
      return "\(background ? 48 : 38);2;\(red);\(green);\(blue)"
    }
    if value.hasPrefix("rgb:"), value.count == 7 {
      let hex = String(value.dropFirst(4))
      guard hex.allSatisfy(\.isHexDigit), let packed = Int(hex, radix: 16) else { return nil }
      let red = ((packed >> 8) & 0xF) * 17
      let green = ((packed >> 4) & 0xF) * 17
      let blue = (packed & 0xF) * 17
      return "\(background ? 48 : 38);2;\(red);\(green);\(blue)"
    }
    let offset = background ? 10 : 0
    switch value {
    case "black": return "\(30 + offset)"
    case "red": return "\(31 + offset)"
    case "green": return "\(32 + offset)"
    case "yellow", "brown": return "\(33 + offset)"
    case "blue", "dark-blue": return "\(34 + offset)"
    case "magenta", "purple": return "\(35 + offset)"
    case "cyan": return "\(36 + offset)"
    case "white": return "\(37 + offset)"
    case "grey", "bright-black": return "\(90 + offset)"
    case "bright-red": return "\(91 + offset)"
    case "bright-green": return "\(92 + offset)"
    case "bright-yellow", "orange": return "\(93 + offset)"
    case "bright-blue": return "\(94 + offset)"
    case "bright-magenta", "violet", "pink": return "\(95 + offset)"
    case "bright-cyan": return "\(96 + offset)"
    case "bright-white": return "\(97 + offset)"
    default: return nil
    }
  }

  static func normalizedColor(_ rawValue: String) -> String? {
    let value = rawValue.lowercased()
    if ["none", "default", "off", "-"].contains(value) { return "" }
    return colorCode(value, background: false) == nil ? nil : value
  }

  static func foregroundColorCode(_ value: String) -> String? {
    colorCode(value, background: false)
  }

  static func backgroundColorCode(_ value: String) -> String? {
    colorCode(value, background: true)
  }

  private static func terminalSize() -> (columns: Int, rows: Int) {
    var size = winsize()
    guard ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &size) == 0 else { return (80, 24) }
    return (size.ws_col > 0 ? Int(size.ws_col) : 80, size.ws_row > 0 ? Int(size.ws_row) : 24)
  }

  static func terminalColumns() -> Int { terminalSize().columns }
  static func terminalRows() -> Int { terminalSize().rows }

  private func truncatedPrompt(_ prompt: String, maximumWidth: Int) -> String {
    guard maximumWidth > 0 else { return "" }
    guard displayWidth(prompt) > maximumWidth else { return prompt }
    guard maximumWidth > 2 else { return String(repeating: " ", count: maximumWidth) }
    let contentWidth = maximumWidth - 2
    var result = ""
    var width = 0
    for character in prompt {
      let characterWidth = displayWidth(String(character))
      guard width + characterWidth <= contentWidth else { break }
      result.append(character)
      width += characterWidth
    }
    return result + "… "
  }

  /// The part of one line that fits `maximumWidth` cells around the cursor:
  /// as much before it as possible, then as much after it as still fits.
  private func visibleInputRange(
    in bytes: [UInt8],
    line: Range<Int>,
    cursor: Int,
    maximumWidth: Int
  ) -> Range<Int> {
    let boundaries = characterBoundaries(in: bytes[line])
    let cursorIndex = boundaries.firstIndex { $0 >= cursor } ?? boundaries.count - 1
    var start = cursorIndex
    var end = cursorIndex
    var width = 0
    while start > 0 {
      let characterWidth = displayWidth(bytes[boundaries[start - 1]..<boundaries[start]])
      guard width + characterWidth <= maximumWidth else { break }
      start -= 1
      width += characterWidth
    }
    while end < boundaries.count - 1 {
      let characterWidth = displayWidth(bytes[boundaries[end]..<boundaries[end + 1]])
      guard width + characterWidth <= maximumWidth else { break }
      end += 1
      width += characterWidth
    }
    return boundaries[start]..<boundaries[end]
  }

  /// Input bytes as drawn: a tab takes one cell, shown as a space.
  private func renderable(_ bytes: ArraySlice<UInt8>) -> String {
    String(decoding: bytes.map { $0 == 9 ? 32 : $0 }, as: UTF8.self)
  }

  private func displayWidth(_ bytes: ArraySlice<UInt8>) -> Int {
    displayWidth(String(decoding: bytes, as: UTF8.self))
  }

  private func displayWidth(_ value: String) -> Int {
    Self.displayWidth(of: value)
  }

  /// Terminal columns a string occupies: wide and emoji characters take two,
  /// combining marks none.
  static func displayWidth(of value: String) -> Int {
    value.reduce(into: 0) { width, character in
      let scalars = character.unicodeScalars
      if scalars.allSatisfy({
        switch $0.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format: true
        default: false
        }
      }) {
        return
      }
      let emojiPresentation =
        scalars.contains { $0.properties.isEmojiPresentation }
        || (scalars.contains { $0.value == 0xFE0F } && scalars.contains { $0.properties.isEmoji })
      width += emojiPresentation || scalars.contains { isWide($0.value) } ? 2 : 1
    }
  }

  private static func isWide(_ value: UInt32) -> Bool {
    switch value {
    case 0x1100...0x115F, 0x2329...0x232A, 0x2E80...0xA4CF, 0xAC00...0xD7A3,
      0xF900...0xFAFF, 0xFE10...0xFE19, 0xFE30...0xFE6F, 0xFF00...0xFF60,
      0xFFE0...0xFFE6, 0x1F200...0x1F251, 0x20000...0x3FFFD:
      true
    default:
      false
    }
  }

  // MARK: - Bytes

  private func readCharacter(startingWith first: UInt8) -> [UInt8] {
    let count: Int
    switch first {
    case 0xC0...0xDF: count = 2
    case 0xE0...0xEF: count = 3
    case 0xF0...0xF7: count = 4
    default: return [first]
    }
    var result = [first]
    while result.count < count, let byte = readByte() { result.append(byte) }
    return result
  }

  private var hasPromptUpdate: Bool {
    tracksPromptUpdates && promptLock.withLock { pendingPrompt != nil || parkRequested }
  }

  private func readByte(timeoutMilliseconds: Int32? = nil) -> UInt8? {
    guard case .byte(let byte) = readInput(timeoutMilliseconds: timeoutMilliseconds) else { return nil }
    return byte
  }

  private func readInput(timeoutMilliseconds: Int32? = nil, interruptForPrompt: Bool = false) -> Key? {
    // Preserve the event that interrupted the read. A second size check
    // can see the original geometry again and turn a resize into EOF.
    func interruption() -> Key? {
      guard interruptForPrompt else { return nil }
      if hasPromptUpdate { return .refreshPrompt }
      return drawnSize != Self.terminalSize() ? .resize : nil
    }
    let deadline = timeoutMilliseconds.map { Date().addingTimeInterval(Double($0) / 1000) }
    while dialogCancelled?() != true {
      let result: (event: Key?, done: Bool) = inputGate.read {
        if let event = interruption() { return (event, true) }
        if typeahead.isEmpty, let surface { typeahead = surface.pendingInput() }
        if !typeahead.isEmpty { return (.byte(typeahead.removeFirst()), true) }
        let remaining = deadline.map { max(0, Int32($0.timeIntervalSinceNow * 1000)) } ?? 50
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, min(50, remaining))
        if ready < 0 { return (nil, errno != EINTR) }
        if ready == 0 { return (nil, deadline.map { Date() >= $0 } ?? false) }
        // An update may have arrived during poll. Apply it before consuming
        // the first byte of the answer, leaving that byte in the terminal.
        if let event = interruption() { return (event, true) }
        var byte: UInt8 = 0
        let count = read(STDIN_FILENO, &byte, 1)
        if count < 0, errno == EINTR { return (nil, false) }
        return (count == 1 ? .byte(byte) : nil, true)
      }
      if result.done { return result.event }
    }
    return nil
  }

  // MARK: - Lines

  /// The lines of the input, split at newlines, as ranges of its bytes.
  private func lineRanges(in bytes: [UInt8]) -> [Range<Int>] {
    var ranges: [Range<Int>] = []
    var start = 0
    for (index, byte) in bytes.enumerated() where byte == 10 {
      ranges.append(start..<index)
      start = index + 1
    }
    ranges.append(start..<bytes.count)
    return ranges
  }

  /// Where the line holding `position` starts: just after the previous newline.
  private func lineStart(in bytes: [UInt8], at position: Int) -> Int {
    var index = position
    while index > 0, bytes[index - 1] != 10 { index -= 1 }
    return index
  }

  /// Where the line holding `position` ends: at the next newline or the end.
  private func lineEnd(in bytes: [UInt8], at position: Int) -> Int {
    var index = position
    while index < bytes.count, bytes[index] != 10 { index += 1 }
    return index
  }

  /// Move through visual rows in multi mode and logical lines in single mode.
  private func moveVertically(in bytes: [UInt8], cursor: inout Int, prompt: String, direction: Int) -> Bool {
    let layout = inputLayout(prompt: prompt, bytes: bytes, cursor: cursor, columns: Self.terminalColumns())
    let target = layout.cursorLine + direction
    guard layout.rows.indices.contains(target) else { return false }
    let column = displayWidth(bytes[layout.rows[layout.cursorLine].bytes.lowerBound..<cursor])
    let line = layout.rows[target].bytes
    cursor = line.lowerBound
    var cells = 0
    let boundaries = characterBoundaries(in: bytes[line])
    for (from, to) in zip(boundaries, boundaries.dropFirst()) {
      cells += displayWidth(bytes[from..<to])
      guard cells <= column else { break }
      // Do not land on the following visual row at a soft boundary.
      if to == line.upperBound, target + 1 < layout.rows.count,
        layout.rows[target + 1].bytes.lowerBound == to { break }
      cursor = to
    }
    return true
  }

  // MARK: - Characters

  private func previousCharacterStart(in bytes: [UInt8], before position: Int) -> Int {
    guard position > 0 else { return 0 }
    return characterBoundaries(in: bytes[...]).last(where: { $0 < position }) ?? 0
  }

  private func nextCharacterEnd(in bytes: [UInt8], after position: Int) -> Int {
    guard position < bytes.count else { return bytes.count }
    return characterBoundaries(in: bytes[...]).first(where: { $0 > position }) ?? bytes.count
  }

  /// Where the characters of a slice start and end, as indices of the array
  /// it comes from, first and last included.
  private func characterBoundaries(in bytes: ArraySlice<UInt8>) -> [Int] {
    var boundaries = [bytes.startIndex]
    var offset = bytes.startIndex
    for character in String(decoding: bytes, as: UTF8.self) {
      offset += character.utf8.count
      boundaries.append(min(offset, bytes.endIndex))
    }
    if boundaries.last != bytes.endIndex { boundaries.append(bytes.endIndex) }
    return boundaries
  }

  private func previousWordStart(in bytes: [UInt8], before position: Int) -> Int {
    var index = position
    while index > 0 {
      let previous = previousCharacterStart(in: bytes, before: index)
      guard isWhitespace(bytes[previous..<index]) else { break }
      index = previous
    }
    while index > 0 {
      let previous = previousCharacterStart(in: bytes, before: index)
      guard !isWhitespace(bytes[previous..<index]) else { break }
      index = previous
    }
    return index
  }

  private func isWhitespace(_ bytes: ArraySlice<UInt8>) -> Bool {
    String(decoding: bytes, as: UTF8.self).allSatisfy(\.isWhitespace)
  }

  // MARK: - History

  /// Read or change history only while the REPL input reader is parked.
  var inputHistory: [String] { history.map(\.text) }
  var inputHistoryURL: URL? { historyURL }

  func clearInputHistory() throws {
    try saveHistory([])
    history.removeAll()
  }

  func removeInputHistory(at index: Int) throws {
    var updated = history
    updated.remove(at: index)
    try saveHistory(updated)
    history = updated
  }

  private func saveHistory(_ entries: [HistoryEntry]) throws {
    guard let historyURL else { return }
    try FileManager.default.createDirectory(
      at: historyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(entries).write(to: historyURL, options: .atomic)
  }

  private func remember(_ line: String, pasted: IndexSet = []) {
    guard !line.isEmpty else { return }
    let command = line.split(whereSeparator: \.isWhitespace).prefix(2).map(String.init)
    if command.first == "/history" { return }
    if command.count == 2, command[0] == "/remote", command[1].lowercased() == "pair" { return }
    let entry = HistoryEntry(text: line, scope: activePrompt.historyScope, pasted: pasted.isEmpty ? nil : pasted)
    if history.last?.text == line, history.last?.scope == entry.scope {
      history[history.count - 1] = entry
    } else {
      history.append(entry)
    }
    if history.count > maximumHistory {
      history.removeFirst(history.count - maximumHistory)
    }
    guard !activePrompt.shell else { return }
    do {
      try saveHistory(history)
    } catch {
      // Input must remain usable even if history persistence is unavailable.
    }
  }

  private static func loadHistory(from url: URL?) -> [HistoryEntry] {
    guard let url, let data = try? Data(contentsOf: url) else { return [] }
    let decoder = JSONDecoder()
    if let entries = try? decoder.decode([HistoryEntry].self, from: data) { return entries }
    // Older files have no conversation attribution. Keep their inputs in global recall.
    return (try? decoder.decode([String].self, from: data))?.map { HistoryEntry(text: $0) } ?? []
  }
}

