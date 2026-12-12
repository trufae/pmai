import Foundation
import MaiCore

extension MaiCLI {
  static func editAutoModelSettings(
    profile: SessionProfile, runtime: AgentRuntime, configuration: inout MaiConfiguration?,
    configurationPath: String?, terminal: TerminalWriter
  ) async {
    guard var draft = configuration, let configurationPath else {
      await terminal.line("error: No writable configuration is active.", to: .standardError)
      return
    }
    do {
      var template = draft.autoModel ?? .init()
      if template.mode != .first { template.mode = .turn }
      template.decisionModel = template.decisionModel ?? ""
      template.prompt = template.prompt ?? ""
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      guard
        let data = await editTemporaryData(
          try encoder.encode(template), suffix: "auto-model.json", terminal: terminal)
      else { return }
      var settings = try JSONDecoder().decode(AutoModelSettings.self, from: data)
      guard settings.mode == .first || settings.mode == .turn else {
        await terminal.line("error: Auto model policy must be first or turn.", to: .standardError)
        return
      }
      if let decision = settings.decisionModel?.trimmingCharacters(in: .whitespacesAndNewlines),
        !decision.isEmpty
      {
        settings.decisionModel = try await configuredAutoModel(
          decision, currentProvider: profile.provider, runtime: runtime)
      } else {
        settings.decisionModel = nil
      }
      if settings.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
        settings.prompt = nil
      }
      for (name, value) in settings.profiles {
        settings.profiles[name] = try await configuredAutoModel(
          value, currentProvider: profile.provider, runtime: runtime)
      }
      draft.autoModel = settings
      try draft.save(to: URL(fileURLWithPath: configurationPath))
      configuration = draft
      await terminal.line("Saved Auto model settings.")
    } catch {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
    }
  }

  private static func configuredAutoModel(
    _ value: String, currentProvider: ProviderID, runtime: AgentRuntime
  ) async throws -> String {
    let target = try ModelSelection(value, currentProvider: currentProvider)
    guard await runtime.registeredProvider(target.provider) != nil else {
      throw MaiConfigurationError.unknownProvider(target.provider.rawValue)
    }
    return "\(target.provider.rawValue)::\(target.model)"
  }
}
