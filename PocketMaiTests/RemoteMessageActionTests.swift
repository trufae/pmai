import Combine
import Foundation
import MaiACP
import MaiCore
import SwiftUI
import UIKit
import XCTest

@testable import PocketMai

@MainActor
final class RemoteMessageActionTests: XCTestCase {
  func testFailedConnectionKeepsAnUnsentBubbleUntilExplicitRetry() async throws {
    try await withChat { chat, store, fixture, setOffline in
      chat.disconnect()
      fixture.rejectConnections(true)
      XCTAssertTrue(chat.send("diff", command: "review"))
      let id = try XCTUnwrap(chat.conversation.unsentMessages?.last?.id)
      XCTAssertTrue(chat.isSendingUnsent(id))
      try await self.waitForIdle(chat)
      let bubble = try XCTUnwrap(chat.presentation.messages.last)
      XCTAssertEqual(bubble.id, id)
      XCTAssertEqual(bubble.role, .user)
      XCTAssertEqual(bubble.text, "/review diff")
      XCTAssertNotNil(chat.error)
      XCTAssertTrue(chat.isUnsent(bubble.id))
      XCTAssertFalse(chat.isSendingUnsent(bubble.id))
      XCTAssertTrue(fixture.prompts.isEmpty)
      XCTAssertEqual(chat.presentation.messages.last?.id, bubble.id)

      let saved = try XCTUnwrap(
        store.host(chat.bookmark.id)?.conversations?.first { $0.id == chat.conversation.id })
      let restored = try JSONDecoder().decode(
        RemoteAgentConversation.self, from: JSONEncoder().encode(saved))
      XCTAssertEqual(restored.presentation.messages.last?.id, bubble.id)
      XCTAssertEqual(restored.unsentMessages?.first?.command, "review")

      fixture.rejectConnections(false)
      chat.connect()
      try await self.waitForIdle(chat)
      XCTAssertTrue(chat.connected)
      XCTAssertTrue(chat.isUnsent(bubble.id))
      XCTAssertTrue(fixture.prompts.isEmpty)
      setOffline(true)
      chat.retryUnsent(bubble.id)
      XCTAssertTrue(chat.isUnsent(bubble.id))
      setOffline(false)
      chat.retryUnsent(bubble.id)
      chat.retryUnsent(bubble.id)
      try await self.waitForIdle(chat)
      XCTAssertFalse(chat.isUnsent(bubble.id))
      XCTAssertEqual(fixture.prompts, ["diff"])
      XCTAssertEqual(chat.presentation.messages.filter { $0.text == "diff" }.count, 1)
    }
  }

  func testDisconnectDuringConnectionRetainsTheUnsentPromptAndSkill() async throws {
    try await withChat { chat, _, fixture, _ in
      chat.disconnect()
      XCTAssertTrue(chat.send("code", skillID: "remote-skill-id"))
      let id = try XCTUnwrap(chat.conversation.unsentMessages?.last?.id)
      chat.disconnect()
      XCTAssertTrue(chat.isUnsent(id))
      XCTAssertFalse(chat.isSendingUnsent(id))
      chat.retryUnsent(id)
      try await self.waitForIdle(chat)
      XCTAssertFalse(chat.isUnsent(id))
      XCTAssertEqual(fixture.prompts, ["code"])
      XCTAssertEqual(chat.presentation.messages.filter { $0.text == "code" }.count, 1)
    }
  }

  func testSharedComposerSendsAttachmentsAfterReconnectAndLeavesLocalChatUntouched() async throws {
    try await withChat { chat, _, fixture, setOffline in
      try await self.withLocalStore { local in
        let original = local.currentConversation
        let session = ChatInputSession(store: local, remoteChat: chat)
        let attachments: [ChatAttachment] = [
          .textFile(filename: "notes.txt", text: "Document <content>"),
          .textFile(filename: "voice.txt", text: "Recorded voice note"),
        ]
        chat.disconnect()
        setOffline(true)
        let rejected = await session.send(prompt: "Read these", attachments: attachments)
        XCTAssertFalse(rejected)
        XCTAssertTrue(fixture.prompts.isEmpty)
        setOffline(false)

        let sent = await session.send(prompt: "Read these", attachments: attachments)
        XCTAssertTrue(sent)
        try await self.waitForIdle(chat)
        let prompt = try XCTUnwrap(fixture.prompts.first)
        XCTAssertEqual(fixture.prompts.count, 1)
        XCTAssertTrue(prompt.hasPrefix("Read these\n\n"))
        XCTAssertTrue(prompt.contains("filename=\"notes.txt\""))
        XCTAssertTrue(prompt.contains("Document &lt;content&gt;"))
        XCTAssertTrue(prompt.contains("Recorded voice note"))
        XCTAssertEqual(session.conversation?.id, chat.conversation.id)
        XCTAssertEqual(session.conversation?.messages.last?.text, "New answer")
        XCTAssertEqual(local.currentConversation, original)
        chat.messages.append(.init(role: "thought", text: "Private reasoning"))
        chat.messages.append(.init(role: "tool", text: "Tool output"))
        XCTAssertEqual(session.assistantMessages.last?.text, "New answer")
        XCTAssertFalse(session.assistantMessages.contains { $0.text == "Private reasoning" })

        let attachmentOnly = await session.send(prompt: "", attachments: attachments)
        XCTAssertTrue(attachmentOnly)
        try await self.waitForIdle(chat)
        XCTAssertEqual(fixture.prompts.count, 2)
        XCTAssertEqual(local.currentConversation, original)
      }
    }
  }

  func testSharedShortcutsExpandLocalAndRemoteResourcesWithoutChangingTheLocalChat() async throws {
    try await withChat { chat, _, fixture, _ in
      try await self.withLocalStore { local in
        local.settings.userPrompts = [UserPrompt(name: "review", text: "Local review: $ARGUMENTS")]
        await chat.refreshPromptCatalog()
        let session = ChatInputSession(store: local, remoteChat: chat)
        let catalog = session.promptCatalog(local: local.promptCatalog())
        XCTAssertNotNil(catalog.entry(named: "review"))
        XCTAssertNotNil(catalog.entry(named: "remote:review"))
        XCTAssertNotNil(catalog.entry(named: "remote-skill"))
        let original = local.currentConversation
        let name = "local-" + UUID().uuidString
        let directory = SkillTools.directoryURL.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "---\nname: \(name)\ndisable-model-invocation: true\n---\nLocal skill: $ARGUMENTS".write(
          to: directory.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let skillSentLocally = await session.send(prompt: "$\(name) change")
        XCTAssertTrue(skillSentLocally)
        try await self.waitForIdle(chat)
        XCTAssertEqual(fixture.prompts.last, "Local skill: change")
        for prefix in ["/", "$"] {
          let sent = await session.send(prompt: prefix + "review diff")
          XCTAssertTrue(sent)
          try await self.waitForIdle(chat)
          XCTAssertEqual(fixture.prompts.last, "Local review: diff")
        }
        let skillSent = await session.send(prompt: "$remote-skill code")
        XCTAssertTrue(skillSent)
        try await self.waitForIdle(chat)
        XCTAssertEqual(fixture.prompts.last, "code")
        let commandSent = await session.send(prompt: "$remote:review diff")
        XCTAssertTrue(commandSent)
        try await self.waitForIdle(chat)
        XCTAssertTrue(fixture.mutations.contains("POST /api/session/ses_test/command"))
        XCTAssertEqual(fixture.prompts.last, "diff")
        XCTAssertEqual(chat.messages.last?.text, "New answer")
        local.settings.systemPrompts = [SystemPrompt(name: "concise", text: "Be concise")]
        let count = fixture.prompts.count
        let selected = await session.send(prompt: "$concise")
        XCTAssertTrue(selected)
        XCTAssertEqual(fixture.prompts.count, count)
        let followup = await session.send(prompt: "Next turn")
        XCTAssertTrue(followup)
        try await self.waitForIdle(chat)
        XCTAssertEqual(fixture.prompts.last, "Be concise\n\nNext turn")
        XCTAssertEqual(local.currentConversation, original)
      }
    }
  }

  func testMissingLiveModelFallsBackWithoutChangingLanguageOrPrivacy() async throws {
    try await withLocalStore { local in
      local.settings.conversation.speechRecognitionBackend = .nativeIOSSpeechTranscriber
      local.settings.conversation.speechRecognitionLanguageIdentifier = "ca-ES"
      let live = ComposerSpeechEngine()
      live.startError = .liveUnavailable
      let file = ComposerSpeechEngine()
      file.languageIdentifier = "ca-ES"
      file.finalText = "Bon dia"
      let voice = LiveVoiceSession { settings, policy in
        XCTAssertEqual(settings.speechRecognitionLanguageIdentifier, "ca-ES")
        XCTAssertFalse(policy.allowsServerRecognition)
        return settings.speechRecognitionBackend == .nativeIOS ? file : live
      }
      let player = TTSPlayer()
      defer { voice.stop(cancelResponse: false) }
      voice.startVoiceNoteAttachment(store: local, ttsPlayer: player)
      for _ in 0..<500 {
        if voice.state == .listening || voice.state.isError { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertEqual(voice.state, .listening)
      XCTAssertEqual(voice.activeBackend, .nativeIOS)
      XCTAssertEqual(local.settings.conversation.speechRecognitionBackend, .nativeIOSSpeechTranscriber)
      let draft = await voice.stopForDraft(cancelResponse: false)
      XCTAssertEqual(draft, "Bon dia")
    }
  }

  func testSpokenRepliesFollowSuccessiveInputLanguagesInOneChat() async throws {
    StubChatEndpoint.install()
    defer { StubChatEndpoint.uninstall() }
    StubChatEndpoint.script = { _ in (StubChatEndpoint.completion(content: "OK."), 0) }
    try await withLocalStore { store in
      let endpoint = OpenAIEndpoint(baseURL: "https://\(StubChatEndpoint.host)/v1", defaultModel: "stub")
      store.settings.openAIEndpoints = [endpoint]
      store.settings.followUps.isEnabled = false
      store.updateCurrentConversation {
        $0.provider = .openAICompatible
        $0.endpointID = endpoint.id
        $0.modelID = "stub"
        $0.usesStreaming = false
        $0.toolsEnabled = false
      }
      var defaults = RoleVoiceSettings(language: "en-US", voiceIdentifier: "english")
      defaults.replyVoiceIdentifiers = ["es-ES": "spanish", "ca-ES": "catalan"]
      store.settings.toolSettings.voices.assistant = defaults
      let engine = ComposerSpeechEngine()
      let session = LiveVoiceSession { _, _ in engine }
      let synth = PlaybackSpeechSynthesizer()
      let player = TTSPlayer(integratesWithSystemPlayback: false, synthesizer: synth)
      defer { session.stop(cancelResponse: false) }
      session.start(store: store, ttsPlayer: player)
      for (language, text, voice, stream) in [
        ("es-ES", "Buenos días", "spanish", false), ("ca-ES", "Bon dia", "catalan", true),
      ] {
        let listening = self.expectation(description: "Listening for \(language)")
        let token = session.$state.first { $0 == .listening }.sink { _ in listening.fulfill() }
        await self.fulfillment(of: [listening], timeout: 10)
        token.cancel()
        store.settings.conversation.streamTTS = stream
        let spoken = self.expectation(description: "Speaking \(language)")
        synth.onSpeak = { _ in spoken.fulfill() }
        engine.languageIdentifier = language
        engine.finalText = text
        session.submitCurrentTurn(store: store, ttsPlayer: player)
        await self.fulfillment(of: [spoken], timeout: 10)
        XCTAssertEqual(player.currentVoice?.language, language)
        XCTAssertEqual(player.currentVoice?.voiceIdentifier, voice)
        synth.finish()
      }
      XCTAssertEqual(store.settings.toolSettings.voices.assistant, defaults)
    }
  }

  func testFinalVoiceTranslationReplacesPartialPreview() async throws {
    StubChatEndpoint.install()
    defer { StubChatEndpoint.uninstall() }
    StubChatEndpoint.script = { request in
      let text = String(describing: request["messages"])
      let translation = text.contains("Bon dia") ? "Buenos días" : "Buen"
      return (StubChatEndpoint.completion(content: translation), 0)
    }
    try await withLocalStore { store in
      let endpoint = OpenAIEndpoint(
        baseURL: "https://\(StubChatEndpoint.host)/v1", defaultModel: "small")
      store.settings.openAIEndpoints = [endpoint]
      store.settings.conversation.speechTranslationTarget = "es"
      store.updateCurrentConversationSettings {
        $0.provider = .openAICompatible
        $0.endpointID = endpoint.id
        $0.modelID = "small"
      }
      let engine = ComposerSpeechEngine()
      engine.finalText = "Bon dia"
      let session = LiveVoiceSession { _, _ in engine }
      let player = TTSPlayer()
      defer { session.stop(cancelResponse: false) }
      let listening = self.expectation(description: "Listening")
      let preview = self.expectation(description: "Translated preview")
      let started = session.$state.first { $0 == .listening }.sink { _ in listening.fulfill() }
      let translated = session.$processedTranscript.first { $0 == "Buen" }.sink { _ in preview.fulfill() }
      defer { started.cancel(); translated.cancel() }
      session.startVoiceNoteAttachment(store: store, ttsPlayer: player)
      await self.fulfillment(of: [listening], timeout: 5)
      engine.onTranscript?(.init(text: "Bon", isFinal: false, languageIdentifier: "ca-ES"))
      await self.fulfillment(of: [preview], timeout: 10)
      let draft = await session.stopForDraft(cancelResponse: false)
      XCTAssertEqual(draft, "Buenos días")
      XCTAssertNil(StubChatEndpoint.requests.last?["tools"])
    }
  }

  func testLiveVoiceSubmitsToRemoteAndPausesOnRemoteFailure() async throws {
    for streamTTS in [false, true] {
      try await withChat { chat, _, fixture, _ in
        try await self.withLocalStore { local in
          local.settings.conversation.streamTTS = streamTTS
          let original = local.currentConversation
          let engine = ComposerSpeechEngine()
          engine.finalText = "Use the remote host"
          let voice = LiveVoiceSession(recognitionEngineFactory: { _, _ in engine })
          let player = TTSPlayer()
          defer { voice.stop(cancelResponse: false) }
          fixture.rejectNextPrompt()
          voice.start(store: local, ttsPlayer: player, remoteChat: chat)
          for _ in 0..<500 {
            if voice.state == .listening { break }
            try await Task.sleep(for: .milliseconds(10))
          }
          XCTAssertEqual(voice.state, .listening)
          if streamTTS {
            engine.onTranscript?(
              .init(text: "Use the remote", isFinal: false, languageIdentifier: "en-US"))
            for _ in 0..<500 {
              if voice.previewMessage?.text == "Use the remote" { break }
              try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(voice.previewMessage?.text, "Use the remote")
            voice.submitCurrentTurn(store: local, ttsPlayer: player)
          } else {
            engine.onTranscript?(
              .init(text: "Use the remote host", isFinal: true, languageIdentifier: "en-US"))
          }
          for _ in 0..<500 {
            if voice.state == .paused { break }
            try await Task.sleep(for: .milliseconds(10))
          }
          XCTAssertEqual(voice.state, .paused)
          XCTAssertEqual(voice.errorMessage, "This API key has expired.")
          XCTAssertEqual(fixture.prompts.count, 1)
          XCTAssertTrue(fixture.prompts.first?.contains("Input mode: voice") == true)
          XCTAssertTrue(fixture.prompts.first?.contains("Use the remote host") == true)
          XCTAssertEqual(local.currentConversation, original)
          voice.stop(cancelResponse: true)
          XCTAssertTrue(chat.connected)
          XCTAssertTrue(chat.canSend)
          XCTAssertEqual(local.currentConversation, original)
        }
      }
    }
  }

  private func withLocalStore(_ body: @MainActor (AppStore) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(persistence: PersistenceStore(localBaseURL: root), monitorNetwork: false)
    for _ in 0..<500 {
      if store.hasLoadedPersistedSettings { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(store.hasLoadedPersistedSettings)
    await store.loadStoredConversationsForSearch()
    store.newConversation()
    try await body(store)
  }

  func testRetryAndResubmitUseTheRemoteSessionAndPersistItsHistory() async throws {
    try await withChat { chat, store, fixture, setOffline in
      let selected = try XCTUnwrap(chat.messages.first { $0.text == "Second" })
      let originalIDs = chat.messages.map(\.id)
      XCTAssertTrue(chat.canRetry(selected.id))
      XCTAssertTrue(chat.canResubmit(selected.id))
      let assistant = try XCTUnwrap(chat.messages.first { $0.role == "assistant" })
      XCTAssertFalse(chat.canResubmit(assistant.id))
      XCTAssertTrue(chat.canRetry(assistant.id))
      XCTAssertFalse(chat.canResubmit(UUID()))

      setOffline(true)
      XCTAssertFalse(chat.canRetry(selected.id))
      XCTAssertFalse(chat.canResubmit(selected.id))
      chat.retry(selected.id)
      chat.resubmit(selected.id)
      XCTAssertEqual(chat.messages.map(\.id), originalIDs)
      XCTAssertTrue(fixture.mutations.isEmpty)
      setOffline(false)

      chat.retry(selected.id)
      XCTAssertTrue(chat.busy)
      XCTAssertFalse(chat.canResubmit(selected.id))
      chat.resubmit(selected.id)  // A second tap while busy must not send again.
      try await waitForIdle(chat)
      XCTAssertNil(chat.error)
      XCTAssertEqual(chat.messages.map(\.text), ["First", "First answer", "Second", "New answer"])
      XCTAssertEqual(fixture.boundaries, ["msg_second"])
      XCTAssertEqual(fixture.prompts, ["Second"])
      XCTAssertEqual(chat.messages.first?.id, originalIDs.first)
      XCTAssertFalse(chat.canResubmit(selected.id))  // The removed message is stale.

      let reply = try XCTUnwrap(chat.messages.last)
      chat.retry(reply.id)
      try await waitForIdle(chat)
      XCTAssertNil(chat.error)
      XCTAssertEqual(fixture.boundaries.first, "msg_second")
      XCTAssertEqual(chat.messages.map(\.text), ["First", "First answer", "Second", "New answer"])

      let existingIDs = chat.messages.map(\.id)
      let second = try XCTUnwrap(chat.messages.first { $0.text == "Second" })
      chat.resubmit(second.id)
      try await waitForIdle(chat)
      XCTAssertEqual(chat.messages.suffix(4).map(\.text), ["Second", "New answer", "Second", "New answer"])
      XCTAssertEqual(Array(chat.messages.prefix(4).map(\.id)), existingIDs)
      XCTAssertEqual(fixture.boundaries.count, 2)
      XCTAssertEqual(fixture.prompts, ["Second", "Second", "Second"])
      let saved = try XCTUnwrap(store.host(chat.bookmark.id)?.conversations?.first)
      XCTAssertEqual(saved.sessionID, "ses_test")
      XCTAssertEqual(saved.messages.map(\.text), chat.messages.map(\.text))

      chat.disconnect()
      XCTAssertTrue(chat.canResubmit(second.id))
      chat.resubmit(second.id)
      try await waitForIdle(chat)
      XCTAssertEqual(fixture.prompts, ["Second", "Second", "Second", "Second"])
    }
  }

  func testEditingAnOpenCodePromptResendsItFromTheSamePoint() async throws {
    try await withChat { chat, _, fixture, _ in
      let prompt = try XCTUnwrap(chat.presentation.messages.first { $0.text == "Second" })
      XCTAssertTrue(chat.canEdit(prompt))
      XCTAssertFalse(chat.editsMessagesInPlace)

      try await chat.edit(prompt, text: "Updated prompt", inPlace: false)
      try await waitForIdle(chat)

      XCTAssertEqual(fixture.boundaries, ["msg_second"])
      XCTAssertEqual(fixture.prompts, ["Updated prompt"])
      XCTAssertEqual(chat.messages.map(\.text), ["First", "First answer", "Updated prompt", "New answer"])
    }
  }

  func testStartingFromARemotePromptSelectsAFreshChatInTheSameFolder() async throws {
    try await withChat { chat, store, fixture, _ in
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [RemoteActionURLProtocol.self]
      let navigation = HostNavigationStore(remotes: store, httpConfiguration: configuration)
      defer { navigation.suspendConnections() }
      navigation.selectHost(chat.bookmark.id, isOffline: false)
      navigation.selectConversation(chat.conversation.id)
      let prompt = try XCTUnwrap(chat.messages.first { $0.text == "Second" })

      navigation.startConversation(from: prompt.id, in: chat)

      let draft = try XCTUnwrap(navigation.selectedConversation)
      XCTAssertNotEqual(draft.id, chat.conversation.id)
      XCTAssertEqual(draft.cwd, chat.conversation.cwd)
      XCTAssertNil(draft.sessionID)
      XCTAssertNil(navigation.takeInitialPrompt(for: chat.conversation.id))
      XCTAssertEqual(navigation.takeInitialPrompt(for: draft.id), "Second")
      XCTAssertNil(navigation.takeInitialPrompt(for: draft.id))
      XCTAssertEqual(chat.messages.map(\.text), ["First", "First answer", "Second", "Old answer"])
      XCTAssertTrue(fixture.mutations.isEmpty)
    }
  }

  func testWorkspaceInspectsAChildAgentWithoutReplacingTheParentTranscript() async throws {
    try await withChat { chat, _, fixture, _ in
      let original = chat.messages
      let agents = try await chat.workspaceAgents()
      XCTAssertEqual(agents.map(\.name), ["Review tests"])
      let agent = try XCTUnwrap(agents.first)
      XCTAssertEqual(agent.state, .completed)
      let transcript = try await chat.workspaceAgentTranscript(agent)
      XCTAssertEqual(transcript.map(\.text), ["Check tests", "All tests passed"])
      XCTAssertEqual(chat.messages, original)
      XCTAssertTrue(fixture.prompts.isEmpty)
    }
  }

  func testWorkspaceLoadsGitDetailsFromTheRemoteFolder() async throws {
    let fixture = RemoteActionEndpoint()
    let host = "changes-\(UUID().uuidString.lowercased()).example"
    RemoteActionURLProtocol.install(fixture, host: host)
    defer { RemoteActionURLProtocol.remove(host: host) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [RemoteActionURLProtocol.self]
    let profile = try OpenCodeConnection(
      url: XCTUnwrap(URL(string: "https://\(host)")), token: "test", cwd: "/work")
    let connection = WorkspaceConnection.openCode(
      try OpenCodeWorkspace(connection: profile, configuration: configuration))
    let changes = try await WorkspaceChanges.load(on: connection)
    XCTAssertEqual(changes.root, "/work")
    XCTAssertEqual(changes.files.map(\.path), ["Source.swift"])
    XCTAssertTrue(changes.patch.contains("-let value = 1\n+let value = 2\n let other = 3\n"))
    let untracked = try await WorkspaceUntrackedFiles.load(on: connection)
    XCTAssertEqual(untracked, [".draft notes.md", "nested/new\nfile.swift"])
    let drafts = try await WorkspaceReviewDraft.onHost(connection)
    let draft = try XCTUnwrap(drafts.first)
    XCTAssertEqual(draft.target.url.absoluteString, "https://gitlab.example/team/repo/-/merge_requests/8")
    XCTAssertEqual(draft.text, "Cover the empty result.")
    let loaded = try await WorkspaceGitRepository.load(on: connection)
    let repository = try XCTUnwrap(loaded)
    XCTAssertEqual(repository.currentWorktree?.branch?.name, "topic")
    XCTAssertEqual(repository.worktrees.map(\.path), ["/main repo\ncopy", "/work"])
    XCTAssertEqual(repository.worktrees.first?.branch?.name, "main")
    XCTAssertEqual(repository.branches.filter(\.isRemote).map(\.name), ["origin/main"])
    let head = try XCTUnwrap(repository.head)
    let history = try await WorkspaceGitCommit.loadPage(head: head, offset: 0, on: connection)
    XCTAssertFalse(history.hasMore)
    let commit = try XCTUnwrap(history.commits.first)
    XCTAssertEqual(commit.id, head)
    XCTAssertEqual(commit.subject, "Add release notes")
    XCTAssertEqual(commit.author, "Sam")
    XCTAssertEqual(commit.tags, ["v1", "release/1,0"])
    let committed = try await WorkspaceChanges.load(on: connection, commit: commit)
    XCTAssertEqual(committed.files.map(\.path), ["Notes.md"])
    XCTAssertTrue(committed.patch.contains("+First release"))
    let ready = try XCTUnwrap(repository.branches.first { $0.name == "ready" })
    try await WorkspaceGitRepository.switchBranch(ready, on: connection)
    let switched = try await WorkspaceGitRepository.load(on: connection)
    XCTAssertEqual(switched?.currentWorktree?.branch?.name, "ready")
    await connection.close()
  }

  func testFailedRewindDoesNotTrimCachedHistoryOrSendAPrompt() async throws {
    try await withChat { chat, store, fixture, _ in
      fixture.rejectRewind()
      let selected = try XCTUnwrap(chat.messages.first { $0.text == "Second" })
      let before = chat.messages.map(\.id)
      chat.retry(selected.id)
      try await waitForIdle(chat)
      XCTAssertNotNil(chat.error)
      XCTAssertTrue(chat.connected)
      XCTAssertFalse(store.failedHostIDs.contains(chat.bookmark.id))
      XCTAssertEqual(chat.messages.map(\.id), before)
      XCTAssertTrue(fixture.prompts.isEmpty)
      XCTAssertFalse(fixture.mutations.contains("POST /api/session/ses_test/revert/commit"))
    }
  }

  func testDeletingFromHereRequiresConfirmingTheFullOpenCodeHistoryChange() async throws {
    try await withChat { chat, _, fixture, _ in
      let selected = try XCTUnwrap(chat.messages.first { $0.text == "First answer" })
      XCTAssertTrue(chat.canDelete(selected.id))

      XCTAssertTrue(chat.deletesThroughEnd(selected.id))
      do {
        try await chat.delete(selected.id, throughEnd: false)
        XCTFail("The single-message confirmation must not delete later messages")
      } catch {}
      XCTAssertFalse(chat.busy)
      XCTAssertTrue(fixture.mutations.isEmpty)
      try await chat.delete(selected.id, throughEnd: true)

      XCTAssertNil(chat.error)
      XCTAssertEqual(fixture.boundaries, ["msg_answer"])
      XCTAssertEqual(chat.messages.map(\.text), ["First"])
    }
  }

  func testConfigurationIsReusedUntilRefreshOrReconnect() async throws {
    try await withChat { chat, _, fixture, _ in
      await chat.refreshConfiguration()
      XCTAssertEqual(fixture.catalogRequests, 1)
      fixture.changeModelExternally("other")
      await chat.refreshConfiguration()
      XCTAssertEqual(fixture.catalogRequests, 1)
      XCTAssertEqual(
        chat.configurationOptions.first { $0.id == "model" }?.currentValue, .string("original"))
      await chat.refreshConfiguration(force: true)
      XCTAssertEqual(fixture.catalogRequests, 2)
      XCTAssertEqual(
        chat.configurationOptions.first { $0.id == "model" }?.currentValue, .string("other"))
      chat.disconnect()
      fixture.changeModelExternally("original")
      chat.connect()
      try await waitForIdle(chat)
      await chat.refreshConfiguration()
      XCTAssertEqual(fixture.catalogRequests, 3)
      XCTAssertEqual(
        chat.configurationOptions.first { $0.id == "model" }?.currentValue, .string("original"))
    }
  }

  func testFailedModelResponseKeepsSettingsAndRetryAvailable() async throws {
    try await withChat { chat, store, fixture, _ in
      fixture.rejectNextPrompt()
      chat.send("First attempt")
      try await waitForIdle(chat)
      XCTAssertEqual(chat.error, "This API key has expired.")
      XCTAssertEqual(chat.status, "Session failed")
      XCTAssertTrue(chat.connected)
      XCTAssertFalse(store.failedHostIDs.contains(chat.bookmark.id))
      XCTAssertTrue(chat.canSend)

      await chat.refreshConfiguration()
      XCTAssertNil(chat.settingsError)
      XCTAssertEqual(chat.configurationOptions.first { $0.id == "model" }?.choices.count, 2)
      chat.setConfigurationOption(id: "model", value: .string("other"))
      try await waitForIdle(chat)
      XCTAssertNil(chat.settingsError)
      XCTAssertEqual(
        chat.configurationOptions.first { $0.id == "model" }?.currentValue, .string("other"))

      chat.send("Try the other model")
      try await waitForIdle(chat)
      XCTAssertNil(chat.error)
      XCTAssertTrue(chat.connected)
      XCTAssertEqual(chat.status, "Connected")
      XCTAssertEqual(fixture.prompts, ["First attempt", "Try the other model"])
      XCTAssertEqual(chat.messages.last?.text, "New answer")
    }
  }

  func testSendingWhileDisconnectedReconnectsBeforeSubmittingThePrompt() async throws {
    try await withChat { chat, _, fixture, _ in
      chat.disconnect()
      XCTAssertFalse(chat.connected)
      XCTAssertTrue(chat.canSubmit)

      chat.send("Send after reconnecting")
      XCTAssertTrue(chat.busy)
      XCTAssertEqual(chat.status, "Connecting…")

      try await waitForIdle(chat)
      XCTAssertNil(chat.error)
      XCTAssertTrue(chat.connected)
      XCTAssertEqual(fixture.prompts, ["Send after reconnecting"])
      XCTAssertEqual(chat.messages.suffix(2).map(\.text), ["Send after reconnecting", "New answer"])
    }
  }

  func testGroupedSettingsApplyEverySelectionAndBlockOverlappingActions() async throws {
    try await withChat { chat, _, fixture, _ in
      chat.setConfigurationOptions([
        (id: "model", value: .string("other")),
        (id: "model", value: .string("original")),
      ])
      XCTAssertTrue(chat.busy)
      XCTAssertTrue(chat.settingsLoading)
      chat.send("Do not interleave a prompt")
      chat.setConfigurationOption(id: "model", value: .string("other"))
      try await waitForIdle(chat)

      XCTAssertNil(chat.settingsError)
      XCTAssertFalse(chat.settingsLoading)
      XCTAssertEqual(fixture.selectedModels, ["other", "original"])
      XCTAssertTrue(fixture.prompts.isEmpty)
      XCTAssertEqual(
        chat.configurationOptions.first { $0.id == "model" }?.currentValue, .string("original"))
    }
  }

  func testGroupedSettingsKeepSuccessfulChangesAndStopAfterAnError() async throws {
    try await withChat { chat, _, fixture, _ in
      chat.setConfigurationOptions([
        (id: "model", value: .string("other")),
        (id: "model", value: .string("missing")),
        (id: "model", value: .string("original")),
      ])
      try await waitForIdle(chat)

      XCTAssertNotNil(chat.settingsError)
      XCTAssertFalse(chat.settingsLoading)
      XCTAssertTrue(chat.canSend)
      XCTAssertEqual(fixture.selectedModels, ["other"])
      XCTAssertEqual(
        chat.configurationOptions.first { $0.id == "model" }?.currentValue, .string("other"))
    }
  }

  private func waitForIdle(_ chat: RemoteAgentChat) async throws {
    for _ in 0..<500 {
      if !chat.busy {
        await chat.preparePresentation()
        return
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Remote operation did not finish")
    throw URLError(.timedOut)
  }

  func testHostDiscoveryRecoversAndResumesTheSavedFolderAndChat() async throws {
    try await withChat { chat, store, fixture, _ in
      let suite = "remote-navigation-\(UUID())"
      let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { preferences.removePersistentDomain(forName: suite) }
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [RemoteActionURLProtocol.self]
      let navigation = HostNavigationStore(
        remotes: store, preferences: preferences, httpConfiguration: configuration)
      defer { navigation.suspendConnections() }
      fixture.interruptNextDiscovery()
      navigation.selectHost(chat.bookmark.id, isOffline: false)
      navigation.selectFolder("/work")
      navigation.selectedConversationID = chat.conversation.id
      try await waitForHost(navigation, id: chat.bookmark.id)
      XCTAssertEqual(navigation.selectedConversationID, chat.conversation.id)
      navigation.suspendConnections()
      let restored = HostNavigationStore(
        remotes: store, preferences: preferences, httpConfiguration: configuration)
      defer { restored.suspendConnections() }
      XCTAssertEqual(restored.selectedHostID, chat.bookmark.id)
      XCTAssertEqual(restored.selectedFolderID, "/work")
      XCTAssertEqual(restored.selectedConversationID, chat.conversation.id)
      restored.resumeConnections(isOffline: true)
      XCTAssertFalse(restored.loading)
      restored.resumeConnections(isOffline: false)
      try await waitForHost(restored, id: chat.bookmark.id)
      XCTAssertNil(restored.error)
      restored.disconnect(chat.bookmark.id)
      XCTAssertNil(HostNavigationStore(remotes: store, preferences: preferences).selectedHostID)
    }
  }

  func testSidebarAndComposerRemainUsableDuringPendingDiscovery() async throws {
    try await withChat { chat, store, fixture, _ in
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [RemoteActionURLProtocol.self]
      let navigation = HostNavigationStore(remotes: store, httpConfiguration: configuration)
      defer { navigation.suspendConnections() }
      try await withLocalStore { local in
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let composer = ChatComposer(store: local, remoteChat: chat, remoteHosts: navigation,
          placeholder: "Type a remote message", conversationID: chat.conversation.id,
          isResponding: false, isKeyboardVisible: false, isCollapsed: false,
          onExpand: {}, onBrowseRemoteFiles: {}, onOpenRemoteTerminal: {},
          queuedMessagePendingEdit: .constant(nil), liveVoiceSession: LiveVoiceSession())
          .environmentObject(local)
          .environmentObject(TTSPlayer.shared)
        let host = UIHostingController(rootView: composer)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
          window.isHidden = true
          previousWindow?.makeKeyAndVisible()
        }

        @MainActor func editor(in view: UIView) -> (UIView & UITextInput)? {
          if let field = view as? UITextField { return field }
          if let field = view as? UITextView { return field }
          return view.subviews.lazy.compactMap { editor(in: $0) }.first
        }
        let viewDeadline = ContinuousClock.now + .seconds(5)
        while editor(in: host.view) == nil, ContinuousClock.now < viewDeadline {
          host.view.layoutIfNeeded()
          try await Task.sleep(for: .milliseconds(20))
        }

        let requested = expectation(description: "Remote discovery requested")
        let stopped = expectation(description: "Remote discovery cancelled")
        fixture.holdDiscovery(requested: requested, stopped: stopped)
        navigation.selectHost(chat.bookmark.id, isOffline: false)
        await fulfillment(of: [requested], timeout: 10)

        XCTAssertTrue(navigation.loading)
        navigation.selectConversation(chat.conversation.id)
        XCTAssertEqual(navigation.selectedConversation?.id, chat.conversation.id)
        navigation.toggleConversationPin(chat.conversation.id)
        XCTAssertTrue(navigation.isConversationPinned(chat.conversation.id))

        let input = try XCTUnwrap(editor(in: host.view))
        // Focus only after the mock request is pending so keyboard startup cannot delay it.
        if let field = input as? UITextField { field.inputView = UIView() }
        if let view = input as? UITextView { view.inputView = UIView() }
        XCTAssertTrue(input.becomeFirstResponder())
        let draft = "Typed while the host was busy"
        input.insertText(draft)
        let draftDeadline = ContinuousClock.now + .seconds(10)
        while local.draftText(for: chat.conversation.id) != draft, ContinuousClock.now < draftDeadline {
          try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(local.draftText(for: chat.conversation.id), draft)
        XCTAssertTrue(navigation.loading, navigation.error ?? "Discovery ended before cancellation")

        navigation.selectHost(nil, isOffline: false)
        await fulfillment(of: [stopped], timeout: 10)
        XCTAssertNil(navigation.selectedHostID)
        XCTAssertFalse(navigation.loading)
        await store.flushPersistence()
        XCTAssertTrue(store.host(chat.bookmark.id)?.pinnedConversationIDs?.contains(chat.conversation.id) == true)
      }
    }
  }

  func testDiscoveryChoosesADefaultFolderWithoutReplacingTheDraft() async throws {
    try await withChat { chat, store, _, _ in
      let profile = try OpenCodeConnection(
        name: chat.bookmark.name, url: chat.bookmark.url, token: "test", cwd: "")
      let id = try await store.add(profile, replacing: chat.bookmark.id)
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [RemoteActionURLProtocol.self]
      let navigation = HostNavigationStore(remotes: store, httpConfiguration: configuration)
      defer { navigation.suspendConnections() }
      navigation.selectHost(id, isOffline: false)
      let draftID = try XCTUnwrap(navigation.selectedConversationID)
      try await waitForHost(navigation, id: id)
      XCTAssertEqual(navigation.selectedFolderID, "/work")
      XCTAssertEqual(navigation.selectedConversation?.cwd, "/work")
      XCTAssertEqual(navigation.selectedConversationID, draftID)
    }
  }

  private func waitForHost(_ navigation: HostNavigationStore, id: UUID) async throws {
    for _ in 0..<1000 {
      if navigation.isConnected(id) && !navigation.loading { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail(navigation.error ?? "Host did not reconnect")
    throw URLError(.timedOut)
  }

  private func withChat(
    _ body:
      @MainActor (
        RemoteAgentChat, RemoteAgentStore, RemoteActionEndpoint, @MainActor (Bool) -> Void
      ) async throws
      -> Void
  ) async throws {
    let fixture = RemoteActionEndpoint()
    let host = "actions-\(UUID().uuidString.lowercased()).example"
    RemoteActionURLProtocol.install(fixture, host: host)
    defer { RemoteActionURLProtocol.remove(host: host) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = await RemoteAgentStore(file: directory.appendingPathComponent("connections.json"))
    let connection = try OpenCodeConnection(
      url: XCTUnwrap(URL(string: "https://\(host)")), token: "test", cwd: "/work")
    let id = try await store.add(connection)
    let bookmark = try XCTUnwrap(store.host(id))
    var offline = false
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [RemoteActionURLProtocol.self]
    let chat = RemoteAgentChat(
      bookmark: bookmark, conversation: .init(cwd: "/work", sessionID: "ses_test"),
      store: store, isOffline: { offline }, httpConfiguration: configuration)
    var failure: (any Error)?
    do {
      chat.connect()
      try await waitForIdle(chat)
      XCTAssertTrue(chat.connected, chat.error ?? "Not connected")
      try await body(chat, store, fixture, { offline = $0 })
    } catch { failure = error }
    chat.stopPreparingPresentation()
    chat.disconnect()
    _ = await store.remove(id)
    if let failure { throw failure }
  }
}

@MainActor
private final class ComposerSpeechEngine: LiveSpeechRecognitionEngine {
  var onTranscript: ((LiveSpeechRecognitionEvent) -> Void)?
  var onError: ((Error) -> Void)?
  var languageIdentifier = "en-US"
  let recordingFilename: String? = nil
  var startError: LiveSpeechRecognitionError?
  var finalText: String?
  func start() async throws {
    if let startError { throw startError }
  }
  func finalize() async throws -> LiveSpeechRecognitionEvent? {
    finalText.map { .init(text: $0, isFinal: true, languageIdentifier: languageIdentifier) }
  }
  func stop() {}
}

private final class RemoteActionEndpoint: @unchecked Sendable {
  struct DiscoveryHold {
    let requested: XCTestExpectation
    let stopped: XCTestExpectation
  }
  private let lock = NSLock()
  private var history: [[String: JSONValue]] = [
    ["id": .string("msg_first"), "type": .string("user"), "text": .string("First")],
    [
      "id": .string("msg_answer"), "type": .string("assistant"),
      "content": .array([.object(["type": .string("text"), "text": .string("First answer")])]),
    ],
    ["id": .string("msg_second"), "type": .string("user"), "text": .string("Second")],
    [
      "id": .string("msg_last"), "type": .string("assistant"),
      "content": .array([.object(["type": .string("text"), "text": .string("Old answer")])]),
    ],
  ]
  private var recordedBoundaries: [String] = []
  private var recordedPrompts: [String] = []
  private var recordedMutations: [String] = []
  private var recordedModels: [String] = []
  private var failRewind = false
  private var failNextPrompt = false
  private var failNextDiscovery = false
  private var discoveryHold: DiscoveryHold?
  private var failConnections = false
  private var model = "original"
  private var recordedCatalogRequests = 0
  private var shellOutput = ""
  private var currentBranch = "topic"
  private let commitID = String(repeating: "a", count: 40)
  var catalogRequests: Int { lock.withLock { recordedCatalogRequests } }
  func changeModelExternally(_ value: String) { lock.withLock { model = value } }
  var boundaries: [String] { lock.withLock { recordedBoundaries } }
  var prompts: [String] { lock.withLock { recordedPrompts } }
  var mutations: [String] { lock.withLock { recordedMutations } }
  var selectedModels: [String] { lock.withLock { recordedModels } }
  func rejectRewind() { lock.withLock { failRewind = true } }
  func rejectNextPrompt() { lock.withLock { failNextPrompt = true } }
  func interruptNextDiscovery() { lock.withLock { failNextDiscovery = true } }
  func holdDiscovery(requested: XCTestExpectation, stopped: XCTestExpectation) {
    lock.withLock { discoveryHold = DiscoveryHold(requested: requested, stopped: stopped) }
  }
  func takeDiscoveryHold() -> DiscoveryHold? {
    lock.withLock {
      defer { discoveryHold = nil }
      return discoveryHold
    }
  }
  func rejectConnections(_ reject: Bool) { lock.withLock { failConnections = reject } }

  func respond(_ request: URLRequest) throws -> (Int, Data) {
    try lock.withLock {
      let method = request.httpMethod ?? "GET"
      let path = request.url!.path
      if method != "GET" { recordedMutations.append(method + " " + path) }
      var data = request.httpBody ?? Data()
      if let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var bytes = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
          let count = stream.read(&bytes, maxLength: bytes.count)
          if count <= 0 { break }
          data.append(contentsOf: bytes.prefix(count))
        }
      }
      let input =
        data.isEmpty ? nil : try JSONDecoder().decode(JSONValue.self, from: data).objectValue
      let result: JSONValue
      switch (method, path) {
      case ("GET", "/api/project"):
        if failNextDiscovery {
          failNextDiscovery = false
          throw URLError(.networkConnectionLost)
        }
        result = .array([.object(["canonical": .string("/work")])])
      case ("GET", "/api/session"):
        let parent = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
          .queryItems?.first(where: { $0.name == "parentID" })?.value
        let session: JSONValue = if parent == "ses_test" {
          .object(["id": .string("ses_child"), "parentID": .string("ses_test"),
            "title": .string("Review tests"), "outcome": .string("succeeded")])
        } else {
          .object(["id": .string("ses_test"), "location": .object(["directory": .string("/work")])])
        }
        result = .object(["data": .array([session])])
      case ("GET", "/api/session/ses_child/message"):
        result = .object(["data": .array([
          .object(["id": .string("msg_child_task"), "type": .string("user"), "text": .string("Check tests")]),
          .object(["id": .string("msg_child_reply"), "type": .string("assistant"), "content": .array([
            .object(["type": .string("text"), "text": .string("All tests passed")])
          ])])
        ])])
      case ("POST", "/api/shell"):
        XCTAssertEqual(input?["cwd"]?.stringValue, "/work")
        let command = try XCTUnwrap(input?["command"]?.stringValue)
        if command.contains("gsadv review-drafts") {
          shellOutput = #"[{"url":"https://gitlab.example/team/repo/-/merge_requests/8","body":"Cover the empty result.","updated":1800000000000}]"#
        } else if command.contains(" ls-files ") {
          shellOutput = ".draft notes.md\0nested/new\nfile.swift\0"
        } else if command.contains(" worktree list ") {
          shellOutput = "/work\n\0\(commitID)\n\0refs/heads/main\t\nrefs/heads/ready\t\nrefs/heads/topic\t\n"
            + "refs/remotes/origin/HEAD\trefs/remotes/origin/main\nrefs/remotes/origin/main\t\n\0"
            + "worktree /main repo\ncopy\0HEAD \(commitID)\0branch refs/heads/main\0\0"
            + "worktree /work\0HEAD \(commitID)\0branch refs/heads/\(currentBranch)\0\0"
        } else if command.contains(" log "), command.hasSuffix("\(commitID) --") {
          shellOutput = "\(commitID)\0Sam\0" + "1800000000\0Add release notes\0tag: refs/tags/v1, tag: refs/tags/release/1,0\0"
        } else if command.contains(" show "), command.hasSuffix("\(commitID) --") {
          shellOutput = """
            diff --git a/Notes.md b/Notes.md
            new file mode 100644
            --- /dev/null
            +++ b/Notes.md
            @@ -0,0 +1 @@
            +First release
            """ + "\n"
        } else if command.contains(" switch "), command.hasSuffix("'ready'") {
          currentBranch = "ready"
          shellOutput = ""
        } else {
          guard command.contains(" diff "), command.contains("--unified="), !command.contains("--cached")
          else { throw URLError(.unsupportedURL) }
          shellOutput = "/work\n\0" + """
            diff --git a/Source.swift b/Source.swift
            --- a/Source.swift
            +++ b/Source.swift
            @@ -1,2 +1,2 @@
            -let value = 1
            +let value = 2
             let other = 3
            """ + "\n"
        }
        result = .object(["data": .object(["id": .string("review-shell")])])
      case ("GET", "/api/shell/review-shell"):
        result = .object(["data": .object(["status": .string("exited"), "exit": .integer(0)])])
      case ("GET", "/api/shell/review-shell/output"):
        let size = JSONValue.integer(shellOutput.utf8.count)
        result = .object(["data": .object(["output": .string(shellOutput), "cursor": size, "size": size])])
      case ("DELETE", "/api/shell/review-shell"):
        result = .null
      case ("GET", "/api/session/active"):
        result = .object(["data": .object([:])])
      case ("GET", "/api/session/ses_test"):
        result = .object([
          "data": .object([
            "location": .object(["directory": .string("/work")]),
            "model": .object(["id": .string(model), "providerID": .string("test")]),
          ])
        ])
      case ("GET", "/api/model"):
        recordedCatalogRequests += 1
        result = .object([
          "data": .array(["original", "other"].map {
            .object(["id": .string($0), "name": .string($0), "providerID": .string("test")])
          })
        ])
      case ("GET", "/api/agent"):
        result = .object(["data": .array([])])
      case ("GET", "/api/command"):
        result = .object(["data": .array([.object(["name": .string("review")])])])
      case ("GET", "/api/skill"):
        result = .object(["data": .array([.object([
          "id": .string("remote-skill-id"), "name": .string("remote-skill"),
          "content": .string("Remote instructions for $ARGUMENTS"),
        ])])])
      case ("POST", "/api/session/ses_test/model"):
        model = try XCTUnwrap(input?["model"]?.objectValue?["id"]?.stringValue)
        recordedModels.append(model)
        result = .null
      case ("GET", "/api/session/ses_test/message"), ("GET", "/api/session/ses_test/context"):
        if failConnections { return (401, Data("{}".utf8)) }
        result = .object(["data": .array(history.map(JSONValue.object))])
      case ("POST", "/api/session/ses_test/revert/stage"):
        XCTAssertEqual(input?["files"], .bool(false))
        if failRewind { return (409, Data("{}".utf8)) }
        recordedBoundaries.append(try XCTUnwrap(input?["messageID"]?.stringValue))
        result = .null
      case ("POST", "/api/session/ses_test/revert/commit"):
        let index = try XCTUnwrap(
          history.firstIndex { $0["id"]?.stringValue == recordedBoundaries.last })
        history.removeSubrange(index...)
        result = .null
      case ("POST", "/api/session/ses_test/prompt"), ("POST", "/api/session/ses_test/command"):
        if path.hasSuffix("/command") { XCTAssertEqual(input?["name"], .string("review")) }
        let text = try XCTUnwrap(input?["text"]?.stringValue)
        if text == "code" {
          XCTAssertEqual(input?["skills"], .array([.object(["id": .string("remote-skill-id")])]))
        }
        recordedPrompts.append(text)
        history.append([
          "id": .string(UUID().uuidString), "type": .string("user"), "text": .string(text),
        ])
        if !failNextPrompt {
          history.append([
            "id": .string(UUID().uuidString), "type": .string("assistant"),
            "content": .array([.object(["type": .string("text"), "text": .string("New answer")])]),
          ])
        }
        history.append([
          "id": .string(UUID().uuidString), "type": .string("idle"),
          "outcome": .string(failNextPrompt ? "failed" : "succeeded"),
          "error": failNextPrompt
            ? .object(["message": .string("This API key has expired.")]) : .null,
        ])
        failNextPrompt = false
        result = .null
      case ("POST", "/api/experimental/session/ses_test/wait"):
        result = .null
      case ("GET", "/api/session/ses_test/permission"):
        result = .object(["data": .array([])])
      default:
        XCTFail("Unexpected request: \(method) \(path)")
        throw URLError(.unsupportedURL)
      }
      return (200, try JSONEncoder().encode(result))
    }
  }
}

private final class RemoteActionURLProtocol: URLProtocol, @unchecked Sendable {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var endpoints: [String: RemoteActionEndpoint] = [:]
  private let requestLock = NSLock()
  private var stopDiscovery: XCTestExpectation?
  static func install(_ fixture: RemoteActionEndpoint, host: String) {
    lock.withLock { endpoints[host] = fixture }
  }
  static func remove(host: String) {
    lock.withLock { endpoints[host] = nil }
  }
  override class func canInit(with request: URLRequest) -> Bool {
    lock.withLock { endpoints[request.url?.host ?? ""] != nil }
  }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    do {
      let fixture = try Self.lock.withLock {
        try XCTUnwrap(Self.endpoints[request.url?.host ?? ""])
      }
      if request.url?.path == "/api/project", let hold = fixture.takeDiscoveryHold() {
        requestLock.withLock { stopDiscovery = hold.stopped }
        hold.requested.fulfill()
        return
      }
      let (status, data) = try fixture.respond(request)
      let response = try XCTUnwrap(
        HTTPURLResponse(
          url: request.url!, statusCode: status, httpVersion: nil,
          headerFields: ["Content-Type": "application/json"]))
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
    }
  }
  override func stopLoading() {
    let stopped = requestLock.withLock {
      defer { stopDiscovery = nil }
      return stopDiscovery
    }
    stopped?.fulfill()
  }
}
