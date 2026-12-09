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

  /// Values with a fixed set of choices use a list. Other settings accept a typed value.
  var choices: [String] {
    switch key {
    case "airplane", "awake", "export.thinking", "export.tools", "ui.broadcast", "ui.markdown",
      "ui.tableborders", "ui.toolgroups", "use.plan":
      ["off", "on"]
    case "debug", "tool.auto", "tool.systemone": ["false", "true"]
    case "acp.context", "acp.prompt": ["agent", "replace"]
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
    case "ui.color": ["dark", "light"]
    case "ui.line": ["single", "multi"]
    case "ui.mode": ["classic", "buffer"]
    case "ui.subagents": SubagentOutputLevel.allCases.map(\.rawValue)
    case "ui.thinking": ThinkingDisplay.allCases.map(\.rawValue)
    case "use.agentsmd": ["off", "on", "ask"]
    default: []
    }
  }
}
