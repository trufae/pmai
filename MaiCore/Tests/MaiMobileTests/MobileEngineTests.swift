import Foundation
import MaiCore
import Testing
@testable import MaiMobile

private actor StreamingProvider: ChatProvider {
  nonisolated let descriptor = ProviderDescriptor(id: "fixture", displayName: "Fixture")
  func availableModels() async throws -> [ModelDescriptor] { [ModelDescriptor(id: "fixture")] }
  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws -> ProviderResponse {
    await emit(.textDelta("Partial reply"))
    try await Task.sleep(for: .seconds(30))
    return ProviderResponse(message: .assistant("Complete reply"), stopReason: .stop)
  }
}

private actor ToolProvider: ChatProvider {
  nonisolated let descriptor = ProviderDescriptor(id: "fixture", displayName: "Fixture", capabilities: [.nativeToolCalling, .streaming])
  func availableModels() async throws -> [ModelDescriptor] { [ModelDescriptor(id: "fixture")] }
  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws -> ProviderResponse {
    if request.messages.contains(where: { !$0.toolResults.isEmpty }) {
      await emit(.textDelta("5"))
      return ProviderResponse(message: .assistant("5"), stopReason: .stop)
    }
    if request.tools.contains(where: { $0.name == "ask_user" }) {
      return ProviderResponse(message: AgentMessage(role: .assistant, content: [
        .toolCall(.init(id: "choice", name: "ask_user", arguments: JSONValue(json: [
          "questions": [["type": "confirm", "question": "Continue?", "recommended": 0]]
        ]))),
      ]), stopReason: .toolCall)
    }
    return ProviderResponse(message: AgentMessage(role: .assistant, content: [
      .toolCall(.init(id: "calculate", name: "calc", arguments: .object(["expression": .string("2 + 3")]))),
    ]), stopReason: .toolCall)
  }
}

private actor CaptureProvider: ChatProvider {
  nonisolated let descriptor = ProviderDescriptor(id: "fixture", displayName: "Fixture")
  var requests: [ProviderRequest] = []
  func availableModels() async throws -> [ModelDescriptor] { [] }
  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws -> ProviderResponse {
    requests.append(request)
    return ProviderResponse(message: .assistant("**Saved answer**"), stopReason: .stop)
  }
}

private struct RateLimitedProvider: ChatProvider {
  let descriptor = ProviderDescriptor(id: "fixture", displayName: "Fixture")
  static let message = "Provider returned HTTP 429: Free usage limit reached."

  struct RateLimit: LocalizedError {
    var errorDescription: String? { RateLimitedProvider.message }
  }

  func availableModels() async throws -> [ModelDescriptor] { [] }

  func complete(_ request: ProviderRequest, emit: @escaping ProviderEventHandler) async throws -> ProviderResponse {
    throw RateLimit()
  }
}

private func command(_ fields: [String: String]) throws -> String {
  String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor
func providerIssuesReachTheMobileConversation(toolsEnabled: Bool) async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let (updates, continuation) = AsyncStream<String>.makeStream()
  defer { continuation.finish() }
  let engine = try MobileEngine(directory: directory, update: { continuation.yield($0) },
    makeProvider: { _ in RateLimitedProvider() })
  try engine.chat.chooseModel("fixture")
  let chatID = engine.chat.chat.id
  if toolsEnabled { engine.execute(try command(["action": "toolsEnabled", "enabled": "true"])) }
  engine.observe()
  engine.execute(try command(["action": "send", "text": "My message"]))

  var stoppedDuringRetry = false
  for await update in updates {
    let snapshot = try state(update)
    if let retry = snapshot["replyRetry"] as? [String: Any], !stoppedDuringRetry {
      #expect(toolsEnabled)
      #expect(retry["error"] as? String == RateLimitedProvider.message)
      #expect(retry["attempt"] as? Int == 1)
      #expect(retry["limit"] as? Int == AgentRetryPolicy.defaultAttempts)
      stoppedDuringRetry = true
      engine.execute(try command(["action": "stop"]))
    }
    if !toolsEnabled, snapshot["replyError"] as? String == RateLimitedProvider.message { break }
    if stoppedDuringRetry, snapshot["isGenerating"] as? Bool == false { break }
  }

  let final = try state(engine.snapshotJSON())
  #expect(final["error"] as? String == "")
  #expect(final["replyRetry"] is NSNull)
  #expect(final["replyError"] as? String == (toolsEnabled ? "" : RateLimitedProvider.message))
  let promptID = try #require(engine.chat.messages.last?.id)
  #expect(final["retryPromptID"] as? String == (toolsEnabled ? "" : promptID))
  #expect(stoppedDuringRetry == toolsEnabled)
  #expect(engine.chat.messages.last?.text == "My message")
  try engine.chat.newChat()
  #expect(try state(engine.snapshotJSON())["replyError"] as? String == "")
  #expect(try state(engine.snapshotJSON())["retryPromptID"] as? String == "")
  try engine.chat.openChat(chatID)
  #expect(try state(engine.snapshotJSON())["replyError"] as? String == (toolsEnabled ? "" : RateLimitedProvider.message))
  if !toolsEnabled {
    await engine.chat.refreshModels()
    let afterDiscovery = try state(engine.snapshotJSON())
    #expect(afterDiscovery["replyError"] as? String == RateLimitedProvider.message)
    #expect(afterDiscovery["retryPromptID"] as? String == promptID)
    engine.execute(try command(["action": "deleteMessage", "id": promptID]))
    #expect(try state(engine.snapshotJSON())["retryPromptID"] as? String == "")
  }
}

// A reopened Android draft may never have had a transcript file.
@Test @MainActor func openDraftRestoresItsConversationID() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let engine = try MobileEngine(directory: directory, update: { _ in })
  engine.execute(try command(["action": "new"]))
  let draftID = engine.chat.chat.id
  let reloaded = try MobileEngine(directory: directory, update: { _ in })
  reloaded.execute(try command(["action": "open", "id": draftID.uuidString, "restoreDraft": "true"]))
  #expect(reloaded.chat.chat.id == draftID)
  #expect(reloaded.chat.messages.isEmpty)
  #expect(reloaded.chat.chats.isEmpty)
}

// A conversation can be moved through a PocketMai file with its attachments.
// Reimporting it must keep the existing transcript and the device's provider.
@Test(.timeLimit(.minutes(1))) @MainActor func portableConversationTransfer() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let source = directory.appendingPathComponent("source")
  let destination = directory.appendingPathComponent("destination")
  let engine = try MobileEngine(directory: source, update: { _ in }, makeProvider: { _ in CaptureProvider() })
  engine.chat.apiKey = "fixture-secret"
  try engine.chat.saveProvider()
  try engine.chat.chooseModel("fixture")
  let attachment = ContentPart.image(.init(source: .data(Data([1, 2, 3])), mimeType: "image/png", name: "photo.png"))
  await engine.chat.send("Move this", attachments: [attachment])
  let id = engine.chat.chat.id
  let token = UUID().uuidString.lowercased()
  let result = try await state(engine.conversationArchiveRequest(command(["action": "export", "token": token])))
  let path = source.appendingPathComponent("conversation-files/exports/\(token)")
    .appendingPathComponent(try #require(result["filename"] as? String))
  let data = try Data(contentsOf: path)
  let portable = try MaiArchive.decode(from: data)
  #expect(portable.settings == nil)
  #expect(!String(decoding: data, as: UTF8.self).contains("fixture-secret"))
  #expect(portable.chats?.first?.messages.contains { $0.content.contains(attachment) } == true)

  let receiver = try MobileEngine(directory: destination, update: { _ in })
  receiver.chat.apiKey = "local-secret"
  try receiver.chat.saveProvider()
  let incoming = destination.appendingPathComponent("conversation-files/incoming/\(token).json")
  try FileManager.default.createDirectory(at: incoming.deletingLastPathComponent(), withIntermediateDirectories: true)
  try data.write(to: incoming)
  let request = try command(["action": "import", "token": token])
  #expect(try await state(receiver.conversationArchiveRequest(request))["imported"] as? Int == 1)
  var changed = portable
  changed.chats?[0].title = "Keep the local copy"
  try changed.encoded().write(to: incoming)
  #expect(try await state(receiver.conversationArchiveRequest(request))["skipped"] as? Int == 1)
  try Data("invalid archive".utf8).write(to: incoming)
  #expect(try await state(receiver.conversationArchiveRequest(request))["error"] as? String != nil)
  let reopened = try MobileEngine(directory: destination, update: { _ in })
  try reopened.chat.openChat(id)
  #expect(reopened.chat.chat.title == engine.chat.chat.title)
  #expect(reopened.chat.messages == engine.chat.messages)
  #expect(reopened.chat.apiKey == "local-secret")
}

// Android only clears the draft after Swift confirms its own message was saved.
@Test(.timeLimit(.minutes(1))) @MainActor func sendReceiptMatchesSavedMessage() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = CaptureProvider()
  let (updates, continuation) = AsyncStream<String>.makeStream()
  defer { continuation.finish() }
  let engine = try MobileEngine(directory: directory, update: { continuation.yield($0) }, makeProvider: { _ in provider })
  try engine.chat.chooseModel("fixture")
  let rejected = UUID().uuidString
  engine.execute(try command(["action": "send", "text": "Other chat", "requestID": rejected,
    "conversationID": UUID().uuidString]))
  let rejection = try #require(state(engine.snapshotJSON())["sendReceipt"] as? [String: Any])
  #expect(rejection["id"] as? String == rejected)
  #expect(rejection["accepted"] as? Bool == false)
  #expect(engine.chat.messages.isEmpty)

  let id = UUID().uuidString
  engine.observe()
  engine.execute(try command(["action": "send", "text": "My message", "requestID": id,
    "conversationID": engine.chat.chat.id.uuidString]))
  var accepted = false
  for await update in updates {
    let snapshot = try state(update)
    if let receipt = snapshot["sendReceipt"] as? [String: Any], receipt["id"] as? String == id {
      accepted = receipt["accepted"] as? Bool == true
      if snapshot["isGenerating"] as? Bool == true {
        #expect(snapshot["activeReplyID"] as? String == id)
      }
      if snapshot["isGenerating"] as? Bool == false { break }
    }
  }
  #expect(accepted)
  let completion = try #require(state(engine.snapshotJSON())["completedReply"] as? [String: String])
  #expect(completion["id"] == id)
  #expect(completion["chatID"] == engine.chat.chat.id.uuidString)
  let reloaded = try MobileEngine(directory: directory, update: { _ in })
  let user = try #require(reloaded.chat.messages.first)
  #expect(user.id == id)
  #expect(user.text == "My message")
  #expect(await provider.requests.count == 1)
}

@Test(.timeLimit(.minutes(1))) @MainActor func incognitoMobileTurnIsMissingFromFoldersAndNotifications() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = CaptureProvider()
  let (updates, continuation) = AsyncStream<String>.makeStream()
  defer { continuation.finish() }
  let engine = try MobileEngine(directory: directory, update: { continuation.yield($0) }, makeProvider: { _ in provider })
  try engine.chat.chooseModel("fixture")
  engine.execute(try command(["action": "saveFolder", "name": "Work"]))
  let organization = try #require(state(engine.snapshotJSON())["organization"] as? [String: Any])
  let folder = try #require((organization["folders"] as? [[String: String]])?.first?["id"])
  engine.execute(try command(["action": "selectFolder", "id": folder]))
  let regularID = engine.chat.chat.id
  let settingsURL = directory.appendingPathComponent("settings.json")
  let foldersURL = directory.appendingPathComponent("folders.json")
  let settings = try Data(contentsOf: settingsURL)
  let folders = try Data(contentsOf: foldersURL)
  engine.observe()
  engine.execute(try command(["action": "newIncognito"]))
  let id = engine.chat.chat.id.uuidString
  let requestID = UUID().uuidString
  engine.execute(try command(["action": "send", "text": "Private message", "requestID": requestID,
    "conversationID": id]))
  for await update in updates {
    let snapshot = try state(update)
    if snapshot["isGenerating"] as? Bool == false,
      (snapshot["messages"] as? [[String: Any]])?.last?["role"] as? String == "assistant"
    {
      #expect(snapshot["incognito"] as? Bool == true)
      #expect(snapshot["completedReply"] is NSNull)
      #expect(snapshot["privateReplyCompletionID"] as? String == requestID)
      #expect((snapshot["chats"] as? [[String: Any]])?.isEmpty == true)
      break
    }
  }
  #expect(engine.chat.messages.map(\.text) == ["Private message", "**Saved answer**"])
  #expect(await provider.requests.first?.tools.isEmpty == true)
  #expect(try Data(contentsOf: settingsURL) == settings)
  #expect(try Data(contentsOf: foldersURL) == folders)
  #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("reply-checkpoint.json").path))
  let reopened = try MobileEngine(directory: directory, update: { _ in })
  #expect(reopened.chat.chats.isEmpty)
  engine.execute(try command(["action": "closeIncognito"]))
  #expect(!engine.chat.isIncognito)
  #expect(engine.chat.privateReplyCompletionID == nil)
  #expect(engine.chat.chat.id == regularID)
}

// Retrying must discard later turns, restarting must also discard earlier
// turns, and both must resend attachments and save the regenerated history.
@Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor
func retryAndRestartPreserveSelectedMessage(restarting: Bool) async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = CaptureProvider()
  let (updates, continuation) = AsyncStream<String>.makeStream()
  defer { continuation.finish() }
  let engine = try MobileEngine(directory: directory, update: { continuation.yield($0) }, makeProvider: { _ in provider })
  try engine.chat.chooseModel("fixture")
  await engine.chat.send("Earlier question")
  let earlier = engine.chat.messages
  let attachment = ContentPart.file(.init(name: "notes.txt", mimeType: "text/plain", text: "Keep these notes"))
  await engine.chat.send("Read this", attachments: [attachment])
  let selected = try #require(engine.chat.messages.last { $0.role == .user })
  await engine.chat.send("Later question")
  let oldAnswer = try #require(engine.chat.messages.last)
  let chatID = engine.chat.chat.id
  engine.observe()
  engine.execute(try command(["action": restarting ? "restartMessage" : "retryMessage", "id": selected.id]))
  for await update in updates {
    let snapshot = try state(update)
    let messages = snapshot["messages"] as? [[String: Any]] ?? []
    if snapshot["isGenerating"] as? Bool == false,
      messages.last?["role"] as? String == "assistant",
      messages.last?["id"] as? String != oldAnswer.id { break }
  }
  #expect(engine.chat.errorMessage == nil)
  let expected = (restarting ? [] : earlier) + [selected]
  let request = try #require(await provider.requests.last)
  #expect(request.messages.filter { $0.role != .system } == expected)
  #expect(engine.chat.messages.dropLast() == expected[...])
  #expect(engine.chat.messages.last?.text == "**Saved answer**")
  let reloaded = try MobileEngine(directory: directory, update: { _ in })
  #expect(reloaded.chat.chat.id == chatID)
  #expect(reloaded.chat.messages == engine.chat.messages)
  #expect(reloaded.chat.chat.displayTitle == (restarting ? "Read this" : "Earlier question"))
}

// Prevent tools running without a user decision and transcripts losing tool
// results when the native engine saves a completed agent turn.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func toolApprovalAndTranscriptPersist(questions: Bool) async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = ToolProvider()
  let (updates, continuation) = AsyncStream<String>.makeStream()
  defer { continuation.finish() }
  let engine = try MobileEngine(directory: directory, update: { continuation.yield($0) }, makeProvider: { _ in provider })
  engine.observe()
  engine.execute(try command(["action": "toolsEnabled", "enabled": "true"]))
  engine.execute(try command(["action": "model", "id": "fixture"]))
  if questions {
    engine.execute(try command(["action": "toolEnabled", "name": "ask_user", "enabled": "true"]))
  }
  engine.execute(try command(["action": "send", "text": "Calculate 2 + 3"]))
  var iterator = updates.makeAsyncIterator()
  var decisionSeen = false
  while let update = await iterator.next() {
    let snapshot = try state(update)
    let agent = snapshot["agent"] as? [String: Any]
    if let approval = (agent?["approvals"] as? [[String: String]])?.first {
      #expect(approval["name"] == "calc")
      #expect(!questions)
      decisionSeen = true
      engine.execute(try command(["action": "toolApproval", "id": try #require(approval["id"]), "choice": "approve"]))
    }
    if let question = agent?["question"] as? [String: Any] {
      #expect(questions)
      decisionSeen = true
      engine.execute(try command(["action": "questionAnswer", "id": try #require(question["id"] as? String),
        "choice": "selected", "text": "2"]))
    }
    if decisionSeen, snapshot["isGenerating"] as? Bool == false { break }
  }
  #expect(decisionSeen)
  let reloaded = try MobileEngine(directory: directory, update: { _ in })
  let messages = try #require(state(reloaded.snapshotJSON())["messages"] as? [[String: Any]])
  #expect(messages.last?["text"] as? String == "5")
  #expect(messages.contains { $0["role"] as? String == "tool" && ($0["text"] as? String)?.contains(questions ? "No" : "5") == true })
}
private func state(_ json: String) throws -> [String: Any] {
  try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
}

#if os(macOS) || os(Linux)
// Opening the first shell must publish its readiness/output to Kotlin, without
// relying on an unrelated chat/settings change to enable the terminal keyboard.
@Test(.timeLimit(.minutes(1))) @MainActor
func newlyOpenedShellPublishesReadinessAndRunsInput() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let (updates, continuation) = AsyncStream<String>.makeStream()
  defer { continuation.finish() }
  let engine = try MobileEngine(directory: directory, update: { continuation.yield($0) })
  engine.observe()
  var iterator = updates.makeAsyncIterator()
  // Finish initial catalog work so it cannot accidentally reveal the new shell.
  while let update = await iterator.next() {
    let agent = try #require(state(update)["agent"] as? [String: Any])
    if agent["loading"] as? Bool == false, let tools = agent["tools"] as? [Any], !tools.isEmpty { break }
  }
  let id = UUID().uuidString
  engine.execute(try command(["action": "shellOpen", "id": id]))
  defer { engine.execute((try? command(["action": "shellClose", "id": id])) ?? "{}") }
  var sent = false
  var output = Data()
  var sequence = -1
  while let update = await iterator.next() {
    let shells = try #require(state(update)["shells"] as? [[String: Any]])
    guard let shell = shells.first(where: { $0["id"] as? String == id }) else { continue }
    #expect((shell["error"] as? String ?? "").isEmpty)
    if shell["interactive"] as? Bool == true, !sent {
      sent = true
      engine.execute(try command(["action": "shellInput", "id": id,
        "data": Data("printf 'LOCAL_%s\\n' working\rexit\r".utf8).base64EncodedString()]))
    }
    if let encoded = shell["data"] as? String, let data = Data(base64Encoded: encoded), !data.isEmpty,
      let serial = shell["sequence"] as? Int, serial != sequence {
      sequence = serial
      output.append(data)
      engine.execute(try command(["action": "shellAck", "id": id, "sequence": String(serial)]))
    }
    if (shell["status"] as? String)?.hasPrefix("Exited") == true { break }
  }
  #expect(sent)
  #expect(String(decoding: output, as: UTF8.self).contains("LOCAL_working"))
}
#endif

@Test @MainActor func multipleProvidersRetainIndependentCredentials() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let engine = try MobileEngine(directory: directory, update: { _ in })
  engine.execute(try command(["action": "provider", "baseURL": "https://one.example/v1", "apiKey": "one-key", "model": "one", "name": "First"]))
  engine.execute(try command(["action": "provider", "id": "second", "name": "Second", "baseURL": "https://two.example/v1", "apiKey": "two-key", "model": "two"]))
  engine.execute(try command(["action": "selectProvider", "id": "openai"]))
  let reloaded = try MobileEngine(directory: directory, update: { _ in })
  #expect(reloaded.chat.providers.count == 2)
  #expect(reloaded.chat.apiKey == "one-key")
  #expect(reloaded.chat.providers.first { $0.id == "second" }?.apiKey == "two-key")
  #expect(reloaded.chat.model == "one")
}

// Folder removal must keep conversations, and message editing must preserve
// attachment content in both the provider request and the saved transcript.
@Test @MainActor func folderAndMessageChangesPreserveAttachments() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = CaptureProvider()
  let engine = try MobileEngine(directory: directory, update: { _ in }, makeProvider: { _ in provider })
  engine.execute(try command(["action": "saveFolder", "name": "Work"]))
  let organization = try #require(state(engine.snapshotJSON())["organization"] as? [String: Any])
  let folder = try #require((organization["folders"] as? [[String: String]])?.first?["id"])
  engine.execute(try command(["action": "selectFolder", "id": folder]))
  engine.execute(try command(["action": "new"]))
  try engine.chat.chooseModel("fixture")
  let attachment = ContentPart.file(.init(name: "notes.md", mimeType: "text/markdown", text: "# Notes\nDetails"))
  await engine.chat.send("Read this", attachments: [attachment])
  #expect(await provider.requests.first?.messages.last?.content.contains(attachment) == true)
  let user = try #require(engine.chat.messages.first)
  let pin = ["action": "pinMessage", "id": user.id, "conversationID": engine.chat.chat.id.uuidString]
  engine.execute(try command(pin.merging(["pinned": "true"]) { _, new in new }))
  engine.execute(try command(["action": "editMessage", "id": user.id, "text": "Read the notes"]))
  let answer = try #require(engine.chat.messages.last)
  engine.execute(try command(["action": "deleteMessage", "id": answer.id]))
  engine.execute(try command(["action": "removeFolder", "id": folder]))
  let reloaded = try MobileEngine(directory: directory, update: { _ in })
  #expect(reloaded.chat.messages.count == 1)
  #expect(reloaded.chat.messages.first?.content.contains(.text("Read the notes")) == true)
  #expect(reloaded.chat.messages.first?.content.contains(attachment) == true)
  #expect(reloaded.chat.messages.pinnedMessages.map(\.id) == [user.id])
  reloaded.execute(try command(pin.merging(["pinned": "false"]) { _, new in new }))
  let unpinned = try MobileEngine(directory: directory, update: { _ in })
  #expect(unpinned.chat.messages.pinnedMessages.isEmpty)
  let chats = try #require(state(reloaded.snapshotJSON())["chats"] as? [[String: Any]])
  #expect(chats.count == 1)
  #expect(chats.first?["folderID"] as? String == "unfiled")
}

@Test @MainActor func groupToggleKeepsIndividualToolChoices() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let tools = try MobileTools(directory: directory)
  await tools.loadCatalog()
  let groups = try #require(tools.snapshot["groups"] as? [[String: Any]])
  let group = try #require(groups.first { ($0["tools"] as? [String] ?? []).contains("calc") }?["id"] as? String)
  try tools.configure(["action": "toolEnabled", "name": "calc", "enabled": "false"])
  try tools.configure(["action": "groupEnabled", "id": group, "enabled": "false"])
  try tools.configure(["action": "groupEnabled", "id": group, "enabled": "true"])
  let reloaded = try MobileTools(directory: directory)
  await reloaded.loadCatalog()
  let definitions = try #require(reloaded.snapshot["tools"] as? [[String: Any]])
  #expect(definitions.first { $0["name"] as? String == "calc" }?["enabled"] as? Bool == false)
}

// Prevent losing provider/prompt settings when going through the generated API's
// serialized command boundary, including multiline and non-ASCII input.
@Test @MainActor func settingsCommandsPersist() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let engine = try MobileEngine(directory: directory, update: { _ in })
  engine.execute(try command(["action": "provider", "baseURL": "http://127.0.0.1:8080/v1",
    "apiKey": "fixture-secret", "model": "fixture-model"]))
  engine.execute(try command(["action": "prompt", "name": "Català", "text": "Respon en català.\nBreu." ]))
  let reloaded = try MobileEngine(directory: directory, update: { _ in })
  let snapshot = try state(reloaded.snapshotJSON())
  #expect(snapshot["model"] as? String == "fixture-model")
  #expect(snapshot["apiKey"] as? String == "fixture-secret")
  let prompts = try #require(snapshot["prompts"] as? [[String: String]])
  #expect(prompts.last?["text"] == "Respon en català.\nBreu.")
}

// Prevent a Kotlin observer missing streamed text or a Stop command failing to
// cancel Swift work and save the partial conversation. No live provider needed.
@Test(.timeLimit(.minutes(1))) @MainActor func streamingStopPublishesAndPersists() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = StreamingProvider()
  let (updates, continuation) = AsyncStream<String>.makeStream()
  defer { continuation.finish() }
  let engine = try MobileEngine(directory: directory, update: { continuation.yield($0) },
    makeProvider: { _ in provider })
  engine.observe()
  engine.execute(try command(["action": "model", "id": "fixture"]))
  engine.execute(try command(["action": "send", "text": "Hello"]))
  var iterator = updates.makeAsyncIterator()
  while let update = await iterator.next() {
    if try state(update)["streamedText"] as? String == "Partial reply" { break }
  }
  engine.execute(try command(["action": "stop"]))
  while let update = await iterator.next() {
    let snapshot = try state(update)
    if snapshot["isGenerating"] as? Bool == false && snapshot["status"] as? String == "Stopped" {
      #expect(snapshot["completedReply"] is NSNull)
      break
    }
  }
  let reloaded = try MobileEngine(directory: directory, update: { _ in })
  let messages = try #require(state(reloaded.snapshotJSON())["messages"] as? [[String: Any]])
  #expect(messages.map { $0["text"] as? String } == ["Hello", "Partial reply"])
}

@Test("Mobile awake state is local, persistent, and rejects malformed toggles")
@MainActor func mobileAwakePreference() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let suite = "awake-test-" + UUID().uuidString
  let preferences = try #require(UserDefaults(suiteName: suite))
  defer {
    preferences.removePersistentDomain(forName: suite)
    try? FileManager.default.removeItem(at: directory)
  }
  let engine = try MobileEngine(directory: directory, update: { _ in }, preferences: preferences)
  #expect(try state(engine.snapshotJSON())["awake"] as? Bool == false)
  engine.execute(try command(["action": "awake", "enabled": "true"]))
  #expect(try state(engine.snapshotJSON())["awake"] as? Bool == true)
  engine.execute(try command(["action": "awake", "enabled": "invalid"]))
  #expect(try state(engine.snapshotJSON())["awake"] as? Bool == true)
  let reloaded = try MobileEngine(directory: directory, update: { _ in }, preferences: preferences)
  #expect(try state(reloaded.snapshotJSON())["awake"] as? Bool == true)
  reloaded.execute(try command(["action": "awake", "enabled": "false"]))
  #expect(!preferences.bool(forKey: AwakeController.preferenceKey))
}
