import SwiftUI

struct SpeechInputPickers: View {
  @Binding var language: String
  @Binding var backend: LiveSpeechRecognitionBackend
  let usesProvider: Bool
  let allowServer: Bool
  let offline: Bool
  @Binding var detectLanguage: Bool
  var ready: Binding<Bool> = .constant(false)
  @State private var catalog: SpeechLanguages?
  private enum Lookup { case checking, complete, timedOut }
  @State private var lookup = Lookup.checking
  @State private var refresh = false
  @State private var installing: String?
  @State private var installError: String?
  @Environment(\.scenePhase) private var phase

  private var selected: String {
    if usesProvider { return SystemLanguageSupport.primaryLanguageCode(language) ?? language }
    return SystemLanguageSupport.canonicalLanguageIdentifier(language)
  }
  private var options: [String] {
    if usesProvider { return SpeechLanguages.providerLanguages }
    return catalog?.recorded ?? []
  }

  // Recording validates the selected locale itself. A partial catalog can’t
  // tell us whether the current language will work.
  private var canSave: Bool {
    guard installing == nil else { return false }
    if usesProvider { return detectLanguage || options.contains(selected) }
    return options.contains(selected) || (lookup != .complete && !selected.isEmpty)
  }

  private var modeDescription: String {
    if usesProvider {
      return "This provider transcribes the audio file after you stop speaking. Choose Apple Speech for Live."
    }
    if !LiveSpeechRecognitionBackend.nativeIOSSpeechTranscriber.isRuntimeAvailable {
      return "File transcribes after you stop speaking. Live requires iOS 26 or later."
    }
    if backend == .nativeIOS {
      return "File transcribes the recording after you stop speaking."
    }
    if catalog?.live.contains(selected) == true {
      return "Live transcribes on this device as you speak."
    }
    return "Live needs an installed speech model. If it’s unavailable, PocketMai tries File after you stop speaking."
  }

  private var transcriptionMode: some View {
    let fileOnly = usesProvider || !LiveSpeechRecognitionBackend.nativeIOSSpeechTranscriber.isRuntimeAvailable
    return VStack(alignment: .leading, spacing: 8) {
      Picker("Transcribe", selection: fileOnly ? .constant(.nativeIOS) : $backend) {
        ForEach(LiveSpeechRecognitionBackend.allCases) { mode in
          Text(mode.displayName).tag(mode)
        }
      }
      .pickerStyle(.segmented)
      .disabled(fileOnly)
      Text(modeDescription).font(.caption).foregroundStyle(.secondary)
    }
  }

  var body: some View {
    Section {
      transcriptionMode
      if usesProvider {
        Toggle("Detect language automatically", isOn: $detectLanguage)
      }
      if !usesProvider && lookup == .timedOut {
        Text("Some speech languages couldn’t be checked.")
        Button("Retry Language Check") { refresh.toggle() }
      }
      if !usesProvider || !detectLanguage {
        if !options.isEmpty {
          Picker("Language", selection: Binding(
            get: { options.contains(selected) ? selected : "" },
            set: { code in
              // Preserve a regional preference when switching back to Apple Speech.
              if usesProvider, let region = Locale.Language(identifier: code).region {
                language = "\(code)-\(region.identifier)"
              } else {
                language = code
              }
            }
          )) {
            if !options.contains(selected) {
              Text(usesProvider || lookup == .complete
                ? "Choose a language" : SystemLanguageSupport.languageDisplayName(selected))
                .tag("").disabled(true)
            }
            ForEach(options, id: \.self) { id in
              Text(SystemLanguageSupport.languageDisplayName(id)).tag(id)
            }
          }
        } else if !usesProvider {
          LabeledContent("Language", value: SystemLanguageSupport.languageDisplayName(selected))
        }
        if !usesProvider && lookup == .checking && !options.contains(selected)
          && catalog?.downloads.contains(selected) != true {
          ProgressView("Checking speech languages…").controlSize(.small)
        }
        if !options.contains(selected) && (usesProvider || lookup == .complete)
          && (offline || catalog?.downloads.contains(selected) != true) {
          Text("\(SystemLanguageSupport.languageDisplayName(selected)) is unavailable. Choose another language or provider.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      if !usesProvider, let catalog {
        if #available(iOS 26, *), !offline, !catalog.downloads.isEmpty {
          if let installing {
            ProgressView("Downloading \(installing)…")
          } else {
            if catalog.downloads.contains(selected) {
              Button("Download \(SystemLanguageSupport.languageDisplayName(selected))") {
                install(selected)
              }
            }
            Menu("Download a Speech Language", systemImage: "arrow.down.circle") {
              ForEach(catalog.downloads, id: \.self) { id in
                Button(SystemLanguageSupport.languageDisplayName(id)) { install(id) }
              }
            }
          }
          if let installError { Text(installError).foregroundStyle(.red) }
        }
      }
    }
    .task(id: [allowServer, usesProvider, phase == .active, refresh, installing != nil]) {
      guard !usesProvider, phase == .active, installing == nil else { return }
      lookup = .checking
      catalog = nil
      let complete = await SpeechLanguages.load(allowServer: allowServer, selected: selected) {
        if !Task.isCancelled { catalog = $0 }
      }
      if !Task.isCancelled { lookup = complete ? .complete : .timedOut }
    }
    .onChange(of: canSave, initial: true) { _, value in ready.wrappedValue = value }
  }

  @available(iOS 26, *)
  private func install(_ id: String) {
    installing = id
    installError = nil
    Task {
      defer { installing = nil }
      do {
        try await SpeechLanguages.install(id)
        if !usesProvider { language = id }
      } catch {
        installError = error.localizedDescription
      }
    }
  }
}

extension AppStore {
  var transcriptionProviders: [OpenAIEndpoint] {
    settings.openAIEndpoints.filter {
      !$0.transcriptionModels(endpointModelDescriptors[$0.id] ?? []).isEmpty
    }
  }

  func selectTranscriptionProvider(_ id: UUID?) {
    guard settings.transcriptionEndpointID != id else { return }
    settings.transcriptionEndpointID = id
    let endpoint = transcriptionProviders.first { $0.id == id }
    settings.transcriptionModel = endpoint.flatMap {
      $0.transcriptionModels(endpointModelDescriptors[$0.id] ?? []).first
    } ?? ""
    if id != nil { settings.conversation.backgroundVoiceListeningEnabled = false }
  }
}

struct SpeechProviderPicker: View {
  let endpoints: [OpenAIEndpoint]
  @Binding var selection: UUID?
  let offline: Bool

  var body: some View {
    Picker("Speech to Text", selection: $selection) {
      Text("Apple Speech").tag(Optional<UUID>.none)
      if let selection, !endpoints.contains(where: { $0.id == selection }) {
        Text("Unavailable provider").tag(Optional(selection)).disabled(true)
      }
      ForEach(endpoints) { endpoint in
        Text(endpoint.displayName).tag(Optional(endpoint.id)).disabled(offline)
      }
    }
  }
}

struct AppleServerOption: View {
  @Binding var allowed: Bool
  let offline: Bool

  var body: some View {
    Toggle("Allow Apple Server Transcription", isOn: Binding(
      get: { allowed && !offline }, set: { allowed = $0 }
    ))
    .disabled(offline)
    Text(offline
      ? "Offline mode requires on-device transcription."
      : "If on-device transcription fails, Apple can receive recordings and imported audio when this is on.")
      .font(.caption)
      .foregroundStyle(.secondary)
  }
}

struct VoiceInputOptions: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var store: AppStore
  @ObservedObject var session: LiveVoiceSession
  let hasChatOverride: Bool
  @State var language: String
  @State var backend: LiveSpeechRecognitionBackend
  @State var provider: UUID? = nil
  @State var allowServer: Bool
  @State var detectLanguage: Bool
  @State var refine: Bool
  @State var target: String
  @State var vocabulary: String
  @State private var ready = true
  @State private var replyVoiceEdits: [String: String] = [:]

  private var assistantVoice: RoleVoiceSettings {
    let voice = store.settings.toolSettings.voices.assistant
    return store.settings.isOffline ? voice.withoutOnlineProvider() : voice
  }

  private var replyLocale: String? {
    guard assistantVoice.provider == .system else { return nil }
    let input = provider != nil && detectLanguage ? session.replyLanguage : language
    guard let requested = target.isEmpty ? input : target else { return nil }
    return assistantVoice.forVoiceReply(in: requested).language
  }

  @ViewBuilder
  private var replyOptions: some View {
    if assistantVoice.provider == .system {
      Section("Spoken replies") {
        if let locale = replyLocale, !locale.isEmpty {
          let voices = TTSVoiceCache.voiceOptions(for: locale)
          let selected = replyVoiceEdits[locale] ?? assistantVoice.replyVoiceIdentifiers[locale] ?? ""
          Picker("Voice", selection: Binding(
            get: { selected }, set: { replyVoiceEdits[locale] = $0 }
          )) {
            Text("Default").tag("")
            if !selected.isEmpty && !voices.contains(where: { $0.identifier == selected }) {
              Text("Unavailable voice").tag(selected).disabled(true)
            }
            ForEach(voices, id: \.identifier) { voice in
              Text(voice.name).tag(voice.identifier)
            }
          }
          Text("Voice for \(SystemLanguageSupport.languageDisplayName(locale)) across voice chats.")
            .font(.caption).foregroundStyle(.secondary)
        } else {
          Text("The reply voice follows the language detected in each transcript.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
    }
  }

  private var recording: Bool {
    session.state == .listening || session.state == .requestingPermission
  }

  private var saveTitle: String {
    if recording { return "Save and Restart" }
    return session.state.isError ? "Save and Retry" : "Save"
  }

  var body: some View {
    NavigationStack {
      Form {
        if let error = session.errorMessage {
          Section { Text(error).foregroundStyle(.red) }
        }
        if !session.transcript.isEmpty {
          Section("Transcript") {
            Text(session.transcript).textSelection(.enabled)
            if !session.processedTranscript.isEmpty {
              Text(session.processedTranscript).textSelection(.enabled).foregroundStyle(.secondary)
            }
          }
        }
        SpeechInputPickers(
          language: $language, backend: $backend, usesProvider: provider != nil,
          allowServer: allowServer && !store.settings.isOffline, offline: store.settings.isOffline,
          detectLanguage: $detectLanguage, ready: $ready)
        if hasChatOverride {
          Text("This chat has its own language for voice input and spoken replies.")
            .font(.caption).foregroundStyle(.secondary)
        }
        replyOptions
        Section("Voice and imported audio") {
          SpeechProviderPicker(endpoints: store.transcriptionProviders, selection: $provider,
            offline: store.settings.isOffline)
          if provider == nil {
            AppleServerOption(allowed: $allowServer, offline: store.settings.isOffline)
          } else {
            Text("Recordings and imported audio are sent to the selected provider.")
              .font(.caption).foregroundStyle(.secondary)
          }
        }
        Section("Voice processing") {
          VoiceProcessingOptions(refine: $refine, target: $target, vocabulary: $vocabulary)
        }
      }
      .navigationTitle("Voice Input")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button(saveTitle) {
            apply()
            dismiss()
          }
          .disabled(!ready || session.isTranscribing || (provider != nil &&
            (store.settings.isOffline || !store.transcriptionProviders.contains { $0.id == provider })))
        }
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
      }
    }
  }

  private func apply() {
    let previous = hasChatOverride ? store.currentConversation?.effectiveLanguageOverrideIdentifier
      : store.settings.conversation.speechRecognitionLanguageIdentifier
    let languageChanged = previous != language || target != store.settings.conversation.speechTranslationTarget
    for (locale, id) in replyVoiceEdits {
      store.settings.toolSettings.voices.assistant.replyVoiceIdentifiers[locale] = id.isEmpty ? nil : id
    }
    if hasChatOverride {
      store.setCurrentConversationLanguageOverride(language)
    } else {
      store.settings.conversation.speechRecognitionLanguageIdentifier = language
    }
    store.settings.conversation.speechRecognitionBackend = backend
    if backend != .nativeIOSSpeechTranscriber || provider != nil {
      store.settings.conversation.backgroundVoiceListeningEnabled = false
    }
    store.selectTranscriptionProvider(provider)
    store.settings.conversation.detectSpeechLanguage = detectLanguage
    store.settings.conversation.refineSpeech = refine
    store.settings.conversation.speechTranslationTarget = target
    store.settings.conversation.speechVocabulary = vocabulary
    store.settings.allowAppleServerTranscription = allowServer
    store.saveSettings()
    if let locale = replyLocale, languageChanged || replyVoiceEdits[locale] != nil {
      session.updateReplyLanguage(locale)
    }
    if recording || session.state.isError { session.restartRecording() }
  }
}

struct VoiceProcessingOptions: View {
  @Binding var refine: Bool
  @Binding var target: String
  @Binding var vocabulary: String

  var body: some View {
    Toggle("Correct words using chat context", isOn: $refine)
    Picker("Translate to", selection: $target) {
      Text("Off").tag("")
      ForEach(SpeechLanguages.providerLanguages, id: \.self) { code in
        Text(SystemLanguageSupport.primaryLanguageDisplayName(code)).tag(code)
      }
    }
    TextField("Preferred languages, names and terms", text: $vocabulary, axis: .vertical)
    Text("Hints go to your transcription provider. Translation and correction send partial transcripts and hints to the Voice agent or current chat model. Correction includes recent messages. If processing fails, the original text is used.")
      .font(.caption).foregroundStyle(.secondary)
  }
}
