import MaiACP
import Foundation
import MaiStandardTools
import MaiUI
import SwiftUI
import UIKit
import XCTest

@testable import PocketMai

@MainActor
final class WorkspaceFileBrowserTests: XCTestCase {
  func testFilesShowsOnlyVisibleCodeInConversationOrderWithinEachReply() async {
    let messages = [
      ChatMessage(role: .user, text: "original", displayText: "```\nexample\n```"),
      ChatMessage(role: .tool, text: "```\nlog\n```"),
      ChatMessage(role: .assistant, text: """
        <think>
        ```swift
        hidden
        ```
        </think>
        Use `foo`:
        ```swift
          foo()
        ```
        ```
        ```
        ```sh
        echo café
        ```
        """),
    ]
    let blocks = await ConversationCodeBlock.collect(from: messages) { ($0.role.rawValue, $0.presentationText) }
    XCTAssertEqual(blocks.map(\.language), ["swift", "sh", ""])
    XCTAssertEqual(blocks.map(\.code), ["  foo()", "echo café", "example"])
  }

  func testPhoneWidthWorkspaceShowsItsFileFilterInsideThePanel() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousWindow = scene.keyWindow
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-layout-\(UUID())")
    let folder = storage.appendingPathComponent("Project")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("Some text".utf8).write(to: folder.appendingPathComponent("Notes.md"))
    defer { try? FileManager.default.removeItem(at: storage) }
    let store = AppStore(persistence: PersistenceStore(localBaseURL: storage), monitorNetwork: false)
    let width: CGFloat = 340
    let panel = ChatWorkspacePanel(
      store: store, storeObservation: AppStoreViewObservation(scope: .chat),
      hosts: HostNavigationStore(remotes: await RemoteAgentStore(file: storage.appendingPathComponent("hosts.json"))),
      locationOverride: .local(.custom(rootURL: folder, displayName: "Project")),
      page: .constant(.files), isVisible: true, onClose: {}, onInsertPath: { _ in }, onInsertText: { _ in },
      onBrowseWorktree: { _ in })
    let host = UIHostingController(rootView: panel.frame(width: width))
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: width, height: 780)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      previousWindow?.makeKeyAndVisible()
    }

    func filter(in view: UIView) -> UITextField? {
      if let field = view as? UITextField { return field }
      return view.subviews.lazy.compactMap { filter(in: $0) }.first
    }

    let deadline = ContinuousClock.now + .seconds(5)
    while filter(in: host.view) == nil, ContinuousClock.now < deadline {
      host.view.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(20))
    }
    let field = try XCTUnwrap(filter(in: host.view))
    let frame = field.convert(field.bounds, to: host.view)
    XCTAssertGreaterThan(frame.width, width / 2)
    XCTAssertLessThanOrEqual(frame.maxX, host.view.bounds.maxX)

    let screenshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
      window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
    }
    let attachment = XCTAttachment(image: screenshot)
    attachment.name = "iOS workspace files"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func testTextPreviewAndEditingSaveCompleteContentsToOriginalPath() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "browser-edit-\(UUID())")
    let folder = root.appendingPathComponent("nested")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = folder.appendingPathComponent("notes.md")
    let original = "# Notes\n" + String(repeating: "Hello 🌍\n", count: 70_000) + "End of file\n"
    try Data(original.utf8).write(to: url)
    let browser = WorkspaceFileBrowser(
      location: .local(.custom(rootURL: root, displayName: "Test")))
    defer { browser.close() }
    browser.browse(folder.path)
    await browser.operation?.value
    browser.open(try XCTUnwrap(browser.entries.first))
    await browser.operation?.value
    let file = try XCTUnwrap(browser.preview)
    XCTAssertFalse(file.isPartial)
    XCTAssertEqual(BrowserFile.textContent(try Data(contentsOf: file.url)), original)

    // Saving targets the opened file even if the directory listing changes.
    browser.browse(root.path)
    await browser.operation?.value
    let edited = original + "\n## Edited\nMore text ✓\n"
    try await browser.update(file, text: edited)
    XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), edited)
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: root.appendingPathComponent("notes.md").path))
    XCTAssertFalse(browser.isBusy)
    XCTAssertNil(browser.status)
    try await browser.update(file, text: "")
    XCTAssertEqual(try Data(contentsOf: url), Data())
  }

  func testChangedFileIsPreservedUntilReopenedAndClosedPreviewCannotBeSaved() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "browser-retry-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("notes.txt")
    try Data("Original".utf8).write(to: url)
    let browser = WorkspaceFileBrowser(
      location: .local(.custom(rootURL: root, displayName: "Test")))
    defer { browser.close() }
    browser.browse()
    await browser.operation?.value
    browser.open(try XCTUnwrap(browser.entries.first))
    await browser.operation?.value
    let file = try XCTUnwrap(browser.preview)
    try Data("Changed on the host".utf8).write(to: url)
    do {
      try await browser.update(file, text: "Draft")
      XCTFail("Saving a stale preview must fail")
    } catch {
      XCTAssertNotNil(browser.preview)
      XCTAssertFalse(browser.isBusy)
      XCTAssertNil(browser.status)
      XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Changed on the host")
    }
    browser.clearPreview()
    browser.open(try XCTUnwrap(browser.entries.first))
    await browser.operation?.value
    let current = try XCTUnwrap(browser.preview)
    try await browser.update(current, text: "Retry ✓")
    XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Retry ✓")
    browser.clearPreview()
    do {
      try await browser.update(current, text: "Stale")
      XCTFail("A closed preview must not be saved")
    } catch {
      XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Retry ✓")
    }
  }

  func testConditionalUploadDoesNotReplaceAFileChangedMidTransfer() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("browser-race-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("tool.sh")
    try Data("Original".utf8).write(to: file)
    let files = MaiWorkspaceFiles(configuration: .init(rootURL: root))
    let chunk = try await files.request(.init(.read, path: file.path, limit: 1)).chunk
    let version = try XCTUnwrap(chunk?.version)
    let response = try await files.request(
      .init(.uploadBegin, path: file.path, overwrite: true, version: version))
    let transfer = try XCTUnwrap(response.transferID)
    let draft = Data("My changes".utf8)
    _ = try await files.request(.init(.uploadChunk, transferID: transfer, data: draft))
    try Data("Agent wrote this".utf8).write(to: file)
    do {
      _ = try await files.request(.init(.uploadFinish, offset: draft.count, transferID: transfer))
      XCTFail("The in-flight upload must fail after the file changes")
    } catch {
      XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Agent wrote this")
    }
    await files.close()
  }

  func testDiffLocatesBothVersionsOfAQuotedFilenameAndItsLines() throws {
    let patch = #"""
      diff --git "a/nested/space\011tab.swift" "b/nested/space\011tab.swift"
      --- "a/nested/space\011tab.swift"
      +++ "b/nested/space\011tab.swift"
      @@ -1,2 +1,3 @@
       let same = 0
      -let old = 1
      +let new = 2
      +let extra = 3
      \ No newline at end of file
      """# + "\n"
    let snapshot = try WorkspaceChanges.parse(Data(("/project\n\0" + patch).utf8))
    let file = try XCTUnwrap(snapshot.files.first)
    XCTAssertEqual(snapshot.patch, patch)
    XCTAssertEqual(file.oldPath, "nested/space\ttab.swift")
    XCTAssertEqual(file.newPath, file.oldPath)
    XCTAssertEqual(file.lines.compactMap(\.oldNumber), [1, 2])
    XCTAssertEqual(file.lines.compactMap(\.newNumber), [1, 2, 3])
    XCTAssertEqual(file.lines.compactMap(\.code), ["let same = 0", "let old = 1", "let new = 2", "let extra = 3"])
  }

  func testCombinedDiffKeepsConflictMarkersAndResultLineNumbers() throws {
    let patch = """
      diff --cc conflict.txt
      --- a/conflict.txt
      +++ b/conflict.txt
      @@@ -1,3 -1,3 +1,7 @@@
        one
      ++<<<<<<< HEAD
       +ours
      ++=======
      + theirs
      ++>>>>>>> other
        three
      """
    let snapshot = try WorkspaceChanges.parse(Data(("/project\n\0" + patch).utf8))
    let file = try XCTUnwrap(snapshot.files.first)
    XCTAssertEqual(file.path, "conflict.txt")
    XCTAssertEqual(file.lines.compactMap(\.newNumber), Array(1...7))
    XCTAssertEqual(file.lines.compactMap(\.oldNumber), [1, 2, 3])
    XCTAssertEqual(file.lines.first(where: { $0.newNumber == 2 })?.code, "<<<<<<< HEAD")
  }

  func testDiffFileActionsFindHiddenEntriesAndOperateOnTheCurrentPath() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("file-actions-\(UUID())")
    let folder = root.appendingPathComponent("nested")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent(".tracked")
    let destination = folder.appendingPathComponent(".tracked")
    try Data("source".utf8).write(to: source)
    let browser = WorkspaceFileBrowser(
      location: .local(.custom(rootURL: root, displayName: "Test")))
    defer { browser.close() }
    browser.browse()
    await browser.operation?.value
    XCTAssertFalse(browser.entries.contains { $0.name == ".tracked" })

    browser.locate(source.path) { browser.cutEntry = $0 }
    await browser.operation?.value
    let entry = try XCTUnwrap(browser.cutEntry)
    browser.move(entry, to: try XCTUnwrap(browser.entries.first { $0.isDirectory }).path)
    await browser.operation?.value
    XCTAssertNil(browser.error)
    XCTAssertNil(browser.cutEntry)
    XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    XCTAssertEqual(try Data(contentsOf: destination), Data("source".utf8))

    browser.remove(try XCTUnwrap(browser.entries.first { $0.isDirectory }))
    await browser.operation?.value
    XCTAssertNil(browser.error)
    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
  }

  func testPreviewTextRejectsBinaryData() {
    XCTAssertEqual(BrowserFile.textContent(Data()), "")
    XCTAssertEqual(BrowserFile.textContent(Data("# Hello ✓\n".utf8)), "# Hello ✓\n")
    XCTAssertNil(BrowserFile.textContent(Data([65, 0, 66])))
    XCTAssertNil(BrowserFile.textContent(Data([0xff, 0xfe])))
    let partial = Data("Hello 🌍".utf8).dropLast()
    XCTAssertNil(BrowserFile.textContent(partial))
    XCTAssertEqual(BrowserFile.textContent(partial, isPartial: true), "Hello ")
    XCTAssertNil(BrowserFile.textContent(Data([0xff, 65, 66, 67]), isPartial: true))
  }

  func testFileBrowserKeepsCutSelectionUntilPasteSucceeds() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("browser-cut-\(UUID())")
    let occupied = root.appendingPathComponent("Occupied")
    let target = root.appendingPathComponent("Target")
    try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("move this".utf8).write(to: root.appendingPathComponent("Notes.md"))
    try Data("keep this".utf8).write(to: occupied.appendingPathComponent("Notes.md"))
    let browser = WorkspaceFileBrowser(location: .local(.custom(rootURL: root, displayName: "Project")))
    defer { browser.close() }

    browser.browse()
    await browser.operation?.value
    let entry = try XCTUnwrap(browser.entries.first { $0.name == "Notes.md" })
    browser.cutEntry = entry
    browser.move(entry, to: occupied.path)
    await browser.operation?.value
    XCTAssertNotNil(browser.error)
    XCTAssertEqual(browser.cutEntry, entry)
    XCTAssertEqual(try String(contentsOf: occupied.appendingPathComponent("Notes.md"), encoding: .utf8), "keep this")

    browser.move(entry, to: target.path)
    await browser.operation?.value
    XCTAssertNil(browser.error)
    XCTAssertNil(browser.cutEntry)
    XCTAssertFalse(browser.entries.contains { $0.name == "Notes.md" })
    XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Notes.md"), encoding: .utf8), "move this")
  }

  func testLocalBrowsingUploadPreviewAndDownloadPreserveBinaryContents() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("browser-ui-\(UUID())")
    let root = base.appendingPathComponent("workspace")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    let source = base.appendingPathComponent("binary.dat")
    let bytes = Data((0..<WorkspaceFileRequest.chunkSize + 31).map { UInt8($0 % 256) })
    try bytes.write(to: source)
    let browser = WorkspaceFileBrowser(
      location: .local(.custom(rootURL: root, displayName: "Test")))
    defer { browser.close() }
    browser.browse()
    await browser.operation?.value
    XCTAssertNil(browser.error)
    XCTAssertFalse(browser.canGoUp)
    browser.createDirectory("new folder")
    await browser.operation?.value
    let folder = try XCTUnwrap(browser.entries.first)
    XCTAssertTrue(folder.isDirectory)
    browser.open(folder)
    await browser.operation?.value
    XCTAssertTrue(browser.canGoUp)
    browser.upload([source])
    await browser.operation?.value
    XCTAssertNil(browser.error)
    let file = try XCTUnwrap(browser.entries.first)
    XCTAssertEqual(file.name, "binary.dat")
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file.path)), bytes)
    browser.open(file)
    await browser.operation?.value
    let preview = try XCTUnwrap(browser.preview)
    XCTAssertFalse(preview.isPartial)
    XCTAssertEqual(try Data(contentsOf: preview.url), bytes)
    browser.clearPreview()
    let previewPath = preview.url.path
    let removed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
      !FileManager.default.fileExists(atPath: previewPath)
    }, object: nil)
    await fulfillment(of: [removed], timeout: 10)
    browser.save(file)
    await browser.operation?.value
    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(browser.download).url), bytes)
    browser.clearDownload()
    try Data([42]).write(to: source)
    browser.upload([source])
    await browser.operation?.value
    XCTAssertNotNil(browser.error)
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file.path)), bytes)
    browser.upload([source], overwrite: true)
    await browser.operation?.value
    XCTAssertNil(browser.error)
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file.path)), Data([42]))
    browser.goUp()
    await browser.operation?.value
    XCTAssertEqual(browser.path, root.resolvingSymlinksInPath().path)
    browser.browse(base.path)
    await browser.operation?.value
    XCTAssertNotNil(browser.error)
    XCTAssertEqual(browser.path, root.resolvingSymlinksInPath().path)
  }

  func testGrowingFileStillUsesBoundedPreviewAndRemoteOfflineMakesNoConnection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "browser-large-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("large.bin")
    try Data([0]).write(to: url)
    let browser = WorkspaceFileBrowser(
      location: .local(.custom(rootURL: root, displayName: "Test")))
    defer { browser.close() }
    browser.browse()
    await browser.operation?.value
    let entry = try XCTUnwrap(browser.entries.first)
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: UInt64(WorkspaceFileBrowser.previewLimit + 1))
    try handle.close()
    browser.open(entry)
    await browser.operation?.value
    let preview = try XCTUnwrap(browser.preview)
    XCTAssertTrue(preview.isPartial)
    XCTAssertEqual(try Data(contentsOf: preview.url).count, 64 * 1024)
    do {
      try await browser.update(preview, text: "Truncated")
      XCTFail("Partial previews must not be saved")
    } catch {
      XCTAssertEqual(
        try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
        WorkspaceFileBrowser.previewLimit + 1)
    }
    let host = RemoteAgentBookmark(
      name: "Offline", url: URL(string: "wss://invalid.example/acp")!, cwd: "/project")
    let remote = WorkspaceFileBrowser(location: .remote(host, cwd: "/project"), isOffline: { true })
    defer { remote.close() }
    remote.browse()
    await remote.operation?.value
    XCTAssertTrue(remote.error?.contains("Airplane Mode") == true)
    XCTAssertTrue(remote.entries.isEmpty)
  }
}
