import Foundation
import MaiCore

typealias OllamaScanResult = LocalInferenceDiscovery.Endpoint

enum OllamaNetworkScanner {
  static let defaultPort = 11434

  static func defaultRange() -> String {
    LocalInferenceDiscovery.defaultRange()
  }

  static func scan(
    rangeText: String,
    port: Int,
    onFound: @escaping @MainActor @Sendable (OllamaScanResult) -> Void
  ) async throws -> [OllamaScanResult] {
    guard !rangeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw MissingRange()
    }
    return try await LocalInferenceDiscovery.scan(range: rangeText, ports: [port], onFound: onFound)
  }

  static func isLikelyLocalOllamaBaseURL(_ value: String) -> Bool {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let components = URLComponents(string: trimmed),
      components.scheme?.lowercased() == "http",
      components.path == "/v1",
      components.port == defaultPort,
      let host = components.host?.lowercased()
    else { return false }
    if host == "localhost" || host == "127.0.0.1" { return true }
    let octets = host.split(separator: ".").compactMap { UInt8($0) }
    guard octets.count == 4 else { return false }
    switch (octets[0], octets[1]) {
    case (10, _), (172, 16...31), (192, 168): return true
    default: return false
    }
  }

  private struct MissingRange: LocalizedError {
    var errorDescription: String? { "Enter a local network range to scan." }
  }
}
