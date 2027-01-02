import Foundation
import MaiCore
import MaiMarkdown
import Testing

@testable import MaiCLI

@Test("Terminal buffer reflows styled lines and controls split across writes")
func terminalBufferReflow() {
  var buffer = TerminalOutputBuffer()
  buffer.append("\u{1B}[")
  buffer.append("31mabcd  ef\n界e")
  buffer.append("\u{301}👩")
  buffer.append("\u{200D}💻\u{1B}[0m")
  let narrow = buffer.visibleRows(width: 4, height: 10)
  #expect(
    narrow == [
      "\u{1B}[0m\u{1B}[31mabcd", "\u{1B}[0m\u{1B}[31mef",
      "\u{1B}[0m\u{1B}[31m界e\u{301}", "\u{1B}[0m\u{1B}[31m👩‍💻",
    ])
  #expect(
    buffer.visibleRows(width: 20, height: 10) == [
      "\u{1B}[0m\u{1B}[31mabcd  ef", "\u{1B}[0m\u{1B}[31m界e\u{301}👩‍💻",
    ])
}

@Test("Terminal buffer anchors history while output streams and resumes at the end")
func terminalBufferScroll() {
  var buffer = TerminalOutputBuffer()
  buffer.append((0..<30).map { "line \($0)" }.joined(separator: "\n"))
  #expect(buffer.scrollPercentage(width: 40, height: 5) == 100)
  #expect(buffer.visibleRows(width: 40, height: 5).first == "line 25")
  buffer.scroll(lines: -10, width: 40, height: 5)
  let history = buffer.visibleRows(width: 40, height: 5)
  #expect(history.first == "line 15")
  #expect(buffer.scrollPercentage(width: 40, height: 5) == 60)
  buffer.append("\nnew output\nmore output")
  #expect(!buffer.isFollowing)
  #expect(buffer.visibleRows(width: 40, height: 5) == history)
  #expect(buffer.scrollPercentage(width: 40, height: 5) == 55)
  // The logical anchor survives a width change, including long wrapped lines.
  #expect(buffer.visibleRows(width: 4, height: 5).first == "line")
  #expect(buffer.visibleRows(width: 40, height: 5) == history)
  buffer.scroll(lines: 1000, width: 40, height: 5)
  #expect(buffer.isFollowing)
  #expect(buffer.scrollPercentage(width: 40, height: 5) == 100)
  #expect(buffer.visibleRows(width: 40, height: 5).last == "more output")
  buffer.scroll(lines: -1000, width: 40, height: 5)
  #expect(buffer.visibleRows(width: 40, height: 5).first == "line 0")
  #expect(buffer.scrollPercentage(width: 40, height: 5) == 0)
  buffer.follow()
  #expect(buffer.visibleRows(width: 40, height: 5).last == "more output")
}

@Test("Scroll percentages use wrapped rows after reflow and handle empty buffers")
func terminalBufferScrollPercentageReflow() {
  var buffer = TerminalOutputBuffer()
  #expect(buffer.scrollPercentage(width: 10, height: 2) == 100)
  buffer.append("abcdefghij\nklmnopqrst\nuvwxyzabcd\nefghijklmn")
  buffer.scroll(to: 1, width: 10, height: 2)
  #expect(buffer.scrollPercentage(width: 10, height: 2) == 50)
  #expect(buffer.scrollPercentage(width: 5, height: 2) == 33)
  #expect(buffer.scrollPercentage(width: 10, height: 2) == 50)
  #expect(buffer.scrollPercentage(width: 10, height: 20) == 100)
  buffer.clear()
  #expect(buffer.scrollPercentage(width: 10, height: 2) == 100)
}

@Test("User bubbles retain multiline Unicode text within the pane after resizing")
func terminalBufferUserMessageReflow() {
  var buffer = TerminalOutputBuffer()
  buffer.append("prior\n")
  buffer.appendUserMessage("abcdefghij\n界e\u{301}👩‍💻")
  buffer.append("after")
  func plain(_ text: String) -> String {
    text.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
  }
  for theme: ConfiguredTerminalUI? in [
    ConfiguredTerminalUI(), TerminalTheme.builtins["sand"],
    ConfiguredTerminalUI(bubbleBackground: ""), nil,
  ] {
    buffer.configureColors(theme)
    let outlined = theme?.bubbleBackground.isEmpty ?? true
    for width in [40, 12, 6, 5, 40] {
      let rendered = buffer.visibleRows(width: width, height: 100)
      let rows = rendered.map(plain)
      #expect(rows.allSatisfy { TerminalLineEditor.displayWidth(of: $0) <= width })
      #expect(rows.first == "prior")
      #expect(rows.last == "after")
      // Only trim layout padding; graphemes must survive wrapping intact.
      let content = width >= 6 ? rows.dropFirst(3).dropLast(3).map {
        String($0.dropFirst(2).dropLast(outlined ? 2 : 1))
          .trimmingCharacters(in: .whitespaces)
      } : Array(rows.dropFirst().dropLast())
      #expect(content.joined() == "abcdefghij界e\u{301}👩‍💻")
      if theme == nil { #expect(!rendered.joined().contains("\u{1B}")) }
    }
  }
  buffer.clear()
  buffer.append("cleared")
  #expect(buffer.visibleRows(width: 40, height: 10) == ["cleared"])
}

@Test("User bubbles omit spaces at soft wraps and keep explicit indentation")
func terminalBufferUserMessageWrapSpaces() {
  var buffer = TerminalOutputBuffer()
  buffer.appendUserMessage("0123456789   next token   \n  indented")

  let narrow = buffer.visibleRows(width: 14, height: 10)
    .filter { $0.contains("│") }.map { String($0.dropFirst(2).dropLast(2)) }
  #expect(narrow == ["0123456789", "next token", "  indented"])

  let selection = TerminalTextSelection(inView: false, anchor: .init(row: 2, column: 2),
    end: .init(row: 4, column: 11))
  let lines = buffer.visibleTextRows(width: 14, height: 10)
  #expect(selection.text(in: lines[selection.rows], width: 14) == "0123456789   next token\n  indented")

  let wide = buffer.visibleRows(width: 40, height: 10)
  #expect(wide.contains { $0.contains("0123456789   next token") })
}

@Test("Slash commands keep the bubble fill but drop the edges and spacer row")
func terminalBufferCommandUserMessage() {
  func plain(_ text: String) -> String {
    text.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
  }
  var buffer = TerminalOutputBuffer()
  buffer.configureColors(TerminalTheme.builtins["sand"])
  buffer.append("prior\n")
  buffer.appendUserMessage("/help me")
  buffer.append("after")
  let raw = buffer.visibleRows(width: 40, height: 100)
  let rows = raw.map(plain)
  #expect(rows == ["prior", "/help me", "after"])
  #expect(rows.allSatisfy { !$0.contains("◢") && !$0.contains("▂") && !$0.contains("█") })
  // The command row keeps the bubble background, just without the ornament.
  let fill = TerminalLineEditor.backgroundColorCode(
    TerminalTheme.builtins["sand"]!.bubbleBackground)!
  #expect(!fill.isEmpty && raw[1].contains(fill))

  // Regular messages keep the bubble and its spacer row.
  var chat = TerminalOutputBuffer()
  chat.configureColors(TerminalTheme.builtins["sand"])
  chat.append("prior\n")
  chat.appendUserMessage("hello there")
  chat.append("after")
  let bubbleRows = chat.visibleRows(width: 40, height: 100).map(plain)
  #expect(bubbleRows.count == 7)
  #expect(bubbleRows.contains { $0.contains("◢") })
  #expect(bubbleRows.first == "prior")
  #expect(bubbleRows.last == "after")
}

@Test("Terminal buffer handles progress lines and strips cursor and title controls")
func terminalBufferControls() {
  var buffer = TerminalOutputBuffer()
  buffer.append("old progress\rnew\u{1B}[K\n\u{1B}[2J\u{1B}[99;1Hsafe")
  buffer.append("\u{1B}]0;ignored title")
  buffer.append("\u{1B}\\\tend")
  #expect(buffer.visibleRows(width: 80, height: 10) == ["new", "safe    end"])
}

@Test("Cursor edits preserve text across styles, Unicode graphemes and erased tails")
func terminalBufferStyledCursorEdits() {
  var buffer = TerminalOutputBuffer()
  buffer.append("\u{1B}[31mabc\u{1B}[0mdef\r12\u{1B}[32m界")
  buffer.append("\u{8}e")
  buffer.append("\u{301}\u{1B}[K\tend\n")
  buffer.append("👩")
  buffer.append("\u{200D}💻!")
  buffer.append("\rX\u{1B}[K\n\u{600}")
  buffer.append("a\u{8}Z")
  let rows = buffer.visibleRows(width: 40, height: 10).map {
    $0.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
  }
  #expect(rows == ["12e\u{301}     end", "X", "Z"])
  #expect(buffer.visibleRows(width: 4, height: 20).allSatisfy {
    TerminalLineEditor.displayWidth(of: $0.replacingOccurrences(
      of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)) <= 4
  })
}

@Test("Terminal thinking blocks can be hidden, shortened and restored without losing text")
func terminalBufferThinking() {
  var buffer = TerminalOutputBuffer()
  buffer.append("prompt\n")
  let block = buffer.appendThinking("one\ntwo\nthree\nfour\nfive\nsix\n")
  buffer.finishThinking(block)
  buffer.append("answer")
  for display in [ThinkingDisplay.full, .line, .three, .five, .status, .full] {
    buffer.configureThinking(display)
    let reasoning = ["one", "two", "three", "four", "five", "six"]
    let expected =
      display == .status
      ? []
      : display == .full ? reasoning : Array(reasoning.suffix(display.lineCount))
    #expect(buffer.visibleRows(width: 80, height: 40) == ["prompt"] + expected + ["answer"])
  }
  // Compact height counts wrapped terminal rows.
  buffer.configureThinking(.three)
  #expect(
    buffer.visibleRows(width: 3, height: 40) == [
      "pro", "mpt", "fiv", "e", "six", "ans", "wer",
    ])
}

@Test("Compact live thinking uses the footer and each completed block has its own limit")
func terminalBufferLiveThinking() {
  var buffer = TerminalOutputBuffer()
  buffer.configureThinking(.line)
  buffer.append("prompt\n")
  let first = buffer.appendThinking("first\nlast")
  #expect(buffer.visibleRows(width: 80, height: 40) == ["prompt", ""])
  buffer.configureThinking(.full)
  #expect(buffer.visibleRows(width: 80, height: 40) == ["prompt", "first", "last", ""])
  buffer.configureThinking(.line)
  buffer.appendThinking(" delta", to: first)
  buffer.finishThinking(first)
  buffer.append("tool result\n")
  let second = buffer.appendThinking("child first\nchild last")
  buffer.finishThinking(second)
  buffer.append("answer")
  #expect(
    buffer.visibleRows(width: 80, height: 40) == [
      "prompt", "last delta", "tool result", "child last", "answer",
    ])
  buffer.configureThinking(.status)
  #expect(buffer.visibleRows(width: 80, height: 40) == ["prompt", "tool result", "answer"])
}

@Test("Thinking presentation changes preserve history anchors and reflow retained text")
func terminalBufferThinkingAnchor() {
  var buffer = TerminalOutputBuffer()
  let block = buffer.appendThinking("abcdef\nghijkl")
  buffer.finishThinking(block)
  buffer.append((0..<30).map { "line \($0)" }.joined(separator: "\n"))
  buffer.scroll(lines: -10, width: 40, height: 5)
  let history = buffer.visibleRows(width: 40, height: 5)
  for display in [ThinkingDisplay.status, .line, .full] {
    buffer.configureThinking(display)
    #expect(buffer.visibleRows(width: 40, height: 5) == history)
  }
  buffer.scroll(lines: -1000, width: 40, height: 5)
  #expect(buffer.visibleRows(width: 3, height: 5).prefix(4) == ["abc", "def", "ghi", "jkl"])
  buffer.configureThinking(.line)
  #expect(buffer.visibleRows(width: 3, height: 5).first == "jkl")
  buffer.configureThinking(.status)
  #expect(buffer.visibleRows(width: 40, height: 5).first == "line 0")
}

@Test("Buffer markdown settings redraw retained replies and preserve literal output")
func terminalBufferMarkdown() {
  var buffer = TerminalOutputBuffer()
  buffer.append("literal **tool output**\n")
  let reply = buffer.appendReply("# Heading\n\n**bold** and `code`\n```\ndocker run --rm alpine:latest\n```\n")
  buffer.finishReply(reply)
  buffer.append("done")
  let raw = buffer.visibleRows(width: 80, height: 40)
  #expect(raw.contains("# Heading"))
  #expect(raw.contains("**bold** and `code`"))
  #expect(raw.contains("```"))
  for _ in 0..<2 {
    buffer.configureMarkdown(MarkdownTerminalRenderer(theme: .plain))
    let styled = buffer.visibleRows(width: 80, height: 40)
    #expect(styled.first == "literal **tool output**")
    #expect(styled.contains { $0.contains("Heading") && !$0.contains("#") })
    #expect(styled.contains { $0.contains("bold") && !$0.contains("**") && !$0.contains("`") })
    #expect(styled.contains {
      $0.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        == "docker run --rm alpine:latest"
    })
    #expect(!styled.contains { $0.contains("```") })
    #expect(styled.last == "done")
    buffer.configureMarkdown(nil)
    #expect(buffer.visibleRows(width: 80, height: 40) == raw)
  }
}

@Test("User bubbles and reasoning between tool calls render Markdown")
func terminalBufferInterleavedMarkdown() {
  var buffer = TerminalOutputBuffer()
  buffer.configureMarkdown(MarkdownTerminalRenderer(theme: .plain))
  buffer.configureTools(.icons)
  buffer.appendTool(call: ToolCall(id: "one", name: "files_read", arguments: .object([:])),
    result: ToolResult(callID: "one", text: "done"))
  let thinking = buffer.appendThinking("**Comparing changes**\n")
  buffer.finishThinking(thinking)
  buffer.appendTool(call: ToolCall(id: "two", name: "files_read", arguments: .object([:])),
    result: ToolResult(callID: "two", text: "done"))
  buffer.appendUserMessage("**Check this** and `that`", prompt: "you: ")
  buffer.appendUserMessage("/set ui.tools icons")

  let rendered = buffer.visibleRows(width: 80, height: 30).joined(separator: "\n")
  #expect(rendered.contains("Comparing changes") && !rendered.contains("**Comparing changes**"))
  #expect(rendered.contains("Check this") && !rendered.contains("**Check this**"))
  #expect(rendered.contains("that") && !rendered.contains("`that`"))
  #expect(rendered.contains("/set ui.tools icons"))
  #expect(rendered.contains("📖"))

  buffer.configureMarkdown(nil)
  let raw = buffer.visibleRows(width: 80, height: 30).joined(separator: "\n")
  #expect(raw.contains("**Comparing changes**"))
  #expect(raw.contains("**Check this** and `that`"))
}

@Test("Clicking a Markdown summary only toggles that section, even after reflow")
func terminalBufferDetails() throws {
  var buffer = TerminalOutputBuffer()
  buffer.configureMarkdown(MarkdownTerminalRenderer(theme: .plain))
  let reply = buffer.appendReply("<details><summary>First</summary>\n")
  _ = buffer.visibleRows(width: 40, height: 12)
  buffer.appendReply("hidden\n</details>\n<details open><summary>Next</summary>shown</details>", to: reply)
  buffer.finishReply(reply)
  let rows = buffer.visibleRows(width: 40, height: 12)
  #expect(!rows.contains("hidden"))
  #expect(rows.contains("shown"))
  let row = try #require(rows.firstIndex { $0.contains("First") })
  _ = buffer.toggleDetails(row: row)
  let expanded = buffer.visibleRows(width: 24, height: 12)
  #expect(expanded.contains("hidden"))
  #expect(expanded.contains("shown"))
  _ = buffer.toggleDetails(row: row)
  #expect(buffer.visibleRows(width: 24, height: 12) == rows)
}

@Test("Markdown can be toggled during a stream and reflows after resize")
func terminalBufferLiveMarkdown() {
  var buffer = TerminalOutputBuffer()
  let reply = buffer.appendReply("**bold")
  buffer.configureMarkdown(MarkdownTerminalRenderer(theme: .plain))
  _ = buffer.visibleRows(width: 20, height: 40)
  buffer.appendReply("** and tail\n", to: reply)
  _ = buffer.visibleRows(width: 8, height: 40)
  buffer.appendReply("---", to: reply)
  buffer.finishReply(reply)
  let narrowRule = String(repeating: "─", count: 8)
  #expect(buffer.visibleRows(width: 8, height: 40).contains { $0.contains(narrowRule) })
  let styled = buffer.visibleRows(width: 20, height: 40)
  #expect(styled.contains { $0.contains("bold") && !$0.contains("**") })
  #expect(styled.contains { $0.contains(String(repeating: "─", count: 20)) })
  buffer.configureMarkdown(nil)
  #expect(buffer.visibleRows(width: 80, height: 40) == ["**bold** and tail", "---", ""])
  #expect(buffer.visibleRows(width: 4, height: 40).prefix(2) == ["**bo", "ld**"])
}

@Test("Word wrap reflows a streamed reply across styles and splits overlong words")
func terminalBufferWordWrap() {
  var buffer = TerminalOutputBuffer()
  buffer.configureMarkdown(MarkdownTerminalRenderer())
  let reply = buffer.appendReply("short 界**面**\n")
  func rows(_ width: Int) -> [String] {
    buffer.visibleRows(width: width, height: 10).map {
      $0.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
    }
  }

  #expect(rows(8).prefix(2) == ["short 界", "面"])
  buffer.configureWrap(.word)
  #expect(rows(8).prefix(2) == ["short", "界面"])
  buffer.appendReply("0123456789", to: reply)
  buffer.finishReply(reply)
  #expect(rows(8) == ["short", "界面", "01234567", "89", ""])
  #expect(rows(20) == ["short 界面", "0123456789", ""])
  buffer.configureWrap(.char)
  #expect(rows(8).prefix(2) == ["short 界", "面"])
}

@Test("Copy joins soft wraps while preserving spaces, blank lines and partial endpoints")
func terminalBufferCopyWrappedText() {
  var buffer = TerminalOutputBuffer()
  let reply = buffer.appendReply("1234567   abcdefghijklmnop\n\n  next")
  buffer.finishReply(reply)
  let selection = TerminalTextSelection(inView: false, anchor: .init(row: 4, column: 3),
    end: .init(row: 0, column: 2))
  for mode: TerminalWrapMode in [.char, .word] {
    buffer.configureWrap(mode)
    let lines = buffer.textRows(in: selection.rows, width: 8)
    #expect(selection.text(in: lines[...], width: 8) == "34567   abcdefghijklmnop\n\n  ne")
  }
}

@Test("Copy keeps wrapped Markdown code on its original lines")
func terminalBufferCopyWrappedCode() {
  var buffer = TerminalOutputBuffer()
  buffer.configureMarkdown(MarkdownTerminalRenderer())
  let reply = buffer.appendReply("```sh\n  echo 界面\n  done\n```")
  buffer.finishReply(reply)
  let lines = buffer.visibleTextRows(width: 8, height: 10)
  let selection = TerminalTextSelection(inView: false, anchor: .init(row: 1, column: 0),
    end: .init(row: 3, column: 5))
  #expect(selection.text(in: lines[selection.rows], width: 8) == "  echo 界面\n  done")
}

@Test("Buffer theme roles recolor independently even when their original colors match")
func terminalBufferThemeRoles() {
  var buffer = TerminalOutputBuffer()
  let initial = ConfiguredTerminalUI()
  buffer.configureColors(initial)
  for role in [TerminalThemeStyle.promptForeground, .toolResultForeground, .warningForeground] {
    buffer.append("\u{1B}[33m" + role.marker + "text\u{1B}[0m\n")
  }
  var theme = initial
  theme.promptForeground = "red"
  theme.toolResultForeground = "green"
  theme.warningForeground = "blue"
  buffer.configureColors(theme)
  let rows = buffer.visibleRows(width: 80, height: 20)
  #expect(rows[0].contains("\u{1B}[31mtext"))
  #expect(rows[1].contains("\u{1B}[32mtext"))
  #expect(rows[2].contains("\u{1B}[34mtext"))
  #expect(!rows.joined().contains("\u{1B}[?"))
  theme.promptForeground = ""
  buffer.configureColors(theme)
  #expect(buffer.visibleRows(width: 80, height: 20)[0].contains("\u{1B}[39mtext"))
}

@Test(
  "Themes recolor cached reasoning, replies and wrapped history without changing literal colors")
func terminalBufferThemeHistory() {
  var buffer = TerminalOutputBuffer()
  buffer.configureColors(ConfiguredTerminalUI())
  let thinking = buffer.appendThinking(
    "\u{1B}[3;90m" + TerminalThemeStyle.thinkingForeground.marker + "reasoning\u{1B}[0m")
  buffer.finishThinking(thinking)
  let reply = buffer.appendReply("reply")
  buffer.finishReply(reply)
  buffer.append("\u{1B}[35mliteral\u{1B}[0m\n")
  _ = buffer.visibleRows(width: 80, height: 20)
  var theme = ConfiguredTerminalUI()
  theme.thinkingForeground = "cyan"
  theme.foreground = "blue"
  buffer.configureColors(theme)
  let rows = buffer.visibleRows(width: 80, height: 20)
  #expect(rows[0].contains("\u{1B}[36mreasoning"))
  #expect(rows[0].contains("\u{1B}[3;90m"))
  #expect(rows[1].contains("\u{1B}[34mreply"))
  #expect(rows[2].contains("\u{1B}[35mliteral"))
  let narrow = buffer.visibleRows(width: 3, height: 20).joined()
  #expect(narrow.contains("\u{1B}[36mrea"))
  #expect(!narrow.contains("\u{1B}[?"))
  buffer.configureThinking(.status)
  buffer.configureColors(ConfiguredTerminalUI(thinkingForeground: "green"))
  buffer.configureThinking(.full)
  #expect(buffer.visibleRows(width: 80, height: 20)[0].contains("\u{1B}[32mreasoning"))
}

@Test("Tool backgrounds fill wrapped rows and bold calls recolor without styling replies")
func terminalBufferToolAppearance() throws {
  var ui = ConfiguredTerminalUI(background: "#1e1e1e",
    toolResultBackground: "#2b2620", toolCallBackground: "#233028", toolCallBold: true)
  var buffer = TerminalOutputBuffer()
  buffer.configureColors(ui)
  buffer.configureTools(.all)
  buffer.appendTool(
    call: ToolCall(id: "read", name: "files_read", arguments: .object(["path": .string("界.txt")])),
    result: ToolResult(callID: "read", text: "TOOL_VALUE"))
  func plain(_ text: String) -> String {
    text.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
  }
  let rows = buffer.visibleRows(width: 18, height: 30)
  #expect(rows[0].contains("\u{1B}[48;2;35;48;40m"))
  #expect(rows[0].contains("\u{1B}[1m"))
  let toolRows = rows.filter { !plain($0).isEmpty }
  #expect(toolRows.allSatisfy { TerminalLineEditor.displayWidth(of: plain($0)) == 18 })
  let result = try #require(rows.first { $0.contains("TOOL_VALUE") })
  #expect(result.contains("\u{1B}[48;2;43;38;32m"))
  #expect(!result.contains("\u{1B}[1m"))

  ui.toolCallBold = false
  ui.toolCallBackground = ""
  ui.toolResultBackground = ""
  buffer.configureColors(ui)
  let unfilled = buffer.visibleRows(width: 80, height: 30)
  #expect(!unfilled.joined().contains("\u{1B}[1m"))
  #expect(unfilled.allSatisfy { !plain($0).hasSuffix(" ") })
  #expect(!unfilled.joined().contains("\u{1B}[49m"))

  buffer.configureColors(nil)
  #expect(!buffer.visibleRows(width: 80, height: 30).joined().contains("\u{1B}"))
}

@Test("Theme switches clear tool overrides and preserve the old light name")
func terminalThemeToolSettings() throws {
  let directory = URL(fileURLWithPath: "/nonexistent-pmai-test-themes")
  let summer = try TerminalTheme.load("summer", directory: directory, ui: .init())
  #expect(try TerminalTheme.load("light", directory: directory, ui: .init()) == summer)
  #expect(!summer.background.isEmpty)
  let codark = try TerminalTheme.load("codark", directory: directory, ui: summer)
  #expect(codark.toolCallBold)
  #expect(TerminalTheme.script(codark).contains("/theme color boldtoolcall on\n"))
  let ansi = try TerminalTheme.load("ansi", directory: directory, ui: codark)
  #expect(!ansi.toolCallBold)
  #expect(ansi.toolCallBackground.isEmpty && ansi.toolResultBackground.isEmpty)
  #expect(ansi.background.isEmpty)
}

@Test("Theme choices and completion follow the mode and saved theme overrides")
func terminalThemeModes() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let light: Set<String> = ["summer", "sand", "colit", "tango"]
  let dark = Set(TerminalTheme.builtins.keys).subtracting(light)
  #expect(Set(TerminalTheme.names(directory: directory, color: .light)) == light)
  #expect(Set(TerminalTheme.names(directory: directory, color: .dark)) == dark)

  let saved = try TerminalTheme.load("colit", directory: directory, ui: .init(mode: .classic))
  #expect(saved.mode == .classic)
  try TerminalTheme.script(saved).write(to: directory.appendingPathComponent("daylight"),
    atomically: true, encoding: .utf8)
  // A user override takes precedence over a built-in's usual classification.
  try TerminalTheme.script(saved).write(to: directory.appendingPathComponent("night"),
    atomically: true, encoding: .utf8)
  try "/set ui.fgprompt green\n".write(to: directory.appendingPathComponent("legacy"),
    atomically: true, encoding: .utf8)
  for mode in [TerminalColorMode.dark, .light] {
    var configuration = MaiConfiguration()
    configuration.ui.color = mode
    let names = Set(TerminalTheme.names(directory: directory, color: mode))
    let expected = mode == .light ? light.union(["daylight", "night"]) : dark.subtracting(["night"]).union(["legacy"])
    #expect(names == expected)
    let completions = Set(MaiCLI.completionCandidates(
      workspace: .init(), configuration: configuration, availableProviders: [], toolGroups: [],
      themesDirectory: directory))
    for command in ["use", "show"] {
      let prefix = "/theme \(command) "
      let choices = Set(completions.filter { $0.hasPrefix(prefix) && $0 != prefix }
        .map { String($0.dropFirst(prefix.count)) })
      #expect(choices == names)
    }
  }
}

@Test(
  "Tool previews retain complete results when switching between compact, limited and full output")
func terminalBufferTools() {
  var buffer = TerminalOutputBuffer()
  let call = ToolCall(
    id: "read", name: "files_read", arguments: .object(["path": .string("file.txt")]))
  buffer.append("prompt\n")
  buffer.configureTools(.lines(0))
  let block = buffer.appendTool(call: call, result: nil)
  #expect(buffer.visibleRows(width: 80, height: 40) == ["prompt", ""])
  buffer.configureTools(.all)
  #expect(buffer.visibleRows(width: 80, height: 40).contains("→ files_read file.txt"))
  let result = ToolResult(callID: "read", text: "one\ntwo\nthree\nfour\nfive")
  buffer.appendTool(call: nil, result: result, to: block)
  buffer.append("answer")
  for display in [ToolResultDisplay.lines(0), .lines(1), .relevant, .all, .lines(0), .all] {
    buffer.configureTools(display)
    let rows = buffer.visibleRows(width: 80, height: 40)
    #expect(rows.first == "prompt")
    #expect(rows.last == "answer")
    if display == .lines(0) {
      #expect(rows == ["prompt", "✔ files_read file.txt", "answer"])
    } else {
      #expect(rows.contains("→ files_read file.txt"))
      #expect(rows.contains("← one"))
      #expect(rows.contains("  five") == (display == .all))
      #expect(rows.contains("  three") == (display != .lines(1)))
    }
  }
}

@Test("Limited tool previews keep one screen row per requested line on a narrow terminal")
func terminalBufferLongToolLines() {
  var buffer = TerminalOutputBuffer()
  buffer.configureColors(ConfiguredTerminalUI())
  buffer.append("prompt\n")
  let long = String(repeating: "x", count: 400)
  buffer.appendTool(
    call: ToolCall(id: "read", name: "files_read", arguments: .object(["path": .string("a.txt")])),
    result: nil)
  buffer.appendTool(
    call: nil, result: ToolResult(callID: "read", text: "\(long)\n\(long)\n\(long)"), to: 1)
  buffer.append("answer")
  for count in [1, 2, 3] {
    buffer.configureTools(.lines(count))
    for width in [20, 40, 80, 200, 20] {
      let rows = buffer.visibleRows(width: width, height: 40)
      let plain = rows.map {
        $0.replacingOccurrences(
          of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
      }
      // prompt, call line, `count` result rows plus the "more lines" tail, answer, tail
      #expect(plain.first == "prompt")
      #expect(plain.last == "answer")
      let body = plain.dropFirst(2).dropLast(1)
      #expect(body.count == count + (count < 3 ? 1 : 0))
      for row in plain where row.hasPrefix("←") || row.hasPrefix("  ") {
        #expect(TerminalLineEditor.displayWidth(of: row) <= width)
      }
      #expect(plain.contains { $0.hasSuffix("…") })
    }
  }
  // Complete output still wraps instead of losing the rest of a long line.
  buffer.configureTools(.all)
  let all = buffer
    .visibleRows(width: 40, height: 400)
    .map {
      $0.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
    }
    .joined()
    .replacingOccurrences(of: "\n", with: "")
  #expect(all.contains(String(repeating: "x", count: 400)))
}

@Test("Compact tool entries fit one row and reveal retained text after resize", arguments: [false, true])
func terminalBufferCompactToolWidth(isError: Bool) {
  for prefix in ["", "\u{1B}[36magent#3 \u{1B}[0m"] {
    var buffer = TerminalOutputBuffer()
    buffer.configureColors(ConfiguredTerminalUI())
    let path = String(repeating: "界🙂e\u{301}", count: 10) + ".txt"
    buffer.appendTool(
      call: ToolCall(id: "read", name: "files_read", arguments: .object(["path": .string(path)])),
      result: ToolResult(callID: "read", text: "HIDDEN_TOOL_RESULT", isError: isError), prefix: prefix)
    buffer.append("z")
    let fullWidth = buffer.visibleRows(width: 200, height: 40)
    #expect(fullWidth.count == 2)
    #expect(fullWidth[0].contains(path))
    #expect(fullWidth[0].contains(isError ? "\u{1B}[31m✘" : "\u{1B}[32m✔"))
    for width in [80, 24, 8, 1, 120, 24] {
      let rows = buffer.visibleRows(width: width, height: 40)
      #expect(rows.count == 2)
      let plain = rows[0].replacingOccurrences(
        of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
      #expect(TerminalLineEditor.displayWidth(of: plain) <= width)
      if width <= 24 { #expect(plain.hasSuffix("…")) }
      #expect(!rows.joined().contains("HIDDEN_TOOL_RESULT"))
    }
    #expect(buffer.visibleRows(width: 200, height: 40) == fullWidth)
    buffer.configureTools(.all)
    let expanded = buffer.visibleRows(width: 24, height: 40)
    #expect(expanded.count > 2)
    let plainExpanded = expanded.joined().replacingOccurrences(
      of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
    #expect(plainExpanded.contains("HIDDEN_TOOL_RESULT"))
    buffer.configureTools(.lines(0))
    #expect(buffer.visibleRows(width: 200, height: 40) == fullWidth)
  }
}

@Test("Relevant buffer output expands important results and errors and keeps child prefixes")
func terminalBufferRelevantTools() {
  for important in [true, false] {
    var buffer = TerminalOutputBuffer()
    buffer.configureTools(.relevant)
    buffer.appendTool(
      call: nil,
      result: ToolResult(
        callID: "result", text: "one\ntwo\nthree\nfour", isError: !important,
        importance: important ? .important : .normal), prefix: "agent#3 ")
    let full = buffer.visibleRows(width: 80, height: 40)
    #expect(full.contains("agent#3   four"))
    buffer.configureTools(.lines(1))
    let limited = buffer.visibleRows(width: 80, height: 40)
    #expect(!limited.contains("agent#3   four"))
    #expect(limited.contains("agent#3   … 3 more lines"))
    buffer.configureTools(.relevant)
    #expect(buffer.visibleRows(width: 80, height: 40) == full)
  }
}

@Test("Consecutive tools collapse, expand on click, and retain errors and full output")
func terminalBufferToolGroups() {
  var buffer = TerminalOutputBuffer()
  buffer.configureToolGroups(true)
  buffer.configureTools(.all)
  buffer.append("prompt\n")
  let first = buffer.appendTool(
    call: ToolCall(id: "1", name: "files_read", arguments: .object([:])), result: nil)
  let second = buffer.appendTool(
    call: ToolCall(id: "2", name: "run", arguments: .object([:])), result: nil)
  let live = buffer.visibleRows(width: 80, height: 20)
  #expect(live.contains { $0.contains("2 tool calls") && $0.contains("running") })
  buffer.appendTool(call: nil, result: ToolResult(callID: "1", text: "contents"), to: first)
  buffer.appendTool(
    call: nil, result: ToolResult(callID: "2", text: "failure details", isError: true), to: second)
  let collapsed = buffer.visibleRows(width: 80, height: 20)
  #expect(collapsed.count == 3)
  #expect(collapsed[1].contains("2 tool calls") && collapsed[1].contains("error"))
  #expect(!collapsed.joined().contains("contents"))
  #expect(!collapsed.joined().contains("running"))
  #expect(!buffer.hasRunningToolSummary)
  #expect(buffer.toggleToolGroup(row: 0) == false)
  #expect(buffer.toggleToolGroup(row: 1) == true)
  let expanded = buffer.visibleRows(width: 80, height: 20).joined(separator: "\n")
  #expect(expanded.contains("contents") && expanded.contains("failure details"))
  #expect(buffer.toggleToolGroup(row: 1) == true)
  #expect(buffer.visibleRows(width: 80, height: 20) == collapsed)
  let retry = buffer.appendTool(
    call: ToolCall(id: "3", name: "files_read", arguments: .object([:])), result: nil)
  let retrying = buffer.visibleRows(width: 80, height: 20)
  #expect(retrying[1].contains("files_read") && retrying[1].contains("running"))
  #expect(!retrying[1].contains("error"))
  buffer.appendTool(call: nil, result: ToolResult(callID: "3", text: "recovered"), to: retry)
  #expect(!buffer.visibleRows(width: 80, height: 20)[1].contains("error"))
  buffer.configureToolGroups(false)
  #expect(buffer.visibleRows(width: 80, height: 20).joined().contains("contents"))
  buffer.configureToolGroups(true)
  #expect(buffer.visibleRows(width: 8, height: 20).allSatisfy {
    TerminalLineEditor.displayWidth(of: $0) <= 8
  })
  buffer.clear()
  #expect(buffer.toggleToolGroup(row: 1) == false)
}

@Test("Activity can be hidden without hiding the answer or losing nested tool details")
func terminalBufferActivityFrame() throws {
  var buffer = TerminalOutputBuffer(framesActivity: true)
  buffer.configureThinking(.status)
  buffer.configureToolGroups(true)
  buffer.configureTools(.lines(1))
  buffer.configureToolCalls(.lines(2))
  func rows() -> [String] {
    buffer.visibleRows(width: 40, height: 20).map {
      $0.replacingOccurrences(of: #"\x1B\[[0-?]*[ -/]*m"#, with: "", options: .regularExpression)
    }
  }
  let bottom = "╰" + String(repeating: "─", count: 38) + "╯"
  let thinking = buffer.appendThinking("checking the source")
  let active = rows()
  #expect(!active.contains(bottom))
  #expect(!active.joined().contains("checking the source"))
  buffer.finishThinking(thinking)
  let update = buffer.appendReply("Checking before I answer")
  buffer.finishReply(update)
  buffer.markReplyActivity(update)
  // The border must move below a new tool, not split an already displayed frame.
  #expect(rows().contains(bottom))
  let call = ToolCall(id: "read", name: "files_read", arguments: .object([
    "path": .string(String(repeating: "directory/", count: 6) + "last-file.txt")
  ]))
  buffer.appendTool(call: call, result: ToolResult(callID: call.id, text: "read result\nextra line"))
  buffer.appendReply("Final answer")

  let initial = rows()
  #expect(initial.filter { $0.contains("Activity") }.count == 1)
  #expect(initial.contains { $0.hasPrefix("│ ") && $0.contains("Checking before I answer") })
  #expect(initial.filter { $0 == bottom }.count == 1)
  #expect(initial.joined(separator: "\n").contains("\(bottom)\nFinal answer"))
  let group = try #require(initial.firstIndex { $0.contains("▸ 📖 files_read") })
  #expect(buffer.toggleToolGroup(row: group) == true)
  let expanded = rows()
  #expect(expanded.contains { $0.contains("last-file.txt") })
  #expect(expanded.contains { $0.contains("read result") })
  #expect(expanded.allSatisfy { TerminalLineEditor.displayWidth(of: $0) <= 40 })

  let header = try #require(expanded.firstIndex { $0.contains("▾ Activity") })
  #expect(buffer.toggleActivityFrame(row: header) == true)
  let collapsed = rows()
  #expect(collapsed.joined(separator: "\n").contains("\(bottom)\nFinal answer"))
  #expect(!collapsed.joined().contains("Checking before I answer"))
  #expect(!collapsed.joined().contains("read result"))
  let disclosure = try #require(collapsed.firstIndex { $0.contains("▸ Activity") })
  #expect(collapsed[disclosure].contains("▸ Activity · 1 tool call · "))
  #expect(buffer.toggleActivityFrame(row: disclosure) == true)
  #expect(rows().contains { $0.contains("read result") })
  buffer.configureToolGroups(false)
  let ungrouped = rows()
  #expect(ungrouped.contains { $0.contains("last-file.txt") })
  #expect(ungrouped.allSatisfy { TerminalLineEditor.displayWidth(of: $0) <= 40 })
}

@Test("Long Activity keeps both disclosures reachable without covering the answer")
func terminalBufferScrollingActivity() throws {
  var buffer = TerminalOutputBuffer(framesActivity: true)
  buffer.configureThinking(.activity)
  buffer.configureToolGroups(true)
  buffer.configureTools(.all)
  func rows(height: Int = 6) -> [String] {
    buffer.visibleTextRows(width: 40, height: height, pinToolGroups: true).map(\.text)
  }
  buffer.append("prompt\n")
  buffer.appendTool(call: ToolCall(id: "1", name: "files_read", arguments: .object([:])),
    result: ToolResult(callID: "1", text: "one\ntwo\nthree\nfour\nfive\nsix"))
  let thought = buffer.appendThinking("first detail\na\nb\nc\nd\nlast detail")
  buffer.finishThinking(thought)
  buffer.appendTool(call: ToolCall(id: "2", name: "run", arguments: .object([:])),
    result: ToolResult(callID: "2", text: "done"))
  buffer.append("answer")

  let tail = rows()
  #expect(tail.count == 6 && tail.first?.contains("▾ Activity") == true)
  #expect(tail.joined().contains("last detail") && tail.last == "answer")
  let bar = buffer.scrollbar(width: 40, height: 6)
  #expect(bar.maximum > 0 && bar.leadingRows == 1)
  buffer.scroll(to: bar.offset(at: 1, grab: 0), width: 40, height: 6)
  let start = rows()
  #expect(start.first?.contains("▾ Activity") == true && start.joined().contains("first detail"))
  let group = try #require(start.firstIndex { $0.contains("files_read") })
  #expect(buffer.toggleToolGroup(row: group, showLatest: true) == true)
  let nested = rows()
  #expect(nested.first?.contains("▾ Activity") == true && nested.dropFirst().first?.contains("▾ 📖") == true)
  #expect(nested.last?.contains("six") == true)
  buffer.configureHighlight("two")
  #expect(buffer.scrollToFirstHighlight(width: 40) == true)
  #expect(rows().joined().contains("two"))
  #expect(buffer.toggleToolGroup(row: 1) == true)
  buffer.follow()
  #expect(rows().last == "answer")
  #expect(buffer.toggleActivityFrame(row: 0) == true)
  let folded = rows(height: 10)
  #expect(folded.joined().contains("▸ Activity · 2 tool calls · ") && folded.last == "answer")
  #expect(folded.joined().contains("last detail"))
  #expect(!folded.joined().contains("first detail") && !buffer.hasBlockScrollbar)
}

@Test("Prose, reasoning and agent prefixes break tool groups; tool views keep calls ungrouped")
func terminalBufferToolGroupBoundaries() {
  var buffer = TerminalOutputBuffer()
  buffer.configureToolGroups(true)
  buffer.configureTools(.all)
  func call(_ id: String) -> ToolCall {
    ToolCall(id: id, name: "files_read", arguments: .object([:]))
  }
  buffer.appendTool(call: call("1"), result: ToolResult(callID: "1", text: "one"))
  buffer.appendTool(call: call("2"), result: ToolResult(callID: "2", text: "two"))
  buffer.appendReply("prose")
  buffer.appendTool(call: call("3"), result: ToolResult(callID: "3", text: "three"))
  buffer.appendTool(call: call("4"), result: ToolResult(callID: "4", text: "four"))
  buffer.appendThinking("reasoning")
  buffer.appendTool(call: call("5"), result: ToolResult(callID: "5", text: "five"))
  buffer.appendTool(
    call: call("6"), result: ToolResult(callID: "6", text: "six"), prefix: "agent#2 ")
  let rows = buffer.visibleRows(width: 80, height: 40)
  #expect(rows.filter { $0.contains("2 tool calls") }.count == 2)
  #expect(rows.contains("prose") && rows.contains("reasoning"))
  let singleCalls = rows.indices.filter { rows[$0].contains("1 tool call") }
  #expect(singleCalls.count == 2)
  #expect(singleCalls.last.map { rows[$0].hasPrefix("agent#2 ") } == true)
  #expect(!rows.joined().contains("five") && !rows.joined().contains("six"))
  var expanded = rows
  for row in singleCalls.reversed() {
    let toggled = buffer.toggleToolGroup(row: row)
    #expect(toggled)
    expanded = buffer.visibleRows(width: 80, height: 40)
  }
  #expect(expanded.joined().contains("five") && expanded.joined().contains("six"))
  var view = TerminalOutputBuffer()
  view.updateView(from: buffer, selection: .tools(nil))
  let details = view.visibleRows(width: 80, height: 40).joined()
  #expect(!details.contains("tool calls"))
  #expect(details.contains("one") && details.contains("four"))
}

@Test("Highlight matches cross styles and wraps, restore colors, and jump to the first hit")
func terminalBufferHighlight() {
  var buffer = TerminalOutputBuffer()
  buffer.append("before\n\u{1B}[31mnee\u{1B}[1mdle\u{1B}[0m tail needle\n")
  buffer.append((0..<20).map { "after \($0)" }.joined(separator: "\n"))
  let original = buffer.visibleRows(width: 80, height: 30)
  buffer.configureHighlight("needle")
  let foundFirst = buffer.scrollToFirstHighlight(width: 4)
  #expect(foundFirst)
  let narrow = buffer.visibleRows(width: 4, height: 3).joined()
  #expect(narrow.contains(TerminalOutputBuffer.highlightStyle))
  #expect(!narrow.contains("before"))
  buffer.scroll(lines: Int.min, width: 80, height: 30)
  let rows = buffer.visibleRows(width: 80, height: 30)
  #expect(rows[1].components(separatedBy: TerminalOutputBuffer.highlightStyle).count == 4)
  #expect(rows[1].contains("\u{1B}[0m tail "))
  buffer.configureHighlight("")
  buffer.follow()
  #expect(buffer.visibleRows(width: 80, height: 30) == original)
  buffer.configureHighlight("missing")
  let foundMissing = buffer.scrollToFirstHighlight(width: 80)
  #expect(!foundMissing)
}

@Test("Highlight searches rendered Markdown, tools and Unicode literally during updates")
func terminalBufferHighlightBlocks() {
  var buffer = TerminalOutputBuffer()
  buffer.configureMarkdown(MarkdownTerminalRenderer(theme: .plain))
  let reply = buffer.appendReply("**café** café 🐈\n")
  buffer.finishReply(reply)
  buffer.appendTool(call: ToolCall(id: "read", name: "files_read", arguments: .object([:])),
    result: ToolResult(callID: "read", text: "café [.*]"))
  buffer.configureTools(.all)
  buffer.configureHighlight("café")
  let text = buffer.visibleRows(width: 80, height: 30).joined()
  #expect(text.components(separatedBy: TerminalOutputBuffer.highlightStyle).count == 4)
  #expect(!text.contains("**"))
  buffer.configureHighlight("[.*]")
  let foundLiteral = buffer.scrollToFirstHighlight(width: 80)
  #expect(foundLiteral)
  #expect(buffer.visibleRows(width: 80, height: 30).joined().contains(TerminalOutputBuffer.highlightStyle + "[.*]"))
  buffer.configureHighlight("🐈")
  #expect(buffer.visibleRows(width: 80, height: 30).joined().contains(TerminalOutputBuffer.highlightStyle + "🐈"))
}
