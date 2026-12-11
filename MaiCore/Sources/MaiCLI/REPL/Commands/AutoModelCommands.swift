import Foundation
import MaiCore

extension MaiCLI {
  static let autoModelHelp = """
    /am PROMPT                     Ask the decision model to choose for one reply
    /am fast|coding|hard|cheap PROMPT
                                   Use a saved model directly for one reply
    /am -- PROMPT                  Treat the first word as part of the prompt
    /am --mode off|first|turn|default
                                   Set automatic routing for this chat
    /am --decision [PROVIDER::]MODEL
                                   Save the decision model (use - to clear)
    /am --profile PROFILE [PROVIDER::]MODEL
                                   Save a profile model (use - to clear)
    """

  static func handleAutoModelCommand(
    _ argument: String, session: inout REPLSession, configuration: inout MaiConfiguration?,
    configurationPath: String?, runtime: AgentRuntime, terminal: TerminalWriter
  ) async {
    do {
      let words = try shellWords(argument)
      var settings = configuration?.autoModel ?? .init()
      if words.first == "--mode", words.count == 2 {
        let name = words[1].lowercased()
        let mode = AutoModelMode(rawValue: name)
        guard mode != nil || name == "default" else {
          await terminal.line(autoModelHelp)
          return
        }
        session.profile.autoModelMode = mode
        let effective = mode ?? settings.mode
        await terminal.line("Automatic model selection for this chat: \(effective.rawValue).")
        return
      }
      let profile =
        words.first == "--profile" && words.count == 3
        ? AutoModelProfile(rawValue: words[1].lowercased()) : nil
      guard (words.first == "--decision" && words.count == 2) || profile != nil,
        let value = words.last
      else {
        let mode = session.profile.autoModelMode ?? settings.mode
        var lines = [
          "Mode: \(mode.rawValue)",
          "Decision model: \(settings.decisionModel ?? "fast profile or current model")",
        ]
        for profile in AutoModelProfile.allCases {
          if let model = settings[profile] { lines.append("\(profile.rawValue): \(model)") }
        }
        await terminal.line(lines.joined(separator: "\n") + "\n\n" + autoModelHelp)
        return
      }
      guard var draft = configuration, let configurationPath else {
        await terminal.line("error: No writable configuration is active.", to: .standardError)
        return
      }
      var selector: String?
      if value != "-" {
        let target = try ModelSelection(value, currentProvider: session.profile.provider)
        guard await runtime.registeredProvider(target.provider) != nil else {
          throw MaiConfigurationError.unknownProvider(target.provider.rawValue)
        }
        selector = "\(target.provider.rawValue)::\(target.model)"
      }
      if let profile { settings[profile] = selector } else { settings.decisionModel = selector }
      draft.autoModel = settings
      try draft.save(to: URL(fileURLWithPath: configurationPath))
      configuration = draft
      await terminal.line(
        "Saved /AM \(profile?.rawValue ?? "decision") model: \(selector ?? "default").")
    } catch {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
    }
  }
}
