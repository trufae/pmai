import Foundation
import MaiCore
import Testing

@testable import MaiChat

private actor PortableTestProvider: ChatProvider {
  nonisolated let descriptor = ProviderDescriptor(id: "openai", displayName: "Test")
  var requests: [ProviderRequest] = []
  var fail = false
  var suspend = false

  init(fail: Bool = false, suspend: Bool = false) {
    self.fail = fail
    self.suspend = suspend
  }

  func availableModels() async throws -> [ModelDescriptor] {
    [ModelDescriptor(id: "fixture-model"), ModelDescriptor(id: "other-model")]
  }

  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws
    -> ProviderResponse
  {
    requests.append(request)
    await emit(.textDelta("Hello "))
    if fail { throw CocoaError(.fileReadUnknown) }
    if suspend { try await Task.sleep(for: .seconds(30)) }
    await emit(.textDelta("world"))
    return ProviderResponse(message: .assistant("Hello world"), stopReason: .stop)
  }
}

private func portableTestDirectory() -> URL {
  FileManager.default.temporaryDirectory.appendingPathComponent("pmai-chat-test-\(UUID())")
}

@Test @MainActor
func portableChatOrganizationKeepsTheOriginalConversation() async throws {
  let directory = portableTestDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = PortableTestProvider()
  let store = try PortableChat(directory: directory, makeProvider: { _ in provider })
  try store.chooseModel("fixture-model")
  await store.send("Original prompt")
  let original = store.chat
  try store.newChat()
  let openID = store.chat.id
  try store.renameChat(original.id, to: "  Named conversation  ")
  try store.setChatPinned(original.id, pinned: true)
  try store.setChatArchived(original.id, archived: true)
  #expect(store.chat.id == openID)
  #expect(store.chats.first { $0.id == original.id }?.displayTitle == "Named conversation")

  let reopened = try PortableChat(directory: directory)
  try reopened.openChat(original.id)
  #expect(reopened.chat.displayTitle == "Named conversation")
  #expect(reopened.chat.isPinned)
  #expect(reopened.chat.isArchived)
  #expect(reopened.chat.messages == original.messages)
  #expect(reopened.chat.sessionID == original.sessionID)
  try reopened.setChatArchived(original.id, archived: false)
  #expect(try PortableChat(directory: directory).chats.first { $0.id == original.id }?.isArchived == false)
}

@Test @MainActor
func portableSettingsAndPromptRoundTrip() throws {
  let directory = portableTestDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = try PortableChat(directory: directory)
  store.baseURL = "http://10.0.2.2:8080/v1"
  store.apiKey = "secret"
  store.model = "local-model"
  try store.saveProvider()
  let prompt = try store.savePrompt(
    name: "Translator", text: "Translate to Catalan.\nKeep code intact.")
  let reloaded = try PortableChat(directory: directory)
  #expect(reloaded.baseURL == store.baseURL)
  #expect(reloaded.apiKey == "secret")
  #expect(reloaded.model == "local-model")
  #expect(reloaded.selectedPrompt == prompt)
  let attributes = try FileManager.default.attributesOfItem(
    atPath: directory.appendingPathComponent("settings.json").path)
  #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

@Test @MainActor
func portableModelDiscoveryAndStreamingHistory() async throws {
  let directory = portableTestDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = PortableTestProvider()
  let store = try PortableChat(directory: directory, makeProvider: { _ in provider })
  await store.refreshModels()
  #expect(store.models.map(\.id) == ["fixture-model", "other-model"])
  try store.chooseModel("fixture-model")
  try store.setReasoning(effort: "high", budget: "3012")
  let prompt = try store.savePrompt(name: "Brief", text: "Answer briefly.")
  await store.send("Hello")
  #expect(store.errorMessage == nil)
  #expect(!store.isGenerating)
  #expect(store.messages.map(\.text) == ["Hello", "Hello world"])
  let requests = await provider.requests
  #expect(requests.count == 1)
  #expect(requests[0].model == "fixture-model")
  #expect(requests[0].options.reasoningEffort == "high")
  #expect(requests[0].options.thinkingBudget == 3012)
  #expect(requests[0].messages.first?.role == .system)
  #expect(requests[0].messages.first?.text == prompt.text)
  #expect(requests[0].tools.isEmpty)
  #expect(requests[0].toolChoice == .none)
  #expect(requests[0].sessionID == store.chat.sessionID)
  let reloaded = try PortableChat(directory: directory)
  #expect(reloaded.chat.id == store.chat.id)
  #expect(reloaded.chat.messages == store.chat.messages)
  #expect(reloaded.chat.primaryAgent == store.chat.primaryAgent)
  #expect(reloaded.chat.sessionID == store.chat.sessionID)
  #expect(reloaded.chats.count == 1)
  try store.newChat()
  #expect(store.messages.isEmpty)
  #expect(store.chats.count == 1)
  try store.openChat(reloaded.chat.id)
  #expect(store.messages.map(\.text) == ["Hello", "Hello world"])
}

@Test @MainActor
func failedProviderEditsRetainTheSelectedEndpoint() throws {
  let directory = portableTestDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = try PortableChat(directory: directory)
  try store.saveProvider(id: "original", name: "Original", baseURL: "http://10.0.2.2:8080/v1", apiKey: "fixture", model: "local-model")
  #expect(throws: PortableChatError.self) {
    try store.saveProvider(id: "invalid", name: "Invalid", baseURL: "http://", apiKey: "invalid", model: "other-model")
  }
  let reopened = try PortableChat(directory: directory)
  #expect(store.selectedProviderID == "original")
  #expect(store.baseURL == reopened.baseURL && reopened.baseURL == "http://10.0.2.2:8080/v1")
  #expect(store.apiKey == reopened.apiKey && reopened.apiKey == "fixture")
  #expect(store.model == reopened.model && reopened.model == "local-model")

  let settings = directory.appendingPathComponent("settings.json")
  try FileManager.default.removeItem(at: settings)
  try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: false)
  #expect(throws: (any Error).self) { try store.chooseModel("other-model") }
  #expect(store.model == "local-model")
}

@Test @MainActor
func providerEditsDoNotCarryHeadersBetweenEndpoints() throws {
  let directory = portableTestDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  var settings = PortableChatConfiguration()
  settings.provider.headers = ["X-API-Key": "fixture"]
  try MaiJSONCoding.default.makeEncoder().encode(settings).write(to: directory.appendingPathComponent("settings.json"))
  let store = try PortableChat(directory: directory)
  try store.saveProvider(baseURL: "https://api.openai.com/v1/", apiKey: "", model: "")
  #expect(store.providers.first?.headers == ["X-API-Key": "fixture"])
  try store.saveProvider(baseURL: "http://10.0.2.2:8080/v1", apiKey: "", model: "")
  #expect(try PortableChat(directory: directory).providers.first?.headers.isEmpty == true)
}

private struct CheckpointReplyProvider: ChatProvider {
  let descriptor = ProviderDescriptor(id: "openai", displayName: "Checkpoint fixture")
  let partialWritten: @Sendable () -> Void
  let release: AsyncStream<Void>

  func availableModels() async throws -> [ModelDescriptor] { [] }

  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws
    -> ProviderResponse
  {
    await emit(.textDelta("First part"))
    partialWritten()
    for await _ in release { break }
    return ProviderResponse(message: .assistant("First part and the rest"), stopReason: .stop)
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor
func portableReplyCheckpointRecoversAnInterruptedTurn(incognito: Bool) async throws {
  let directory = portableTestDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let (partials, partialSignal) = AsyncStream<Void>.makeStream()
  let (release, providerGate) = AsyncStream<Void>.makeStream()
  defer {
    partialSignal.finish()
    providerGate.finish()
  }
  let provider = CheckpointReplyProvider(partialWritten: { partialSignal.yield(()) }, release: release)
  let store = try PortableChat(directory: directory, makeProvider: { _ in provider })
  try store.chooseModel("fixture-model")
  if incognito { try store.newChat(incognito: true) }

  let task = Task { await store.send("Keep my answer") }
  var events = partials.makeAsyncIterator()
  _ = try #require(await events.next())
  #expect(store.streamedText == "First part")
  #expect(store.messages.last?.role == .user)

  let checkpointURL = directory.appendingPathComponent("reply-checkpoint.json")
  if incognito {
    #expect(!FileManager.default.fileExists(atPath: checkpointURL.path))
    #expect(try PortableChat(directory: directory).chats.isEmpty)
  } else {
    let savedCheckpoint = try Data(contentsOf: checkpointURL)
    let reopened = try PortableChat(directory: directory)
    #expect(reopened.chat.id == store.chat.id)
    #expect(reopened.messages.map(\.text) == ["Keep my answer", "First part"])
    #expect(reopened.messages.last?.isPartialReply == true)
    #expect(try PortableChat(directory: directory).messages == reopened.messages)

    providerGate.finish()
    await task.value
    // A restart between saving the final answer and removing the checkpoint must keep one reply.
    try savedCheckpoint.write(to: checkpointURL, options: .atomic)
    let completed = try PortableChat(directory: directory)
    #expect(completed.messages.map(\.text) == ["Keep my answer", "First part and the rest"])
    #expect(completed.messages.last?.isPartialReply == false)
  }
  providerGate.finish()
  await task.value
}

@Test @MainActor
func portableIncognitoKeepsTurnsOutOfHistoryAndTheHostRuntime() async throws {
  let directory = portableTestDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = PortableTestProvider()
  let store = try PortableChat(directory: directory, makeProvider: { _ in provider }, runTurn: { request, _, _ in
    request.messages + [.assistant("Host runtime")]
  })
  try store.chooseModel("fixture-model")
  try store.savePrompt(name: "Saved prompt", text: "Saved instructions")
  await store.send("Saved conversation")
  let savedID = store.chat.id
  let settingsURL = directory.appendingPathComponent("settings.json")
  let settings = try Data(contentsOf: settingsURL)
  store.draft = "Existing draft"

  try store.newChat(incognito: true)
  let privateID = store.chat.id
  await store.send("Private question")
  await store.send("Private follow-up")
  #expect(store.messages.map(\.text) == ["Private question", "Hello world", "Private follow-up", "Hello world"])
  let requests = await provider.requests
  #expect(requests.count == 2)
  #expect(requests.allSatisfy { $0.tools.isEmpty && $0.toolChoice == .none })
  #expect(requests.last?.messages.map(\.text).suffix(3) == ["Private question", "Hello world", "Private follow-up"])
  #expect(requests.first?.messages.first?.text == IncognitoChat.instructions)
  #expect(store.chats.map(\.id) == [savedID])
  #expect(try Data(contentsOf: settingsURL) == settings)
  #expect(try PortableChat(directory: directory).chat.id == savedID)

  try store.closeIncognitoChat()
  #expect(!store.isIncognito)
  #expect(store.draft == "Existing draft")
  try store.openChat(privateID)
  #expect(store.chat.id == savedID)
}

@Test @MainActor
func portableInvalidSetupDoesNotAppendMessages() async throws {
  let directory = portableTestDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = try PortableChat(directory: directory)
  store.baseURL = "file:///tmp/model"
  store.model = "model"
  await store.send("Hello")
  #expect(store.messages.isEmpty)
  #expect(store.errorMessage == PortableChatError.invalidURL.errorDescription)
  store.baseURL = "https://api.example.com/v1"
  store.model = ""
  await store.send("Hello")
  #expect(store.messages.isEmpty)
  #expect(store.errorMessage == PortableChatError.missingModel.errorDescription)
}

@Test @MainActor
func portableFailurePreservesPartialReply() async throws {
  let directory = portableTestDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = PortableTestProvider(fail: true)
  let store = try PortableChat(directory: directory, makeProvider: { _ in provider })
  store.model = "model"
  await store.send("Hello")
  #expect(store.errorMessage != nil)
  #expect(!store.isGenerating)
  #expect(store.messages.map(\.text) == ["Hello", "Hello "])
  #expect(try PortableChat(directory: directory).messages == store.messages)
}

@Test @MainActor
func portableStopAndConcurrentSendGuard() async throws {
  let directory = portableTestDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = PortableTestProvider(suspend: true)
  let store = try PortableChat(directory: directory, makeProvider: { _ in provider })
  store.model = "model"
  store.draft = "Hello"
  store.sendDraft()
  while store.streamedText.isEmpty { await Task.yield() }
  #expect(store.isGenerating)
  #expect(throws: PortableChatError.self) { try store.newChat() }
  await store.send("A second send")
  #expect(await provider.requests.count == 1)
  store.stop()
  while store.isGenerating { await Task.yield() }
  #expect(store.status == "Stopped")
  #expect(store.errorMessage == nil)
  #expect(store.messages.map(\.text) == ["Hello", "Hello "])
}

@Test @MainActor
func portableResumeRetainsOriginalInstructions() async throws {
  let directory = portableTestDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = PortableTestProvider()
  let store = try PortableChat(directory: directory, makeProvider: { _ in provider })
  store.model = "model"
  let prompt = try store.savePrompt(name: "Custom", text: "Original instructions")
  await store.send("Hello")
  let originalChatID = store.chat.id
  try store.savePrompt(id: prompt.id, name: "Custom", text: "Changed instructions")
  try store.newChat()
  try store.openChat(originalChatID)
  #expect(store.selectedPrompt?.text == "Original instructions")
  await store.send("Again")
  #expect(await provider.requests.last?.messages.first?.text == "Original instructions")
}

@Test @MainActor
func portableCorruptSettingsAreNotOverwritten() throws {
  let directory = portableTestDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  let url = directory.appendingPathComponent("settings.json")
  let invalid = Data("not json".utf8)
  try invalid.write(to: url)
  #expect(throws: DecodingError.self) { try PortableChat(directory: directory) }
  #expect(try Data(contentsOf: url) == invalid)
}
