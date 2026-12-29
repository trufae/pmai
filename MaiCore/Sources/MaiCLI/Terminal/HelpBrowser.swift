import Foundation
import MaiCore

/// Navigation stays inside the dialog. Actions can only prepare an editable draft.
struct HelpBrowser: Sendable {
  typealias Topic = HelpIndex.Topic

  private static let groups: [(String, String)] = [
    ("Conversation", "chat msg tab fork thread last copy reply retry continue good bad btw"),
    ("Agents & jobs", "agent subagents sessions job ps goal stop hurry hey queue then unthen"),
    ("Models & providers", "model provider scan baseurl usage stats nothink"),
    ("Tools & permissions", "tools mcp plugins path skills"),
    ("Settings", "set reset"),
    ("Interface", "theme view highlight clear"),
    ("Files & projects", "project git cd cwd cat attach image import export box"),
    ("Context & memory", "memory prompt todo reminders"),
    ("Remote & shell", "remote shell"),
    ("Voice", "voice"),
    ("Commands & editing", "about version help keys edit history recover alias unalias exit"),
  ]
  private static let index = HelpIndex.shared
  private static let roots = index.topics.filter { !$0.path.contains(" ") }
  private static let shortcuts = MaiCLI.keysHelp.split(separator: "\n").dropFirst().map {
    let line = TerminalListPicker.singleLine(String($0))
    return Topic(path: "keys", summary: line, detail: line + "\n\n" + MaiCLI.keysHelp)
  }

  private struct Page: Sendable {
    let rows: [Topic]
    var picker: TerminalListPicker
    let reading: Bool
    let overview: Bool
    var offset = 0
    var lastOffset = 0
    var query: String?
    var height = 1
    var listWidth = 0
    var first = 0
    var selected: Topic? { picker.selected.map { rows[$0] } }

    init(_ title: String, _ rows: [Topic], reading: Bool = false, overview: Bool = false, query: String? = nil) {
      self.rows = rows
      self.reading = reading
      self.overview = overview
      self.query = query
      let labels = rows.map { topic in
        if topic.path.isEmpty { return topic.summary }
        if topic.path == "keys" && topic.summary != HelpIndex.shared.lookup("keys")?.summary {
          return topic.summary
        }
        let warning = ["clear", "del", "delete", "reset", "kill"].contains(String(topic.path.split(separator: " ").last ?? "")) ? " ! " : " · "
        return topic.command + warning + topic.summary
      }
      picker = TerminalListPicker(title: title, labels: labels, selected: 0)
    }
  }

  private static let home: Page = {
    var rows = groups.map { title, names in
      let commands = names.split(separator: " ").compactMap { index.lookup(String($0)) }
      return Topic(path: "", summary: title + "  ›  " + String(commands.count),
        detail: title + "\n\n" + commands.map { $0.command + "  " + $0.summary }.joined(separator: "\n"))
    }
    rows.append(Topic(path: "", summary: "Keyboard shortcuts", detail: MaiCLI.keysHelp))
    rows.append(Topic(path: "", summary: "All commands  ›  " + String(roots.count),
      detail: roots.map { $0.command + "  " + $0.summary }.joined(separator: "\n")))
    return Page("Help", rows)
  }()

  private var page = home
  private var history: [Page] = []
  private var current: [String: String] = [:]
  private let profile: SessionProfile?
  var searching: Bool { page.query != nil }
  var query: String { page.query ?? "" }
  var insertion: String? {
    guard let topic = page.selected, !topic.path.isEmpty else { return nil }
    return topic.command + " "
  }

  /// Keep an ordinary draft or free-form argument intact. Only a command
  /// name or a recognized partial path can be replaced by Tab.
  static func context(_ prefix: String, ui: ConfiguredTerminalUI) -> (browser: Self, replacePrefix: Bool) {
    var browser = HelpBrowser(settings: MaiCLI.uiSettings(ui), profile: nil)
    guard prefix.hasPrefix("/"), !prefix.contains("\n") else { return (browser, false) }
    var path = String(prefix.dropFirst()).trimmingCharacters(in: .whitespaces)
    if path.hasPrefix("help ") { path = String(path.dropFirst(5)) }
    if path.isEmpty { return (browser, true) }
    if let topic = index.lookup(path) {
      browser.open(topic, detailed: false)
      return (browser, true)
    }
    let partial = path.lowercased()
    if index.topics.contains(where: { $0.key.hasPrefix(partial) }) {
      browser.search(path)
      return (browser, true)
    }
    var words = path.split(separator: " ")
    while !words.isEmpty {
      words.removeLast()
      if let topic = index.lookup(words.joined(separator: " ")) {
        browser.open(topic, detailed: false)
        break
      }
    }
    return (browser, false)
  }

  var settingKey: String? {
    guard let key = page.selected?.setting, current[key.lowercased()] != nil else { return nil }
    return key
  }

  private var values: [String] {
    guard let key = settingKey, let value = current[key.lowercased()] else { return [] }
    switch key {
    case "ui.tools": return ["all", "relevant", "icons", "live", "working", "0"]
    case "ui.toolcalls": return ["truncate", "first", "5"]
    case "voice.provider": return []
    default:
      return REPLSettingPicker(line: key + " = " + value, ui: .init())?
        .choices(voiceBackends: [], providerIDs: []) ?? []
    }
  }

  mutating func showValues() {
    guard let key = settingKey, let topic = page.selected, !values.isEmpty else { return }
    let items = values.map { value in
      Topic(path: topic.path + " " + value, summary: value == current[key.lowercased()] ? "● Current" : value,
        detail: topic.detail)
    }
    history.append(page)
    page = Page("Help › " + key + " › Values", items)
  }

  private init(settings: [String], profile: SessionProfile?) {
    self.profile = profile
    for line in settings {
      guard let gap = line.range(of: " = ") else { continue }
      current[line[..<gap.lowerBound].lowercased()] = TerminalListPicker.singleLine(String(line[gap.upperBound...]))
    }
  }

  init?(_ argument: String, detailed: Bool, settings: [String], profile: SessionProfile? = nil) {
    self.init(settings: settings, profile: profile)
    if argument.isEmpty { return }
    if argument == "all" { page = Page("Help › All commands", Self.roots); return }
    if let topic = Self.index.lookup(argument) {
      open(topic, detailed: detailed)
    } else {
      search(argument)
      if page.rows.isEmpty { return nil }
    }
  }

  mutating func search(_ input: String) {
    if !searching { history.append(page) }
    let text = TerminalListPicker.singleLine(input).lowercased()
    let words = text.split(separator: " ").map(String.init)
    let matches = (Self.index.topics + Self.shortcuts).filter { topic in
      let aliases = MaiCLI.commandHelpAliases.filter { $0.value == topic.key }.keys.joined(separator: " ")
      let keywords = topic.key.hasPrefix("set ui.scroll") ? "mouse wheel scrolling" : ""
      let description = [topic.command, topic.summary, aliases, keywords].joined(separator: " ")
      return words.allSatisfy { description.localizedStandardContains($0) }
    }
    let prefix = text.hasPrefix("/") ? String(text.dropFirst()) : text
    let preferred = matches.filter { $0.key.contains(prefix) }
    let others = matches.filter { !$0.key.contains(prefix) }
    page = Page("Help", preferred + others, query: input)
  }

  mutating func back() -> Bool {
    guard let parent = history.popLast() else { return false }
    page = parent
    return true
  }

  mutating func openSelection(details: Bool = false) {
    if page.reading { _ = back(); return }
    guard let topic = page.selected, let selected = page.picker.selected else { return }
    if !topic.path.isEmpty {
      open(topic, detailed: details || (page.overview && selected == 0))
      return
    }
    history.append(page)
    if selected == Self.groups.count {
      page = Page("Help › Keyboard shortcuts", Self.shortcuts)
    } else if selected > Self.groups.count {
      page = Page("Help › All commands", Self.roots)
    } else {
      let (name, commands) = Self.groups[selected]
      let topics = commands.split(separator: " ").compactMap { Self.index.lookup(String($0)) }
      page = Page("Help › " + name, topics)
    }
  }

  private mutating func open(_ topic: Topic, detailed: Bool) {
    history.append(page)
    let prefix = topic.key + (topic.key.hasSuffix(".") ? "" : " ")
    let children = detailed ? [] : Self.index.topics.filter {
      $0.key != topic.key && $0.key.hasPrefix(prefix)
        && !$0.key.dropFirst(prefix.count).contains(" ")
    }
    page = Page("Help › " + topic.command, [topic] + children, reading: children.isEmpty, overview: true)
  }

  mutating func move(_ step: Int, pages: Bool = false) {
    let amount = pages ? step * max(1, page.height - 1) : step
    if page.reading || (pages && page.listWidth > 0 && page.lastOffset > 0) {
      page.offset = max(0, min(page.lastOffset, page.offset + amount))
    } else {
      page.picker.move(by: amount)
      page.offset = 0
    }
  }

  mutating func mouse(_ event: TerminalMouseEvent, row: Int, column: Int) {
    let inPreview = page.reading || (page.listWidth > 0 && column >= page.listWidth)
    switch event.action {
    case .press where !inPreview && row >= 0 && row < page.height:
      let index = page.first + row
      guard page.rows.indices.contains(index) else { return }
      page.picker.select(at: index)
      openSelection()
    case .scroll(let direction, horizontal: false):
      if inPreview { page.offset = min(page.lastOffset, max(0, page.offset + direction)) }
      else { move(direction) }
    default: break
    }
  }

  private func document(_ topic: Topic) -> String {
    guard let key = topic.setting, let value = current[key.lowercased()] else { return topic.detail }
    var info = ["Current   " + value]
    if let profile, let setting = try? MaiCLI.resetSetting(key, profile: profile) {
      info.append("Default   " + setting.value)
    } else if key.hasPrefix("ui.") {
      info.append("Default   " + MaiCLI.uiSetting(key, in: .init()))
    }
    if key.hasPrefix("ui.") { info.append("Scope     Configuration") }
    if ["debug", "debugfile", "tool.approval"].contains(key) { info.append("Scope     Project") }
    let lines = topic.detail.components(separatedBy: "\n")
    return ([lines.first ?? topic.command, ""] + info + [""] + lines.dropFirst()).joined(separator: "\n")
  }

  mutating func render(width: Int, height: Int, style: String, highlight: String,
    fill: (String, Int) -> String
  ) -> (String, String, [String]) {
    page.height = max(1, height)
    let wide = !page.reading && width >= 96
    page.listWidth = wide ? min(width / 2, 54) : 0
    let listWidth = wide ? page.listWidth : width
    var lines: [String] = []
    if !page.reading {
      let visible = page.picker.visibleItems(height: height)
      page.first = visible.startIndex
      for index in visible {
        let selected = page.picker.selected == index
        let text = (selected ? " › " : "   ") + page.picker.labels[index]
        lines.append((selected ? highlight : "") + fill(text, listWidth) + style)
      }
      if lines.isEmpty { lines.append(fill(" No matching topics", listWidth)) }
    }
    if (wide || page.reading), let topic = page.selected {
      let available = wide ? width - listWidth - 1 : width
      var buffer = TerminalOutputBuffer()
      buffer.configureWrap(.word)
      buffer.append(document(topic))
      let rows = buffer.visibleRows(width: max(1, available - 2), height: Int.max)
      page.lastOffset = max(0, rows.count - height)
      page.offset = min(page.offset, page.lastOffset)
      for i in 0..<max(0, height) {
        let left = wide ? (i < lines.count ? lines[i] : fill("", listWidth)) + "│" : ""
        let row = page.offset + i
        let right = fill(rows.indices.contains(row) ? " " + rows[row] : "", available)
        if i < lines.count { lines[i] = left + right } else { lines.append(left + right) }
      }
    } else { page.lastOffset = 0 }
    let count = page.rows.count
    let position = page.reading ? "\(page.offset + 1)/\(page.lastOffset + 1)" : "\(count == 0 ? 0 : page.picker.position)/\(count)"
    let heading = page.query.map { "Help / " + $0 + "▏" } ?? page.picker.title
    let settingActions = (values.isEmpty ? "" : "v Values · ") + "e Edit · r Reset · Tab Insert · Esc Back"
    let footer = page.reading ? (settingKey == nil ? "↑↓ Scroll · Tab Insert · Esc Back · q Close" : settingActions)
      : searching ? "↑↓ Move · Enter Open · Tab Insert · Esc Back"
      : "/ Search · Enter Open · Tab Insert · ? Details · Esc Back · q Close"
    return (heading + "   " + position, footer, lines)
  }
}
