import MaiCore
import MaiUI
import SwiftUI

struct ForgeMaiSharing: View {
  let endpoints: [OpenAIEndpoint]
  @State private var selected = Set<String>()
  @State private var status = ""
  @State private var busy = true

  private var available: [ConfiguredProvider] {
    endpoints.compactMap { endpoint in
      guard endpoint.isEnabled, endpoint.kind == .openAI, endpoint.authMethod == .apiKey,
        let url = URL(string: endpoint.baseURL), url.host != nil, !endpoint.defaultModel.isEmpty
      else { return nil }
      return ConfiguredProvider(id: endpoint.id.uuidString, kind: .openAI, displayName: endpoint.name,
        baseURL: url, defaultModel: endpoint.defaultModel, apiKey: endpoint.apiKey, headers: endpoint.headers)
    }
  }

  var body: some View {
    Form {
      Section {
        ForEach(available) { profile in
          Toggle(isOn: Binding(get: { selected.contains(profile.id) }, set: { enabled in
            if enabled { selected.insert(profile.id) } else { selected.remove(profile.id) }
          })) {
            Text(profile.displayName ?? profile.id)
            Text(profile.defaultModel ?? "").font(.caption)
          }
        }
        if available.isEmpty { Text("No enabled OpenAI-compatible profiles with a default model.") }
      } footer: {
        Text("Share a copy of the selected endpoints, API keys and headers with the Mai app group on this device. Save again after changing keys. OAuth accounts are excluded.")
      }
      Section {
        Button("Save shared providers") { save(available.filter { selected.contains($0.id) }) }
        Button("Stop sharing all providers", role: .destructive) { save([]) }
        if !status.isEmpty { Text(status) }
      }
    }
    .disabled(busy)
    .navigationTitle("ForgeMai")
    .task {
      defer { busy = false }
      do { selected = Set(try await DeviceKeychain.shared.profiles().map(\.id)) }
      catch { status = error.localizedDescription }
    }
  }

  private func save(_ profiles: [ConfiguredProvider]) {
    busy = true
    Task {
      defer { busy = false }
      do {
        try await DeviceKeychain.shared.share(profiles)
        selected = Set(profiles.map(\.id))
        status = profiles.isEmpty ? "Sharing stopped." : "Shared \(profiles.count) providers."
      } catch { status = error.localizedDescription }
    }
  }
}
