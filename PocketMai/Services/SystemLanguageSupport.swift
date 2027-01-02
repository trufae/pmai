import AVFoundation
import Foundation
import Observation
import Speech

enum SystemLanguageSupport {
  struct Catalog: Sendable {
    let textToSpeechVoices: [AVSpeechSynthesisVoice]
    let textToSpeechLanguageIdentifiers: [String]
    let speechRecognitionLocaleIdentifiers: [String]
    let chatLanguageIdentifiers: [String]
    let chatLanguageIdentifierSet: Set<String>

    init(voices: [AVSpeechSynthesisVoice], recognitionLocales: [String]) {
      let textToSpeech = SystemLanguageSupport.sortedLanguageIdentifiersUncached(
        voices.map(\.language)
      )
      let speechRecognition = SystemLanguageSupport.sortedLanguageIdentifiersUncached(
        recognitionLocales
      )
      let speechRecognitionSet = Set(speechRecognition)
      let chat = SystemLanguageSupport.sortedLanguageIdentifiersUncached(
        textToSpeech.filter { speechRecognitionSet.contains($0) }
      )

      textToSpeechVoices = voices
      textToSpeechLanguageIdentifiers = textToSpeech
      speechRecognitionLocaleIdentifiers = speechRecognition
      chatLanguageIdentifiers = chat
      chatLanguageIdentifierSet = Set(chat)
    }
  }

  @MainActor @Observable
  final class CatalogLoader {
    private(set) var catalog: Catalog?
    private var started = false

    func preload(
      load: @escaping @Sendable () -> Catalog = {
        Catalog(
          voices: AVSpeechSynthesisVoice.speechVoices(),
          recognitionLocales: SFSpeechRecognizer.supportedLocales().map(\.identifier))
      }
    ) {
      guard !started else { return }
      started = true
      // These synchronous system APIs can wait on services. Keep them off both
      // the main actor and Swift's cooperative executor, and never wait in a getter.
      DispatchQueue.global(qos: .utility).async {
        let loaded = load()
        Task { @MainActor in self.catalog = loaded }
      }
    }
  }

  @MainActor private static let loader = CatalogLoader()

  @MainActor private static var catalog: Catalog? {
    loader.preload()
    return loader.catalog
  }

  @MainActor
  static func preload() {
    loader.preload()
  }

  @MainActor
  static var textToSpeechVoices: [AVSpeechSynthesisVoice] {
    catalog?.textToSpeechVoices ?? []
  }

  @MainActor
  static var textToSpeechLanguageIdentifiers: [String] {
    catalog?.textToSpeechLanguageIdentifiers ?? []
  }

  @MainActor
  static var speechRecognitionLocaleIdentifiers: [String] {
    catalog?.speechRecognitionLocaleIdentifiers ?? []
  }

  @MainActor
  static func chatLanguageIdentifiers(including selected: String? = nil) -> [String] {
    let catalog = catalog
    guard let selected = normalizedLanguageIdentifier(selected),
      catalog?.chatLanguageIdentifierSet.contains(selected) != true
    else { return catalog?.chatLanguageIdentifiers ?? [] }
    return sortedLanguageIdentifiers((catalog?.chatLanguageIdentifiers ?? []) + [selected])
  }

  static func normalizedLanguageIdentifier(_ identifier: String?) -> String? {
    guard let identifier else { return nil }
    let normalized = canonicalLanguageIdentifier(identifier)
    return normalized.isEmpty ? nil : normalized
  }

  static func canonicalLanguageIdentifier(_ identifier: String) -> String {
    identifier.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "_", with: "-")
  }

  static func primaryLanguageCode(_ identifier: String) -> String? {
    let code = Locale(identifier: identifier).language.languageCode?.identifier
    return code?.isEmpty == false ? code : nil
  }

  static func primaryLanguageDisplayName(_ code: String) -> String {
    Locale.current.localizedString(forLanguageCode: code) ?? code
  }

  static func variantDisplayName(_ identifier: String) -> String {
    let locale = Locale(identifier: identifier)
    if let region = locale.region?.identifier,
      let regionName = Locale.current.localizedString(forRegionCode: region)
    {
      return "\(regionName) (\(canonicalLanguageIdentifier(identifier)))"
    }
    return languageDisplayName(identifier)
  }

  static func languageDisplayName(_ identifier: String) -> String {
    uncachedLanguageDisplayName(identifier)
  }

  static func sortedLanguageIdentifiers(_ identifiers: [String]) -> [String] {
    sortLanguageIdentifiers(identifiers, displayName: languageDisplayName)
  }

  private static func sortedLanguageIdentifiersUncached(_ identifiers: [String]) -> [String] {
    sortLanguageIdentifiers(identifiers, displayName: uncachedLanguageDisplayName)
  }

  private static func sortLanguageIdentifiers(
    _ identifiers: [String],
    displayName: (String) -> String
  ) -> [String] {
    let unique = Set(identifiers.map(canonicalLanguageIdentifier).filter { !$0.isEmpty })
    return
      unique
      .map { identifier in (identifier, displayName(identifier)) }
      .sorted { lhs, rhs in
        let order = lhs.1.localizedCaseInsensitiveCompare(rhs.1)
        return order == .orderedSame ? lhs.0 < rhs.0 : order == .orderedAscending
      }
      .map(\.0)
  }

  private static func uncachedLanguageDisplayName(_ identifier: String) -> String {
    let normalized = canonicalLanguageIdentifier(identifier)
    let name = Locale.current.localizedString(forIdentifier: normalized) ?? normalized
    return "\(name) (\(normalized))"
  }
}

/// Live recognition needs an installed analyzer model. Recorded audio can also
/// use the older recognizer, whose offline coverage varies by device.
struct SpeechLanguages: Sendable {
  let live: [String]
  let recorded: [String]
  let downloads: [String]

  init(installed: [String], supported: [String], legacy: [String]) {
    live = SystemLanguageSupport.sortedLanguageIdentifiers(installed)
    recorded = SystemLanguageSupport.sortedLanguageIdentifiers(live + legacy)
    let available = Set(live)
    downloads = SystemLanguageSupport.sortedLanguageIdentifiers(supported).filter {
      !available.contains($0)
    }
  }

  // Each inventory can wait on a different system service. Publish usable models
  // immediately and stop waiting even if a service ignores cancellation.
  @MainActor
  static func load(
    allowServer: Bool, selected: String? = nil, update: @MainActor (Self) -> Void
  ) async -> Bool {
    let cached = SystemLanguageSupport.speechRecognitionLocaleIdentifiers
    let preferred = allowServer ? nil : SystemLanguageSupport.normalizedLanguageIdentifier(selected)
    var sources: [@Sendable () async -> Self] = []
    if let preferred {
      // The current offline language should never queue behind unrelated locales.
      sources.append { await legacyLanguages([preferred], allowServer: false) }
    }
    sources.append {
      let identifiers = cached.isEmpty ? await supportedIdentifiers() : cached
      return await legacyLanguages(identifiers.filter { $0 != preferred }, allowServer: allowServer)
    }
    if #available(iOS 26, *) {
      sources.append {
        guard SpeechTranscriber.isAvailable else {
          return Self(installed: [], supported: [], legacy: [])
        }
        let installed = await SpeechTranscriber.installedLocales.map(\.identifier)
        let supported = await SpeechTranscriber.supportedLocales.map(\.identifier)
        return Self(installed: installed, supported: supported, legacy: [])
      }
      sources.append {
        let installed = await DictationTranscriber.installedLocales.map(\.identifier)
        let supported = await DictationTranscriber.supportedLocales.map(\.identifier)
        return Self(installed: installed, supported: supported, legacy: [])
      }
    }
    return await collect(sources, update: update)
  }

  static func collect(
    _ sources: [@Sendable () async -> Self], timeout: Duration = .seconds(5),
    update: @MainActor (Self) -> Void
  ) async -> Bool {
    let (results, continuation) = AsyncStream<Self>.makeStream()
    let workers = sources.map { source in
      Task.detached(priority: .userInitiated) {
        continuation.yield(await source())
        return
      }
    }
    let deadline = Task {
      try await Task.sleep(for: timeout)
      continuation.finish()
    }
    defer {
      deadline.cancel()
      continuation.finish()
      for worker in workers { worker.cancel() }
    }
    var catalog = Self(installed: [], supported: [], legacy: [])
    var remaining = sources.count
    for await result in results {
      guard !Task.isCancelled else { return false }
      catalog = Self(installed: catalog.live + result.live,
        supported: catalog.downloads + result.downloads, legacy: catalog.recorded + result.recorded)
      await update(catalog)
      remaining -= 1
      if remaining == 0 { return true }
    }
    return false
  }

  private static func supportedIdentifiers() async -> [String] {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .utility).async {
        continuation.resume(returning: SFSpeechRecognizer.supportedLocales().map {
          SystemLanguageSupport.canonicalLanguageIdentifier($0.identifier)
        })
      }
    }
  }

  private static func legacyLanguages(_ identifiers: [String], allowServer: Bool) async -> Self {
    let status = SFSpeechRecognizer.authorizationStatus()
    guard status == .authorized || status == .notDetermined else {
      return Self(installed: [], supported: [], legacy: [])
    }
    // Server mode only needs Apple's supported list. Recording checks current
    // service availability for the chosen locale before capturing any audio.
    if allowServer { return Self(installed: [], supported: [], legacy: identifiers) }

    var offline: [String] = []
    for id in identifiers {
      // Dismissing Voice Input or enabling server mode stops further probes.
      guard !Task.isCancelled else { break }
      let available: String? = await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
          guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: id)),
            recognizer.isAvailable, recognizer.supportsOnDeviceRecognition
          else { return continuation.resume(returning: nil) }
          continuation.resume(returning: recognizer.locale.identifier)
        }
      }
      if let available { offline.append(available) }
    }
    return Self(installed: [], supported: [], legacy: offline)
  }

  @available(iOS 26, *)
  static func model(for requested: Locale, live: Bool) async -> LocalSpeechModel? {
    if SpeechTranscriber.isAvailable,
      let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested),
      await SpeechTranscriber.installedLocales.contains(where: {
        $0.identifier(.bcp47) == locale.identifier(.bcp47)
      })
    {
      return .speech(SpeechTranscriber(
        locale: locale, preset: live ? .progressiveTranscription : .transcription))
    }
    if let locale = await DictationTranscriber.supportedLocale(equivalentTo: requested),
      await DictationTranscriber.installedLocales.contains(where: {
        $0.identifier(.bcp47) == locale.identifier(.bcp47)
      })
    {
      return .dictation(DictationTranscriber(
        locale: locale, preset: live ? .progressiveLongDictation : .longDictation))
    }
    return nil
  }

  @available(iOS 26, *)
  static func install(_ identifier: String) async throws {
    let locale = Locale(identifier: identifier)
    let module: any SpeechModule
    if SpeechTranscriber.isAvailable,
      let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
      module = SpeechTranscriber(locale: supported, preset: .transcription)
    } else {
      module = DictationTranscriber(locale: locale, preset: .longDictation)
    }
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
      try await request.downloadAndInstall()
    }
    guard await AssetInventory.status(forModules: [module]) == .installed else {
      throw AudioTranscriptionService.TranscriptionError.onDeviceUnavailable(identifier)
    }
  }
}

@available(iOS 26, *)
enum LocalSpeechModel: Sendable {
  case speech(SpeechTranscriber)
  case dictation(DictationTranscriber)

  var module: any LocaleDependentSpeechModule {
    switch self {
    case .speech(let model): model
    case .dictation(let model): model
    }
  }

  struct Segment: Sendable {
    let text: AttributedString
    let range: CMTimeRange
  }

  var results: any AsyncSequence<Segment, Error> & Sendable {
    switch self {
    case .speech(let model): model.results.map { Segment(text: $0.text, range: $0.range) }
    case .dictation(let model): model.results.map { Segment(text: $0.text, range: $0.range) }
    }
  }
}

extension SpeechLanguages {
  // Multilingual transcription providers take a language code, not a regional model.
  static let providerLanguages = SystemLanguageSupport.sortedLanguageIdentifiers(
    ("af ar hy az be bs bg ca zh hr cs da nl en et fi fr gl de el he hi hu is id it ja kn kk "
      + "ko lv lt mk ms mr mi ne no fa pl pt ro ru sr sk sl es sw sv tl ta th tr uk ur vi cy")
      .split(separator: " ").map(String.init))
}
