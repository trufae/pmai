import Foundation
@testable import MaiCore
import Testing

@testable import MaiStandardTools

private actor PathConfirmations {
  var urls: [URL] = []
  var approve = true

  func decide(_ url: URL) -> Bool {
    urls.append(url)
    return approve
  }
  func reject() { approve = false }
}

private struct PathFixture {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent("mai-policy-\(UUID())")
  var root: URL { base.appendingPathComponent("workspace") }
  var secret: URL { root.appendingPathComponent("private") }
  var external: URL { base.appendingPathComponent("external") }

  init() throws {
    for url in [root, secret, external] {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    for url in [
      root.appendingPathComponent("public.txt"), secret.appendingPathComponent("secret.txt"),
      external.appendingPathComponent("outside.txt"),
    ] {
      try Data("sensitive needle".utf8).write(to: url)
    }
  }

  func tool(_ operation: MaiFileWorkspaceTool.Operation, policy: MaiFileAccessPolicy)
    -> MaiFileWorkspaceTool
  {
    .init(operation: operation, configuration: .init(rootURL: root, pathAccessPolicy: policy))
  }

  func cleanup() { try? FileManager.default.removeItem(at: base) }
}

private func policyCall(_ tool: MaiFileWorkspaceTool, _ args: [String: JSONValue]) async throws
  -> ToolOutput
{
  try await tool.call(
    arguments: .object(args),
    context: .init(
      run: .init(runID: UUID(), parentRunID: nil, agentID: "test", depth: 0), modelTurn: 0))
}

private var nativeAbsolutePathStyles: [Bool] {
  #if os(Windows)
  [false, true]
  #else
  [false]
  #endif
}

private func nativeAbsolutePath(_ url: URL, forwardSlashes: Bool) -> String {
  let native = url.withUnsafeFileSystemRepresentation { String(cString: $0!) }
  return forwardSlashes ? native.replacingOccurrences(of: "\\", with: "/") : native
}

@Test("Native absolute Files paths write, read and rename the requested file",
  arguments: nativeAbsolutePathStyles)
func filePathPolicyNativeAbsoluteOperations(forwardSlashes: Bool) async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let policy = MaiFileAccessPolicy { _, _ in false }
  let source = fixture.root.appendingPathComponent("native ü.txt")
  let destination = fixture.root.appendingPathComponent("renamed ü.txt")
  func path(_ url: URL) -> JSONValue {
    .string(nativeAbsolutePath(url, forwardSlashes: forwardSlashes))
  }
  let written = try await policyCall(fixture.tool(.write, policy: policy), [
    "path": path(source), "content": .string("native contents"),
  ])
  #expect(!written.isError)
  #expect(try String(contentsOf: source, encoding: .utf8) == "native contents")
  let read = try await policyCall(fixture.tool(.read, policy: policy), ["path": path(source)])
  #expect(fileReadBody(read) == "native contents")
  let renamed = try await policyCall(fixture.tool(.rename, policy: policy), [
    "path": path(source), "new_path": path(destination),
  ])
  #expect(!renamed.isError)
  #expect(!FileManager.default.fileExists(atPath: source.path))
  #expect(try String(contentsOf: destination, encoding: .utf8) == "native contents")

  let tree = fixture.root.appendingPathComponent("native tree ü")
  let movedTree = fixture.root.appendingPathComponent("moved tree ü")
  let hidden = tree.appendingPathComponent(".secret")
  try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
  try Data("protected".utf8).write(to: hidden)
  policy.set(.init(url: hidden, access: .allow, descendants: false))
  policy.set(.init(url: movedTree.appendingPathComponent(".secret"), access: .deny, descendants: false))
  let denied = try await policyCall(fixture.tool(.rename, policy: policy), [
    "path": path(tree), "new_path": path(movedTree),
  ])
  #expect(denied.isError)
  #expect(try String(contentsOf: hidden, encoding: .utf8) == "protected")
  #expect(!FileManager.default.fileExists(atPath: movedTree.path))
}

@Test("CLI scratch defaults permit /tmp writes and aliases while preserving rules and resolved boundaries")
func filePathPolicyTemporaryDefaults() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let scratch = URL(fileURLWithPath: "/tmp").appendingPathComponent("pmai-policy-\(UUID())")
  defer { try? FileManager.default.removeItem(at: scratch) }
  let confirmations = PathConfirmations()
  let policy = MaiFileAccessPolicy(
    outside: .deny, hidden: .ask,
    defaultAllowedURLs: ConfiguredFileAccess.defaultAllowedPaths.map { URL(fileURLWithPath: $0) }
  ) { url, _ in await confirmations.decide(url) }
  let file = scratch.appendingPathComponent("gen.py")
  let written = try await policyCall(fixture.tool(.write, policy: policy), [
    "path": .string(file.path), "content": .string("print('scratch')"),
  ])
  #expect(!written.isError)
  #expect(try String(contentsOf: file, encoding: .utf8) == "print('scratch')")
  let resolved = file.resolvingSymlinksInPath()
  #expect(!(try await policyCall(fixture.tool(.read, policy: policy), ["path": .string(resolved.path)])).isError)
  #expect(await confirmations.urls.isEmpty)
  #expect(policy.access(to: scratch.appendingPathComponent(".env"), insideWorkspace: false) == .ask)
  policy.setSensitive(.deny)
  #expect(policy.access(to: scratch.appendingPathComponent("server.key"), insideWorkspace: false) == .deny)
  #expect(policy.access(to: URL(fileURLWithPath: "/tmp-other/gen.py"), insideWorkspace: false) == .deny)
  #expect(policy.access(to: URL(fileURLWithPath: "/tmp/../etc/gen.py"), insideWorkspace: false) == .deny)
  let alias = scratch.appendingPathComponent("escape")
  try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: URL(fileURLWithPath: "/etc"))
  #expect(policy.access(to: alias.appendingPathComponent("hosts"), insideWorkspace: false) == .deny)
  #expect((try await policyCall(fixture.tool(.write, policy: policy), [
    "path": .string(alias.appendingPathComponent("pmai-policy-\(UUID()).py").path),
    "content": .string("print('escape')"),
  ])).isError)
  policy.set(.init(url: scratch, access: .ask))
  #expect(!(try await policyCall(fixture.tool(.read, policy: policy), ["path": .string(file.path)])).isError)
  #expect(await confirmations.urls.count == 1)
  policy.set(.init(url: scratch, access: .deny))
  #expect((try await policyCall(fixture.tool(.read, policy: policy), ["path": .string(file.path)])).isError)
  #expect(await confirmations.urls.count == 1)
}

@Test("Path denials apply to existing tool instances, symlink aliases, and searches")
func filePathPolicyDenials() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let policy = MaiFileAccessPolicy { _, _ in
    Issue.record("A deny must never prompt")
    return true
  }
  let read = fixture.tool(.read, policy: policy)
  #expect(!(try await policyCall(read, ["path": .string("private/secret.txt")])).isError)
  policy.set(.init(url: fixture.secret, access: .deny))
  policy.set(.init(url: fixture.secret.appendingPathComponent("secret.txt"), access: .allow))
  #expect((try await policyCall(read, ["path": .string("private/secret.txt")])).isError)
  try FileManager.default.createSymbolicLink(
    at: fixture.root.appendingPathComponent("alias"), withDestinationURL: fixture.secret)
  #expect((try await policyCall(read, ["path": .string("alias/secret.txt")])).isError)
  for operation in [MaiFileWorkspaceTool.Operation.list, .find, .grep] {
    let output = try await policyCall(
      fixture.tool(operation, policy: policy), ["query": .string("*")])
    #expect(!output.isError)
    #expect(!output.text.contains("private"))
    #expect(!output.text.contains("alias"))
  }
  let grep = try await policyCall(fixture.tool(.grep, policy: policy), ["query": .string("needle")])
  #expect(grep.text.contains("public.txt"))
  #expect(!grep.text.contains("secret.txt"))
  policy.remove(fixture.secret)
  #expect(!(try await policyCall(read, ["path": .string("private/secret.txt")])).isError)
}

@Test("Hidden path defaults prompt for new dotfiles, directories, and symlink aliases")
func filePathPolicyHiddenDefaults() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let confirmations = PathConfirmations()
  let policy = MaiFileAccessPolicy(hidden: .ask) { url, _ in await confirmations.decide(url) }
  let read = fixture.tool(.read, policy: policy)
  let hidden = fixture.root.appendingPathComponent(".env")
  try Data("hidden secret".utf8).write(to: hidden)
  let directory = fixture.root.appendingPathComponent("private/.credentials")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  try Data("nested secret".utf8).write(to: directory.appendingPathComponent("key"))
  try FileManager.default.createSymbolicLink(
    at: fixture.root.appendingPathComponent("visible-alias"), withDestinationURL: hidden)
  try FileManager.default.createSymbolicLink(
    at: fixture.root.appendingPathComponent(".hidden-alias"),
    withDestinationURL: fixture.root.appendingPathComponent("public.txt"))
  for path in [".env", ".env", "private/.credentials/key", "visible-alias", ".hidden-alias"] {
    #expect(!(try await policyCall(read, ["path": .string(path)])).isError)
  }
  #expect(await confirmations.urls.count == 5)
  #expect(!(try await policyCall(
    fixture.tool(.write, policy: policy),
    ["path": .string(".new-secret"), "content": .string("new secret")])).isError)
  #expect(await confirmations.urls.count == 6)
  policy.set(.init(url: hidden, access: .ask, descendants: false))
  #expect(!(try await policyCall(
    fixture.tool(.find, policy: policy), ["query": .string("*")])).isError)
  #expect(await confirmations.urls.count == 6)
  await confirmations.reject()
  let rejected = try await policyCall(read, ["path": .string(".env")])
  #expect(rejected.isError)
  #expect(!rejected.text.contains("hidden secret"))
  policy.set(.init(url: hidden, access: .allow, descendants: false))
  #expect(!(try await policyCall(read, ["path": .string(".env")])).isError)
  policy.remove(hidden)
  policy.setHidden(.deny)
  #expect((try await policyCall(read, ["path": .string(".env")])).isError)
}

@Test("Workspace .tmp files need no hidden approval, while secrets, escapes, and rules still apply")
func filePathPolicyScratchDirectory() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let confirmations = PathConfirmations()
  let policy = MaiFileAccessPolicy(hidden: .ask) { url, _ in await confirmations.decide(url) }
  let path = fixture.root.appendingPathComponent(".tmp/gen_open_md.py")
  let written = try await policyCall(fixture.tool(.write, policy: policy), [
    "path": .string(path.path), "content": .string("print('scratch')"),
  ])
  #expect(!written.isError)
  #expect(await confirmations.urls.isEmpty)
  #expect(policy.access(to: path, insideWorkspace: true) == .allow)
  #expect(policy.access(to: path, insideWorkspace: false) == .deny)
  let secret = path.deletingLastPathComponent().appendingPathComponent(".env")
  #expect(policy.access(to: secret, insideWorkspace: true) == .ask)
  let hiddenParent = fixture.root.appendingPathComponent(".private/.tmp/script.py")
  #expect(policy.access(to: hiddenParent, insideWorkspace: true) == .ask)
  let alias = fixture.root.appendingPathComponent(".tmp/outside")
  try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.external)
  #expect(
    policy.access(to: alias.appendingPathComponent("outside.txt"), insideWorkspace: false) == .deny)
  policy.set(.init(url: path.deletingLastPathComponent(), access: .ask))
  #expect(policy.access(to: path, insideWorkspace: true) == .ask)
  policy.set(.init(url: path.deletingLastPathComponent(), access: .deny))
  #expect(policy.access(to: path, insideWorkspace: true) == .deny)
}

@Test("Directory mutations authorize hidden descendants, including through visible symlinks")
func filePathPolicyHiddenTreeMutations() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let confirmations = PathConfirmations()
  let policy = MaiFileAccessPolicy(hidden: .ask) { url, _ in await confirmations.decide(url) }
  let hidden = fixture.secret.appendingPathComponent(".key")
  try Data("hidden secret".utf8).write(to: hidden)
  try FileManager.default.createSymbolicLink(
    at: fixture.root.appendingPathComponent("alias"), withDestinationURL: fixture.secret)
  await confirmations.reject()
  for (operation, path) in [(MaiFileWorkspaceTool.Operation.delete, "private"),
    (.rename, "private"), (.rename, "alias")] {
    let result = try await policyCall(
      fixture.tool(operation, policy: policy),
      ["path": .string(path), "new_path": .string("moved"), "recursive": .bool(true)])
    #expect(result.isError)
    #expect(FileManager.default.fileExists(atPath: hidden.path))
  }
  #expect(await confirmations.urls.count == 3)
  policy.set(.init(url: hidden, access: .deny, descendants: false))
  #expect((try await policyCall(
    fixture.tool(.rename, policy: policy),
    ["path": .string("alias"), "new_path": .string("moved")])).isError)
  #expect(await confirmations.urls.count == 3)
  policy.remove(hidden)
  policy.setHidden(.deny)
  #expect((try await policyCall(
    fixture.tool(.delete, policy: policy),
    ["path": .string("private"), "recursive": .bool(true)])).isError)
  #expect(await confirmations.urls.count == 3)
  policy.set(.init(url: hidden, access: .allow, descendants: false))
  #expect((try await policyCall(
    fixture.tool(.rename, policy: policy),
    ["path": .string("private"), "new_path": .string("moved")])).isError)
  policy.setHidden(.allow)
  policy.setSensitive(.allow)
  #expect(!(try await policyCall(
    fixture.tool(.rename, policy: policy),
    ["path": .string("private"), "new_path": .string("moved")])).isError)
  #expect(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("moved/.key").path))
}

@Test("Directory removal and rename cannot bypass protected descendants or destinations")
func filePathPolicyTreeMutations() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let policy = MaiFileAccessPolicy { _, _ in
    Issue.record("A deny must never prompt")
    return true
  }
  let file = fixture.secret.appendingPathComponent("secret.txt")
  policy.set(.init(url: file, access: .deny, descendants: false))
  for operation in [MaiFileWorkspaceTool.Operation.delete, .rename] {
    let result = try await policyCall(
      fixture.tool(operation, policy: policy),
      [
        "path": .string("private"), "new_path": .string("moved"), "recursive": .bool(true),
      ])
    #expect(result.isError)
    #expect(FileManager.default.fileExists(atPath: file.path))
  }
  let rename = try await policyCall(
    fixture.tool(.rename, policy: policy),
    [
      "path": .string("public.txt"), "new_path": .string("private/secret.txt"),
    ])
  #expect(rename.isError)
  let write = try await policyCall(
    fixture.tool(.write, policy: policy),
    [
      "path": .string("private/secret.txt"), "content": .string("changed"),
      "mode": .string("overwrite"),
    ])
  #expect(write.isError)
  #expect(try String(contentsOf: file, encoding: .utf8) == "sensitive needle")
}

@Test("Ask rules prompt on every call, including allowed roots and searches")
func filePathPolicyAsksEveryTime() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let confirmations = PathConfirmations()
  let policy = MaiFileAccessPolicy { url, _ in await confirmations.decide(url) }
  policy.set(.init(url: fixture.secret, access: .ask))
  let read = fixture.tool(.read, policy: policy)
  for _ in 0..<2 {
    #expect(!(try await policyCall(read, ["path": .string("private/secret.txt")])).isError)
  }
  #expect(await confirmations.urls.count == 2)
  #expect(
    !(try await policyCall(fixture.tool(.grep, policy: policy), ["query": .string("needle")]))
      .isError)
  #expect(await confirmations.urls.count == 3)
  await confirmations.reject()
  let rejected = try await policyCall(read, ["path": .string("private/secret.txt")])
  #expect(rejected.isError)
  #expect(!rejected.text.contains("sensitive needle"))
}

@Test("Outside ask grants apply to one operation; allow and revoke keep file boundaries",
  arguments: nativeAbsolutePathStyles)
func filePathPolicyOutsideScope(forwardSlashes: Bool) async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let confirmations = PathConfirmations()
  let policy = MaiFileAccessPolicy(outside: .ask) { url, _ in await confirmations.decide(url) }
  let read = fixture.tool(.read, policy: policy)
  let file = fixture.external.appendingPathComponent("outside.txt")
  let path = nativeAbsolutePath(file, forwardSlashes: forwardSlashes)
  for _ in 0..<2 {
    let output = try await policyCall(read, ["path": .string(path)])
    #expect(fileReadBody(output) == "sensitive needle")
  }
  #expect(await confirmations.urls == Array(repeating: file.standardizedFileURL.resolvingSymlinksInPath(), count: 2))
  policy.setOutside(.deny)
  #expect((try await policyCall(read, ["path": .string(path)])).isError)
  policy.set(.init(url: file, access: .allow, descendants: false))
  #expect(fileReadBody(try await policyCall(read, ["path": .string(path)])) == "sensitive needle")
  #expect(
    (try await policyCall(
      fixture.tool(.list, policy: policy), ["path": .string(nativeAbsolutePath(fixture.external, forwardSlashes: forwardSlashes))])).isError)
  policy.remove(file)
  #expect((try await policyCall(read, ["path": .string(path)])).isError)
  #expect(await confirmations.urls.count == 2)
}

@Test("External symlink targets require their own authorization and sibling prefixes do not match")
func filePathPolicySymlinkScope() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let confirmations = PathConfirmations()
  let policy = MaiFileAccessPolicy { url, _ in await confirmations.decide(url) }
  let file = fixture.external.appendingPathComponent("outside.txt")
  try FileManager.default.createSymbolicLink(
    at: fixture.root.appendingPathComponent("link.txt"), withDestinationURL: file)
  #expect(
    !(try await policyCall(fixture.tool(.read, policy: policy), ["path": .string("link.txt")]))
      .isError)
  #expect(await confirmations.urls == [file.standardizedFileURL.resolvingSymlinksInPath()])
  try FileManager.default.createSymbolicLink(
    at: fixture.root.appendingPathComponent("linked"), withDestinationURL: fixture.external)
  let listed = try await policyCall(fixture.tool(.list, policy: policy), ["path": .string("linked")])
  #expect(!listed.isError)
  #expect(listed.text.contains("linked/outside.txt"))
  await confirmations.reject()
  #expect((try await policyCall(fixture.tool(.read, policy: policy), ["path": .string("link.txt")])).isError)
  #expect((try await policyCall(fixture.tool(.read, policy: policy), ["path": .string(file.path)])).isError)
  #expect(await confirmations.urls.count == 3)
  policy.setOutside(.deny)
  policy.set(.init(url: fixture.external, access: .allow))
  let sibling = fixture.base.appendingPathComponent("external-other.txt")
  try Data("not allowed".utf8).write(to: sibling)
  #expect(
    (try await policyCall(fixture.tool(.read, policy: policy), ["path": .string(sibling.path)]))
      .isError)
}

@Test("Allowed workspace links support listings and edits without granting direct outside access or bypassing rules")
func filePathPolicyAllowedSymlinks() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let policy = MaiFileAccessPolicy(hidden: .deny, symlinks: .allow) { _, _ in
    Issue.record("Allowed links and denied targets must not prompt")
    return false
  }
  let link = fixture.root.appendingPathComponent("linked")
  try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.external)
  let listed = try await policyCall(fixture.tool(.list, policy: policy), ["path": .string("linked")])
  #expect(!listed.isError)
  #expect(listed.text.contains("linked/outside.txt"))
  let written = try await policyCall(fixture.tool(.write, policy: policy), [
    "path": .string("linked/new.txt"), "content": .string("through link"),
  ])
  #expect(!written.isError)
  #expect(try String(contentsOf: fixture.external.appendingPathComponent("new.txt"), encoding: .utf8) == "through link")
  let nested = try await policyCall(fixture.tool(.write, policy: policy), [
    "path": .string("linked/nested/new.txt"), "content": .string("nested through link"),
  ])
  #expect(!nested.isError)
  #expect(try String(contentsOf: fixture.external.appendingPathComponent("nested/new.txt"), encoding: .utf8) == "nested through link")
  #expect((try await policyCall(fixture.tool(.read, policy: policy), [
    "path": .string(fixture.external.appendingPathComponent("new.txt").path),
  ])).isError)
  let read = fixture.tool(.read, policy: policy)
  policy.set(.init(url: fixture.external.appendingPathComponent("outside.txt"), access: .deny))
  #expect((try await policyCall(read, ["path": .string("linked/outside.txt")])).isError)
  try Data("hidden".utf8).write(to: fixture.external.appendingPathComponent(".hidden"))
  #expect((try await policyCall(read, ["path": .string("linked/.hidden")])).isError)
  policy.setSensitive(.deny)
  try Data("secret".utf8).write(to: fixture.external.appendingPathComponent("key.pem"))
  #expect((try await policyCall(read, ["path": .string("linked/key.pem")])).isError)
  try FileManager.default.createSymbolicLink(
    at: fixture.secret.appendingPathComponent("escape"), withDestinationURL: fixture.external)
  policy.set(.init(url: fixture.secret, access: .deny))
  #expect((try await policyCall(read, ["path": .string("private/escape/new.txt")])).isError)
  policy.setSymlinks(.deny)
  #expect((try await policyCall(read, ["path": .string("linked/new.txt")])).isError)
  policy.setSymlinks(.allow)
  policy.remove(fixture.external.appendingPathComponent("outside.txt"))
  policy.setHidden(.allow)
  policy.setSensitive(.allow)
  let deleted = try await policyCall(fixture.tool(.delete, policy: policy), ["path": .string("linked")])
  #expect(!deleted.isError)
  #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == nil)
  #expect(FileManager.default.fileExists(atPath: fixture.external.appendingPathComponent("new.txt").path))
}

@Test("VDB respects revoked source paths and protected index files")
func filePathPolicyVectorDatabase() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let policy = MaiFileAccessPolicy { _, _ in
    Issue.record("A deny must never prompt")
    return true
  }
  let tool = MaiVectorDatabaseTool(
    configuration: .init(rootURL: fixture.root, pathAccessPolicy: policy))
  let context = ToolExecutionContext(
    run: .init(runID: UUID(), parentRunID: nil, agentID: "test", depth: 0), modelTurn: 0)
  #expect(
    !(try await tool.call(arguments: .object(["action": .string("index")]), context: context))
      .isError)
  policy.set(.init(url: fixture.secret, access: .deny))
  let queried = try await tool.call(
    arguments: .object(["query": .string("needle")]), context: context)
  #expect(!queried.text.contains("private/secret.txt"))
  policy.set(.init(url: fixture.root.appendingPathComponent(".pmai"), access: .deny))
  #expect(
    (try await tool.call(arguments: .object(["action": .string("status")]), context: context))
      .isError)
}

@Test("Exact new-file grants cannot create unapproved parent directories")
func filePathPolicyNewFiles() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let policy = MaiFileAccessPolicy { _, _ in
    Issue.record("Explicit grants do not prompt")
    return false
  }
  let file = fixture.external.appendingPathComponent("new.txt")
  policy.set(.init(url: file, access: .allow, descendants: false))
  let write = fixture.tool(.write, policy: policy)
  #expect(
    !(try await policyCall(write, ["path": .string(file.path), "content": .string("new")])).isError)
  let nested = fixture.external.appendingPathComponent("unapproved/new.txt")
  policy.set(.init(url: nested, access: .allow, descendants: false))
  #expect(
    (try await policyCall(write, ["path": .string(nested.path), "content": .string("new")])).isError
  )
  #expect(!FileManager.default.fileExists(atPath: nested.deletingLastPathComponent().path))
}

@Test("Policy changes invalidate outstanding one-operation confirmations")
func filePathPolicyChangesDuringConfirmation() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let policy = MaiFileAccessPolicy(outside: .ask) { _, _ in true }
  let configuration = MaiFileWorkspaceConfiguration(rootURL: fixture.root, pathAccessPolicy: policy)
  let authorized = try await configuration.authorizing(
    paths: [fixture.external.path], operation: "test")
  let file = fixture.external.appendingPathComponent("outside.txt")
  #expect(authorized.permits(file))
  policy.set(.init(url: file, access: .ask, descendants: false))
  #expect(!authorized.permits(file))
}

@Test("Rebuilding standard tools retains host Files restrictions")
func filePathPolicyFactoryConfiguration() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let policy = MaiFileAccessPolicy { _, _ in false }
  policy.set(.init(url: fixture.secret, access: .deny))
  let factory = MaiStandardToolFactory(configureFiles: { files in
    var files = files
    files.pathAccessPolicy = policy
    return files
  })
  let tools = try await factory.makeTools(context: .init(
    id: "test", options: ["filesRoot": .string(fixture.root.path)]))
  let read = try #require(tools.compactMap { $0 as? MaiFileWorkspaceTool }.first { $0.operation == .read })
  #expect(read.configuration.pathAccessPolicy === policy)
  #expect((try await policyCall(read, ["path": .string("private/secret.txt")])).isError)
  let vector = try #require(tools.compactMap { $0 as? MaiVectorDatabaseTool }.first)
  #expect(vector.configuration.pathAccessPolicy === policy)
}

@Test("Key, credential and encrypted files prompt inside the workspace and through aliases")
func sensitiveFileDefaults() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let confirmations = PathConfirmations()
  await confirmations.reject()
  let policy = MaiFileAccessPolicy { url, _ in await confirmations.decide(url) }
  let read = fixture.tool(.read, policy: policy)
  for name in ["server.pem", "server.KEY", "id_ed25519", "vault.kdbx", "backup.gpg", "credentials"] {
    let url = fixture.root.appendingPathComponent(name)
    try Data("PRIVATE MATERIAL".utf8).write(to: url)
    let output = try await policyCall(read, ["path": .string(name)])
    #expect(output.isError)
    #expect(!output.text.contains("PRIVATE MATERIAL"))
  }
  try FileManager.default.createSymbolicLink(
    at: fixture.root.appendingPathComponent("alias.txt"),
    withDestinationURL: fixture.root.appendingPathComponent("server.pem"))
  #expect((try await policyCall(read, ["path": .string("alias.txt")])).isError)
  #expect(await confirmations.urls.count == 7)
  let grep = try await policyCall(fixture.tool(.grep, policy: policy), ["query": .string("PRIVATE")])
  #expect(!grep.text.contains("PRIVATE MATERIAL"))
  #expect(await confirmations.urls.count == 7)
  policy.set(.init(url: fixture.root.appendingPathComponent("server.pem"), access: .allow, descendants: false))
  #expect(!(try await policyCall(read, ["path": .string("server.pem")])).isError)
}

@Test("Approving a directory search does not approve secret files within it")
func sensitiveFileDirectoryApproval() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  try Data("PRIVATE MATERIAL".utf8).write(to: fixture.root.appendingPathComponent("key.pem"))
  let confirmations = PathConfirmations()
  let policy = MaiFileAccessPolicy { url, _ in await confirmations.decide(url) }
  policy.setOutside(.ask)
  // An ask for the workspace models approving /etc for a single recursive search.
  policy.set(.init(url: fixture.root, access: .ask))
  let grep = try await policyCall(fixture.tool(.grep, policy: policy), ["query": .string("PRIVATE")])
  #expect(!grep.text.contains("PRIVATE MATERIAL"))
  #expect(await confirmations.urls == [fixture.root])
  #expect(!(try await policyCall(fixture.tool(.read, policy: policy), ["path": .string("key.pem")])).isError)
  #expect(await confirmations.urls.count == 2)
}

@Test("File access logs record scans without matches, successful reads and writes, and child tasks")
func conversationFileAccessLog() async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let log = FileAccessLog()
  let policy = MaiFileAccessPolicy { _, _ in false }
  try Data("PRIVATE MATERIAL".utf8).write(to: fixture.root.appendingPathComponent("secret.pem"))
  try await FileAccessLog.$current.withValue(log) {
    _ = try await policyCall(fixture.tool(.read, policy: policy), ["path": .string("missing.txt")])
    _ = try await policyCall(fixture.tool(.read, policy: policy), ["path": .string("secret.pem")])
    _ = try await policyCall(fixture.tool(.grep, policy: policy), ["query": .string("no-such-match")])
    _ = try await Task {
      try await policyCall(fixture.tool(.write, policy: policy), ["path": .string("child.txt"), "content": .string("child")])
    }.value
    _ = try await policyCall(fixture.tool(.read, policy: policy), ["path": .string("public.txt")])
  }
  #expect(log.snapshot() == ["child.txt", "private/secret.txt", "public.txt"].map {
    fixture.root.appendingPathComponent($0).resolvingSymlinksInPath().path
  }.sorted())
}

@Test("Indexed file reads stop serving content after a change or access revocation", arguments: [false, true])
func indexedFileRecall(revoke: Bool) async throws {
  let fixture = try PathFixture()
  defer { fixture.cleanup() }
  let policy = MaiFileAccessPolicy { _, _ in false }
  let path = fixture.root.appendingPathComponent("public.txt")
  try Data((String(repeating: "padding\n", count: 160) + "needle 29").utf8).write(to: path)
  let scope = IndexedSourceScope(store: IndexedSources(), owner: "chat", byteBudget: 1024)
  let output = try await IndexedSourceScope.$current.withValue(scope) {
    try await policyCall(fixture.tool(.read, policy: policy), ["path": .string("public.txt")])
  }
  let id = try #require(output.structuredContent?.objectValue?["indexed_source"])
  #expect(!output.text.contains("needle 29"))
  let message = AgentMessage(role: .tool, content: [.toolResult(ToolResult(
    callID: "read", content: output.content, structuredContent: output.structuredContent))])
  let args: [String: JSONValue] = ["source_id": id, "queries": .array([.string("needle")])]
  let found = try await scope.recall(args, in: [message])
  #expect(found.text.contains("needle 29"))
  if revoke {
    policy.set(.init(url: path, access: .deny))
  } else {
    try Data("changed".utf8).write(to: path)
  }
  let stale = try await scope.recall(args, in: [message])
  #expect(stale.isError)
  #expect(!stale.text.contains("needle 29"))
}
