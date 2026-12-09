import Foundation
import MaiCore
import MaiMarkdown
import MaiOpenAI

extension MaiCLI {
  static let scanHelp = """
    /scan [RANGE]
    Discover OpenAI-compatible HTTP providers on ports 11434, 8000, 8001, and 8002.
    With no range, use the active local IPv4 subnet or fall back to 127.0.0.1.
    Examples of ranges: 192.168.1, 192.168.1., 192.168.1.*, 192.168.1.42,
    192.168.1.20-40, 192.168.1.0/24, and 192.168.1.0/255.255.255.0.
    Use local IPv4 ranges of up to 1024 addresses. On larger local subnets,
    automatic discovery uses the interface's /24. Press Ctrl+C to cancel.
    A provider must return a model catalog from /v1/models without credentials.
    """

  static func handleScanCommand(_ argument: String, terminal: TerminalWriter) async {
    if ["--help", "-h"].contains(argument) {
      await terminal.line(scanHelp)
      return
    }
    let range = argument.isEmpty ? LocalInferenceDiscovery.defaultRange() : argument
    do {
      await terminal.line("Scanning \(range)…")
      let endpoints = try await LocalInferenceDiscovery.scan(range: range)
      if endpoints.isEmpty {
        await terminal.line("No OpenAI-compatible endpoints found in \(range).")
      } else {
        await terminal.table(inferenceEndpointsTable(endpoints))
      }
    } catch is CancellationError {
      // The REPL reports the interrupted command and restores the prompt.
    } catch {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
    }
  }

  static let providerScanUsage = "/provider scan NAME [RANGE | --use IP]"

  static func handleProviderScanCommand(
    _ fields: [String], session: REPLSession, runtime: AgentRuntime, plugins: PluginRegistry,
    configuration: inout MaiConfiguration?, services: REPLServices, terminal: TerminalWriter
  ) async {
    let replacing = fields.count == 3 && fields[1] == "--use"
    guard replacing || (1...2).contains(fields.count) && !fields.contains("--use") else {
      await terminal.line(providerScanUsage)
      return
    }
    let id = fields[0]
    guard var draft = configuration, let index = draft.providers.firstIndex(where: { $0.id == id }) else {
      await terminal.line("Unknown configured provider '\(id)'. Use /provider list.")
      return
    }
    var provider = draft.providers[index]
    guard let url = providerScanURL(provider, effectiveURL: services.providerBaseURLs.url(for: id)),
      let oldHost = url.host else {
      await terminal.line("Provider '\(id)' needs a saved local IPv4 HTTP base URL. Run without a base URL override.")
      return
    }
    let selectCommand = providerScanCommand(for: id) + " --use"
    do {
      let port = url.port ?? 80
      let basePath: String
      if provider.kind == .systemOne {
        var base = url
        if base.lastPathComponent == "systemone" { base.deleteLastPathComponent() }
        if ["v1", "api"].contains(base.lastPathComponent) { base.deleteLastPathComponent() }
        basePath = base.appendingPathComponent("v1").path
      } else {
        basePath = try OpenAICompatibleProvider.modelCatalogURL(baseURL: url).deletingLastPathComponent().path
      }
      let range = fields.dropFirst().last ?? LocalInferenceDiscovery.defaultRange(near: oldHost)
      if replacing && !LocalInferenceDiscovery.isLocalIPv4(range) {
        await terminal.line("Choose a single local IPv4 address with \(selectCommand) IP.")
        return
      }
      await terminal.line("Scanning \(range) on port \(port) for '\(id)'…")
      let endpoints = try await LocalInferenceDiscovery.scan(range: range, ports: [port], basePath: basePath)
      if replacing {
        guard let endpoint = endpoints.first else {
          await terminal.line("No readable model catalog at \(range):\(port).")
          return
        }
        guard endpoint.host != oldHost else {
          await terminal.line("Provider '\(id)' already uses \(oldHost).")
          return
        }
        guard let path = services.configurationPath,
          var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
          throw MaiConfigurationError.invalidFile("No writable configuration is active.")
        }
        components.host = endpoint.host
        guard let updated = components.url else { throw MaiConfigurationError.invalidFile("Invalid provider URL.") }
        let file = URL(fileURLWithPath: path)
        var saved = FileManager.default.fileExists(atPath: path) ? try MaiConfiguration.load(from: file) : draft
        guard let savedIndex = saved.providers.firstIndex(where: { $0.id == id }),
          saved.providers[savedIndex].kind == provider.kind,
          let savedURL = saved.providers[savedIndex].baseURL, [url, updated].contains(savedURL) else {
          throw MaiConfigurationError.invalidFile("The saved connection for '\(id)' changed. Reopen pmai before repairing it.")
        }
        provider.baseURL = updated
        let instance = try await plugins.makeProvider(from: provider, environment: ProcessInfo.processInfo.environment)
        try Task.checkCancellation()
        saved.providers[savedIndex].baseURL = updated
        try saved.save(to: file)
        try await runtime.register(instance, replacingExisting: true)
        draft.providers[index] = provider
        configuration = draft
        services.providerBaseURLs.set(updated, for: id)
        await terminal.line("Provider '\(id)' moved from \(oldHost) to \(endpoint.host) (saved and reloaded).")
        return
      }

      let providerID = ProviderID(id)
      var known = services.modelCatalog.modelIDs(for: providerID)
      if let model = provider.defaultModel { known.insert(model) }
      if session.profile.provider == providerID { known.insert(session.profile.model) }
      let candidates = endpoints.filter { $0.host != oldHost }
      let matches = candidates.filter { !known.isDisjoint(with: $0.models) }
      if endpoints.contains(where: { $0.host == oldHost }) {
        await terminal.line("The current address \(oldHost) still answers model discovery.")
      }
      guard !candidates.isEmpty else {
        await terminal.line("No other endpoints with a readable model catalog found for '\(id)'.")
        return
      }
      if !known.isEmpty {
        await terminal.line(matches.isEmpty ? "No endpoints advertised a known model for '\(id)'."
          : "Endpoints advertising known models for '\(id)' are listed first.")
      }
      let ordered = matches + candidates.filter { known.isDisjoint(with: $0.models) }
      await terminal.table(inferenceEndpointsTable(ordered))
      await terminal.line("To save the address, run \(selectCommand) IP with the IP you recognize.")
    } catch is CancellationError {
      // The foreground REPL command handles interrupt reporting.
    } catch {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
    }
  }

  static func providerScanHint(
    error: any Error, providerID: ProviderID, configuration: MaiConfiguration?, services: REPLServices
  ) -> String? {
    let id = providerID.rawValue
    guard let provider = configuration?.providers.first(where: { $0.id == id }),
      let host = providerScanURL(provider, effectiveURL: services.providerBaseURLs.url(for: id))?.host,
      !host.hasPrefix("127.") else { return nil }
    let code: URLError.Code?
    if let transport = error as? ProviderTransportError {
      guard transport.statusCode == nil, transport.host == host else { return nil }
      code = .init(rawValue: transport.code)
    } else if let network = error as? URLError {
      if let failedHost = network.failingURL?.host, failedHost != host { return nil }
      code = network.code
    } else { return nil }
    guard let code,
      [.cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet, .timedOut].contains(code)
    else { return nil }
    return "If this provider's local IP address changed, run \(providerScanCommand(for: id))."
  }

  private static func providerScanCommand(for id: String) -> String {
    let simple = id.allSatisfy { $0.isLetter || $0.isNumber || "._-".contains($0) }
    return "/provider scan " + (simple ? id : shellQuote(id))
  }

  private static func providerScanURL(_ provider: ConfiguredProvider, effectiveURL: URL?) -> URL? {
    guard [.openAICompatible, .systemOne].contains(provider.kind),
      let url = provider.baseURL, effectiveURL == nil || effectiveURL == url,
      url.scheme?.lowercased() == "http", let host = url.host,
      LocalInferenceDiscovery.isLocalIPv4(host) else { return nil }
    return url
  }

  private static func inferenceEndpointsTable(_ endpoints: [LocalInferenceDiscovery.Endpoint]) -> MarkdownTable {
    // Only echo valid results from the network, and keep their text out of
    // terminal control sequences and Markdown syntax.
    func cell(_ value: String) -> String {
      let text = value.unicodeScalars.map { scalar in
        switch scalar.properties.generalCategory {
        case .control, .format: return " "
        default: return String(scalar)
        }
      }.joined()
      return markdownTableCell(text).replacingOccurrences(of: "\\|", with: "&#124;")
    }
    let rows = endpoints.map { endpoint in
      let models = endpoint.models.prefix(3).joined(separator: ", ")
      let headers = endpoint.serverHeaders.sorted { $0.key < $1.key }
        .map { "\($0.key): \($0.value)" }.joined(separator: ", ")
      return [endpoint.host, endpoint.url, models, headers].map(cell)
    }
    return MarkdownTable(
      headers: ["IP address", "Base URL", "Models", "Server headers"],
      alignments: Array(repeating: .leading, count: 4), rows: rows)
  }
}
