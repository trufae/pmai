import Foundation
import MaiCore
import XCTest
@testable import MaiDocuments

final class WebXDCStoreTests: XCTestCase {
  @MainActor
  func testChatEditsCanBeRestoredAndExportedFromApps() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = WebXDCStore(rootURL: root.appendingPathComponent("apps"))
    let tools = WebXDCAuthoringTools.makeTools(store: store)
    let create = try XCTUnwrap(tools.first { $0.definition.name == "webxdc_create" })
    let write = try XCTUnwrap(tools.first { $0.definition.name == "webxdc_write" })
    let context = ToolExecutionContext(run: .init(runID: UUID(), parentRunID: nil, agentID: "builder", depth: 0), modelTurn: 1)
    _ = try await create.call(arguments: .object(["name": .string("Demo"), "index_html": .string("Original")]),
      context: context)
    let app = try XCTUnwrap(store.listApps().first)
    _ = try await write.call(arguments: .object([
      "app": .string(app.id.uuidString), "path": .string("index.html"), "content": .string("Edited"),
    ]), context: context)
    let edited = try XCTUnwrap(store.app(id: app.id))
    XCTAssertEqual(try store.readFile(edited, path: "index.html"), Data("Edited".utf8))

    let restored = try store.rollback(edited, to: app.currentRevision)
    let archive = root.appendingPathComponent("demo.xdc")
    try store.exportXDC(restored, to: archive)
    let other = WebXDCStore(rootURL: root.appendingPathComponent("imported"))
    let imported = try other.importXDC(from: archive, fallbackName: "Demo").app
    XCTAssertEqual(try other.readFile(imported, path: "index.html"), Data("Original".utf8))
    XCTAssertEqual(try store.readFile(restored, path: "index.html", revision: edited.currentRevision), Data("Edited".utf8))
  }

  // New apps must appear first, even after an older app is edited.
  func testListsNewestAddedAppsFirst() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = WebXDCStore(rootURL: root)
    var older = try store.createApp(name: "Older", description: "")
    var newest = try store.createApp(name: "Newest", description: "")
    var middle = try store.createApp(name: "Middle", description: "")
    older.createdAt = Date(timeIntervalSince1970: 1_000)
    newest.createdAt = Date(timeIntervalSince1970: 3_000)
    middle.createdAt = Date(timeIntervalSince1970: 2_000)
    for app in [older, newest, middle] { try store.save(app) }
    try store.writeFile(older, path: "index.html", data: Data("Updated".utf8))
    XCTAssertEqual(store.listApps().map(\.id), [newest.id, middle.id, older.id])
  }

  // Importing the same app again must retain its ID, saved updates and browser storage.
  func testImportSurvivesSourceRemovalAndPreservesExistingAppData() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = WebXDCStore(rootURL: root.appendingPathComponent("apps"))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let archive = root.appendingPathComponent("game.xdc")
    let entries = [(path: "index.html", data: Data("Hello".utf8)),
      (path: "manifest.toml", data: Data("name = \"Game\"".utf8))]
    try ZipArchiveWriter.write(entries: entries, to: archive)
    let first = try store.importXDC(from: archive, fallbackName: "game")
    let saved = store.appURL(first.app.id).appendingPathComponent("updates.json")
    try Data("saved move".utf8).write(to: saved)
    try ZipArchiveWriter.write(entries: entries.reversed(), to: archive)
    let again = try store.importXDC(from: archive, fallbackName: "renamed")
    try FileManager.default.removeItem(at: archive)
    XCTAssertTrue(again.alreadyImported)
    XCTAssertEqual(again.app.id, first.app.id)
    XCTAssertEqual(store.listApps().map(\.name), ["Game"])
    XCTAssertEqual(try store.readFile(again.app, path: "index.html"), Data("Hello".utf8))
    XCTAssertEqual(try Data(contentsOf: saved), Data("saved move".utf8))

    XCTAssertThrowsError(try store.writeFile(again.app, path: " index.html ", data: Data(), overwrite: false))
    XCTAssertEqual(store.app(id: again.app.id)?.revisions.count, 1)
    let edited = try store.writeFile(again.app, path: "style.css", data: Data(), overwrite: false)
    try store.deleteOtherRevisions(edited, keeping: edited.currentRevision)
    let kept = try XCTUnwrap(store.app(id: edited.id))
    XCTAssertEqual(kept.origin, .imported)
    XCTAssertEqual(kept.currentRevisionInfo?.note, "add style.css")
    XCTAssertEqual(try store.readFile(kept, path: "index.html"), Data("Hello".utf8))
  }

  func testFailedPruneKeepsBothRevisions() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = WebXDCStore(rootURL: root)
    let app = try store.createApp(name: "Demo", description: "", indexHTML: "Original")
    let edited = try store.writeFile(app, path: "index.html", data: Data("Edited".utf8))
    // Force the metadata write to fail even when tests run as root.
    let metadata = store.appURL(app.id).appendingPathComponent("app.json")
    try FileManager.default.removeItem(at: metadata)
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
    XCTAssertThrowsError(try store.deleteOtherRevisions(edited, keeping: edited.currentRevision))
    XCTAssertEqual(try store.readFile(app, path: "index.html"), Data("Original".utf8))
    XCTAssertEqual(try store.readFile(edited, path: "index.html"), Data("Edited".utf8))
  }

  func testInvalidArchiveDoesNotInstallAndPathsCannotEscapeApp() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = WebXDCStore(rootURL: root)
    try store.ensureRoot()
    let archive = root.appendingPathComponent("invalid.xdc")
    try ZipArchiveWriter.write(entries: [("manifest.toml", Data())], to: archive)
    XCTAssertThrowsError(try store.importXDC(from: archive, fallbackName: "Invalid"))
    XCTAssertTrue(store.listApps().isEmpty)
    for path in ["../outside", "/etc/passwd", "a/../../outside", "a\\outside"] {
      XCTAssertThrowsError(try store.validatedRelativePath(path))
    }
  }
}
