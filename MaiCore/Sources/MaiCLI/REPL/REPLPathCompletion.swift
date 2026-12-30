import Foundation
import MaiDocuments

/// Filesystem candidates are discovered on Tab, relative to the current cwd.
/// Some commands take the entire remaining argument literally; others use shell words.
enum REPLPathCompletion {
  private struct Context {
    var prefix: String
    var path: String
    var shell: Bool
    var directoriesOnly: Bool = false
  }

  private static let patterns: [(NSRegularExpression, Bool, Bool)] = [
    (#"^(\s*\.\s+)(.*)$"#, true, false),
    (#"^(\s*/project\s+(?:open|del|info|show|rename|tint)\s+)(.*)$"#, true, true),
    (#"^(\s*/git\s+worktree\s+)(.*)$"#, true, true),
    (#"^(\s*/fork\s+--reuse\s+)(.*)$"#, true, true),
    (#"^(\s*/app\s+run\s+--allow-exec\s+--chat\s+)(.*)$"#, true, true),
    (#"^(\s*/skills\s+import\s+(?:(?:--user|--project)\s+)?)(.*)$"#, true, false),
    (#"^(\s*/tools\s+(?:set|config)\s+\S+\s+filesRoot\s+)(.*)$"#, false, true),
    (#"^(\s*/provider\s+add\s+.*?--api-key-file\s+)(.*)$"#, true, false),
    (#"^(\s*/mcp\s+add\s+(?:.*?\s+)?--cwd\s+)(.*)$"#, true, true),
    (#"^(\s*/cd\s+)(.*)$"#, false, true),
    (#"^(\s*/attach\s+(?:source|markdown|copy)\s+)(.*)$"#, false, false),
    (#"^(\s*/(?:cat|open|import|attach)\s+)(.*)$"#, false, false),
    (#"^(\s*/copy\s+(?:[0-9]+\s+)?)(.*)$"#, false, false),
    (#"^(\s*/image\s+(?:tiny|small|medium|big|full|ocr)\s+)(.*)$"#, false, false),
    (#"^(\s*/vdb\s+(?:index|del)\s+)(.*)$"#, false, false),
    (#"^(\s*/path\s+(?:allow|add|deny|reject|ask|prompt|del)\s+)(.*)$"#, false, false),
    (#"^(\s*/set\s+debugfile\s+(?:=\s*)?)(.*)$"#, false, false),
  ].map { (try! NSRegularExpression(pattern: $0.0), $0.1, $0.2) }

  static func candidates(for line: String, directory: URL = URL(
    fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
  ) -> [String] {
    guard !line.contains("\n"), let context = context(for: line) else { return [] }
    var path = context.path
    var quote: Character?
    if path.first == "\"" || path.first == "'" {
      quote = path.removeFirst()
      if path.last == quote { path.removeLast() }
    }
    if context.shell {
      // Decode an unfinished shell word without running a shell or expanding variables.
      var decoded = ""
      var escaped = false
      for character in path {
        if escaped { decoded.append(character); escaped = false; continue }
        #if !os(Windows)
        if character == "\\", quote != "'" { escaped = true; continue }
        #endif
        if quote == nil, character.isWhitespace { return [] }
        decoded.append(character)
      }
      path = decoded
    }
    #if os(Windows)
    let slash = path.lastIndex { $0 == "/" || $0 == "\\" }
    #else
    let slash = path.lastIndex(of: "/")
    #endif
    let separator = slash.map { String(path[$0]) } ?? "/"
    let parent = slash.map { String(path[...$0]) } ?? ""
    let name = slash.map { String(path[path.index(after: $0)...]) } ?? path
    #if os(Windows)
    let lookupPath = parent.replacingOccurrences(of: "\\", with: "/")
    #else
    let lookupPath = parent
    #endif
    let expanded = NSString(string: lookupPath.isEmpty ? "." : lookupPath).expandingTildeInPath
    let url = URL(fileURLWithPath: expanded, isDirectory: true, relativeTo: directory)
    guard let entries = try? FileManager.default.contentsOfDirectory(
      at: url, includingPropertiesForKeys: nil) else { return [] }
    return entries.compactMap { entry in
      let filename = entry.lastPathComponent
      guard filename.hasPrefix(name), !filename.hasPrefix(".") || name.hasPrefix(".") else { return nil }
      var directoryFlag: ObjCBool = false
      _ = FileManager.default.fileExists(atPath: entry.path, isDirectory: &directoryFlag)
      let isDirectory = directoryFlag.boolValue
      guard !context.directoriesOnly || isDirectory else { return nil }
      let value = parent + filename + (isDirectory ? separator : "")
      let argument: String
      if context.shell {
        #if os(Windows)
        // REPL arguments on Windows use literal backslashes and quoted spaces.
        if let quote, !value.contains(quote) {
          argument = String(quote) + value + String(quote)
        } else if value.contains(where: { $0.isWhitespace || $0 == "'" }) {
          argument = "\"" + value + "\""
        } else {
          argument = value
        }
        #else
        if let quote, !value.contains(quote), !value.contains("\\"),
          quote == "'" || !value.contains("$") && !value.contains("`")
        {
          argument = String(quote) + value + (isDirectory ? "" : String(quote))
        } else {
          argument = value.reduce(into: "") { result, character in
            if character.isWhitespace || "\\\"'`$;&|<>()*?[]{}!".contains(character) { result.append("\\") }
            result.append(character)
          }
        }
        #endif
      } else {
        // These commands already accept spaces as part of the remaining path.
        argument = value
      }
      return context.prefix + argument
    }.sorted()
  }

  private static func context(for line: String) -> Context? {
    if line.hasPrefix("/then "), var nested = context(for: String(line.dropFirst(6))) {
      nested.prefix = "/then " + nested.prefix
      return nested
    }
    // Appending a marker lets the redirect parser recognize an empty destination too.
    let marker = "__pmai_path_completion__"
    if let redirect = try? REPLRedirectSyntax.parse(line + marker) {
      guard case .file(let target, _) = redirect.destination else { return nil }
      let path = String(target.dropLast(marker.count))
      return Context(prefix: String(line.dropLast(path.count)), path: path, shell: true)
    }
    if let match = line.wholeMatch(of: #/^(\s*\/export\s+(?:--context\s+)?(\S+)\s+)(.*)$/#) {
      let format = String(match.2)
      guard ["archive", "pack", "portable"].contains(format.lowercased())
        || ChatExportFormat(argument: format) != nil else { return nil }
      return Context(prefix: String(match.1), path: String(match.3), shell: false)
    }
    // Only the local side of a transfer can be completed from this filesystem.
    if line.trimmingCharacters(in: .whitespaces).hasPrefix("/remote ") {
      var start = line.startIndex
      var quote: Character?
      var escaped = false
      for index in line.indices {
        let character = line[index]
        if escaped { escaped = false; continue }
        #if !os(Windows)
        if character == "\\", quote != "'" { escaped = true; continue }
        #endif
        if character == quote { quote = nil }
        else if quote == nil, character == "'" || character == "\"" { quote = character }
        else if quote == nil, character.isWhitespace { start = line.index(after: index) }
      }
      let prefix = String(line[..<start])
      guard let words = try? MaiCLI.shellWords(prefix), words.count >= 2 else { return nil }
      let path = String(line[start...])
      switch words[1].lowercased() {
      case "pair" where words.count == 2, "put" where words.count == 3, "get" where words.count == 4:
        return Context(prefix: prefix, path: path, shell: true)
      case "serve":
        guard let flag = words.last(where: { $0.hasPrefix("--") }),
          ["--path", "--paths"].contains(flag), !path.hasPrefix("--") else { return nil }
        return Context(prefix: prefix, path: path, shell: true, directoriesOnly: true)
      default: return nil
      }
    }
    for (regex, shell, directoriesOnly) in patterns {
      guard let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
        let prefix = Range(match.range(at: 1), in: line),
        let path = Range(match.range(at: 2), in: line) else { continue }
      return Context(prefix: String(line[prefix]), path: String(line[path]), shell: shell, directoriesOnly: directoriesOnly)
    }
    return nil
  }
}
