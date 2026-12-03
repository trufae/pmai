import Foundation
import MaiCore
import XCTest

@testable import PocketMai

@MainActor
final class ChatCommandTests: XCTestCase {
  private var store: AppStore!
  private var root: URL!
  private var persistence: PersistenceStore!

  override func setUp() async throws {
    try await super.setUp()
    root = FileManager.default.temporaryDirectory.appendingPathComponent("commands-\(UUID())")
    persistence = PersistenceStore(localBaseURL: root)
    store = AppStore(persistence: persistence, monitorNetwork: false)
    let deadline = Date().addingTimeInterval(5)
    while !store.hasLoadedPersistedSettings {
      guard Date() < deadline else { throw URLError(.timedOut) }
      try await Task.sleep(for: .milliseconds(20))
    }
    await store.loadStoredConversationsForSearch()
    store.newConversation()
  }

  override func tearDown() async throws {
    store = nil
    try? FileManager.default.removeItem(at: root)
    try await super.tearDown()
  }

  func testVersionDoesNotStartOrQueueAModelTurn() async throws {
    let conversation = try XCTUnwrap(store.currentConversation)
    for busy in [false, true] {
      store.respondingConversationIDs = busy ? [conversation.id] : []
      store.showingVersion = false
      let accepted = await store.send(prompt: " /version\n")
      XCTAssertTrue(accepted)
      XCTAssertTrue(store.showingVersion)
      XCTAssertEqual(store.currentConversation?.messages, conversation.messages)
      XCTAssertEqual(store.isResponding, busy)
      XCTAssertTrue(store.queuedUserMessages(in: conversation.id).isEmpty)
    }
    store.showingVersion = false
    XCTAssertTrue(store.enqueueUserMessage(prompt: "/version", in: conversation.id))
    XCTAssertTrue(store.showingVersion)
    XCTAssertTrue(store.queuedUserMessages(in: conversation.id).isEmpty)
    XCTAssertEqual(store.currentConversation?.messages, conversation.messages)
  }

  func testDollarPromptsKeepCommandNamesAvailable() async throws {
    let prompt = SystemPrompt(name: "version", text: "Custom instructions")
    store.settings.systemPrompts = [prompt]
    let accepted = await store.send(prompt: "$version")
    XCTAssertTrue(accepted)
    XCTAssertEqual(store.currentConversation?.systemPromptID, prompt.id)
    XCTAssertFalse(store.showingVersion)
    XCTAssertTrue(store.currentConversation?.messages.isEmpty == true)
  }

  func testForkSavesTheTranscriptAndSettingsWhileTheSourceIsResponding() async throws {
    store.updateCurrentConversation {
      $0.title = "Original"
      $0.modelID = "original-model"
      $0.isPinned = true
      $0.messages = [
        ChatMessage(role: .user, text: "Read this", attachments: [
          .textFile(filename: "note.txt", text: "Context")
        ]),
        ChatMessage(role: .assistant, text: "I read it.", isPinned: true),
      ]
    }
    let source = try XCTUnwrap(store.currentConversation)
    store.respondingConversationIDs = [source.id]
    let accepted = await store.send(prompt: " /fork\n")
    XCTAssertTrue(accepted)
    let fork = try XCTUnwrap(store.currentConversation)
    XCTAssertNotEqual(fork.id, source.id)
    XCTAssertNotEqual(fork.sessionID, source.sessionID)
    XCTAssertEqual(fork.title, "Original (fork)")
    XCTAssertEqual(fork.modelID, source.modelID)
    XCTAssertFalse(fork.isPinned)
    XCTAssertEqual(fork.messages, source.messages)
    XCTAssertEqual(store.respondingConversationIDs, [source.id])
    XCTAssertTrue(store.queuedUserMessages(in: source.id).isEmpty)

    persistence.flushPendingWrites()
    XCTAssertEqual(persistence.loadConversation(id: source.id)?.messages.map(\.text), source.messages.map(\.text))
    XCTAssertEqual(persistence.loadConversation(id: fork.id)?.messages.map(\.text), source.messages.map(\.text))
  }

  func testForkSendsTheRemainderOnlyInTheCopy() async throws {
    StubChatEndpoint.install()
    defer { StubChatEndpoint.uninstall() }
    StubChatEndpoint.script = { _ in
      (StubChatEndpoint.completion(content: "Follow-up reply"), 0)
    }
    let endpoint = OpenAIEndpoint(
      name: "Stub", baseURL: "https://\(StubChatEndpoint.host)/v1",
      apiKey: "stub", defaultModel: "stub", isEnabled: true)
    store.settings.openAIEndpoints = [endpoint]
    store.updateCurrentConversation {
      $0.provider = .openAICompatible
      $0.endpointID = endpoint.id
      $0.modelID = "stub"
      $0.usesStreaming = false
      $0.toolsEnabled = false
      $0.messages = [ChatMessage(role: .user, text: "Earlier question")]
    }
    let source = try XCTUnwrap(store.currentConversation)
    let accepted = await store.send(prompt: "/fork /version")
    XCTAssertTrue(accepted)
    let forkID = try XCTUnwrap(store.selectedConversationID)
    let deadline = Date().addingTimeInterval(10)
    while store.isResponding(in: forkID), Date() < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertFalse(store.showingVersion)
    XCTAssertEqual(store.conversation(withID: source.id)?.messages, source.messages)
    let fork = try await store.conversationPreview(id: forkID)
    XCTAssertEqual(fork.messages.map(\.text), ["Earlier question", "/version", "Follow-up reply"])
  }
}
