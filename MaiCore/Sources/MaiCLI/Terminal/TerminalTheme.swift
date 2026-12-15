import Foundation
import MaiCore

/// Themes are batches of the appearance settings accepted by `/theme color`.
enum TerminalTheme {
  static let lightNames: Set<String> = ["summer", "sand", "colit", "tango"]

  static let builtins: [String: ConfiguredTerminalUI] = [
    "default": .init(
      backgroundLine: "black",
      bubbleForeground: "black",
      bubbleBackground: "white",
      infoForeground: "bright-black"),
    "ansi": .init(
      backgroundLine: "", foreground: "white", background: "",
      promptForeground: "yellow", promptBackground: "",
      bubbleForeground: "black", bubbleBackground: "bright-black",
      toolResultForeground: "yellow", toolCallForeground: "green",
      errorForeground: "red", warningForeground: "yellow", successForeground: "green",
      infoForeground: "white", thinkingForeground: "cyan",
      diffAddedForeground: "green", diffAddedBackground: "",
      diffRemovedForeground: "red", diffRemovedBackground: "",
      diffHeaderForeground: "cyan", selectionForeground: "",
      selectionBackground: "",
      boldForeground: "cyan", italicForeground: "magenta"),
    "mono": .init(
      backgroundLine: "black", foreground: "white", background: "",
      promptForeground: "white", promptBackground: "",
      bubbleForeground: "white", bubbleBackground: "#404040",
      toolResultForeground: "bright-black", toolCallForeground: "white",
      errorForeground: "white", warningForeground: "white", successForeground: "white",
      infoForeground: "white", thinkingForeground: "white",
      diffAddedForeground: "white", diffAddedBackground: "",
      diffRemovedForeground: "white", diffRemovedBackground: "",
      diffHeaderForeground: "white", selectionForeground: "black",
      selectionBackground: "white",
      boldForeground: "", italicForeground: "", bold: true),
    "plum": .init(
      backgroundLine: "#30213f", foreground: "#e6dcf5", background: "#1c1428",
      promptForeground: "#bd9aff", promptBackground: "#30213f",
      bubbleForeground: "#e6dcf5", bubbleBackground: "#261d33",
      toolResultForeground: "#b6a6cf", toolCallForeground: "#c7b4ff",
      toolResultBackground: "#261b34", toolCallBackground: "#342447", toolCallBold: true,
      errorForeground: "#ff969f", warningForeground: "#e8c67e", successForeground: "#a9d5ae",
      infoForeground: "#c4a0e8", thinkingForeground: "#a193b2",
      diffAddedForeground: "#c8ead3", diffAddedBackground: "#263a32",
      diffRemovedForeground: "#f2c0cd", diffRemovedBackground: "#482939",
      diffHeaderForeground: "#c7b4ff", selectionForeground: "#1c1428",
      selectionBackground: "#bd9aff",
      boldForeground: "#d5b4ff", italicForeground: "#c4a0e8"),
    "sand": .init(
      backgroundLine: "#e8d9b5", foreground: "#463a28", background: "#f6eedb",
      promptForeground: "#775b12", promptBackground: "#e8d9b5",
      bubbleForeground: "#463a28", bubbleBackground: "#efe3c9",
      toolResultForeground: "#6c5940", toolCallForeground: "#53652b",
      errorForeground: "#a13e35", warningForeground: "#80601b", successForeground: "#476333",
      infoForeground: "#6f557b", thinkingForeground: "#82745c",
      diffAddedForeground: "#34502b", diffAddedBackground: "#dfe8c8",
      diffRemovedForeground: "#86382e", diffRemovedBackground: "#f1d8c7",
      diffHeaderForeground: "#775b12", selectionForeground: "#f6eedb",
      selectionBackground: "#775b12",
      boldForeground: "#775b12", italicForeground: "#6f557b"),
    "slime": .init(
      backgroundLine: "rgb:021", foreground: "rgb:afa", promptForeground: "rgb:8f8",
      bubbleForeground: "rgb:afa", bubbleBackground: "rgb:132",
      toolResultForeground: "rgb:8c8", toolCallForeground: "rgb:8f8",
      errorForeground: "rgb:f88", warningForeground: "rgb:dc8", successForeground: "rgb:8fb",
      infoForeground: "rgb:8cc", thinkingForeground: "rgb:798",
      diffAddedForeground: "rgb:bfd", diffAddedBackground: "rgb:132",
      diffRemovedForeground: "rgb:fbb", diffRemovedBackground: "rgb:321",
      diffHeaderForeground: "rgb:8cc", selectionForeground: "rgb:021",
      selectionBackground: "rgb:8f8",
      boldForeground: "rgb:8f8", italicForeground: "rgb:8cc", bold: true),
    "summer": .init(
      backgroundLine: "#ffe5a3", foreground: "#49371c", background: "#fffdf5",
      promptForeground: "#9a4d08", promptBackground: "#ffe5a3",
      bubbleForeground: "#49371c", bubbleBackground: "#fff0c7",
      toolResultForeground: "#80571c", toolCallForeground: "#426329",
      toolResultBackground: "#fff3ce", toolCallBackground: "#edf3d9", toolCallBold: true,
      errorForeground: "#ad352b", warningForeground: "#8a5800", successForeground: "#38633d",
      infoForeground: "#886029", thinkingForeground: "#786d59",
      diffAddedForeground: "#365629", diffAddedBackground: "#e7f0d2",
      diffRemovedForeground: "#963e2c", diffRemovedBackground: "#ffe7d5",
      diffHeaderForeground: "#9a4d08", selectionForeground: "#fffdf5",
      selectionBackground: "#956113",
      boldForeground: "#9a4d08", italicForeground: "#6f557b"),
    "ember": .init(
      backgroundLine: "rgb:310", foreground: "rgb:fdb", promptForeground: "rgb:f95",
      bubbleForeground: "rgb:321", bubbleBackground: "rgb:fdb",
      toolResultForeground: "rgb:c96", toolCallForeground: "rgb:fb7",
      errorForeground: "rgb:f77", warningForeground: "rgb:fc7", successForeground: "rgb:bd9",
      infoForeground: "rgb:eb9", thinkingForeground: "rgb:a87",
      diffAddedForeground: "rgb:dfb", diffAddedBackground: "rgb:231",
      diffRemovedForeground: "rgb:fcb", diffRemovedBackground: "rgb:421",
      diffHeaderForeground: "rgb:fb7", selectionForeground: "rgb:310",
      selectionBackground: "rgb:b74",
      boldForeground: "rgb:fb7", italicForeground: "rgb:eb9"),
    "pink": .init(
      backgroundLine: "#4a1837", foreground: "#ffe0f1", background: "#2a1021",
      promptForeground: "#ff7fc0", promptBackground: "#4a1837",
      bubbleForeground: "black", bubbleBackground: "#ffb3db",
      toolResultForeground: "#f1afd4", toolCallForeground: "#ffb3db",
      toolResultBackground: "#311326", toolCallBackground: "#3d1831", toolCallBold: true,
      errorForeground: "#ff879a", warningForeground: "#ffd19a", successForeground: "#b6e6cf",
      infoForeground: "#e7a0ed", thinkingForeground: "#c58aaa",
      diffAddedForeground: "#c8f5df", diffAddedBackground: "#153b30",
      diffRemovedForeground: "#ffc1de", diffRemovedBackground: "#4d2036",
      diffHeaderForeground: "#ff7fc0", selectionForeground: "#2a1021",
      selectionBackground: "#e86aaa",
      boldForeground: "#ff9fce", italicForeground: "#e7a0ed"),
    "blood": .init(
      backgroundLine: "#4b101b", foreground: "#fff1f1", background: "#21090d",
      promptForeground: "#ffb2b2", promptBackground: "#4b101b",
      bubbleForeground: "#ffffff", bubbleBackground: "#9f2339",
      toolResultForeground: "#ffd7d7", toolCallForeground: "#fff5f5",
      toolResultBackground: "#2c0c12", toolCallBackground: "#3b101a", toolCallBold: true,
      errorForeground: "#ff6b6b", warningForeground: "#ffb2b2", successForeground: "#fff1f1",
      infoForeground: "#ff9696", thinkingForeground: "#c98a90",
      diffAddedForeground: "#fff1f1", diffAddedBackground: "#402127",
      diffRemovedForeground: "#ff9999", diffRemovedBackground: "#4b111b",
      diffHeaderForeground: "#ffb2b2", selectionForeground: "#fff1f1",
      selectionBackground: "#9f2339",
      boldForeground: "#ffb2b2", italicForeground: "#ff9696"),
    "night": .init(
      backgroundLine: "rgb:013", foreground: "rgb:def", promptForeground: "rgb:7cf",
      bubbleForeground: "black", bubbleBackground: "rgb:7cf",
      toolResultForeground: "rgb:9bd", toolCallForeground: "rgb:9df",
      errorForeground: "rgb:f88", warningForeground: "rgb:ed9", successForeground: "rgb:fff",
      infoForeground: "rgb:aaf", thinkingForeground: "rgb:89a",
      diffAddedForeground: "rgb:bfe", diffAddedBackground: "rgb:133",
      diffRemovedForeground: "rgb:fbd", diffRemovedBackground: "rgb:324",
      diffHeaderForeground: "rgb:7cf", selectionForeground: "rgb:def",
      selectionBackground: "rgb:367",
      boldForeground: "rgb:7cf", italicForeground: "rgb:aaf"),
    // Dark+ charcoal with Tango accents and darker diff backgrounds.
    "codark": .init(
      backgroundLine: "#2e3436", foreground: "#d3d7cf", background: "#1e1e1e",
      promptForeground: "#729fcf", promptBackground: "#2e3436",
      bubbleForeground: "black", bubbleBackground: "#969696",
      toolResultForeground: "#e9b96e", toolCallForeground: "#8ae234",
      toolResultBackground: "#2b2620", toolCallBackground: "#233028", toolCallBold: true,
      errorForeground: "#ef5c5c", warningForeground: "#fce94f", successForeground: "#8ae234",
      infoForeground: "#ad7fa8", thinkingForeground: "#888a85",
      diffAddedForeground: "#8ae234", diffAddedBackground: "#253022",
      diffRemovedForeground: "#ef5c5c", diffRemovedBackground: "#322323",
      diffHeaderForeground: "#729fcf", selectionForeground: "#eeeeec",
      selectionBackground: "#3465a4",
      boldForeground: "#e9b96e", italicForeground: "#ad7fa8"),
    // Inspired by Visual Studio Code's Light+ palette.
    "colit": .init(
      backgroundLine: "#f3f3f3", foreground: "#333333", background: "#ffffff",
      promptForeground: "#005fb8", promptBackground: "#f3f3f3",
      bubbleForeground: "#333333", bubbleBackground: "#e8eef5",
      toolResultForeground: "#a31515", toolCallForeground: "#001080",
      errorForeground: "#a1260d", warningForeground: "#795e26", successForeground: "#008000",
      infoForeground: "#0451a5", thinkingForeground: "#6a737d",
      diffAddedForeground: "#006400", diffAddedBackground: "#e6ffec",
      diffRemovedForeground: "#a31515", diffRemovedBackground: "#ffeef0",
      diffHeaderForeground: "#0451a5", selectionForeground: "#000000",
      selectionBackground: "#add6ff",
      boldForeground: "#005fb8", italicForeground: "#795e26"),
    // VS Code Dark+ function, parameter, and string colors.
    "vscode": .init(
      backgroundLine: "#2d2d30", foreground: "#dcdcdc", background: "#1e1e1e",
      promptForeground: "#4ec9b0", promptBackground: "#252526",
      bubbleForeground: "#f0f6ff", bubbleBackground: "#233b50",
      toolResultForeground: "#e5a487", toolCallForeground: "#dcdcaa",
      toolResultBackground: "#2c2522", toolCallBackground: "#242e38", toolCallBold: true,
      errorForeground: "#ff8080", warningForeground: "#ffc857", successForeground: "#89d185",
      infoForeground: "#9cdcfe", thinkingForeground: "#91b87a",
      diffAddedForeground: "#b5e8a8", diffAddedBackground: "#203828",
      diffRemovedForeground: "#ffadad", diffRemovedBackground: "#48262c",
      diffHeaderForeground: "#75beff", selectionForeground: "#ffffff",
      selectionBackground: "#0072bd",
      boldForeground: "#e09bd9", italicForeground: "#75dfce"),
    // Neovim's Tokyo Night palette.
    "neovim": .init(
      backgroundLine: "#24283b", foreground: "#cdd6f4", background: "#1a1b26",
      promptForeground: "#ff9e64", promptBackground: "#202438",
      bubbleForeground: "#f0f3ff", bubbleBackground: "#2a3356",
      toolResultForeground: "#73daca", toolCallForeground: "#82aaff",
      toolResultBackground: "#162c34", toolCallBackground: "#292440", toolCallBold: true,
      errorForeground: "#ff8099", warningForeground: "#e0af68", successForeground: "#9ece6a",
      infoForeground: "#bb9af7", thinkingForeground: "#9aa5ce",
      diffAddedForeground: "#b9f27c", diffAddedBackground: "#213b36",
      diffRemovedForeground: "#ff9eb2", diffRemovedBackground: "#43243d",
      diffHeaderForeground: "#7dcfff", selectionForeground: "#16161e",
      selectionBackground: "#7dcfff",
      boldForeground: "#ffd580", italicForeground: "#ff9ed8"),
    // Gruvbox's warm dark background and bright syntax accents.
    "gruvbox": .init(
      backgroundLine: "#3c3836", foreground: "#ebdbb2", background: "#282828",
      promptForeground: "#fe954b", promptBackground: "#32302f",
      bubbleForeground: "#fbf1c7", bubbleBackground: "#44382f",
      toolResultForeground: "#8ec9bd", toolCallForeground: "#fabd2f",
      toolResultBackground: "#253330", toolCallBackground: "#3a3126", toolCallBold: true,
      errorForeground: "#ff8171", warningForeground: "#ffb454", successForeground: "#b8d751",
      infoForeground: "#e59bbe", thinkingForeground: "#bdae93",
      diffAddedForeground: "#d2e97a", diffAddedBackground: "#333b23",
      diffRemovedForeground: "#ffab92", diffRemovedBackground: "#492b26",
      diffHeaderForeground: "#8ec7e8", selectionForeground: "#282828",
      selectionBackground: "#fabd2f",
      boldForeground: "#c3db52", italicForeground: "#a6dbed"),
    // GNOME's Tango palette on a light editor canvas.
    "tango": .init(
      backgroundLine: "#e6e9e4", foreground: "#2e3436", background: "#fafbf9",
      promptForeground: "#703b86", promptBackground: "#eef0ec",
      bubbleForeground: "#172d43", bubbleBackground: "#dce9f7",
      toolResultForeground: "#00665c", toolCallForeground: "#204a87",
      toolResultBackground: "#e6f3ef", toolCallBackground: "#e9eff9", toolCallBold: true,
      errorForeground: "#a40000", warningForeground: "#934500", successForeground: "#386900",
      infoForeground: "#8f480c", thinkingForeground: "#56616a",
      diffAddedForeground: "#315c02", diffAddedBackground: "#e4f2ce",
      diffRemovedForeground: "#a40000", diffRemovedBackground: "#fce3e1",
      diffHeaderForeground: "#604078", selectionForeground: "#ffffff",
      selectionBackground: "#3465a4",
      boldForeground: "#8b2455", italicForeground: "#205a94"),
  ]

  static var colors: [(String, WritableKeyPath<ConfiguredTerminalUI, String>)] {
    [
      ("bgline", \.backgroundLine), ("fgcolor", \.foreground),
      ("bgcolor", \.background), ("fgprompt", \.promptForeground),
      ("bgprompt", \.promptBackground), ("fgbubble", \.bubbleForeground),
      ("bgbubble", \.bubbleBackground), ("fgtoolresult", \.toolResultForeground),
      ("fgtoolcall", \.toolCallForeground), ("fgerror", \.errorForeground),
      ("bgtoolresult", \.toolResultBackground), ("bgtoolcall", \.toolCallBackground),
      ("fgwarning", \.warningForeground), ("fgsuccess", \.successForeground),
      ("fginfo", \.infoForeground), ("fgthinking", \.thinkingForeground),
      ("fgbold", \.boldForeground), ("fgitalic", \.italicForeground),
      ("fgdiffadd", \.diffAddedForeground), ("bgdiffadd", \.diffAddedBackground),
      ("fgdiffdel", \.diffRemovedForeground), ("bgdiffdel", \.diffRemovedBackground),
      ("fgdiffheader", \.diffHeaderForeground),
      ("fgselection", \.selectionForeground), ("bgselection", \.selectionBackground),
    ]
  }

  static var flags: [(String, WritableKeyPath<ConfiguredTerminalUI, Bool>)] {
    [("bold", \.bold), ("boldtoolcall", \.toolCallBold)]
  }

  static var keys: [String] { colors.map(\.0) + flags.map(\.0) }

  static func showcase(_ themes: [(name: String, ui: ConfiguredTerminalUI)], columns: Int,
    colors: Bool) -> String
  {
    let perRow = columns >= 79 && themes.count > 1 ? 2 : 1
    let cardColumns = perRow == 2 ? (columns - 1) / 2 : columns
    let cards = themes.map {
      preview($0.name, ui: $0.ui, columns: cardColumns, colors: colors)
        .components(separatedBy: "\n")
    }
    return stride(from: 0, to: cards.count, by: perRow).map { index in
      if perRow == 2, index + 1 < cards.count {
        return zip(cards[index], cards[index + 1]).map { $0 + "  " + $1 }.joined(separator: "\n")
      }
      return cards[index].joined(separator: "\n")
    }.joined(separator: "\n\n")
  }

  /// Use literal colors so buffer recoloring keeps each preview's own palette.
  private static func preview(_ name: String, ui: ConfiguredTerminalUI, columns: Int, colors: Bool)
    -> String
  {
    let width = max(1, min(60, columns - 5))
    func styled(_ text: String, foreground: String, background: String, bold: Bool = false,
      italic: Bool = false)
      -> String
    {
      guard colors else { return text }
      let codes = [
        "0", TerminalLineEditor.foregroundColorCode(foreground) ?? "39",
        TerminalLineEditor.backgroundColorCode(background) ?? "49", bold ? "1" : "22",
        italic ? "3" : "23",
      ]
      return "\u{1B}[\(codes.joined(separator: ";"))m" + text + "\u{1B}[0m"
    }
    func frame(_ text: String) -> String {
      styled(text, foreground: ui.infoForeground, background: ui.background)
    }
    func row(_ text: String, foreground: String, background: String? = nil,
      bold: Bool = false, italic: Bool = false, prompt: Bool = false,
      toolCall: ToolCall? = nil) -> String
    {
      // Each sample character occupies one terminal cell.
      let text = String(text.prefix(width))
      let shown: String
      if colors, let toolCall {
        shown = TerminalToolBlock.highlightedCall(text, call: toolCall, display: .truncate) {
          TerminalThemeStyle.resolve($0.marker, ui: ui)
        }
      } else {
        shown = text
      }
      let padded = shown + String(repeating: " ", count: width - text.count)
      let content: String
      if prompt {
        let prefix = String(padded.prefix(2))
        content = styled(prefix, foreground: ui.promptForeground, background: ui.inputBackground)
          + styled(String(padded.dropFirst(prefix.count)), foreground: foreground,
            background: ui.inputBackground, bold: bold)
      } else {
        content = styled(padded, foreground: foreground,
          background: background ?? ui.background, bold: bold, italic: italic)
      }
      return frame("| ") + content + frame(" |")
    }
    let border = frame("+" + String(repeating: "-", count: width + 2) + "+")
    let call = ToolCall(id: "preview", name: "files_find",
      arguments: .object(["path": .string("."), "query": .string("*")]))
    let bubble = TerminalOutputBuffer.userMessage("List the project files", prompt: "You: ",
      width: width, colors: colors ? ui : nil).components(separatedBy: "\n").compactMap { line -> String? in
      let plain = line.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "",
        options: .regularExpression)
      guard !plain.isEmpty else { return nil }
      let padding = String(repeating: " ", count: max(0, width - TerminalLineEditor.displayWidth(of: plain)))
      return frame("| ") + line + frame(padding + " |")
    }.joined(separator: "\n")
    return [
      border,
      row(name, foreground: ui.infoForeground, background: ui.backgroundLine, bold: true),
      border,
      row("> Ask a follow-up", foreground: ui.foreground, bold: ui.bold, prompt: true),
      bubble,
      row("Thinking... inspecting the project", foreground: ui.thinkingForeground),
      row(ToolCallPreview.render(call), foreground: ui.toolCallForeground,
        background: ui.toolCallBackground.isEmpty ? ui.background : ui.toolCallBackground,
        bold: ui.toolCallBold, toolCall: call),
      row("<- README.md  Sources/  Tests/", foreground: ui.toolResultForeground,
        background: ui.toolResultBackground.isEmpty ? ui.background : ui.toolResultBackground),
      row("pmai: Project files listed. Ready!", foreground: ui.successForeground),
      row("Bold Markdown emphasis",
        foreground: ui.boldForeground.isEmpty ? ui.foreground : ui.boldForeground,
        bold: true),
      row("Italic Markdown emphasis",
        foreground: ui.italicForeground.isEmpty ? ui.foreground : ui.italicForeground,
        italic: true),
      border,
    ].joined(separator: "\n")
  }

  static func value(_ key: String, in ui: ConfiguredTerminalUI) -> String? {
    if let (_, path) = flags.first(where: { $0.0 == key }) {
      return ui[keyPath: path] ? "on" : "off"
    }
    guard let (_, path) = colors.first(where: { $0.0 == key }) else { return nil }
    let color = ui[keyPath: path]
    return color.isEmpty ? "none" : color
  }

  struct Invalid: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  static func set(_ key: String, value: String, in ui: inout ConfiguredTerminalUI) throws {
    if let (_, path) = flags.first(where: { $0.0 == key }) {
      switch value.lowercased() {
      case "1", "true", "yes", "on": ui[keyPath: path] = true
      case "0", "false", "no", "off": ui[keyPath: path] = false
      default: throw Invalid(message: "Usage: /theme color \(key) <on|off>")
      }
    } else if let (_, path) = colors.first(where: { $0.0 == key }) {
      guard let color = TerminalLineEditor.normalizedColor(value) else {
        throw Invalid(
          message: "Unknown color '\(value)'. Use a named ANSI color, rgb:RGB, or none.")
      }
      ui[keyPath: path] = color
    } else {
      throw Invalid(message: "Unknown theme color '\(key)'. Use /theme color to list settings.")
    }
  }

  static func script(_ ui: ConfiguredTerminalUI) -> String {
    (["/set ui.color \(ui.color.rawValue)"] + colors.map { key, path in
      "/theme color \(key) \(ui[keyPath: path].isEmpty ? "none" : ui[keyPath: path])"
    } + flags.map { key, path in
      "/theme color \(key) \(ui[keyPath: path] ? "on" : "off")"
    }).joined(separator: "\n") + "\n"
  }

  static func validName(_ name: String) -> Bool {
    !name.isEmpty && !name.hasPrefix(".")
      && name.allSatisfy {
        $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0))
      }
  }

  static func file(_ name: String, directory: URL) throws -> URL {
    guard validName(name) else {
      throw Invalid(
        message:
          "Use a theme name containing letters, digits, '.', '_' or '-', without a leading '.'.")
    }
    return directory.appendingPathComponent(name)
  }

  static func names(directory: URL, color: TerminalColorMode) -> [String] {
    let files =
      (try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
    let custom = files.filter {
      validName($0.lastPathComponent)
        && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }.map(\.lastPathComponent)
    return Set(builtins.keys).union(custom).sorted().filter {
      (try? load($0, directory: directory, ui: .init()).color) == color
    }
  }

  static func load(_ name: String, directory: URL, ui: ConfiguredTerminalUI,
    requiredColor: TerminalColorMode? = nil) throws
    -> ConfiguredTerminalUI
  {
    let url = try file(name, directory: directory)
    let source: String
    if FileManager.default.fileExists(atPath: url.path) {
      source = try String(contentsOf: url, encoding: .utf8)
    } else if var builtin = builtins[name == "light" ? "summer" : name] {
      builtin.color = lightNames.contains(name) || name == "light" ? .light : .dark
      source = script(builtin)
    } else {
      throw Invalid(message: "Unknown theme '\(name)'. Use /theme list.")
    }
    var result = ui
    // Legacy scripts have no color mode; retain the built-in classification when
    // overriding one, and treat other unclassified themes as dark.
    result.color = lightNames.contains(name) || name == "light" ? .light : .dark
    for (index, line) in source.components(separatedBy: .newlines).enumerated() {
      let line = line.trimmingCharacters(in: .whitespaces)
      if line.isEmpty || line.hasPrefix("#") { continue }
      let parts = line.replacingOccurrences(of: "=", with: " ")
        .split(whereSeparator: \.isWhitespace).map(String.init)
      do {
        if parts.count == 4, parts[0] == "/theme", parts[1].lowercased() == "color" {
          try set(parts[2].lowercased(), value: parts[3], in: &result)
        } else if parts.count == 3, parts[0] == "/set", parts[1].lowercased() == "ui.color" {
          guard let color = TerminalColorMode(rawValue: parts[2].lowercased()) else {
            throw Invalid(message: "Expected /set ui.color <dark|light>.")
          }
          result.color = color
        } else if parts.count == 3, parts[0] == "/set",
          parts[1].lowercased().hasPrefix("ui.")
        {
          // Saved themes from before /theme color retain their original spelling.
          try set(String(parts[1].lowercased().dropFirst(3)), value: parts[2], in: &result)
        } else {
          throw Invalid(message: "Expected /theme color SETTING VALUE.")
        }
      } catch {
        throw Invalid(message: "Theme '\(name)', line \(index + 1): \(error.localizedDescription)")
      }
    }
    if let requiredColor, result.color != requiredColor {
      throw Invalid(message:
        "Theme '\(name)' is \(result.color.rawValue). Run /set ui.color \(result.color.rawValue) first.")
    }
    return result
  }
}
