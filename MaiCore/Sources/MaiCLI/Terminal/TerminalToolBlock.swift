import Foundation
import MaiCore
import MaiMarkdown

/// Cache the group facts, but fit the purpose to the current terminal width.
struct TerminalToolGroupSummary {
  let failed: Bool
  private let label: String
  private let purpose: String?
  private let timing: String
  private let speed: String?

  init(_ blocks: [TerminalToolBlock]) {
    let latest = blocks.last
    let name = latest?.call?.name ?? "tool"
    failed = latest?.result?.isError == true
    label = ToolIcon.emoji(for: name) + " " + TerminalListPicker.singleLine(name)
      + (failed ? " · error" : "")
    purpose = latest?.call?.displayPurpose
    timing = " · " + ToolRunTiming.summary(blocks.map(\.timing))
    speed = latest?.call?.progress?.modelSpeed.map { " · avg " + $0 }
  }

  func header(prefix: String, width: Int, expanded: Bool) -> String {
    let start = prefix + label
    let available = width - TerminalThemeStyle.clippedRow(start + timing, width: .max).cells
    let activity = expanded ? "" : purpose.map { TerminalToolBlock.truncatedCall($0, width: available - 3) } ?? ""
    let detail = activity.isEmpty ? "" : " · " + activity
    let remaining = available - TerminalLineEditor.displayWidth(of: detail)
    let rate = speed.flatMap { $0.count <= remaining ? $0 : nil } ?? ""
    return start + detail + timing + rate
  }
}

/// Complete tool data is retained independently of its current preview size.
struct TerminalToolBlock {
  var call: ToolCall?
  var result: ToolResult?
  var prefix: String
  var timing = ToolRunTiming()

  func render(
    display: ToolResultDisplay, calls: ToolCallDisplay = .truncate, colors: Bool, width: Int = .max,
    inExpandedGroup: Bool = false, markdown: MarkdownTerminalRenderer? = nil
  ) -> (text: String, previewStart: Int?) {
    let prefixWidth = TerminalThemeStyle.clippedRow(prefix, width: .max).cells
    var call = self.call
    var output: [String] = []
    // Keep each reason with its own call, ahead of potentially long arguments.
    if inExpandedGroup, let purpose = call?.displayPurpose {
      call?.purpose = nil
      let style = colors ? TerminalThemeStyle.thinkingForeground.marker : ""
      output.append(prefix + style + purpose + (colors ? "\u{1B}[0m" : ""))
    }
    func styled(_ text: String, color: TerminalThemeStyle,
      background: TerminalThemeStyle = .toolCallBackground, diff: Bool = false,
      truncate: Bool = false) -> String {
      var text = text.components(separatedBy: "\n").map { line in
        truncate ? Self.truncatedCall(line, width: width - prefixWidth) : line
      }.joined(separator: "\n")
      if colors, background == .toolCallBackground, display != .icons, let call {
        text = Self.highlightedCall(text, call: call, display: calls, color: color)
      }
      let visiblePrefix = truncate && prefixWidth >= width
        ? TerminalThemeStyle.clippedRow(prefix, width: width - 1).text + "…" : prefix
      return TerminalThemeStyle.lineRoles(text, color: color, background: background, diff: diff).map { line in
        let markers =
          colors ? [line.background,
            background == .toolCallBackground ? .toolCallBold : nil, line.foreground]
            .compactMap { $0?.marker }.joined() : ""
        return visiblePrefix + markers + line.text + (colors ? "\u{1B}[0m" : "")
      }.joined(separator: "\n")
    }
    if display == .icons {
      return (styled(
        ToolIcon.emoji(for: call?.name ?? ""),
        color: result?.isError == true ? .errorForeground : .toolCallForeground), nil)
    }
    if display == .lines(0), let result {
      let label =
        call.map { String(ToolCallPreview.render($0, display: calls).dropFirst(2)) }
        ?? (result.isError ? "error" : "done")
      output.append(styled(
        "\(result.isError ? "✘" : "✔") \(label)",
        color: result.isError ? .errorForeground : .toolCallForeground, truncate: calls == .truncate))
      return (output.joined(separator: "\n"), nil)
    }
    if let call, inExpandedGroup || display != .lines(0) || call.progress != nil || call.purpose != nil {
      output.append(styled(ToolCallPreview.render(call, display: calls), color: .toolCallForeground,
        truncate: calls == .truncate))
    }
    var previewStart: Int?
    if let result {
      let contentWidth = max(1, width - prefixWidth)
      let bounded = ToolResultPreview.clipsToWidth(result, display: display)
      if bounded {
        previewStart = output.reduce(0) { count, block in
          count + 1 + block.filter { $0 == "\n" || $0 == "\r\n" }.count
        }
      }
      var preview = ToolResultPreview.render(result, display: display, maxLineLength: contentWidth)
      if call?.name == MaiTodoTools.listName, !result.isError,
        !bounded, let markdown
      {
        var options = markdown.options
        options.width = contentWidth
        preview = MarkdownTerminalRenderer(theme: markdown.theme, options: options).render(preview)
      }
      output.append(
        styled(
          preview, color: result.isError ? .errorForeground : .toolResultForeground,
          background: .toolResultBackground, diff: true))
    }
    return (output.joined(separator: "\n"), previewStart)
  }

  /// Apply semantic colors after clipping, preserving the status glyph and ellipsis.
  /// Values may contain spaces, equals signs or JSON, so do not tokenize the preview.
  static func highlightedCall(_ text: String, call: ToolCall, display: ToolCallDisplay,
    color: TerminalThemeStyle = .toolCallForeground,
    style: (TerminalThemeStyle) -> String = { $0.marker }) -> String
  {
    var remaining = text[...]
    return ToolCallPreview.parts(call, display: display).map { part in
      let shown = remaining.prefix(part.text.count)
      remaining = remaining.dropFirst(shown.count)
      guard !shown.isEmpty else { return "" }
      let role: TerminalThemeStyle = switch part.role {
      case .name: color
      case .parameter: .infoForeground
      case .value: .foreground
      }
      return shown.components(separatedBy: "\n").map { style(role) + $0 }.joined(separator: "\n")
    }.joined()
  }

  /// Clip before styling, reserving cells for the child prefix and ellipsis.
  static func truncatedCall(_ text: String, width: Int, prefix: String = "") -> String {
    let available = width - TerminalThemeStyle.clippedRow(prefix, width: .max).cells
    guard available > 0 else { return "" }
    guard TerminalLineEditor.displayWidth(of: text) > available else { return text }
    var used = 0
    var visible = ""
    for character in text {
      let cells = TerminalLineEditor.displayWidth(of: String(character))
      guard used + cells < available else { break }
      visible.append(character)
      used += cells
    }
    return visible + "…"
  }
}

