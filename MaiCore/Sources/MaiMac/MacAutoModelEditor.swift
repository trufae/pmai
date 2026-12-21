import Foundation
import MaiCore
import SwiftUI

extension Notification.Name {
  static let macAutoModelSaved = Notification.Name("pmai.mac.autoModelSaved")
}

/// The HTTP proxy reads the selected workspace's configuration when it starts.
struct MacAutoModelDraft: Identifiable {
  var id: URL { document.url }
  private let document: ConfigurationDocument
  var decision: String
  var prompt: String
  var profiles: [String: String]
  var custom: [MacKeyValue]

  init(url: URL) throws {
    document = try ConfigurationDocument(url: url, initialData: MacSettingsStore.initialData())
    let settings = document.configuration.autoModel ?? .init()
    decision = settings.decisionModel ?? ""
    prompt = settings.prompt ?? ""
    profiles = settings.profiles
    custom = MacKeyValue.rows(settings.profiles.filter { AutoModelProfile(rawValue: $0.key) == nil })
  }

  var models: [String] {
    document.configuration.providers.compactMap { provider in
      guard provider.kind.rawValue != "acp", let model = provider.defaultModel else { return nil }
      return provider.id + "::" + model
    }.sorted()
  }

  func save() throws {
    var document = document
    var configuration = document.configuration
    var settings = configuration.autoModel ?? .init()
    func selector(_ raw: String) throws -> String? {
      let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !value.isEmpty else { return nil }
      let selection = try ModelSelection(value, currentProvider: "default")
      if value.contains("::") {
        guard let provider = configuration.providers.first(where: { $0.id == selection.provider.rawValue }) else {
          throw MaiConfigurationError.unknownProvider(selection.provider.rawValue)
        }
        guard provider.kind.rawValue != "acp" else {
          throw MaiConfigurationError.invalidFile("Auto routing requires a model provider. ACP agents manage their own tool loop.")
        }
      }
      return value
    }
    settings.decisionModel = try selector(decision)
    settings.prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : prompt
    settings.profiles = [:]
    for profile in AutoModelProfile.allCases {
      settings[profile] = try selector(profiles[profile.rawValue] ?? "")
    }
    for row in custom where !row.key.isEmpty || !row.value.isEmpty {
      guard AutoModelSettings.isProfileName(row.key), AutoModelProfile(rawValue: row.key) == nil,
        settings.profiles[row.key] == nil, let model = try selector(row.value) else {
        throw MaiConfigurationError.invalidFile("Each custom profile needs a unique lowercase name and a model.")
      }
      settings.profiles[row.key] = model
    }
    configuration.autoModel = settings
    try document.save(configuration)
  }
}

struct MacAutoModelEditor: View {
  @State var draft: MacAutoModelDraft
  let didSave: (URL) -> Void

  var body: some View {
    MacSettingsSheet(title: "Auto Model Routing", save: {
      try draft.save()
      didSave(draft.id)
    }) {
      Form {
        Section("OpenAI-compatible proxy") {
          Text("Request the model “auto” to route each request. These settings also apply to chats using Auto.")
          Text(draft.id.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
          model("Decision model", $draft.decision)
          Text("Leave blank to use the fast profile or the current model.").font(.caption).foregroundStyle(.secondary)
        }
        Section("Model profiles") {
          ForEach(AutoModelProfile.allCases, id: \.rawValue) { profile in
            model(profile.rawValue.capitalized, $draft.profiles[profile.rawValue].orEmpty)
          }
          Text("Use provider::model or a model on the current provider. Leave unused profiles blank.")
            .font(.caption).foregroundStyle(.secondary)
          MacKeyValueEditor(title: "Custom profiles", rows: $draft.custom)
        }
        MacSettingsText(title: "Routing instructions (optional)", text: $draft.prompt, height: 100)
      }.formStyle(.grouped)
    }
  }

  private func model(_ title: String, _ value: Binding<String>) -> some View {
    HStack {
      TextField(title, text: value)
      if !draft.models.isEmpty {
        Menu("Choose…") {
          ForEach(draft.models, id: \.self) { name in Button(name) { value.wrappedValue = name } }
        }.fixedSize()
      }
    }
  }
}
