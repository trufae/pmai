import MaiMeters
import Foundation
import MaiCore

struct REPLSettingPicker {
  let key: String
  let current: String
  let label: String

  init?(line: String, ui: ConfiguredTerminalUI) {
    guard let separator = line.range(of: " = ") else { return nil }
    key = String(line[..<separator.lowerBound])
    let displayed = String(line[separator.upperBound...])
    label = line
    // Display annotations are useful in the list but aren't part of the setter's value.
    switch key {
    case "airplane": current = displayed == "off" ? "off" : "on"
    case "ctx.compact": current = String(displayed.prefix { !$0.isWhitespace })
    case "retry.delay": current = String(displayed.dropLast())
    case "ui.editor": current = ui.editor.isEmpty ? "none" : ui.editor
    case "effort":
      if let guidance = displayed.range(of: " — ") {
        current = String(displayed[..<guidance.lowerBound]) + " " + displayed[guidance.upperBound...]
      } else {
        current = displayed
      }
    default: current = displayed
    }
  }

  static func canonicalKey(_ name: String) -> String {
    switch name.lowercased() {
    case "ui.toolresultlines": "ui.tools"
    case "usage.warn": "ui.usagewarn"
    case "effort-model": "effort_model"
    case "thinking-budget", "thinkingbudget": "thinking_budget"
    case "tool.aproval": "tool.approval"
    default: name.lowercased()
    }
  }

  func read(editor: TerminalLineEditor, screen: TerminalScreen, config: MaiConfiguration,
    voiceBackends: [String], cancelled: @escaping () -> Bool) -> TerminalDialogResult<String>? {
    let title = "Set \(key)"
    let options = choices(voiceBackends: voiceBackends, providerIDs: config.providers.map(\.id))
    func input(_ initial: String) -> TerminalDialogResult<String>? {
      editor.readDialogValue(title: title, initial: initial, detail: detail(voice: config.voice),
        adjust: adjustment, range: config.ui.meters == .off ? nil : sliderRange, on: screen,
        cancelled: cancelled)
    }
    let edited: TerminalDialogResult<String>?
    if options.isEmpty {
      edited = input(current)
    } else {
      let level = String(current.prefix { !$0.isWhitespace })
      let selected = key == "effort" && level != "default"
        ? ReasoningEffort(name: level)?.rawValue ?? level : current
      let picker = TerminalListPicker(title: title, labels: options.map(choiceLabel),
        selected: options.firstIndex(of: selected) ?? 0, returnsOnEscape: true,
        spaceToggles: spaceToggles, editable: key == "effort" ? Set(options.indices.dropFirst()) : [])
      edited = editor.readListDialog(picker, on: screen, cancelled: cancelled) { choice in
        let value = options[choice.index]
        let initial = value == selected ? current : value
        return choice.action == .edit ? input(initial) : .submit(initial)
      }
    }
    guard let edited else { return nil }
    guard let value = edited.value?.trimmingCharacters(in: .whitespacesAndNewlines),
      !value.isEmpty, value != current else { return .back }
    return .submit("\(key) = \(value)")
  }

  var spaceToggles: Bool {
    switch key {
    case "voice.bargeIn", "voice.liveTranscription", "airplane", "awake", "export.thinking", "export.tools", "ui.broadcast", "ui.markdown",
      "ui.tableborders", "ui.toolgroups", "use.plan", "debug", "tool.auto", "tool.systemone", "ctx.background":
      true
    default: false
    }
  }

  /// Values with a fixed set of choices use a list. Other settings accept a typed value.
  func choices(voiceBackends: [String], providerIDs: [String]) -> [String] {
    if spaceToggles { return current == "true" || current == "false" ? ["false", "true"] : ["off", "on"] }
    return switch key {
    case "effort": ["default"] + ReasoningEffort.names
    case "acp.context", "acp.prompt": ["agent", "replace"]
    case "ctx.sources": ["off", "indexed"]
    case "subagents.strategy": SubagentStrategy.allCases.map(\.rawValue)
    case "ctx.strategy": AgentContextMode.allCases.map(\.rawValue)
    case "delegation": ["off", "subagent"]
    case "http.transport":
      #if os(Windows)
      ["auto", "curl", "winhttp", "urlsession"]
      #else
      ["auto", "curl", "urlsession"]
      #endif
    case "redact": RedactionMode.allCases.map(\.rawValue)
    case "tool.approval": ToolApprovalMode.allCases.map(\.rawValue)
    case "tool.calling": ["off", "automatic", "native", "text", "xml", "json"]
    case "tool.proxy": ["off", "on", "all"]
    case "ui.meters": MeterMode.allCases.map(\.rawValue)
    case "ui.meterstyle": MeterStyle.allCases.map(\.rawValue)
    case "ui.color": ["dark", "light"]
    case "ui.line": ["single", "multi"]
    case "ui.mode": ["classic", "buffer"]
    case "ui.wrap": ["char", "word"]
    case "ui.subagents": SubagentOutputLevel.allCases.map(\.rawValue)
    case "ui.thinking": ThinkingDisplay.allCases.map(\.rawValue)
    case "use.agentsmd": ["off", "on", "ask"]
    case "voice.input", "voice.output": voiceBackends.map(Self.quoted)
    case "voice.mode": VoiceCaptureMode.allCases.map { Self.quoted($0.rawValue) }
    case "voice.provider": ["null"] + providerIDs.map(Self.quoted)
    default: []
    }
  }

  private static func quoted(_ value: String) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? value
  }

  func choiceLabel(_ value: String) -> String {
    if key == "effort" {
      if value == ReasoningEffort.automatic.rawValue { return "auto" }
      if value == ReasoningEffort.disabled.rawValue { return "off" }
    }
    if key == "ui.meterstyle", let style = MeterStyle(rawValue: value) {
      return value + "  " + style.bar(0.625, width: 12)
    }
    guard key.hasPrefix("voice."), key != "voice.provider" else { return value }
    return (try? JSONDecoder().decode(String.self, from: Data(value.utf8))) ?? value
  }

  func detail(voice: ConfiguredVoice) -> String? {
    switch key {
    case "effort_model": return "auto effort · local skips extra calls · PROVIDER::MODEL chooses a helper"
    case "thinking_budget": return "default clears the limit · 0 turns thinking off · positive token count"
    case "effort":
      let levels = ["default", "auto", "off"] + ReasoningEffort.names.dropFirst(2)
      return "Levels: \(levels.joined(separator: " · ")). Optional guidance follows the level."
    case "ui.toolcalls": return "truncate · first · positive line count"
    case "ui.tools": return "all · relevant · icons · live · working · non-negative line count"
    case "ui.editor": return "Editor command · none uses the default editor"
    case "ui.highlight": return "Text to highlight · none clears the highlight"
    case "ui.fgbold", "ui.fgitalic": return "Color name or RGB value · none clears the color"
    case "debugfile": return "Path · default uses the project's debug log"
    case "limits.maxTotalTokens": return "off · token count (e.g. 64k)"
    case "ctx.compact": return "off · token count (e.g. 64k)"
    case "ctx.recent", "ctx.window": return "auto · token count (e.g. 8k)"
    case "limits.maxSeconds", "acp.timeout": return "off · duration (e.g. 90s or 10m)"
    case "limits.runTimeoutSeconds": return "default · duration from 1 to 600 seconds"
    case "limits.terminalTimeout": return "0 keeps sessions open · duration (e.g. 3m20s)"
    case "ui.scrollbar": return "Positive moves the scrollbar right · negative moves it left · 0 hides it"
    case "ui.usagewarn": return "0 disables warnings · 1–100 sets the warning percentage"
    default:
      return key.hasPrefix("voice.") ? MaiCLI.voiceSettingHelp(String(key.dropFirst(6)), settings: voice) : nil
    }
  }

  var sliderRange: ClosedRange<Double>? {
    switch key {
    case "ui.usagewarn": 0...100
    case "voice.speed": 0.25...4
    case "voice.silenceSeconds": 0.2...10
    case "voice.speechThreshold": 0.0001...1
    case "voice.maximumRecordingSeconds": 1...300
    default: nil
    }
  }

  var adjustment: ((String, Int) -> String?)? {
    switch key {
    case "ui.scroll": Self.integerStep(1...Int.max)
    case "ui.scrollbar": Self.integerStep(Int.min...Int.max)
    case "ui.usagewarn": Self.integerStep(0...100)
    case "ui.toolcalls":
      Self.integerStep(0...Int.max, parse: {
        switch $0.lowercased() {
        case "truncate": 0
        case "first": 1
        default: Int($0)
        }
      }, format: { $0 == 0 ? "truncate" : ToolCallDisplay.lines($0).description })
    case "ui.tools", "retry.attempts", "limits.maxToolCalls", "limits.maxModelTurns",
      "limits.maxSubagents", "limits.maxSubagentDepth", "ctx.recent":
      Self.integerStep(0...Int.max)
    case "ctx.window": Self.integerStep(1...Int.max)
    case "ctx.compact", "limits.maxTotalTokens":
      Self.integerStep(0...Int.max, parse: { $0 == "off" ? 0 : Int($0) },
        format: { $0 == 0 ? "off" : String($0) })
    case "limits.maxSeconds", "acp.timeout":
      Self.integerStep(0...Int.max, parse: { $0 == "off" ? 0 : MaiCLI.parseDurationSeconds($0) },
        format: { $0 == 0 ? "off" : String($0) })
    case "limits.runTimeoutSeconds":
      Self.integerStep(1...600, parse: MaiCLI.parseDurationSeconds)
    case "limits.terminalTimeout":
      Self.integerStep(0...31_536_000, parse: { $0 == "0" ? 0 : MaiCLI.parseDurationSeconds($0) })
    case "retry.delay": Self.decimalStep(0...Decimal(Int.max - 1), by: 1)
    case "voice.speed": Self.decimalStep(0.25...4, by: 0.1)
    case "voice.silenceSeconds": Self.decimalStep(0.2...10, by: 0.1)
    case "voice.speechThreshold": Self.decimalStep(0.0001...1, by: 0.001)
    case "voice.maximumRecordingSeconds": Self.decimalStep(1...300, by: 1)
    default: nil
    }
  }

  private static func integerStep(
    _ range: ClosedRange<Int>, parse: @escaping (String) -> Int? = { Int($0) },
    format: @escaping (Int) -> String = { String($0) }
  ) -> (String, Int) -> String? {
    { text, direction in
      guard let value = parse(text) else { return nil }
      let (next, overflow) = value.addingReportingOverflow(direction)
      return overflow || !range.contains(next) ? text : format(next)
    }
  }

  private static func decimalStep(_ range: ClosedRange<Decimal>, by step: Decimal) -> (String, Int) -> String? {
    { text, direction in
      guard let number = Double(text), number.isFinite, let value = Decimal(string: text) else { return nil }
      let next = min(range.upperBound, max(range.lowerBound, value + step * Decimal(direction)))
      return next == value ? text : NSDecimalNumber(decimal: next).stringValue
    }
  }
}
