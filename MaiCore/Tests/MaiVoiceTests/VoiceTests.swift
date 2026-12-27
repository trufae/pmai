import MaiCore
import XCTest

@testable import MaiVoice

final class VoiceTests: XCTestCase {
  func testLegacySettingsAndPartialVoiceConfiguration() throws {
    let config = try JSONDecoder().decode(
      MaiConfiguration.self,
      from: Data(#"{"voice":{"language":"ca-ES","mode":"walkie-talkie"}}"#.utf8))
    XCTAssertEqual(config.voice.language, "ca-ES")
    XCTAssertEqual(config.voice.mode, .walkieTalkie)
    XCTAssertEqual(config.voice.input, "system")
    try config.voice.validate()
    XCTAssertEqual(
      try JSONDecoder().decode(MaiConfiguration.self, from: Data("{}".utf8)).voice.output, "system")
    XCTAssertEqual(
      try JSONDecoder().decode(MaiConfiguration.self, from: JSONEncoder().encode(config)), config)
  }
  func testSentenceStreamingAndSpeechFiltering() {
    var buffer = VoiceSentenceBuffer()
    XCTAssertEqual(buffer.append("Done. Next"), ["Done."])
    XCTAssertEqual(buffer.append(" sentence! "), ["Next sentence!"])
    XCTAssertEqual(buffer.finish(), [])
    var url = VoiceSentenceBuffer()
    XCTAssertEqual(url.append("See https://example."), [])
    XCTAssertEqual(url.append("org/a. Then continue. "), ["See", "Then continue."])
    XCTAssertEqual(
      VoiceSentenceBuffer.speechText("**Read** [this](https://example.org) and 123456789 now."),
      "Read this and now.")
  }
  func testInvalidSettingsRejected() {
    var config = ConfiguredVoice()
    config.silenceSeconds = .infinity
    XCTAssertThrowsError(try config.validate())
  }
}

@MainActor private final class TestInput: VoiceInputProvider {
  var receive: (@Sendable (VoiceInputEvent) -> Void)?
  var starts = 0
  var finishes = 0
  var text = "hello from the microphone"
  var endDuringStart = false
  var delayFinish = false
  var pendingFinish: CheckedContinuation<String, Never>?
  func start(receive: @escaping @Sendable (VoiceInputEvent) -> Void) async throws {
    starts += 1
    self.receive = receive
    if endDuringStart {
      receive(.ended)
      try await Task.sleep(for: .milliseconds(20))
    }
  }
  func finish() async throws -> String {
    finishes += 1
    if delayFinish { return await withCheckedContinuation { pendingFinish = $0 } }
    return text
  }
  func stop() { receive = nil }
}

@MainActor private final class TestOutput: VoiceOutputProvider {
  var spoken: [String] = []
  var stopped = false
  var holdPlayback = false
  func speak(_ text: String) async throws {
    stopped = false
    spoken.append(text)
    if holdPlayback { try await Task.sleep(for: .seconds(60)) }
  }
  func stop() { stopped = true }
}

private final class TestSubmissions: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String] = []
  private var tokens: [UUID] = []
  var lastToken: UUID? { lock.withLock { tokens.last } }
  var texts: [String] { lock.withLock { values } }
  func append(_ value: String) { lock.withLock { values.append(value) } }
  func append(_ token: UUID, _ value: String) {
    lock.withLock {
      tokens.append(token)
      values.append(value)
    }
  }
}

extension VoiceTests {
  @MainActor func testOneShotListeningCompletesAnEmptyCapture() async throws {
    // A webxdc listen() promise must finish on silence instead of restarting forever.
    let input = TestInput()
    input.text = ""
    let submitted = expectation(description: "Empty recording returned to the caller")
    let session = VoiceSession(settings: .init(), input: input, output: TestOutput(),
      changed: { _ in }, submit: { _, text in
        XCTAssertEqual(text, "")
        submitted.fulfill()
      }, submitEmptyCaptures: true)
    defer { session.stop() }
    session.start()
    try await waitFor { session.state == .listening }
    session.send()
    await fulfillment(of: [submitted], timeout: 10)
  }

  @MainActor private func waitFor(
    _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Timed out waiting for voice state", file: file, line: line)
  }

  @MainActor func testRealtimeSilenceCommitsAndSpeechStartsBeforeModelEnds() async throws {
    let input = TestInput()
    let output = TestOutput()
    let submitted = TestSubmissions()
    var settings = ConfiguredVoice()
    settings.silenceSeconds = 0.2
    let session = VoiceSession(
      settings: settings, input: input, output: output,
      changed: { _ in }, submit: { _, text in submitted.append(text) })
    defer { session.stop() }
    session.start()
    try await waitFor { input.starts == 1 }
    // Background silence alone must never submit an empty turn.
    input.receive?(.level(0))
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(input.finishes, 0)
    input.receive?(.level(0.2))
    try await waitFor { submitted.texts.count == 1 }
    XCTAssertEqual(submitted.texts, [input.text])
    session.beginReply()
    let context = AgentEventContext(runID: UUID(), parentRunID: nil, agentID: "voice", depth: 1)
    session.consume(.provider(context, .textDelta("First sentence. More")))
    try await waitFor { output.spoken.count == 1 }
    XCTAssertEqual(output.spoken, ["First sentence."])
    XCTAssertEqual(input.starts, 1, "Capture stays stopped while the agent is replying")
    session.consume(.provider(context, .textDelta(" follows.")))
    session.finishReply()
    try await waitFor { input.starts == 2 }
    XCTAssertEqual(output.spoken, ["First sentence.", "More follows."])
  }

  @MainActor func testSpokenInterruptionKeepsFirstWordsWhileOldReplyCancels() async throws {
    let input = TestInput()
    let output = TestOutput()
    output.holdPlayback = true
    let submitted = TestSubmissions()
    let cancelled = expectation(description: "Cancel the speaking agent")
    var settings = ConfiguredVoice()
    settings.bargeIn = true
    let session = VoiceSession(settings: settings, input: input, output: output,
      changed: { _ in }, submit: { _, text in submitted.append(text) },
      interruptReply: { cancelled.fulfill() })
    defer { session.stop() }
    session.start()
    try await waitFor { session.state == .listening }
    session.beginReply()
    session.appendReply("The next step. More to say. ")
    try await waitFor { session.state == .speaking && input.receive != nil }
    input.receive?(.transcript("Wait a second"))
    await fulfillment(of: [cancelled], timeout: 10)
    XCTAssertTrue(output.stopped)
    XCTAssertEqual(session.state, .listening)
    XCTAssertEqual(session.transcript, "Wait a second")
    input.text = "Wait a second, change that."
    session.send()
    try await waitFor { session.state == .thinking }
    session.appendReply("Stale reply. ")
    session.finishReply(error: "Cancelled")
    XCTAssertEqual(submitted.texts, [input.text])
    XCTAssertEqual(output.spoken, ["The next step."])
    XCTAssertEqual(session.state, .thinking)
  }

  @MainActor func testWalkieTalkieNeedsSendAndPauseDiscardsOldCaptureCallbacks() async throws {
    let input = TestInput()
    let output = TestOutput()
    let submitted = TestSubmissions()
    var settings = ConfiguredVoice()
    settings.mode = .walkieTalkie
    settings.silenceSeconds = 0.2
    let session = VoiceSession(
      settings: settings, input: input, output: output,
      changed: { _ in }, submit: { _, text in submitted.append(text) })
    defer { session.stop() }
    session.start()
    try await waitFor { input.starts == 1 }
    let staleCallback = input.receive
    input.receive?(.level(0.2))
    try await Task.sleep(for: .milliseconds(350))
    XCTAssertTrue(submitted.texts.isEmpty)
    session.send()
    try await waitFor { submitted.texts.count == 1 }
    session.finishReply()
    XCTAssertEqual(session.state, .paused)
    XCTAssertEqual(input.starts, 1)
    session.record()
    try await waitFor { input.starts == 2 }
    staleCallback?(.failure("obsolete error"))
    try await Task.sleep(for: .milliseconds(30))
    XCTAssertEqual(session.state, .listening)
    session.pause()
    input.receive?(.ended)
    XCTAssertEqual(session.state, .paused)
    XCTAssertTrue(output.stopped)
  }

  @MainActor func testDiscardRejectsLateTranscriptionAndQueuedSubmissions() async throws {
    let input = TestInput()
    let output = TestOutput()
    let submitted = TestSubmissions()
    var settings = ConfiguredVoice()
    settings.mode = .walkieTalkie
    let session = VoiceSession(
      settings: settings, input: input, output: output,
      changed: { _ in }, submit: { submitted.append($0, $1) })
    defer { session.stop() }
    session.start()
    try await waitFor { session.state == .listening }
    input.receive?(.transcript("unfinished words"))
    try await waitFor { session.transcript == "unfinished words" }
    input.delayFinish = true
    session.send()
    try await waitFor { input.pendingFinish != nil }
    session.discard()
    XCTAssertEqual(session.state, .paused)
    XCTAssertEqual(session.transcript, "")
    input.pendingFinish?.resume(returning: "discarded transcription")
    input.pendingFinish = nil
    input.delayFinish = false
    session.record()
    try await waitFor { session.state == .listening }
    XCTAssertTrue(submitted.texts.isEmpty)
    session.send()
    try await waitFor { submitted.lastToken != nil }
    let token = try XCTUnwrap(submitted.lastToken)
    XCTAssertTrue(session.acceptsSubmission(token))
    session.discard()
    XCTAssertFalse(session.acceptsSubmission(token), "Queued recognition cannot send after discard")
    XCTAssertEqual(session.transcript, "")
  }

  @MainActor func testInputEndingDuringStartupStillFinishesTranscription() async throws {
    let input = TestInput()
    let output = TestOutput()
    let submitted = TestSubmissions()
    input.endDuringStart = true
    var settings = ConfiguredVoice()
    settings.mode = .walkieTalkie
    let session = VoiceSession(
      settings: settings, input: input, output: output,
      changed: { _ in }, submit: { _, text in submitted.append(text) })
    defer { session.stop() }
    session.start()
    try await waitFor { submitted.texts.count == 1 }
    XCTAssertEqual(input.finishes, 1)
  }

  @MainActor func testEmptyCapturesKeepListeningUntilSpeechInEitherMode() async throws {
    for mode in VoiceCaptureMode.allCases {
      let input = TestInput()
      input.text = "  "
      let submitted = TestSubmissions()
      var settings = ConfiguredVoice()
      settings.mode = mode
      let session = VoiceSession(settings: settings, input: input, output: TestOutput(),
        changed: { _ in }, submit: { _, text in submitted.append(text) })
      defer { session.stop() }
      session.start()
      try await waitFor { session.state == .listening }
      for capture in 1...3 {
        input.receive?(.ended)
        try await waitFor { input.starts == capture + 1 && session.state == .listening }
        XCTAssertTrue(submitted.texts.isEmpty)
        XCTAssertNil(session.error)
        XCTAssertTrue(session.canRecord)
      }
      input.text = "commit the README changes"
      session.send()
      try await waitFor { submitted.texts.count == 1 }
      XCTAssertEqual(submitted.texts, [input.text])
    }
  }

  @MainActor func testPauseAndStopCancelAnEmptyCaptureRestart() async throws {
    let input = TestInput()
    input.text = ""
    let session = VoiceSession(settings: .init(), input: input, output: TestOutput(),
      changed: { _ in }, submit: { _, _ in XCTFail("Empty transcript submitted") })
    defer { session.stop() }
    session.start()
    try await waitFor { session.state == .listening }
    session.send()
    try await waitFor { input.finishes == 1 }
    session.discard()
    try await Task.sleep(for: .milliseconds(350))
    XCTAssertEqual(session.state, .paused)
    XCTAssertEqual(input.starts, 1)
    session.record()
    try await waitFor { session.state == .listening }
    session.send()
    try await waitFor { input.finishes == 2 }
    session.stop()
    try await Task.sleep(for: .milliseconds(350))
    XCTAssertEqual(session.state, .off)
    XCTAssertEqual(input.starts, 2)
  }

  func testLocalePreferenceSuffixIsNotUsedAsSpeechLanguage() {
    var settings = ConfiguredVoice()
    settings.language = "en_US@rg=adzzzz"
    XCTAssertEqual(settings.languageIdentifier, "en-US")
    settings.language = "ca-ES"
    XCTAssertEqual(settings.languageIdentifier, "ca-ES")
  }

  func testPluginVoiceFactoryRegistration() async throws {
    let registry = PluginRegistry()
    try await registry.install(MaiVoicePlugin())
    for kind in ["system", "command", "openai"] {
      let factory = try await registry.voiceFactory(kind: kind)
      XCTAssertEqual(factory.kind, kind)
    }
  }

  func testVoiceAgentToolsCanReadAndMessageSiblingsButNotAnotherChat() async throws {
    let supervisor = AgentSupervisor()
    let root = await supervisor.register(
      runID: UUID(), parent: nil, agentID: "text", displayName: "Text", task: "conversation",
      depth: 0)
    let voice = await supervisor.register(
      runID: UUID(), parent: root, agentID: "voice", displayName: "Voice", task: "voice", depth: 1)
    let sibling = await supervisor.register(
      runID: UUID(), parent: root, agentID: "worker", displayName: "Worker", task: "work", depth: 1)
    let other = await supervisor.register(
      runID: UUID(), parent: nil, agentID: "other", displayName: "Other", task: "private", depth: 0)
    let context = ToolExecutionContext(
      run: .init(runID: UUID(), parentRunID: nil, agentID: "voice", depth: 1, pid: voice),
      modelTurn: 0)
    let tools = VoiceAgentTools.tools(supervisor: supervisor)
    let list = try await tools[0].call(arguments: .object([:]), context: context)
    XCTAssertTrue(list.text.contains("\(root) text"))
    XCTAssertTrue(list.text.contains("\(sibling) worker"))
    XCTAssertFalse(list.text.contains("\(other) other"))
    let sent = try await tools[1].call(
      arguments: .object(["pid": .integer(sibling.rawValue), "text": .string("please check")]),
      context: context)
    XCTAssertFalse(sent.isError)
    let inbox = await supervisor.queuedMessages(for: sibling)
    XCTAssertEqual(inbox.first?.message.text, "please check")
    let blocked = try await tools[0].call(
      arguments: .object(["pid": .integer(other.rawValue)]), context: context)
    XCTAssertTrue(blocked.isError)
    let malformed = try await tools[1].call(
      arguments: .object(["pid": .number(1e99), "text": .string("invalid")]), context: context)
    XCTAssertTrue(malformed.isError)
  }
}

#if os(macOS) || os(Linux)
  extension VoiceTests {
    func testProgramFailureIncludesStderrAndDrainsLargeErrors() async throws {
      let command = VoiceProcess(VoiceCommand("/bin/sh", arguments: ["-c",
        "printf 'fixture microphone unavailable' >&2; dd if=/dev/zero bs=8192 count=20 >&2 2>/dev/null; exit 7"]),
        environment: ProcessInfo.processInfo.environment)
      do {
        _ = try await command.run()
        XCTFail("Expected program failure")
      } catch {
        XCTAssertTrue(error.localizedDescription.contains("exit 7"))
        XCTAssertTrue(error.localizedDescription.contains("fixture microphone unavailable"))
        XCTAssertLessThan(error.localizedDescription.utf8.count, 4300)
      }
    }

    @MainActor func testRecorderFailureReportsActualErrorWithoutSubmitting() async throws {
      var settings = ConfiguredVoice()
      settings.captureCommand = .init("/bin/sh", arguments: ["-c", "printf 'fixture device missing' >&2; exit 9"])
      let input = ProgramVoiceInput(settings: settings, environment: ProcessInfo.processInfo.environment,
        transcribe: { _, _ in XCTFail("Failed capture transcribed"); return "" })
      let session = VoiceSession(settings: settings, input: input, output: TestOutput(),
        changed: { _ in }, submit: { _, _ in XCTFail("Failed capture submitted") })
      defer { session.stop() }
      session.start()
      try await waitFor { session.state == .error }
      XCTAssertTrue(session.error?.contains("exit 9") == true)
      XCTAssertTrue(session.error?.contains("fixture device missing") == true)
    }

    func testInputCatalogDoesNotDependOnRemoteSpeechModelOrCredentials() async throws {
      let registry = PluginRegistry()
      try await registry.install(MaiVoicePlugin())
      let factory = try await registry.voiceFactory(kind: "openai")
      let catalog = try await factory.catalog(for: .input, settings: .init(), configuration: .init(), environment: [:])
      XCTAssertTrue(catalog.languages.isEmpty)
      XCTAssertTrue(catalog.voices.isEmpty)
    }

    func testFastProgramExitsNeverWaitForAWorkerRunLoop() async throws {
      for number in 0..<30 {
        let command = VoiceProcess(
          VoiceCommand("/bin/echo", arguments: [String(number)]),
          environment: ProcessInfo.processInfo.environment)
        let data = try await command.run()
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "\(number)\n")
      }
    }

    func testProgramArgumentsAreLiteralAndCancellationStopsChild() async throws {
      let literal = "hello; $(touch /tmp/this-must-not-run) `whoami`"
      let command = VoiceProcess(
        VoiceCommand("/bin/echo", arguments: ["{text}"]),
        environment: ProcessInfo.processInfo.environment, values: ["text": literal])
      let result = try await command.run()
      XCTAssertEqual(String(decoding: result, as: UTF8.self), literal + "\n")
      let sleeping = VoiceProcess(
        VoiceCommand("/bin/sleep", arguments: ["30"]),
        environment: ProcessInfo.processInfo.environment)
      let task = Task { try await sleeping.run() }
      try await Task.sleep(for: .milliseconds(30))
      task.cancel()
      do {
        _ = try await task.value
        XCTFail("Expected cancellation")
      } catch is CancellationError {}
      XCTAssertFalse(sleeping.process.isRunning)
      let earlyExit = VoiceProcess(
        VoiceCommand("/bin/false"),
        environment: ProcessInfo.processInfo.environment)
      do {
        _ = try await earlyExit.run(input: String(repeating: "x", count: 100_000))
        XCTFail("Expected a program failure")
      } catch {}
      XCTAssertFalse(earlyExit.process.isRunning)
    }
  }
#endif
