import Foundation
import Testing
@testable import MaiCLI

@Test("Path completion follows command arguments, shell quoting, and directories")
func replPathCompletion() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  for file in ["prompt.txt", "prompt space.txt", ".hidden", "café.txt"] {
    try "fixture".write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
  }
  let nested = root.appendingPathComponent("nested folder", isDirectory: true)
  try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
  try "nested".write(to: nested.appendingPathComponent("input.txt"), atomically: true, encoding: .utf8)
  func complete(_ line: String) -> [String] { REPLPathCompletion.candidates(for: line, directory: root) }
  #if os(Windows)
  let spaceFile = "\"prompt space.txt\""
  let spaceDirectory = "\"nested folder/\""
  let nestedInput = "\"nested folder/in"
  let nestedFile = "\"nested folder/input.txt\""
  #else
  let spaceFile = "prompt\\ space.txt"
  let spaceDirectory = "nested\\ folder/"
  let nestedInput = "nested\\ folder/in"
  let nestedFile = "nested\\ folder/input.txt"
  #endif

  for prefix in [". ", "/skills import ", "/skills import --user ", "/remote pair ",
    "/remote put host ", "/remote get host \"remote file\" ",
    "/provider add test --api-key-file ", "/msg last > ", "/msg last >> "]
  {
    #expect(complete(prefix + "prom") == [prefix + spaceFile, prefix + "prompt.txt"].sorted())
    #expect(complete(prefix + "\"prompt s") == [prefix + "\"prompt space.txt\""])
    #expect(complete(prefix + "'prompt s") == [prefix + "'prompt space.txt'"])
  }
  for prefix in ["/cat ", "/open ", "/then /cat ", "/export --context md ", "/export word ",
    "/import ", "/attach ", "/attach source ", "/attach markdown ", "/attach copy ",
    "/copy ", "/copy 3 ", "/export markdown ", "/export archive ", "/image ocr ",
    "/vdb index ", "/vdb del ", "/path allow ", "/path deny ", "/path ask ", "/path del ",
    "/set debugfile ", "/set debugfile = "]
  {
    #expect(complete(prefix + "prompt s") == [prefix + "prompt space.txt"])
  }
  for prefix in ["/app run --allow-exec --chat ", "/project del ", "/project info ",
    "/git worktree ", "/fork --reuse "] {
    #expect(complete(prefix + "nes") == [prefix + spaceDirectory])
    #expect(complete(prefix + "prom").isEmpty)
  }
  #expect(complete("/tools set files filesRoot nes") == ["/tools set files filesRoot nested folder/"])
  #expect(complete("/cat nested folder/in") == ["/cat nested folder/input.txt"])
  #if !os(Windows)
  let literal = "draft | final.txt"
  try "fixture".write(to: root.appendingPathComponent(literal), atomically: true, encoding: .utf8)
  let opened = try #require(complete("/open draft").first)
  #expect(opened == "/open " + literal)
  #expect(try REPLRedirectSyntax.parse(opened) == nil)
  #endif
  #expect(complete(". nes") == [". " + spaceDirectory])
  #expect(complete(". " + nestedInput) == [". " + nestedFile])
  #expect(complete(". \"nested folder/in") == [". \"nested folder/input.txt\""])
  #expect(complete("/cd nes") == ["/cd nested folder/"])
  #expect(complete("/cd prom").isEmpty)
  #expect(complete("/project open nes") == ["/project open " + spaceDirectory])
  #expect(complete("/mcp add --cwd nes") == ["/mcp add --cwd " + spaceDirectory])
  #expect(complete("/mcp add --name test --cwd nes") == ["/mcp add --name test --cwd " + spaceDirectory])
  #expect(complete("/then . prom") == ["/then . " + spaceFile, "/then . prompt.txt"].sorted())
  #expect(complete("/remote serve --path nes") == ["/remote serve --path " + spaceDirectory])
  #expect(complete("/remote serve --path /tmp nes") == ["/remote serve --path /tmp " + spaceDirectory])
  #expect(complete("/remote serve --path nes --port 123").isEmpty)
  #expect(complete(". \"\(root.path)/caf") == [". \"\(root.path)/café.txt\""])
  #if os(Windows)
  let nativeRoot = root.withUnsafeFileSystemRepresentation { String(cString: $0!) }
  #expect(complete("/cd \(nativeRoot)\\nes") == ["/cd \(nativeRoot)\\nested folder\\"])
  #expect(complete("/project open \"\(nativeRoot)\\nes")
    == ["/project open \"\(nativeRoot)\\nested folder\\\""])
  #expect(complete("/attach nested folder\\in") == ["/attach nested folder\\input.txt"])
  #expect(complete(". \"nested folder\\in") == [". \"nested folder\\input.txt\""])
  #expect(complete(". 'nested folder\\in") == [". 'nested folder\\input.txt'"])
  #expect(complete("/mcp add --cwd .\\nes") == ["/mcp add --cwd \".\\nested folder\\\""])
  #expect(complete("/remote serve --path \"\(nativeRoot)\\\" .\\nes")
    == ["/remote serve --path \"\(nativeRoot)\\\" \".\\nested folder\\\""])
  #else
  let homeDepth = URL(fileURLWithPath: NSHomeDirectory()).pathComponents.filter { $0 != "/" }.count
  let fromHome = "~/" + String(repeating: "../", count: homeDepth) + root.path.dropFirst() + "/"
  #expect(complete(". \(fromHome)caf") == [". \(fromHome)café.txt"])
  #endif
  #expect(complete(". .h") == [". .hidden"])
  #expect(!complete(". ").contains(". .hidden"))
  for line in ["ordinary prom", "/help prom", "/msg last | prom", ". prompt.txt next", "/image prom", "/copy 3",
    "/remote get host prom", "/remote put host file prom", "/export --context prom"] {
    #expect(complete(line).isEmpty)
  }
}
