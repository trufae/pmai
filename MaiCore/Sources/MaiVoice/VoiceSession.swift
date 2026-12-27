import Foundation
import MaiCore

/// Audio owns no terminal input. Hosts deliver recognized turns through their normal event loop.
@MainActor public final class VoiceSession {
  public enum State: String, Sendable {
    case off, starting, paused, listening, transcribing, thinking, speaking, error
  }
  public private(set) var state: State = .off
  public private(set) var mode: VoiceCaptureMode
  public private(set) var transcript = ""
  public private(set) var error: String?
  public let settings: ConfiguredVoice
  public var canRecord: Bool { enabled && modelFinished }
  private let input: any VoiceInputProvider
  private let output: any VoiceOutputProvider
  private let changed: @Sendable (String?) -> Void
  private let submit: @Sendable (UUID, String) -> Void
  private let submitEmptyCaptures: Bool
  private var captureTask: Task<Void, Never>?
  private var timer: Task<Void, Never>?
  private var animation: Task<Void, Never>?
  private var playback: Task<Void, Never>?
  private var generation = UUID()
  private var captureGeneration = UUID()
  private var sentences = VoiceSentenceBuffer()
  private var queue: [String] = []
  public private(set) var interrupting = false
  private var pendingSubmission = false
  private var monitoring = false
  private var spoken = ""
  private let interruptReply: (@Sendable () -> Void)?
  private var modelFinished = true
  private var modelHasText = false
  private var enabled = false
  private var paused = false
  private var heardSpeech = false
  private var endedDuringStart = false
  private var lastSound = ContinuousClock.now
  private var recordingStarted = ContinuousClock.now
  private var level = 0.0
  private var frame = 0

  public init(
    settings: ConfiguredVoice, input: any VoiceInputProvider,
    output: any VoiceOutputProvider, changed: @escaping @Sendable (String?) -> Void,
    submit: @escaping @Sendable (UUID, String) -> Void,
    interruptReply: (@Sendable () -> Void)? = nil,
    submitEmptyCaptures: Bool = false
  ) {
    self.settings = settings
    self.mode = settings.mode
    self.input = input
    self.output = output
    self.changed = changed
    self.submit = submit
    self.interruptReply = interruptReply
    self.submitEmptyCaptures = submitEmptyCaptures
  }

  public func start() {
    enabled = true
    paused = false
    record()
    animation?.cancel()
    animation = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        guard let self, self.enabled else { return }
        if self.state != .paused && self.state != .error {
          self.frame += 1
          self.notify()
        }
      }
    }
  }

  public func updateContext(_ messages: [AgentMessage]) {
    var words: [String] = []
    var seen = Set<String>()
    for message in messages.suffix(16).reversed() where message.role == .user || message.role == .assistant {
      for token in message.text.suffix(1500).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).reversed() {
        guard (4...32).contains(token.count), token.contains(where: \.isLetter),
          seen.insert(token.lowercased()).inserted else { continue }
        words.append(String(token))
        if words.count == 64 { break }
      }
      if words.count == 64 { break }
    }
    input.setVocabulary(words)
  }

  public func interrupt() { interrupt(keepCapture: false) }

  private func interrupt(keepCapture: Bool) {
    guard enabled, state != .listening, state != .starting else { return }
    interrupting = interrupting || !modelFinished
    modelFinished = true
    if keepCapture {
      monitoring = false
      stopPlayback()
      paused = false
      listen()
    } else {
      record()
    }
    if interrupting { interruptReply?() }
  }

  private func stopPlayback() {
    generation = UUID()
    playback?.cancel()
    playback = nil
    output.stop()
    queue = []
    sentences = VoiceSentenceBuffer()
  }

  public func record() {
    guard enabled, modelFinished else { return }
    paused = false
    pendingSubmission = false
    stopPlayback()
    startCapture(monitor: false)
  }

  private func startCapture(monitor: Bool) {
    captureTask?.cancel()
    monitoring = false
    timer?.cancel()
    input.stop()
    monitoring = monitor
    transcript = ""
    error = nil
    heardSpeech = false
    endedDuringStart = false
    level = 0
    captureGeneration = UUID()
    let capture = captureGeneration
    if !monitor {
      state = .starting
      notify()
    }
    captureTask = Task { [self] in
      do {
        try await input.start { [weak self] event in
          Task { @MainActor in self?.receive(event, generation: capture) }
        }
        guard capture == captureGeneration, !Task.isCancelled, !monitor else { return }
        listen()
        if endedDuringStart { send() }
      } catch {
        guard capture == captureGeneration, !Task.isCancelled else { return }
        if monitor { stopMonitor() } else { fail(error) }
      }
    }
  }

  private func stopMonitor() {
    guard monitoring else { return }
    monitoring = false
    captureGeneration = UUID()
    captureTask?.cancel()
    input.stop()
  }

  private func listen() {
    let generation = generation
    recordingStarted = .now
    lastSound = .now
    state = .listening
    notify()
    timer = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        guard let self, self.state == .listening, generation == self.generation else { return }
        if self.recordingStarted.duration(to: .now)
          >= .seconds(self.settings.maximumRecordingSeconds)
          || (self.mode == .realtime && self.heardSpeech
            && self.lastSound.duration(to: .now) >= .seconds(self.settings.silenceSeconds))
        {
          self.send()
          return
        }
      }
    }
  }

  private func isEcho(_ text: String) -> Bool {
    func normalized(_ value: String) -> String {
      value.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
    let phrase = normalized(text)
    return phrase.isEmpty || normalized(spoken).contains(phrase)
  }

  private func receive(_ event: VoiceInputEvent, generation: UUID) {
    guard generation == captureGeneration else { return }
    if monitoring {
      switch event {
      case .level: return
      case .ended, .failure: stopMonitor()
      case .transcript(let text), .preview(let text):
        guard !isEcho(text) else { return }
        heardSpeech = true
        transcript = text
        interrupt(keepCapture: true)
      }
      return
    }
    guard state == .listening || state == .starting else { return }
    switch event {
    case .level(let level):
      guard level.isFinite else { return }
      self.level = min(1, max(0, level))
      if level >= settings.speechThreshold {
        heardSpeech = true
        lastSound = .now
      }
    case .preview(let text):
      // Batch results arrive late and must never extend the silence deadline.
      transcript = text
    case .transcript(let text):
      if text != transcript {
        heardSpeech = true
        lastSound = .now
      }
      transcript = text
    case .ended:
      if state == .starting { endedDuringStart = true } else { send() }
    case .failure(let message): fail(VoiceError.unavailable(message))
    }
  }

  public func send() {
    guard state == .listening else { return }
    timer?.cancel()
    timer = nil
    captureGeneration = UUID()
    state = .transcribing
    notify()
    let generation = generation
    captureTask = Task {
      do {
        try Task.checkCancellation()
        let text = try await input.finish().trimmingCharacters(in: .whitespacesAndNewlines)
        try Task.checkCancellation()
        guard generation == self.generation else { return }
        guard !text.isEmpty || submitEmptyCaptures else {
          // Silence and empty recognition are idle capture, not a failed turn.
          // Pace restarts for backends that immediately return an empty result.
          try await Task.sleep(for: .milliseconds(250))
          guard generation == self.generation else { return }
          record()
          return
        }
        transcript = text
        state = .thinking
        modelFinished = false
        sentences = VoiceSentenceBuffer()
        notify()
        if interrupting { pendingSubmission = true }
        else { submit(generation, text) }
      } catch {
        guard generation == self.generation, !Task.isCancelled else { return }
        fail(error)
      }
    }
  }

  /// The REPL may receive a queued transcription after the user discarded it.
  public func acceptsSubmission(_ token: UUID) -> Bool {
    enabled && !paused && token == generation
  }

  /// Includes replies to typed turns in the voice agent's tab.
  public func beginReply() {
    guard enabled else { return }
    monitoring = false
    timer?.cancel()
    input.stop()
    captureTask?.cancel()
    captureGeneration = UUID()
    modelFinished = false
    spoken = ""
    modelHasText = false
    sentences = VoiceSentenceBuffer()
    state = .thinking
    notify()
  }
  public func consume(_ event: AgentEvent) {
    guard enabled, !paused, !interrupting else { return }
    switch event {
    case .modelStarted: modelHasText = false
    case .provider(_, .textDelta(let delta)):
      modelHasText = true
      enqueue(sentences.append(delta))
    case .toolStarted: enqueue(sentences.finish())
    case .finished(_, let result) where !modelHasText:
      enqueue(sentences.append(result.response.text))
    default: break
    }
  }
  /// Hosts using a remote chat protocol can supply the completed assistant text.
  public func appendReply(_ text: String) {
    guard enabled, !paused, !interrupting else { return }
    enqueue(sentences.append(text))
  }
  public func finishReply(error: String? = nil) {
    guard enabled else { return }
    if interrupting {
      interrupting = false
      if pendingSubmission {
        pendingSubmission = false
        submit(generation, transcript)
      }
      return
    }
    if let error {
      modelFinished = true
      fail(VoiceError.unavailable(error))
      return
    }
    enqueue(sentences.finish())
    modelFinished = true
    if playback == nil { ready() }
  }

  private func enqueue(_ text: [String]) {
    guard !paused else { return }
    queue += text
    guard playback == nil, !queue.isEmpty else { return }
    let generation = generation
    playback = Task {
      do {
        while !queue.isEmpty {
          try Task.checkCancellation()
          guard generation == self.generation else { return }
          state = .speaking
          notify()
          let text = queue.removeFirst()
          spoken = String((spoken + " " + text).suffix(2000))
          if !monitoring, interruptReply != nil, settings.bargeIn, mode == .realtime,
            ["system", "command"].contains(settings.input) {
            startCapture(monitor: true)
          }
          try await output.speak(text)
        }
        guard generation == self.generation else { return }
        playback = nil
        if modelFinished {
          ready()
        } else {
          state = .thinking
          notify()
        }
      } catch {
        guard generation == self.generation, !Task.isCancelled else { return }
        playback = nil
        fail(error)
      }
    }
  }
  private func ready() {
    guard enabled else { return }
    if mode == .realtime && !paused {
      record()
    } else {
      state = .paused
      notify()
    }
  }
  public func pause() {
    paused = true
    monitoring = false
    if pendingSubmission { modelFinished = true }
    pendingSubmission = false
    stopPlayback()
    captureGeneration = UUID()
    captureTask?.cancel()
    timer?.cancel()
    input.stop()
    state = .paused
    notify()
  }
  /// Drop capture and partial recognition without submitting a turn or touching typed input.
  public func discard() {
    pause()
    transcript = ""
    error = nil
    heardSpeech = false
    level = 0
    sentences = VoiceSentenceBuffer()
    notify()
  }
  public func stop() {
    enabled = false
    animation?.cancel()
    animation = nil
    pause()
    state = .off
    changed(nil)
  }
  private func fail(_ error: Error) {
    pause()
    self.error = error.localizedDescription
    state = .error
    notify()
  }
  private func notify() {
    guard enabled else { return }
    let spinner = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"][frame % 10]
    let meter = String(repeating: "⣿", count: min(8, max(0, Int(level * 80))))
    let icon: String =
      switch state {
      case .listening: "● \(spinner)"
      case .speaking: "◉ \(spinner)"
      case .paused: "Ⅱ"
      case .starting, .thinking, .transcribing: spinner
      case .error: "⊗"
      case .off: "○"
      }
    let action = switch state {
    case .speaking, .thinking: "interrupt"
    case .listening: "send"
    default: "record"
    }
    let label = state == .starting ? "requesting access" : state.rawValue
    let mic = monitoring ? " · mic on" : ""
    let header = "\(icon) Ctrl+Space \(action)\(mic) · voice · \(mode.rawValue) · \(label)"
    let detail: String
    if state == .error {
      detail = error ?? ""
    } else if (state == .listening || state == .transcribing), !transcript.isEmpty {
      detail = String(transcript.suffix(512).map { character in
        character.isWhitespace || character.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
          ? " " : character
      })
    } else {
      detail = "\(meter) Ctrl+G discard · \(settings.languageIdentifier)"
    }
    changed("\(header)  \(detail)")
  }
}
