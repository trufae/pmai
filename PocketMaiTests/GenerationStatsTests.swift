import MaiCore
import XCTest

@testable import PocketMai

@MainActor
final class GenerationStatsTests: XCTestCase {
  private let start = Date(timeIntervalSince1970: 1_000)

  func testIncognitoTurnDoesNotExposeSavedPromptOrRecordChatTelemetry() {
    var settings = AppSettings()
    settings.memory = "Saved personal notes"
    settings.systemPrompts = [.init(name: "Saved assistant", text: "Saved custom instructions")]
    var conversation = Conversation()
    conversation.enabledTools.insert(.memory)
    conversation.messages = [ChatMessage(role: .user, text: "Private question")]
    let messageID = UUID()
    let request = ChatCompletionRequest(conversation: conversation, settings: settings,
      context: "", assistantMessageID: messageID)
    let stats = GenerationStats(providerLabel: "Incognito fixture", modelID: "test",
      inputTokens: 10, outputTokens: 10, receivedTextTokens: 10)
    IncognitoChat.$active.withValue(true) {
      XCTAssertEqual(PromptComposer.systemPrompt(settings: settings, conversation: conversation),
        IncognitoChat.instructions)
      UsageStatsStore.recordContext(.init(usedTokens: 20), request: request)
      UsageStatsStore.record(stats, assistantMessageID: messageID)
    }
    XCTAssertNil(UsageStatsStore.shared.contexts[conversation.id])
    XCTAssertNil(UsageStatsStore.shared.pendingStats(for: messageID))
    XCTAssertFalse(UsageStatsStore.shared.totals.contains { $0.providerLabel == "Incognito fixture" })
  }

  @MainActor
  func testContextLimitAndTelemetry() throws {
    var conversation = Conversation()
    conversation.contextWindowTokens = 4096
    let assistant = ChatMessage(role: .assistant, text: "")
    conversation.messages = [ChatMessage(role: .user, text: "task"), assistant]
    let saved = try JSONEncoder().encode(conversation)
    XCTAssertEqual(try JSONDecoder().decode(Conversation.self, from: saved).contextWindowTokens, 4096)
    let request = ChatCompletionRequest(conversation: conversation, settings: AppSettings(), context: "", assistantMessageID: assistant.id)
    let snapshot = UsageStatsStore.ChatContextSnapshot(usage: .init(usedTokens: 1000, windowTokens: 4096), request: request)
    XCTAssertTrue(snapshot.matches(conversation, settings: request.settings))
    conversation.toolsEnabled.toggle()
    XCTAssertFalse(snapshot.matches(conversation, settings: request.settings))
    conversation.toolsEnabled.toggle()
    conversation.messages[0].text = "edited task"
    XCTAssertFalse(snapshot.matches(conversation, settings: request.settings))
    conversation.messages.removeAll()
    XCTAssertFalse(snapshot.matches(conversation, settings: request.settings))
  }

  func testReportedContextCapacitySurvivesFinalResponseAndStorage() throws {
    let streamed = ContextUsage(usedTokens: 18_000, windowTokens: 128_000, isEstimated: false)
    for reported in [nil, ContextUsage(usedTokens: 19_000, isEstimated: false)] {
      let accumulator = CoreProviderEventAccumulator(onUpdate: { _ in })
      accumulator.consume(.contextUsage(streamed))
      accumulator.consume(.usage(.init(inputTokens: 100, outputTokens: 20)))
      let result = try accumulator.finish(response: .init(
        message: .assistant("Hello"), contextUsage: reported))
      let usage = try XCTUnwrap(result.contextUsage)
      var conversation = Conversation()
      let assistant = ChatMessage(role: .assistant, text: "Hello")
      conversation.messages = [ChatMessage(role: .user, text: "hi"), assistant]
      let request = ChatCompletionRequest(
        conversation: conversation, settings: AppSettings(), context: "", assistantMessageID: assistant.id)
      UsageStatsStore.recordContext(usage, request: request, assistantText: result.content)
      let stored = try XCTUnwrap(UsageStatsStore.shared.contexts[conversation.id])
      XCTAssertTrue(stored.matches(conversation, settings: request.settings))
      XCTAssertEqual(stored.usage.usedTokens, reported?.usedTokens ?? streamed.usedTokens)
      XCTAssertEqual(stored.usage.windowTokens, 128_000)
      XCTAssertFalse(stored.usage.isEstimated)
    }
  }

  func testLiveReasoningRateExcludesHistoryAndStopsWithTheReasoning() {
    var rate = ReasoningGenerationRate()
    rate.observe(characterCount: 4_000, at: start)
    XCTAssertNil(rate.tokensPerSecond)
    rate.observe(characterCount: 4_080, at: start.addingTimeInterval(1))
    rate.observe(characterCount: 4_160, at: start.addingTimeInterval(2))
    XCTAssertEqual(rate.tokensPerSecond ?? -1, 20, accuracy: 0.001)
    // Re-rendering during tool work must not reduce the displayed generation speed.
    rate.observe(characterCount: 4_160, at: start.addingTimeInterval(20))
    XCTAssertEqual(rate.tokensPerSecond ?? -1, 20, accuracy: 0.001)
    rate.observe(characterCount: 10, at: start.addingTimeInterval(21))
    XCTAssertNil(rate.tokensPerSecond)
  }

  func testLiveReasoningBurstDoesNotInventAHighSpeed() {
    var rate = ReasoningGenerationRate()
    rate.observe(characterCount: 0, at: start)
    rate.observe(characterCount: 400, at: start.addingTimeInterval(0.01))
    rate.observe(characterCount: 800, at: start.addingTimeInterval(0.02))
    XCTAssertNil(rate.tokensPerSecond)
  }

  func testStreamedTimingSplitsPromptAndGeneration() {
    var observation = StreamTimingObservation(requestStart: start)
    observation.noteTokenChunk(at: start.addingTimeInterval(0.8))
    observation.noteTokenChunk(at: start.addingTimeInterval(2.0))
    observation.noteTokenChunk(at: start.addingTimeInterval(4.5))
    observation.noteTokenChunk(at: start.addingTimeInterval(6.8))

    let resolved = GenerationStats.resolveTiming(
      observation, end: start.addingTimeInterval(7.1))

    XCTAssertEqual(resolved.firstTokenSeconds ?? -1, 0.8, accuracy: 0.0001)
    XCTAssertEqual(resolved.promptSeconds, 0.8, accuracy: 0.0001)
    // First→last token window; the trailing usage/[DONE] wait is excluded.
    XCTAssertEqual(resolved.generationSeconds, 6.0, accuracy: 0.0001)
  }

  func testBurstDeliveryFallsBackToTotalWallTime() {
    // A local endpoint can hand over the whole SSE body in one network burst.
    // Dividing tokens by the near-zero first→last window would report absurd
    // speeds (thousands of tok/s), so total wall time must be used instead.
    var observation = StreamTimingObservation(requestStart: start)
    observation.noteTokenChunk(at: start.addingTimeInterval(9.98))
    observation.noteTokenChunk(at: start.addingTimeInterval(9.99))

    let resolved = GenerationStats.resolveTiming(
      observation, end: start.addingTimeInterval(10.0))

    XCTAssertEqual(resolved.promptSeconds, 0)
    XCTAssertEqual(resolved.generationSeconds, 10.0, accuracy: 0.0001)
    // Time to first byte of the answer is still real and worth reporting.
    XCTAssertEqual(resolved.firstTokenSeconds ?? -1, 9.98, accuracy: 0.0001)
  }

  func testShortWindowWithManyChunksStillFallsBack() {
    var observation = StreamTimingObservation(requestStart: start)
    for offset in stride(from: 5.00, through: 5.10, by: 0.01) {
      observation.noteTokenChunk(at: start.addingTimeInterval(offset))
    }

    let resolved = GenerationStats.resolveTiming(
      observation, end: start.addingTimeInterval(5.2))

    XCTAssertEqual(resolved.promptSeconds, 0)
    XCTAssertEqual(resolved.generationSeconds, 5.2, accuracy: 0.0001)
  }

  func testNonStreamingUsesTotalWallTimeWithoutFirstToken() {
    let observation = StreamTimingObservation(requestStart: start)

    let resolved = GenerationStats.resolveTiming(
      observation, end: start.addingTimeInterval(3.0))

    XCTAssertNil(resolved.firstTokenSeconds)
    XCTAssertEqual(resolved.promptSeconds, 0)
    XCTAssertEqual(resolved.generationSeconds, 3.0, accuracy: 0.0001)
  }

  func testResolvedRateStaysPlausibleForBurstDelivery() {
    // 500 tokens generated over 10s but delivered all at once must read as
    // ~50 tok/s, never tokens divided by the burst window.
    var observation = StreamTimingObservation(requestStart: start)
    observation.noteTokenChunk(at: start.addingTimeInterval(9.95))
    observation.noteTokenChunk(at: start.addingTimeInterval(10.0))
    let resolved = GenerationStats.resolveTiming(
      observation, end: start.addingTimeInterval(10.0))

    let stats = GenerationStats(
      providerLabel: "Ollama",
      modelID: "llama3",
      inputTokens: 100,
      outputTokens: 500,
      promptSeconds: resolved.promptSeconds,
      generationSeconds: resolved.generationSeconds,
      firstTokenSeconds: resolved.firstTokenSeconds)

    XCTAssertEqual(stats.tokensPerSecond ?? -1, 50.0, accuracy: 0.01)
  }

  func testTokensPerSecondIncludesReasoningAndIgnoresTextEstimate() {
    let stats = GenerationStats(
      providerLabel: "p",
      modelID: "m",
      outputTokens: 300,
      receivedTextTokens: 5,
      reasoningTokens: 100,
      generationSeconds: 10)

    XCTAssertEqual(stats.tokensPerSecond ?? -1, 30.0, accuracy: 0.0001)
  }

  func testTokensPerSecondIsNilWithoutDuration() {
    let stats = GenerationStats(
      providerLabel: "p",
      modelID: "m",
      outputTokens: 300,
      generationSeconds: 0)

    XCTAssertNil(stats.tokensPerSecond)
  }

  func testMergeKeepsEarliestFirstTokenSeconds() {
    var first = GenerationStats(
      providerLabel: "p", modelID: "m", outputTokens: 10, firstTokenSeconds: 0.9)
    let second = GenerationStats(
      providerLabel: "p", modelID: "m", outputTokens: 20, firstTokenSeconds: 0.2)

    first.merge(second)

    XCTAssertEqual(first.firstTokenSeconds ?? -1, 0.9, accuracy: 0.0001)
    XCTAssertEqual(first.outputTokens, 30)

    var missing = GenerationStats(providerLabel: "p", modelID: "m", outputTokens: 5)
    missing.merge(second)
    XCTAssertEqual(missing.firstTokenSeconds ?? -1, 0.2, accuracy: 0.0001)
  }

  func testModelTotalsDecodeWithoutFirstTokenFields() throws {
    // Totals persisted by earlier app versions have no first-token keys.
    let legacy = """
      {"providerLabel":"Ollama","modelID":"llama3","inputTokens":10,
       "outputTokens":20,"cachedTokens":0,"promptSeconds":1,
       "generationSeconds":2,"callCount":1,"estimatedCallCount":0,
       "lastUsedAt":0}
      """
    let decoded = try JSONDecoder().decode(
      UsageStatsStore.ModelTotals.self, from: Data(legacy.utf8))

    XCTAssertNil(decoded.lastFirstTokenSeconds)
    XCTAssertNil(decoded.averageFirstTokenSeconds)
    XCTAssertEqual(decoded.outputTokens, 20)
  }

  func testModelTotalsAverageFirstTokenSeconds() {
    var totals = UsageStatsStore.ModelTotals(providerLabel: "p", modelID: "m")
    totals.firstTokenSecondsTotal = 3.0
    totals.firstTokenSampleCount = 2

    XCTAssertEqual(totals.averageFirstTokenSeconds ?? -1, 1.5, accuracy: 0.0001)
  }
}
