import AVFoundation
import Foundation
import MaiCore
import MaiOpenAI
import UIKit
import XCTest

@testable import PocketMai

@MainActor
final class OpenAISpeechTests: XCTestCase {
  func testDirectOpenAISelectableBeforeDiscoveryAndWithoutCredentials() async throws {
    let endpoint = OpenAIEndpoint(defaultModel: "gpt-chat")
    XCTAssertTrue(endpoint.isSelectableForSpeech)
    let voices = try await OpenAICompatibleProvider.fetchVoices(endpoint: endpoint)
    XCTAssertEqual(voices, OpenAISpeech.voices)
    XCTAssertFalse(OpenAIEndpoint(isEnabled: false).isSelectableForSpeech)
    XCTAssertFalse(OpenAIEndpoint(kind: .chatGPT).isSelectableForSpeech)
    XCTAssertFalse(OpenAIEndpoint(kind: .systemOne).isSelectableForSpeech)
    let compatible = OpenAIEndpoint(baseURL: "http://localhost:8880/v1")
    XCTAssertTrue(compatible.isSelectableForSpeech)
    XCTAssertEqual(compatible.speechVoices(discovered: ["custom"]), ["custom"])
  }

  func testChatAudioDoesNotAdvertiseDedicatedSpeechEndpoints() throws {
    let endpoint = OpenAIEndpoint(baseURL: "https://example.test/v1")
    let chat = try XCTUnwrap(ModelDescriptor.catalogEntry([
      "id": .string("chat"), "input_modalities": .array([.string("audio")]),
      "output_modalities": .array([.string("audio")]),
    ]))
    let speech = try XCTUnwrap(ModelDescriptor.catalogEntry([
      "id": .string("reader"), "capabilities": .array([.string("tts")]),
    ]))
    let whisper = try XCTUnwrap(ModelDescriptor.catalogEntry(["id": .string("whisper-1")]))
    XCTAssertEqual(endpoint.transcriptionModels([chat, speech, whisper]), ["whisper-1"])
    XCTAssertFalse(endpoint.offersSynthesis(models: [chat, whisper], voices: []))
    XCTAssertTrue(endpoint.offersSynthesis(models: [speech], voices: []))
    XCTAssertTrue(endpoint.offersSynthesis(models: [], voices: ["custom"]))
  }

  func testSwitchingProvidersDoesNotCarryAnUnsupportedVoice() {
    let compatible = OpenAIEndpoint(baseURL: "http://localhost:8880/v1")
    let openAI = OpenAIEndpoint()
    var voice = RoleVoiceSettings()
    voice.selectSpeechProvider(compatible, discovered: ["custom"])
    XCTAssertEqual(voice.openAIVoice, "custom")
    voice.selectSpeechProvider(openAI, discovered: [])
    XCTAssertEqual(voice.openAIEndpointID, openAI.id)
    XCTAssertTrue(OpenAISpeech.voices.contains(voice.openAIVoice))
    voice.openAIVoice = "nova"
    voice.selectSpeechProvider(compatible, discovered: ["nova", "custom"])
    XCTAssertEqual(voice.openAIVoice, "nova")
    voice.selectSpeechProvider(OpenAIEndpoint(baseURL: "http://other.local/v1"), discovered: [])
    XCTAssertEqual(voice.openAIVoice, "")
  }

  func testReturningFromSystemAndRefreshingPreservesCustomVoice() {
    let endpoint = OpenAIEndpoint(baseURL: "http://localhost:8880/v1")
    var voice = RoleVoiceSettings(
      provider: .system, openAIEndpointID: endpoint.id, openAIVoice: "manual-voice")
    voice.selectSpeechProvider(endpoint, discovered: [])
    XCTAssertEqual(voice.openAIVoice, "manual-voice")
    voice.selectSpeechProvider(endpoint, discovered: ["different-voice"])
    XCTAssertEqual(voice.openAIVoice, "manual-voice")
    voice.openAIVoice = "  "
    voice.selectSpeechProvider(endpoint, discovered: ["discovered-voice"])
    XCTAssertEqual(voice.openAIVoice, "discovered-voice")
  }

  func testUnsupportedAndDisabledProvidersCannotReplaceSelection() {
    let endpoint = OpenAIEndpoint()
    var voice = RoleVoiceSettings(
      provider: .openAICompatible, openAIEndpointID: endpoint.id, openAIVoice: "nova")
    let original = voice
    for unavailable in [
      OpenAIEndpoint(kind: .chatGPT), OpenAIEndpoint(kind: .systemOne),
      OpenAIEndpoint(isEnabled: false),
    ] {
      voice.selectSpeechProvider(unavailable, discovered: ["stale-cached-voice"])
      XCTAssertEqual(voice, original)
    }
    XCTAssertEqual(OpenAIEndpoint(kind: .chatGPT).speechVoices(discovered: ["stale"]), [])
  }

  func testUnavailableSpeechFailsBeforeSendingARequest() async throws {
    StubChatEndpoint.install()
    defer { StubChatEndpoint.uninstall() }
    let initialRequests = StubChatEndpoint.requests.count
    for endpoint in [
      OpenAIEndpoint(baseURL: "http://stub.local/v1", apiKey: "unused", kind: .chatGPT),
      OpenAIEndpoint(baseURL: "http://stub.local/v1", kind: .systemOne),
      OpenAIEndpoint(baseURL: "http://stub.local/v1", isEnabled: false),
      OpenAIEndpoint(),
    ] {
      do {
        _ = try await OpenAICompatibleProvider.synthesizeSpeechAudio(
          endpoint: endpoint, input: "Hello", voice: "nova")
        XCTFail("Unavailable providers must not synthesize")
      } catch {
        XCTAssertEqual(error.localizedDescription, endpoint.speechUnavailableReason)
      }
    }
    XCTAssertEqual(StubChatEndpoint.requests.count, initialRequests)
    XCTAssertTrue(
      OpenAIEndpoint(kind: .chatGPT).speechUnavailableReason?.contains("API key") == true)
    XCTAssertNil(OpenAIEndpoint(apiKey: "test-key").speechUnavailableReason)
    XCTAssertNil(
      OpenAIEndpoint(headers: ["authorization": "Bearer test-key"]).speechUnavailableReason)
    XCTAssertNil(OpenAIEndpoint(baseURL: "http://localhost:8880/v1").speechUnavailableReason)
  }

  func testSpeechModelIsIndependentOfChatModel() throws {
    var endpoint = OpenAIEndpoint(defaultModel: "gpt-chat")
    XCTAssertEqual(endpoint.effectiveSpeechModel, "gpt-4o-mini-tts")
    endpoint.speechModel = "tts-1-hd"
    endpoint.defaultModel = "other-chat"
    XCTAssertEqual(endpoint.effectiveSpeechModel, "tts-1-hd")
    XCTAssertFalse(endpoint.speechVoices(discovered: ["marin"]).contains("marin"))
    XCTAssertEqual(
      try JSONDecoder().decode(
        OpenAIEndpoint.self,
        from: JSONEncoder().encode(endpoint)), endpoint)
    let archive = ConfiguredProvider(pocketMai: endpoint)
    XCTAssertEqual(OpenAIEndpoint(archive: archive)?.speechModel, "tts-1-hd")
  }

  func testLegacyEndpointsPreserveCompatibleSpeechWithoutReusingOpenAIChatModel() throws {
    for (url, expected) in [
      ("https://api.openai.com/v1", "gpt-4o-mini-tts"),
      ("http://localhost:8880/v1", "old-model"),
    ] {
      let endpoint = OpenAIEndpoint(baseURL: url, defaultModel: "old-model")
      var json = try XCTUnwrap(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(endpoint)) as? [String: Any])
      json.removeValue(forKey: "speechModel")
      var decoded = try JSONDecoder().decode(
        OpenAIEndpoint.self,
        from: JSONSerialization.data(withJSONObject: json))
      XCTAssertEqual(decoded.effectiveSpeechModel, expected)
      decoded.defaultModel = "new-chat-model"
      XCTAssertEqual(decoded.effectiveSpeechModel, expected)
    }
    let newCompatible = OpenAIEndpoint(
      baseURL: "http://localhost:8880/v1", defaultModel: "chat-model")
    XCTAssertEqual(newCompatible.effectiveSpeechModel, "")
  }

  func testLegacyRoleSettingsAndOfflineSelectionSurvive() throws {
    let id = UUID()
    let legacy = Data(
      """
      {"provider":"openAICompatible","openAIEndpointID":"\(id)","openAIVoice":"nova",
       "language":"es-ES","voiceIdentifier":"system-voice","rate":0.4,"pitch":1.2}
      """.utf8)
    let voice = try JSONDecoder().decode(RoleVoiceSettings.self, from: legacy)
    XCTAssertEqual(voice.openAIEndpointID, id)
    XCTAssertEqual(voice.openAIVoice, "nova")
    XCTAssertEqual(
      try JSONDecoder().decode(
        RoleVoiceSettings.self,
        from: JSONEncoder().encode(voice)), voice)
    let offline = voice.withoutOnlineProvider()
    XCTAssertEqual(offline.provider, .system)
    XCTAssertEqual(offline.openAIVoice, "nova")
    XCTAssertEqual(offline.openAIEndpointID, id)
    XCTAssertEqual(offline.voiceIdentifier, "system-voice")
  }

  func testMissingProviderReportsErrorWithoutSwitchingVoice() {
    let player = TTSPlayer(integratesWithSystemPlayback: false) { _, _, _ in
      XCTFail("Must not synthesize")
      return Data()
    }
    player.speak(
      text: "Hello",
      voice: .init(
        provider: .openAICompatible,
        openAIEndpointID: UUID(), openAIVoice: "nova"), role: .assistant)
    XCTAssertFalse(player.isSpeaking)
    XCTAssertTrue(player.errorMessage?.contains("missing or disabled") == true)
  }

  func testPreviewMessageQueueAndToolUseSelectedVoiceAndSpeechModel() async throws {
    let endpoint = OpenAIEndpoint(defaultModel: "chat-only", speechModel: "tts-1-hd")
    let voice = RoleVoiceSettings(
      provider: .openAICompatible, openAIEndpointID: endpoint.id, openAIVoice: "nova")
    var calls: [(String, String)] = []
    let player = TTSPlayer(integratesWithSystemPlayback: false) { endpoint, _, voice in
      calls.append((endpoint.effectiveSpeechModel, voice))
      throw ChatProviderError.providerHTTPError(statusCode: 429, message: "Quota exceeded")
    }
    for entry in 0..<4 {
      switch entry {
      case 0:
        player.speak(
          text: "Preview", voice: voice, role: .assistant, tag: "settings-test:assistant",
          openAIEndpoints: [endpoint])
      case 1:
        player.enqueue(
          text: "Live sentence", voice: voice, role: .assistant, openAIEndpoints: [endpoint])
      case 2:
        player.speakFromHere(
          messages: [ChatMessage(role: .assistant, text: "Read aloud")],
          voices: VoiceSettings(user: voice, assistant: voice), openAIEndpoints: [endpoint])
      default:
        var settings = NativeToolSettings.defaults
        settings.voices.assistant = voice
        _ = TextToSpeechTool.speak(
          arguments: ["text": .string("Tool speech")], settings: settings,
          openAIEndpoints: [endpoint], player: player)
      }
      for _ in 0..<100 where player.isSpeaking { await Task.yield() }
      XCTAssertFalse(player.isSpeaking)
      XCTAssertTrue(player.errorMessage?.contains("Quota exceeded") == true)
    }
    XCTAssertEqual(calls.map { $0.0 }, Array(repeating: "tts-1-hd", count: 4))
    XCTAssertEqual(calls.map { $0.1 }, Array(repeating: "nova", count: 4))
  }

  func testCancellationAndPauseDuringSynthesis() async throws {
    let endpoint = OpenAIEndpoint()
    let voice = RoleVoiceSettings(
      provider: .openAICompatible, openAIEndpointID: endpoint.id, openAIVoice: "coral")
    var calls = 0
    let player = TTSPlayer(integratesWithSystemPlayback: false) { _, _, _ in
      calls += 1
      try await Task.sleep(for: .seconds(30))
      return Data()
    }
    player.speak(text: "Hello", voice: voice, role: .assistant, openAIEndpoints: [endpoint])
    player.pause()
    XCTAssertTrue(player.isPaused)
    player.resume()
    XCTAssertFalse(player.isPaused)
    player.stop()
    await Task.yield()
    XCTAssertFalse(player.isSpeaking)
    XCTAssertNil(player.errorMessage)
    XCTAssertEqual(calls, 0, "Stopping before synthesis starts must not send a request")
  }

  func testPlaybackControlsKeepPauseStateAndQueuedMessages() async throws {
    let synthesizer = PlaybackSpeechSynthesizer()
    let player = TTSPlayer(
      integratesWithSystemPlayback: false, synthesizer: synthesizer)
    defer { player.stop() }
    let messageID = UUID()
    player.speak(text: "First message.", voice: .defaults, role: .assistant, messageID: messageID)
    player.enqueue(text: "Second message.", voice: .defaults, role: .assistant)
    let original = try XCTUnwrap(synthesizer.utterances.last)

    player.toggleMute()
    XCTAssertTrue(player.isMuted)
    XCTAssertEqual(synthesizer.utterances.last?.volume, 0)
    XCTAssertEqual(player.currentMessageID, messageID)
    XCTAssertFalse(player.isPaused)

    player.pause()
    // Changing controls immediately after Pause must not resume the message.
    player.rewind()
    player.changeLanguage("es_ES")
    player.toggleMute()
    XCTAssertTrue(player.isPaused)
    XCTAssertFalse(player.isMuted)
    XCTAssertNil(synthesizer.activeUtterance, "Playback controls must not resume paused speech")
    XCTAssertEqual(player.currentVoice?.language, "es-ES")
    XCTAssertEqual(player.currentVoice?.voiceIdentifier, "")

    // A callback already dispatched by the old utterance must not finish the replacement.
    player.speechSynthesizer(synthesizer, didFinish: original)
    player.resume()
    XCTAssertEqual(synthesizer.utterances.last?.speechString, "First message.")
    XCTAssertEqual(synthesizer.utterances.last?.volume, 1)
    let next = expectation(description: "Next queued message starts")
    synthesizer.onSpeak = { utterance in
      XCTAssertEqual(utterance.speechString, "Second message.")
      next.fulfill()
    }
    synthesizer.finish()
    await fulfillment(of: [next], timeout: 5)
    XCTAssertEqual(player.currentText, "Second message.")
    XCTAssertEqual(player.currentVoice, .defaults, "Language changes apply only to the current message")

    let stopped = expectation(description: "Queue finishes")
    let stopObservation = player.$isSpeaking.sink { if !$0 { stopped.fulfill() } }
    synthesizer.finish()
    await fulfillment(of: [stopped], timeout: 5)
    stopObservation.cancel()
    XCTAssertNil(player.currentMessageID)
    XCTAssertNil(player.currentVoice)
  }

  func testMessageLanguageChoiceUsesSystemSpeechWithoutChangingSavedVoice() async {
    let synthesizer = PlaybackSpeechSynthesizer()
    let player = TTSPlayer(
      integratesWithSystemPlayback: false, synthesizer: synthesizer
    ) { _, _, _ in
      XCTFail("An explicit language must use system speech")
      return Data()
    }
    defer { player.stop() }
    let voice = RoleVoiceSettings(
      provider: .openAICompatible, language: "en-US", voiceIdentifier: "saved-voice",
      openAIEndpointID: UUID(), openAIVoice: "nova", rate: 0.4, pitch: 1.2)
    let message = ChatMessage(role: .assistant, text: "Bonjour.")
    player.speak(
      text: message.text, voice: voice, language: "fr_FR", role: .assistant,
      messageID: message.id)
    XCTAssertEqual(synthesizer.utterances.last?.speechString, message.text)
    XCTAssertEqual(player.currentMessageID, message.id)
    XCTAssertEqual(player.currentVoice?.provider, .system)
    XCTAssertEqual(player.currentVoice?.language, "fr-FR")
    XCTAssertEqual(player.currentVoice?.voiceIdentifier, "")
    XCTAssertEqual(player.currentVoice?.rate, voice.rate)
    XCTAssertEqual(player.currentVoice?.pitch, voice.pitch)
    XCTAssertNil(player.errorMessage)

    let stopped = expectation(description: "Only the selected message is spoken")
    let observation = player.$isSpeaking.sink { if !$0 { stopped.fulfill() } }
    synthesizer.finish()
    await fulfillment(of: [stopped], timeout: 5)
    observation.cancel()

    // The next request without a language still uses the configured provider.
    player.speak(text: "Use my saved voice.", voice: voice, role: .assistant)
    XCTAssertTrue(player.errorMessage?.contains("missing or disabled") == true)
    XCTAssertFalse(player.isSpeaking)
  }

  func testSpeechMenuLanguageStartsSelectedScopeAndDismisses() throws {
    var spoken: [String?] = []
    var queued: [String?] = []
    let menu = MessageActionMenus.speech(
      onSpeakMessage: { spoken.append($0) }, onSpeakFromHere: { queued.append($0) })
    for (index, title) in ["Only This Message", "All Messages From Here"].enumerated() {
      let scope = try XCTUnwrap(menu.children.compactMap { $0 as? UIMenu }.first { $0.title == title })
      let language = try XCTUnwrap(scope.children.compactMap { $0 as? UIAction }.first {
        $0.title == "System Default"
      })
      XCTAssertFalse(language.attributes.contains(.keepsMenuPresented))
      let button = UIButton(type: .system)
      button.addAction(language, for: .touchUpInside)
      button.sendActions(for: .touchUpInside)
      XCTAssertEqual(spoken, [""])
      XCTAssertEqual(queued, index == 0 ? [] : [""])
    }
  }

  func testRecentSpeechLanguagesPersistWithoutDuplicates() throws {
    let suite = "SpeechRecents-\(UUID().uuidString)"
    let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let player = TTSPlayer(
      integratesWithSystemPlayback: false, synthesizer: PlaybackSpeechSynthesizer(),
      preferences: preferences)
    defer { player.stop() }
    player.speak(text: "Hello.", voice: .defaults, language: "es_ES", role: .assistant)
    player.changeLanguage("fr-FR")
    player.changeLanguage("ca-ES")
    player.changeLanguage("fr_FR")
    player.changeLanguage("de-DE")
    player.changeLanguage("")
    XCTAssertEqual(player.recentLanguages, ["de-DE", "fr-FR", "ca-ES"])
    let restored = TTSPlayer(integratesWithSystemPlayback: false, preferences: preferences)
    XCTAssertEqual(restored.recentLanguages, player.recentLanguages)
  }

  func testPlaybackSpeedPreservesPauseAndQueue() async throws {
    let suite = "SpeechSpeed-\(UUID().uuidString)"
    let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let synthesizer = PlaybackSpeechSynthesizer()
    let player = TTSPlayer(
      integratesWithSystemPlayback: false, synthesizer: synthesizer, preferences: preferences)
    defer { player.stop() }
    let voice = RoleVoiceSettings(rate: 0.4, pitch: 1.2)
    player.speak(text: "First.", voice: voice, role: .assistant)
    player.enqueue(text: "Second.", voice: voice, role: .assistant)
    player.changePlaybackRate(1.5)
    XCTAssertEqual(try XCTUnwrap(synthesizer.utterances.last).rate, 0.6, accuracy: 0.001)
    player.pause()
    player.changePlaybackRate(2)
    XCTAssertTrue(player.isPaused)
    XCTAssertNil(synthesizer.activeUtterance)
    player.resume()
    XCTAssertEqual(try XCTUnwrap(synthesizer.utterances.last).rate, 0.8, accuracy: 0.001)
    XCTAssertEqual(synthesizer.utterances.last?.pitchMultiplier, 1.2)
    let next = expectation(description: "The queued message keeps the selected speed")
    synthesizer.onSpeak = { utterance in
      XCTAssertEqual(utterance.speechString, "Second.")
      XCTAssertEqual(utterance.rate, 0.8, accuracy: 0.001)
      next.fulfill()
    }
    synthesizer.finish()
    await fulfillment(of: [next], timeout: 5)
    let restored = TTSPlayer(integratesWithSystemPlayback: false, preferences: preferences)
    XCTAssertEqual(restored.playbackRate, 2)
    player.changePlaybackRate(.nan)
    XCTAssertEqual(player.playbackRate, 2)
  }

  func testMessageLanguageChoiceAppliesToEveryQueuedMessage() async {
    let synthesizer = PlaybackSpeechSynthesizer()
    let player = TTSPlayer(
      integratesWithSystemPlayback: false, synthesizer: synthesizer)
    defer { player.stop() }
    let messages = [
      ChatMessage(role: .user, text: "Hola."),
      ChatMessage(role: .tool, text: "Do not read tool output."),
      ChatMessage(role: .assistant, text: "Buenos días."),
    ]
    let voices = VoiceSettings(
      user: .init(language: "en-US", rate: 0.4),
      assistant: .init(provider: .openAICompatible, openAIEndpointID: UUID(), openAIVoice: "nova"))
    player.speakFromHere(messages: messages, voices: voices, language: "es_ES")
    XCTAssertEqual(player.currentMessageID, messages[0].id)
    XCTAssertEqual(synthesizer.utterances.last?.speechString, "Hola.")
    XCTAssertEqual(player.currentVoice?.language, "es-ES")
    XCTAssertEqual(player.currentVoice?.rate, voices.user.rate)

    let next = expectation(description: "The assistant uses the chosen language too")
    synthesizer.onSpeak = { utterance in
      XCTAssertEqual(utterance.speechString, "Buenos días.")
      next.fulfill()
    }
    synthesizer.finish()
    await fulfillment(of: [next], timeout: 5)
    XCTAssertEqual(player.currentMessageID, messages[2].id)
    XCTAssertEqual(player.currentVoice?.provider, .system)
    XCTAssertEqual(player.currentVoice?.language, "es-ES")
    XCTAssertEqual(player.currentVoice?.voiceIdentifier, "")
    XCTAssertNil(player.errorMessage)
  }

  func testLanguageChangeFollowsQueuedAndIncomingSentencesOfOneReply() async {
    let synth = PlaybackSpeechSynthesizer()
    let player = TTSPlayer(integratesWithSystemPlayback: false, synthesizer: synth)
    defer { player.stop() }
    let id = UUID()
    let voice = RoleVoiceSettings(language: "es-ES")
    player.enqueue(text: "Un.", voice: voice, role: .assistant, messageID: id)
    player.enqueue(text: "Deux.", voice: voice, role: .assistant, messageID: id)
    player.changeLanguage("fr-FR")
    XCTAssertEqual(player.currentVoice?.language, "fr-FR")
    player.enqueue(text: "Trois.", voice: voice, role: .assistant, messageID: id)
    player.enqueue(text: "Otro turno.", voice: voice, role: .assistant, messageID: UUID())
    for language in ["fr-FR", "fr-FR", "es-ES"] {
      let next = expectation(description: "Next sentence in \(language)")
      synth.onSpeak = { _ in next.fulfill() }
      synth.finish()
      await fulfillment(of: [next], timeout: 5)
      XCTAssertEqual(player.currentVoice?.language, language)
    }
  }

  func testChangingLanguageCancelsProviderChunksAndKeepsNextMessage() async throws {
    let endpoint = OpenAIEndpoint()
    let voice = RoleVoiceSettings(
      provider: .openAICompatible, openAIEndpointID: endpoint.id, openAIVoice: "coral")
    let synthesizer = PlaybackSpeechSynthesizer()
    let started = expectation(description: "Provider synthesis starts")
    let cancelled = expectation(description: "Provider synthesis is cancelled")
    let player = TTSPlayer(
      integratesWithSystemPlayback: false, synthesizer: synthesizer
    ) { _, _, _ in
      started.fulfill()
      do {
        try await Task.sleep(for: .seconds(30))
        XCTFail("The replaced provider request must be cancelled")
      } catch {
        cancelled.fulfill()
        throw error
      }
      return Data()
    }
    defer { player.stop() }
    // Just over the provider's chunk limit, so a stale chunk would play next.
    let text = String(repeating: "a", count: 2_001)
    player.speak(text: text, voice: voice, role: .assistant, openAIEndpoints: [endpoint])
    player.enqueue(text: "Next message.", voice: .defaults, role: .assistant)
    await fulfillment(of: [started], timeout: 5)
    player.changeLanguage("fr-FR")
    await fulfillment(of: [cancelled], timeout: 5)
    XCTAssertEqual(synthesizer.utterances.last?.speechString, text)
    XCTAssertEqual(player.currentVoice?.provider, .system)
    XCTAssertEqual(player.currentVoice?.language, "fr-FR")
    XCTAssertNil(player.errorMessage)

    let next = expectation(description: "Later message survives language change")
    synthesizer.onSpeak = { utterance in
      XCTAssertEqual(utterance.speechString, "Next message.")
      next.fulfill()
    }
    synthesizer.finish()
    await fulfillment(of: [next], timeout: 5)
  }

  func testAppSpeechRequestDoesNotUseChatModel() async throws {
    StubChatEndpoint.install()
    defer { StubChatEndpoint.uninstall() }
    StubChatEndpoint.script = { _ in
      (["error": ["message": "Mock synthesis error"]], 0)
    }
    let endpoint = OpenAIEndpoint(
      baseURL: "http://stub.local/v1", apiKey: "mock-key",
      defaultModel: "chat-only", speechModel: "gpt-4o-mini-tts")
    do {
      _ = try await OpenAICompatibleProvider.synthesizeSpeechAudio(
        endpoint: endpoint, input: "Hello", voice: "cedar")
      XCTFail("Expected mocked synthesis error")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("Mock synthesis error"))
    }
    let request = try XCTUnwrap(StubChatEndpoint.requests.last)
    XCTAssertEqual(request["model"] as? String, "gpt-4o-mini-tts")
    XCTAssertEqual(request["voice"] as? String, "cedar")
    XCTAssertEqual(request["response_format"] as? String, "wav")
  }

  func testPausedSynthesisWaitsForResumeAndFinishesQueuedAudio() async throws {
    try requireAudioPlayback()
    let endpoint = OpenAIEndpoint()
    let voice = RoleVoiceSettings(
      provider: .openAICompatible, openAIEndpointID: endpoint.id, openAIVoice: "coral")
    let started = expectation(description: "Synthesis started")
    var continuation: CheckedContinuation<Data, Error>?
    var calls: [String] = []
    let audio = Self.silentWAV()
    let player = TTSPlayer { _, text, _ in
      calls.append(text)
      if calls.count == 1 {
        return try await withCheckedThrowingContinuation { pending in
          continuation = pending
          started.fulfill()
        }
      }
      return audio
    }
    defer { player.stop() }
    player.speak(text: "First.", voice: voice, role: .assistant, openAIEndpoints: [endpoint])
    player.enqueue(text: "Second.", voice: voice, role: .assistant, openAIEndpoints: [endpoint])
    await fulfillment(of: [started], timeout: 2)
    player.pause()
    continuation?.resume(returning: audio)
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertTrue(player.isPaused)
    XCTAssertTrue(player.isSpeaking)
    XCTAssertNil(player.errorMessage)
    XCTAssertEqual(calls, ["First."])
    player.resume()
    for _ in 0..<300 where player.isSpeaking { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertFalse(player.isSpeaking)
    XCTAssertNil(player.errorMessage)
    XCTAssertEqual(calls, ["First.", "Second."])
  }

  func testLongReadAloudUsesExistingQueueInOrder() async throws {
    try requireAudioPlayback()
    let endpoint = OpenAIEndpoint(defaultModel: "chat", speechModel: "gpt-4o-mini-tts")
    let voice = RoleVoiceSettings(
      provider: .openAICompatible, openAIEndpointID: endpoint.id, openAIVoice: "marin")
    let text = String(repeating: "A long spoken sentence. ", count: 180)
    var inputs: [String] = []
    let audio = Self.silentWAV()
    let player = TTSPlayer { endpoint, input, selectedVoice in
      XCTAssertEqual(endpoint.effectiveSpeechModel, "gpt-4o-mini-tts")
      XCTAssertEqual(selectedVoice, "marin")
      inputs.append(input)
      return audio
    }
    defer { player.stop() }
    player.speak(
      text: text, voice: voice, role: .assistant,
      openAIEndpoints: [endpoint], skipTechnicalContent: false)
    let finished = expectation(description: "All speech chunks finished")
    let observation = player.$isSpeaking.sink { speaking in
      if !speaking { finished.fulfill() }
    }
    defer { observation.cancel() }
    await fulfillment(of: [finished], timeout: 30)
    XCTAssertFalse(player.isSpeaking)
    XCTAssertNil(player.errorMessage)
    XCTAssertGreaterThan(inputs.count, 1)
    XCTAssertEqual(inputs.joined(), text.trimmingCharacters(in: .whitespacesAndNewlines))
    XCTAssertTrue(inputs.allSatisfy { $0.utf8.count <= 2_000 })
  }

  func testMalformedAudioStopsQueueWithVisibleError() async throws {
    let endpoint = OpenAIEndpoint()
    let voice = RoleVoiceSettings(
      provider: .openAICompatible, openAIEndpointID: endpoint.id, openAIVoice: "nova")
    var calls = 0
    let player = TTSPlayer(integratesWithSystemPlayback: false) { _, _, _ in
      calls += 1
      return Data("not audio".utf8)
    }
    player.speak(text: "First", voice: voice, role: .assistant, openAIEndpoints: [endpoint])
    player.enqueue(text: "Second", voice: voice, role: .assistant, openAIEndpoints: [endpoint])
    for _ in 0..<100 where player.isSpeaking { await Task.yield() }
    XCTAssertFalse(player.isSpeaking)
    XCTAssertEqual(calls, 1)
    XCTAssertTrue(player.errorMessage?.contains("could not be played") == true)
  }

  private static func silentWAV() -> Data {
    let samples = 4_800  // 0.2 seconds at 24 kHz, mono 16-bit PCM.
    var data = Data()
    func ascii(_ text: String) { data.append(contentsOf: text.utf8) }
    func uint16(_ value: UInt16) {
      var littleEndian = value.littleEndian
      withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
    func uint32(_ value: UInt32) {
      var littleEndian = value.littleEndian
      withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
    ascii("RIFF")
    uint32(UInt32(36 + samples * 2))
    ascii("WAVEfmt ")
    uint32(16)
    uint16(1)
    uint16(1)
    uint32(24_000)
    uint32(48_000)
    uint16(2)
    uint16(16)
    ascii("data")
    uint32(UInt32(samples * 2))
    data.append(Data(count: samples * 2))
    return data
  }

  private func requireAudioPlayback() throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["PMAI_TEST_AUDIO_PLAYBACK"] == "1",
      "Real audio playback requires PMAI_TEST_AUDIO_PLAYBACK=1 and a working audio service")
  }

}

/// Drives speech completion explicitly without a voice service or audio hardware.
final class PlaybackSpeechSynthesizer: AVSpeechSynthesizer {
  var utterances: [AVSpeechUtterance] = []
  var activeUtterance: AVSpeechUtterance?
  var onSpeak: ((AVSpeechUtterance) -> Void)?

  override var isSpeaking: Bool { activeUtterance != nil }

  override func speak(_ utterance: AVSpeechUtterance) {
    activeUtterance = utterance
    utterances.append(utterance)
    onSpeak?(utterance)
  }

  override func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
    guard let utterance = activeUtterance else { return false }
    activeUtterance = nil
    delegate?.speechSynthesizer?(self, didCancel: utterance)
    return true
  }

  override func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
    guard let utterance = activeUtterance else { return false }
    delegate?.speechSynthesizer?(self, didPause: utterance)
    return true
  }

  func finish() {
    guard let utterance = activeUtterance else { return }
    activeUtterance = nil
    delegate?.speechSynthesizer?(self, didFinish: utterance)
  }
}
