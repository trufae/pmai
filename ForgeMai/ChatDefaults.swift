import MaiACP
import MaiCoding
import MaiCore
import SwiftUI

enum ChatScope {
  case global, project

  var title: String { self == .global ? "Global AI defaults" : "Project AI defaults" }
  var reset: String { self == .global ? "Use host defaults" : "Use global defaults" }
}

struct ChatDefaults: Codable, Equatable {
  // Changing providers refreshes the model list. Models can change the available variants.
  static let keys = ["provider", "model", "reasoning", "variant"]
  private var values: [String: String] = [:]

  init?(_ options: [RemoteSessionOption]) {
    for option in options where Self.keys.contains(option.id) {
      values[option.id] = option.currentValue.stringValue
    }
    guard values["model"] != nil else { return nil }
  }

  var summary: String {
    Self.keys.compactMap { values[$0] }.filter { !$0.isEmpty }.joined(separator: " · ")
  }

  var settings: CodingSettings {
    var settings = CodingSettings()
    for key in Self.keys {
      if let value = values[key] { settings.record(key, .string(value)) }
    }
    return settings
  }

  func preview(_ options: [RemoteSessionOption]) -> [RemoteSessionOption] {
    var result = options
    let changed = options.contains { $0.id == "provider" && $0.currentValue.stringValue != values["provider"] }
    for key in Self.keys {
      guard let value = values[key] else { continue }
      if let index = result.firstIndex(where: { $0.id == key }) {
        if changed && key == "model" { result[index].choices = [] }
        result[index].currentValue = .string(value)
      } else {
        result.append(.init(id: key, name: key.capitalized, currentValue: .string(value)))
      }
    }
    return result
  }

  func matchesCatalog(_ options: [RemoteSessionOption]) -> Bool {
    values.allSatisfy { key, value in
      guard let option = options.first(where: { $0.id == key }) else { return false }
      return key == "provider" ? option.currentValue == .string(value) : option.accepts(.string(value))
    }
  }

  func configure(_ client: any RemoteSessionClient, options: inout [RemoteSessionOption]) async throws -> Bool {
    for key in Self.keys {
      guard let value = values[key] else { continue }
      guard let option = options.first(where: { $0.id == key }) else { return false }
      if option.currentValue == .string(value) { continue }
      guard option.accepts(.string(value)) else { return false }
      try Task.checkCancellation()
      options = try await client.setConfigurationOption(id: key, value: .string(value))
    }
    return true
  }
}

struct ChatDefaultsButton: View {
  let project: Project
  let scope: ChatScope
  @Environment(Desk.self) private var desk
  @State private var editing = false
  @State private var runID = UUID()

  var body: some View {
    let saved = desk.chatDefaults(scope, project)
    Button {
      runID = UUID()
      editing = true
    } label: {
      HStack {
        VStack(alignment: .leading, spacing: 3) {
          Label(scope.title, systemImage: "slider.horizontal.3")
          Text(saved?.summary ?? (scope == .global ? "Host defaults" : "Global defaults"))
            .font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
      }.frame(minHeight: 44).contentShape(Rectangle())
    }
    .sheet(isPresented: $editing) {
      ChatSettings(project: project, cwd: project.cwd, runID: runID, sessionID: nil,
        scope: scope, options: desk.recent.chatOptions(in: project)) { _, _ in }
    }
  }
}
