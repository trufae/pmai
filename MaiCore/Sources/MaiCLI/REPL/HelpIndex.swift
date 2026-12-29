import Foundation
import MaiCore

/// Index documented syntax and the static completion vocabulary. Never turn
/// dynamic completions (paths, chat titles, provider IDs) into command names.
struct HelpIndex: Sendable {
  struct Topic: Sendable {
    let path: String
    let summary: String
    let detail: String
    var command: String { "/" + path }
    var key: String { path.lowercased() }
    var setting: String? { path.hasPrefix("set ") ? String(path.dropFirst(4)) : nil }
  }

  static let shared = HelpIndex()
  let topics: [Topic]
  private let byName: [String: Topic]

  private init() {
    var entries: [String: Topic] = [:]
    let candidates = Set(MaiCLI.commandCandidates.map {
      String($0.dropFirst()).trimmingCharacters(in: .whitespaces)
    })
    for (usage, summary) in MaiCLI.commandHelpEntries {
      let root = String(usage.dropFirst().prefix { !$0.isWhitespace })
      let reference = MaiCLI.detailedCommandHelp(root) ?? ""
      let heading = usage + "\n" + summary
      entries[root] = Topic(path: root, summary: summary,
        detail: reference.isEmpty ? heading : heading + "\n\n" + reference)
      // The reference tables separate syntax from its explanation by two spaces.
      let lines = reference.components(separatedBy: "\n")
      for (index, raw) in lines.enumerated() {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("/" + root + " "), let gap = line.range(of: "  ") else { continue }
        let syntax = String(line[..<gap.lowerBound])
        let description = line[gap.upperBound...].trimmingCharacters(in: .whitespaces)
        let words = syntax.dropFirst().split(separator: " ").dropFirst()
        guard let first = words.first else { continue }
        for action in first.split(separator: "|") {
          guard action.first?.isLowercase == true || action.first == "-" else { continue }
          var path = root + " " + action
          guard root == "set" || candidates.contains(path) || action.allSatisfy({ $0.isLowercase || $0 == "-" }) else { continue }
          if root != "set" {
            for word in words.dropFirst() {
              guard candidates.contains(path + " " + word) else { break }
              path += " " + word
            }
          }
          let key = path.lowercased()
          if entries[key] == nil {
            let continuation = lines.dropFirst(index + 1).prefix { $0.hasPrefix("      ") }
              .map { $0.trimmingCharacters(in: .whitespaces) }
            let explanation = ([description] + continuation).joined(separator: " ")
            entries[key] = Topic(path: path, summary: description,
              detail: MaiCLI.detailedCommandHelp(key) ?? (syntax + "\n" + explanation))
          }
        }
      }
    }
    for key in ConfiguredVoice.settingNames {
      let path = "set voice." + key
      let info = MaiCLI.voiceSettingHelp(key, settings: .init())
      entries[path.lowercased()] = Topic(path: path, summary: info, detail: "/" + path + " VALUE\n" + info)
    }
    for path in candidates.sorted() {
      let parts = path.split(separator: " ")
      guard parts.count >= 2, let root = entries[String(parts[0])],
        !["help", "reset", "alias", "unalias"].contains(root.path) else { continue }
      let name = root.path == "set" ? parts.prefix(2).joined(separator: " ") : path
      let key = name.lowercased()
      guard entries[key] == nil, parts[1].first?.isLowercase == true || parts[1].first == "-" else { continue }
      let line = root.detail.components(separatedBy: "\n").first {
        $0.trimmingCharacters(in: .whitespaces).hasPrefix("/" + name + " ")
      }
      entries[key] = Topic(path: name, summary: root.summary,
        detail: line?.trimmingCharacters(in: .whitespaces) ?? ("/" + name + "\n\n" + root.detail))
    }
    entries["set ui.usagewarn"] = Topic(path: "set ui.usagewarn", summary: "Warn at a usage threshold",
      detail: "/set ui.usagewarn N\nWarn at N% used. 0 disables warnings. Alias: /set usage.warn")
    byName = entries
    topics = entries.values.sorted { $0.key < $1.key }
  }

  func lookup(_ input: String) -> Topic? {
    let name = input.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let path = name.hasPrefix("/") ? String(name.dropFirst()) : name
    return byName[MaiCLI.commandHelpAliases[path] ?? path] ?? byName["set " + path]
  }

  /// Only complete command paths are eligible. A question mark in a prompt,
  /// file argument, or setting value is ordinary input.
  func request(_ input: String) -> String? {
    if input == "/?" || input == "/??" { return "/help" + (input == "/??" ? " all" : "") }
    let detailed = input.hasSuffix("??")
    let path = String(input.dropLast(detailed ? 2 : 1))
    guard let topic = lookup(path), path.lowercased() == topic.command.lowercased()
      || MaiCLI.commandHelpAliases[String(path.dropFirst())] != nil else { return nil }
    return (detailed ? "/longhelp " : "/help ") + topic.path
  }
}
