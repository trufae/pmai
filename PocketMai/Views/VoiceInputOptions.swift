import SwiftUI

struct SpeechInputPickers: View {
  @Binding var language: String
  @Binding var backend: LiveSpeechRecognitionBackend
  let usesProvider: Bool

  var body: some View {
    Picker("Speech to Text", selection: $backend) {
      ForEach(LiveSpeechRecognitionBackend.allCases) { backend in
        Label(
          backend.displayName,
          systemImage: backend.systemImage
        )
        .tag(backend)
        .disabled(!backend.isRuntimeAvailable)
      }
    }
    .pickerStyle(.menu)
    .disabled(usesProvider)
    Picker("Language", selection: speechRecognitionPrimaryLanguageBinding) {
      ForEach(speechRecognitionPrimaryLanguages, id: \.self) { primary in
        Text(SystemLanguageSupport.primaryLanguageDisplayName(primary)).tag(primary)
      }
    }
    .pickerStyle(.menu)

    let variants = speechRecognitionVariants(
      forPrimary: speechRecognitionPrimaryLanguageBinding.wrappedValue)
    if variants.count > 1 {
      Picker("Region", selection: Binding(
        get: { SystemLanguageSupport.canonicalLanguageIdentifier(language) },
        set: { language = $0 }
      )) {
        ForEach(variants, id: \.self) { id in
          Text(SystemLanguageSupport.variantDisplayName(id)).tag(id)
        }
      }
      .pickerStyle(.menu)
    }
  }

  private var speechRecognitionLocaleIdentifiers: [String] {
    SystemLanguageSupport.sortedLanguageIdentifiers(
      SystemLanguageSupport.speechRecognitionLocaleIdentifiers + [language])
  }

  private var speechRecognitionPrimaryLanguages: [String] {
    let primaries = Set(
      speechRecognitionLocaleIdentifiers.compactMap {
        SystemLanguageSupport.primaryLanguageCode($0)
      })
    return Array(primaries).sorted {
      SystemLanguageSupport.primaryLanguageDisplayName($0)
        .localizedCaseInsensitiveCompare(SystemLanguageSupport.primaryLanguageDisplayName($1))
        == .orderedAscending
    }
  }

  private func speechRecognitionVariants(forPrimary primary: String) -> [String] {
    speechRecognitionLocaleIdentifiers
      .filter { SystemLanguageSupport.primaryLanguageCode($0) == primary }
      .sorted {
        SystemLanguageSupport.variantDisplayName($0)
          .localizedCaseInsensitiveCompare(SystemLanguageSupport.variantDisplayName($1))
          == .orderedAscending
      }
  }

  private var speechRecognitionPrimaryLanguageBinding: Binding<String> {
    Binding(
      get: { SystemLanguageSupport.primaryLanguageCode(language) ?? language },
      set: { newPrimary in
        let variants = speechRecognitionVariants(forPrimary: newPrimary)
        if variants.contains(SystemLanguageSupport.canonicalLanguageIdentifier(language)) { return }
        language = variants.first ?? newPrimary
      }
    )
  }
}

struct SpeechProviderPicker: View {
  let endpoints: [OpenAIEndpoint]
  @Binding var selection: UUID?
  let offline: Bool

  var body: some View {
    Picker("Audio Provider", selection: $selection) {
      Text("Apple Speech").tag(Optional<UUID>.none)
      ForEach(endpoints.filter { $0.isEnabled && $0.kind == .openAICompatible }) { endpoint in
        Text(endpoint.displayName).tag(Optional(endpoint.id))
          .disabled(offline)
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

  private var recording: Bool {
    session.state == .listening || session.state == .requestingPermission
  }

  private var saveTitle: String {
    if recording { return "Save and Restart Recording" }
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
          }
        }
        Section {
          SpeechInputPickers(language: $language, backend: $backend, usesProvider: provider != nil)
        } footer: {
          if hasChatOverride {
            Text("This chat has its own language for voice input and spoken replies.")
          } else if provider == nil && backend == .nativeIOSSpeechTranscriber {
            Text("If Live is unavailable, transcription starts after you finish speaking.")
          }
        }
        Section("Recordings and imported audio") {
          SpeechProviderPicker(endpoints: store.settings.openAIEndpoints, selection: $provider,
            offline: store.settings.isOffline)
          if provider == nil {
            AppleServerOption(allowed: $allowServer, offline: store.settings.isOffline)
          } else {
            Text("Recordings and imported audio are sent to the selected provider.")
              .font(.caption).foregroundStyle(.secondary)
          }
        }
        Section {
          Button(saveTitle) {
            apply()
            dismiss()
          }
          .disabled(session.isTranscribing || (store.settings.isOffline && provider != nil))
        } footer: {
          if recording {
            Text("Restarting discards this recording. Cancel to keep listening.")
          }
        }
      }
      .navigationTitle("Voice Input")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
      }
    }
  }

  private func apply() {
    if hasChatOverride {
      store.setCurrentConversationLanguageOverride(language)
    } else {
      store.settings.conversation.speechRecognitionLanguageIdentifier = language
    }
    store.settings.conversation.speechRecognitionBackend = backend
    if backend != .nativeIOSSpeechTranscriber || provider != nil {
      store.settings.conversation.backgroundVoiceListeningEnabled = false
    }
    store.settings.transcriptionEndpointID = provider
    store.settings.allowAppleServerTranscription = allowServer
    store.saveSettings()
    if recording || session.state.isError { session.restartRecording() }
  }
}
