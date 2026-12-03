import Foundation
import Testing

@testable import MaiStandardTools

private func fileBrowserFixture() throws -> (URL, URL) {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent("pmai-browser-\(UUID())")
  let root = base.appendingPathComponent("project")
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  return (base, root)
}

@Test("Workspace browsing pages through directories, hidden files, and literal filenames")
func workspaceFilesList() async throws {
  let (base, root) = try fileBrowserFixture()
  defer { try? FileManager.default.removeItem(at: base) }
  let files = MaiWorkspaceFiles(configuration: .init(rootURL: root))
  try Data("spaces".utf8).write(to: root.appendingPathComponent(" leading and trailing "))
  try Data().write(to: root.appendingPathComponent(".hidden"))
  _ = try await files.request(.init(.mkdir, path: "folder"))
  let first = try #require(try await files.request(.init(.list, limit: 1)).listing)
  #expect(first.entries.first?.isDirectory == true && first.nextOffset == 1)
  let second = try #require(try await files.request(.init(.list, offset: 1, limit: 1)).listing)
  #expect(second.entries.first?.name == " leading and trailing " && second.nextOffset == nil)
  let hidden = try #require(try await files.request(.init(.list, showHidden: true)).listing)
  #expect(hidden.entries.contains { $0.name == ".hidden" })
  let content = try #require(
    try await files.request(.init(.read, path: " leading and trailing ")).chunk)
  #expect(String(decoding: content.data, as: UTF8.self) == "spaces")
}

@Test("Binary uploads commit only complete sequential chunks and preserve existing files",
  arguments: [false, true])
func workspaceFilesTransfers(useDefaultTemporaryDirectory: Bool) async throws {
  let (base, root) = try fileBrowserFixture()
  defer { try? FileManager.default.removeItem(at: base) }
  let files = MaiWorkspaceFiles(configuration: .init(
    rootURL: root, temporaryDirectoryURL: useDefaultTemporaryDirectory ? nil : base))
  let temporaryDirectory = useDefaultTemporaryDirectory ? FileManager.default.temporaryDirectory : base
  let destination = root.appendingPathComponent("binary.dat")
  let bytes = Data((0..<WorkspaceFileRequest.chunkSize + 17).map { UInt8($0 % 256) })
  let id = try #require(try await files.request(.init(.uploadBegin, path: "binary.dat")).transferID)
  _ = try await files.request(
    .init(.uploadChunk, transferID: id, data: bytes.prefix(WorkspaceFileRequest.chunkSize)))
  #expect(!FileManager.default.fileExists(atPath: destination.path))
  await #expect(throws: WorkspaceFileError.self) {
    _ = try await files.request(.init(.uploadChunk, transferID: id, data: Data([1])))
  }
  _ = try await files.request(
    .init(
      .uploadChunk, offset: WorkspaceFileRequest.chunkSize,
      transferID: id, data: bytes.suffix(17)))
  _ = try await files.request(.init(.uploadFinish, offset: bytes.count, transferID: id))
  #expect(try Data(contentsOf: destination) == bytes)
  let first = try #require(try await files.request(.init(.read, path: "binary.dat")).chunk)
  let last = try #require(
    try await files.request(
      .init(
        .read, path: "binary.dat",
        offset: first.data.count, version: first.version)
    ).chunk)
  #expect(first.data + last.data == bytes)
  await #expect(throws: WorkspaceFileError.self) {
    _ = try await files.request(.init(.uploadBegin, path: "binary.dat"))
  }
  let replace = try #require(
    try await files.request(.init(.uploadBegin, path: "binary.dat", overwrite: true)).transferID)
  _ = try await files.request(.init(.uploadChunk, transferID: replace, data: Data([42])))
  #expect(try Data(contentsOf: destination) == bytes)
  _ = try await files.request(.init(.uploadFinish, offset: 1, transferID: replace))
  #expect(try Data(contentsOf: destination) == Data([42]))
  await #expect(throws: WorkspaceFileError.self) {
    _ = try await files.request(.init(.read, path: "binary.dat", version: first.version))
  }
  let cancel = try #require(
    try await files.request(.init(.uploadBegin, path: "cancelled")).transferID)
  _ = try await files.request(.init(.uploadCancel, transferID: cancel))
  #expect(
    !FileManager.default.fileExists(
      atPath: temporaryDirectory.appendingPathComponent("pmai-upload-\(cancel)").path))
  let empty = try #require(try await files.request(.init(.uploadBegin, path: "empty")).transferID)
  _ = try await files.request(.init(.uploadFinish, transferID: empty))
  #expect(try Data(contentsOf: root.appendingPathComponent("empty")).isEmpty)
  let abandoned = try #require(
    try await files.request(.init(.uploadBegin, path: "abandoned")).transferID)
  await files.close()
  #expect(
    !FileManager.default.fileExists(
      atPath: temporaryDirectory.appendingPathComponent("pmai-upload-\(abandoned)").path))
  #expect(try FileManager.default.contentsOfDirectory(atPath: base.path) == ["project"])
}

@Test("The browser retains Files tool confinement and read-only policy")
func workspaceFilesConfinement() async throws {
  let (base, root) = try fileBrowserFixture()
  defer { try? FileManager.default.removeItem(at: base) }
  let outside = base.appendingPathComponent("private.txt")
  try Data("private".utf8).write(to: outside)
  try FileManager.default.createSymbolicLink(
    at: root.appendingPathComponent("escape"), withDestinationURL: base)
  let policy = MaiFileAccessPolicy(outside: .allow) { _, _ in false }
  let files = MaiWorkspaceFiles(configuration: .init(rootURL: root, pathAccessPolicy: policy))
  for operation in [WorkspaceFileRequest.Operation.read, .uploadBegin, .mkdir] {
    for path in ["../private.txt", "escape/private.txt"] {
      await #expect(throws: (any Error).self) {
        _ = try await files.request(.init(operation, path: path))
      }
    }
  }
  let listing = try #require(try await files.request(.init(.list)).listing)
  #expect(listing.entries.isEmpty)
  let readOnly = MaiWorkspaceFiles(configuration: .init(rootURL: root, writeEnabled: false))
  #expect(try await readOnly.request(.init(.list)).listing?.writeEnabled == false)
  await #expect(throws: WorkspaceFileError.self) {
    _ = try await readOnly.request(.init(.mkdir, path: "new"))
  }
  try Data().write(to: root.appendingPathComponent("small"))
  policy.set(.init(url: root.appendingPathComponent("small"), access: .deny))
  #expect(try await files.request(.init(.list)).listing?.entries.isEmpty == true)
  await #expect(throws: (any Error).self) {
    _ = try await files.request(.init(.read, path: "small"))
  }
  policy.remove(root.appendingPathComponent("small"))
  await #expect(throws: WorkspaceFileError.self) {
    _ = try await files.request(.init(.read, path: "small", limit: -1))
  }
}

@Test("Workspace moves and recursive removal preserve unrelated and protected data")
func workspaceFilesMoveAndRemove() async throws {
  let (base, root) = try fileBrowserFixture()
  defer { try? FileManager.default.removeItem(at: base) }
  let folder = root.appendingPathComponent("source")
  let destination = root.appendingPathComponent("destination")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
  try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
  let file = folder.appendingPathComponent("note.txt")
  try Data("keep me".utf8).write(to: file)
  let policy = MaiFileAccessPolicy(outside: .deny) { _, _ in false }
  let files = MaiWorkspaceFiles(configuration: .init(rootURL: root, pathAccessPolicy: policy))

  policy.set(.init(url: file, access: .deny))
  await #expect(throws: (any Error).self) {
    _ = try await files.request(.init(.remove, path: "source", recursive: true))
  }
  await #expect(throws: (any Error).self) {
    _ = try await files.request(.init(.move, path: "source", destination: "destination/source"))
  }
  policy.remove(file)

  await #expect(throws: WorkspaceFileError.self) {
    _ = try await files.request(.init(.move, path: "source", destination: "destination"))
  }
  await #expect(throws: WorkspaceFileError.self) {
    _ = try await files.request(.init(.remove, path: "source"))
  }
  #expect(try String(contentsOf: file, encoding: .utf8) == "keep me")
  _ = try await files.request(.init(.move, path: "source", destination: "destination/source"))
  #expect(!FileManager.default.fileExists(atPath: folder.path))
  #expect(try String(contentsOf: destination.appendingPathComponent("source/note.txt"), encoding: .utf8) == "keep me")
  _ = try await files.request(.init(.remove, path: "destination/source", recursive: true))
  #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
}
