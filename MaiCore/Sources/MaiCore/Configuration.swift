import MaiMeters
import Foundation

/// An open-ended configuration discriminator. MaiCore reserves the static
/// values below for its built-in factories; hosts may define any other value.
public struct ConfiguredProviderKind: RawRepresentable, Codable, Hashable, Sendable,
  ExpressibleByStringLiteral, CustomStringConvertible
{
  public var rawValue: String

  public init(rawValue: String) {
    self.rawValue = rawValue == "openAICompatible" ? "openai" : rawValue
  }
  public init(_ rawValue: String) { self.init(rawValue: rawValue) }
  public init(stringLiteral value: String) { self.init(value) }
  public var description: String { rawValue }

  public init(from decoder: Decoder) throws {
    self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }

  public static let hello: ConfiguredProviderKind = "hello"
  public static let openAI: ConfiguredProviderKind = "openai"
  /// Source compatibility for hosts using the former provider-kind name.
  public static let openAICompatible = openAI
  public static let chatGPT: ConfiguredProviderKind = "chatgpt"
  public static let systemOne: ConfiguredProviderKind = "systemone"
  public static let apple: ConfiguredProviderKind = "apple"
  public static let mlx: ConfiguredProviderKind = "mlx"
}

public struct ConfiguredProvider: Codable, Equatable, Identifiable, Sendable {
  public var id: String
  public var kind: ConfiguredProviderKind
  public var displayName: String?
  public var baseURL: URL?
  /// Model to use when an agent does not select one explicitly.
  public var defaultModel: String?
  public var apiKey: String?
  public var apiKeyEnvironment: String?
  /// A file holding the key, for secrets mounted on disk rather than exported
  /// into the environment; read at every use, with surrounding whitespace dropped.
  public var apiKeyFile: String?
  public var headers: [String: String]
  public var headerEnvironment: [String: String]
  public var timeout: TimeInterval?
  /// Provider-specific settings preserved by the shared configuration format.
  public var options: [String: JSONValue]

  public init(
    id: String,
    kind: ConfiguredProviderKind,
    displayName: String? = nil,
    baseURL: URL? = nil,
    defaultModel: String? = nil,
    apiKey: String? = nil,
    apiKeyEnvironment: String? = nil,
    apiKeyFile: String? = nil,
    headers: [String: String] = [:],
    headerEnvironment: [String: String] = [:],
    timeout: TimeInterval? = nil,
    options: [String: JSONValue] = [:]
  ) {
    self.id = id
    self.kind = kind
    self.displayName = displayName
    self.baseURL = baseURL
    self.defaultModel = defaultModel
    self.apiKey = apiKey
    self.apiKeyEnvironment = apiKeyEnvironment
    self.apiKeyFile = apiKeyFile
    self.headers = headers
    self.headerEnvironment = headerEnvironment
    self.timeout = timeout
    self.options = options
  }

  private enum CodingKeys: String, CodingKey {
    case id, kind, displayName, baseURL, defaultModel, apiKey, apiKeyEnvironment, apiKeyFile, headers,
      headerEnvironment, timeout
    case options
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: try container.decode(String.self, forKey: .id),
      kind: try container.decode(ConfiguredProviderKind.self, forKey: .kind),
      displayName: try container.decodeIfPresent(String.self, forKey: .displayName),
      baseURL: try container.decodeIfPresent(URL.self, forKey: .baseURL),
      defaultModel: try container.decodeIfPresent(String.self, forKey: .defaultModel),
      apiKey: try container.decodeIfPresent(String.self, forKey: .apiKey),
      apiKeyEnvironment: try container.decodeIfPresent(String.self, forKey: .apiKeyEnvironment),
      apiKeyFile: try container.decodeIfPresent(String.self, forKey: .apiKeyFile),
      headers: try ProviderHeaders.decode(from: container, forKey: .headers),
      headerEnvironment: try container.decodeIfPresent(
        [String: String].self,
        forKey: .headerEnvironment) ?? [:],
      timeout: try container.decodeIfPresent(TimeInterval.self, forKey: .timeout),
      options: try container.decodeIfPresent([String: JSONValue].self, forKey: .options) ?? [:])
  }

  /// Validates a provider draft before a host saves it or opens a connection.
  /// Missing URLs remain the provider factory's responsibility (some kinds have defaults).
  public func validate() throws {
    if let model = defaultModel, model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      throw ConfiguredProviderValidationError.emptyDefaultModel
    }
    if [.openAICompatible, .systemOne].contains(kind), let baseURL,
      !["http", "https"].contains(baseURL.scheme?.lowercased() ?? "") || baseURL.host?.isEmpty != false
    {
      throw ConfiguredProviderValidationError.invalidBaseURL(baseURL.absoluteString)
    }
    if let timeout, !timeout.isFinite || timeout <= 0 {
      throw ConfiguredProviderValidationError.invalidTimeout
    }
  }

  public func resolvedHeaders(environment: [String: String]) throws -> [String: String] {
    var resolved = headers
    for (header, environmentName) in headerEnvironment {
      guard let value = environment[environmentName], !value.isEmpty else {
        throw MaiConfigurationError.missingEnvironmentVariable(environmentName)
      }
      resolved[header] = value
    }
    return resolved
  }

  /// The key to send: the environment variable when it is set (empty means
  /// none), else the file when one is named, else the literal.
  public func resolvedAPIKey(environment: [String: String]) throws -> String? {
    if let apiKeyEnvironment, !apiKeyEnvironment.isEmpty, let value = environment[apiKeyEnvironment]
    {
      return value.isEmpty ? nil : value
    }
    if let apiKeyFile, !apiKeyFile.trimmingCharacters(in: .whitespaces).isEmpty {
      let value = try Self.apiKey(fromFile: apiKeyFile)
      return value.isEmpty ? nil : value
    }
    return apiKey
  }

  /// The contents of a key file, trimmed: a trailing newline is the norm.
  public static func apiKey(fromFile path: String) throws -> String {
    let expanded = NSString(string: path.trimmingCharacters(in: .whitespacesAndNewlines))
      .expandingTildeInPath
    guard let text = try? String(contentsOfFile: expanded, encoding: .utf8) else {
      throw MaiConfigurationError.unreadableAPIKeyFile(expanded)
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

public enum ConfiguredProviderValidationError: LocalizedError, Equatable, Sendable {
  case emptyDefaultModel
  case invalidBaseURL(String)
  case invalidTimeout

  public var errorDescription: String? {
    switch self {
    case .emptyDefaultModel: "defaultModel must be a model ID or null."
    case .invalidBaseURL(let value):
      "baseURL must be an http:// or https:// URL with a host, got '\(value)'. Use the API endpoint, for example https://api.openai.com/v1."
    case .invalidTimeout: "timeout must be a positive number of seconds, such as 600, or null."
    }
  }
}

public struct ConfiguredPlugin: Codable, Equatable, Sendable {
  public var path: String
  public var enabled: Bool
  public var required: Bool

  public init(path: String, enabled: Bool = true, required: Bool = true) {
    self.path = path
    self.enabled = enabled
    self.required = required
  }

  private enum CodingKeys: String, CodingKey { case path, enabled, required }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      path: try container.decode(String.self, forKey: .path),
      enabled: try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true,
      required: try container.decodeIfPresent(Bool.self, forKey: .required) ?? true)
  }
}

public struct ConfiguredToolSource: Codable, Equatable, Identifiable, Sendable {
  public var id: String
  public var kind: String
  public var enabled: Bool
  public var displayName: String?
  public var options: [String: JSONValue]

  public init(
    id: String,
    kind: String,
    enabled: Bool = true,
    displayName: String? = nil,
    options: [String: JSONValue] = [:]
  ) {
    self.id = id
    self.kind = kind
    self.enabled = enabled
    self.displayName = displayName
    self.options = options
  }

  private enum CodingKeys: String, CodingKey { case id, kind, enabled, displayName, options }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: try container.decode(String.self, forKey: .id),
      kind: try container.decode(String.self, forKey: .kind),
      enabled: try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true,
      displayName: try container.decodeIfPresent(String.self, forKey: .displayName),
      options: try container.decodeIfPresent([String: JSONValue].self, forKey: .options) ?? [:])
  }

  public func context(environment: [String: String]) -> PluginFactoryContext {
    PluginFactoryContext(
      id: id,
      displayName: displayName,
      options: options,
      environment: environment)
  }
}

public struct ConfiguredOCRProvider: Codable, Equatable, Identifiable, Sendable {
  public var id: String
  public var kind: String
  public var enabled: Bool
  public var displayName: String?
  public var options: [String: JSONValue]

  public init(
    id: String,
    kind: String,
    enabled: Bool = true,
    displayName: String? = nil,
    options: [String: JSONValue] = [:]
  ) {
    self.id = id
    self.kind = kind
    self.enabled = enabled
    self.displayName = displayName
    self.options = options
  }

  private enum CodingKeys: String, CodingKey { case id, kind, enabled, displayName, options }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: try container.decode(String.self, forKey: .id),
      kind: try container.decode(String.self, forKey: .kind),
      enabled: try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true,
      displayName: try container.decodeIfPresent(String.self, forKey: .displayName),
      options: try container.decodeIfPresent([String: JSONValue].self, forKey: .options) ?? [:])
  }

  public func context(environment: [String: String]) -> PluginFactoryContext {
    PluginFactoryContext(
      id: id,
      displayName: displayName,
      options: options,
      environment: environment)
  }
}

public struct ConfiguredMCPServer: Codable, Equatable, Identifiable, Sendable {
  public var id: String
  public var kind: String
  public var enabled: Bool
  public var displayName: String?
  public var url: URL?
  public var command: String?
  public var args: [String]
  public var env: [String: String]
  public var cwd: String?
  public var headers: [String: String]
  public var headerEnvironment: [String: String]
  public var bearerToken: String?
  public var bearerTokenEnvironment: String?
  public var timeout: TimeInterval?
  public var toolNamePrefix: String?
  public var defaultApproval: ToolApprovalRequirement
  public var options: [String: JSONValue]

  public init(
    id: String,
    kind: String = "streamable-http",
    enabled: Bool = true,
    displayName: String? = nil,
    url: URL? = nil,
    command: String? = nil,
    args: [String] = [],
    env: [String: String] = [:],
    cwd: String? = nil,
    headers: [String: String] = [:],
    headerEnvironment: [String: String] = [:],
    bearerToken: String? = nil,
    bearerTokenEnvironment: String? = nil,
    timeout: TimeInterval? = nil,
    toolNamePrefix: String? = nil,
    defaultApproval: ToolApprovalRequirement = .confirm,
    options: [String: JSONValue] = [:]
  ) {
    self.id = id
    self.kind = kind
    self.enabled = enabled
    self.displayName = displayName
    self.url = url
    self.command = command
    self.args = args
    self.env = env
    self.cwd = cwd
    self.headers = headers
    self.headerEnvironment = headerEnvironment
    self.bearerToken = bearerToken
    self.bearerTokenEnvironment = bearerTokenEnvironment
    self.timeout = timeout
    self.toolNamePrefix = toolNamePrefix
    self.defaultApproval = defaultApproval
    self.options = options
  }

  private enum CodingKeys: String, CodingKey {
    case id, kind, enabled, displayName, url, command, args, env, cwd
    case headers, headerEnvironment, bearerToken
    case bearerTokenEnvironment
    case timeout, toolNamePrefix, defaultApproval, options
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let command = try container.decodeIfPresent(String.self, forKey: .command)
    self.init(
      id: try container.decode(String.self, forKey: .id),
      kind: try container.decodeIfPresent(String.self, forKey: .kind)
        ?? (command == nil ? "streamable-http" : "stdio"),
      enabled: try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true,
      displayName: try container.decodeIfPresent(String.self, forKey: .displayName),
      url: try container.decodeIfPresent(URL.self, forKey: .url),
      command: command,
      args: try container.decodeIfPresent([String].self, forKey: .args) ?? [],
      env: try container.decodeIfPresent([String: String].self, forKey: .env) ?? [:],
      cwd: try container.decodeIfPresent(String.self, forKey: .cwd),
      headers: try ProviderHeaders.decode(from: container, forKey: .headers),
      headerEnvironment: try container.decodeIfPresent(
        [String: String].self,
        forKey: .headerEnvironment) ?? [:],
      bearerToken: try container.decodeIfPresent(String.self, forKey: .bearerToken),
      bearerTokenEnvironment: try container.decodeIfPresent(
        String.self,
        forKey: .bearerTokenEnvironment),
      timeout: try container.decodeIfPresent(TimeInterval.self, forKey: .timeout),
      toolNamePrefix: try container.decodeIfPresent(String.self, forKey: .toolNamePrefix),
      defaultApproval: try container.decodeIfPresent(
        ToolApprovalRequirement.self,
        forKey: .defaultApproval) ?? .confirm,
      options: try container.decodeIfPresent([String: JSONValue].self, forKey: .options) ?? [:])
  }

  public func resolved(environment: [String: String]) throws -> MCPServerConfiguration {
    guard let url else { throw MaiConfigurationError.mcpServerMissingURL(id) }
    var resolvedHeaders = headers
    for (header, environmentName) in headerEnvironment {
      guard let value = environment[environmentName], !value.isEmpty else {
        throw MaiConfigurationError.missingEnvironmentVariable(environmentName)
      }
      resolvedHeaders[header] = value
    }
    let token: String?
    if let bearerTokenEnvironment, !bearerTokenEnvironment.isEmpty {
      guard let value = environment[bearerTokenEnvironment], !value.isEmpty else {
        throw MaiConfigurationError.missingEnvironmentVariable(bearerTokenEnvironment)
      }
      token = value
    } else {
      token = bearerToken
    }
    if let token, !token.isEmpty {
      resolvedHeaders["Authorization"] = "Bearer \(token)"
    }
    return MCPServerConfiguration(
      id: id,
      displayName: displayName,
      url: url,
      headers: resolvedHeaders,
      timeout: timeout ?? MCPServerConfiguration.defaultTimeout,
      toolNamePrefix: toolNamePrefix,
      defaultApproval: defaultApproval)
  }

  #if !os(iOS)
    public func resolvedStdio(environment: [String: String]) throws
      -> MCPStdioServerConfiguration
    {
      let executable = command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard !executable.isEmpty else {
        throw MaiConfigurationError.mcpServerMissingCommand(id)
      }
      let childEnvironment = LocalProcess.mergedEnvironment(environment, overrides: env)
      let workingDirectory = cwd.flatMap { raw -> URL? in
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = NSString(string: trimmed).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
      }
      return MCPStdioServerConfiguration(
        id: id,
        displayName: displayName,
        command: executable,
        args: args,
        environment: childEnvironment,
        workingDirectory: workingDirectory,
        timeout: timeout ?? MCPServerConfiguration.defaultTimeout,
        toolNamePrefix: toolNamePrefix,
        defaultApproval: defaultApproval)
    }
  #endif
}

public struct ConfiguredApprovals: Codable, Equatable, Sendable {
  public var mode: ToolApprovalMode
  public init(mode: ToolApprovalMode = .ask) { self.mode = mode }

  private enum CodingKeys: String, CodingKey { case mode, yolo, confirm, dangerous }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let mode = try c.decodeIfPresent(ToolApprovalMode.self, forKey: .mode) {
      self.mode = mode
    } else if let legacy = try c.decodeIfPresent(Bool.self, forKey: .yolo) {
      mode = legacy ? .yolo : .ask
    } else if c.contains(.confirm) || c.contains(.dangerous) {
      mode = .ask
    } else {
      mode = .ask
    }
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(mode, forKey: .mode)
  }
}

/// How much of a child agent's run the text REPL prints. Every level keeps the
/// lines that say a child started and what it answered; the levels differ in
/// what is shown in between.
public enum SubagentOutputLevel: String, Codable, CaseIterable, Sendable {
  /// The child's replies and tool calls, as blocks prefixed with its pid.
  case all
  /// Only the tool calls and their results.
  case tools
  /// One line per model turn with the running counts.
  case stats
  /// Nothing while the child runs.
  case none
}

/// Terminal result visibility. Numeric JSON values keep older configurations working.
public enum ToolResultDisplay: Codable, Equatable, Sendable, CustomStringConvertible {
  case all
  case relevant
  case icons
  case live
  case working
  case lines(Int)

  package var isTransient: Bool { self == .live || self == .working }

  public init?(setting: String) {
    switch setting.lowercased() {
    case "all": self = .all
    case "relevant": self = .relevant
    case "icons": self = .icons
    case "live": self = .live
    case "working": self = .working
    default:
      guard let count = Int(setting), count >= 0 else { return nil }
      self = .lines(count)
    }
  }

  public var description: String {
    switch self {
    case .all: "all"
    case .relevant: "relevant"
    case .icons: "icons"
    case .live: "live"
    case .working: "working"
    case .lines(let count): String(max(0, count))
    }
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let count = try? container.decode(Int.self) {
      self = count < 0 ? .all : .lines(count)
    } else if let setting = try? container.decode(String.self),
      let value = Self(setting: setting)
    {
      self = value
    } else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Expected all, relevant, icons, live, working, or a nonnegative line count.")
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .all: try container.encode(-1)
    case .relevant, .icons, .live, .working: try container.encode(description)
    case .lines(let count): try container.encode(max(0, count))
    }
  }
}

/// Source lines shown per tool argument; complete lines wrap to the terminal width.
public enum ToolCallDisplay: Codable, Equatable, Sendable, CustomStringConvertible {
  case truncate
  case lines(Int)

  public init?(setting: String) {
    switch setting.lowercased() {
    case "truncate": self = .truncate
    case "first": self = .lines(1)
    default:
      guard let count = Int(setting), count > 0 else { return nil }
      self = .lines(count)
    }
  }

  public var description: String {
    switch self {
    case .truncate: "truncate"
    case .lines(1): "first"
    case .lines(let count): String(max(1, count))
    }
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let count = try? container.decode(Int.self), count > 0 {
      self = .lines(count)
    } else if let setting = try? container.decode(String.self), let value = Self(setting: setting) {
      self = value
    } else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Expected truncate, first, or a positive line count.")
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .truncate: try container.encode("truncate")
    case .lines(let count): try container.encode(max(1, count))
    }
  }
}

public enum TerminalOutputMode: String, Codable, Sendable {
  case classic
  case buffer
}

public enum TerminalColorMode: String, Codable, Sendable {
  case dark
  case light
}

public enum TerminalInputLineMode: String, Codable, Sendable {
  case single
  case multi
}

public enum TerminalWrapMode: String, Codable, Sendable {
  case char
  case word
}

public struct ConfiguredTerminalUI: Codable, Equatable, Sendable {
  /// Light or dark themes offered by the terminal theme commands.
  public var color: TerminalColorMode
  /// Classic terminal scrollback or an application-owned, reflowable transcript.
  public var mode: TerminalOutputMode
  /// One horizontally scrolling input row, or wrapped multiline editing.
  public var line: TerminalInputLineMode
  /// Where to break long lines in the buffered transcript.
  public var wrap: TerminalWrapMode
  /// Transcript lines scrolled per mouse-wheel event in buffer mode.
  public var scroll: Int
  /// Scrollbar width: positive on the right, negative on the left, zero hidden. Only shown for overflow.
  public var scrollbar: Int
  public var usageWarningPercent: Int
  /// Literal text highlighted throughout the terminal transcript. Empty disables it.
  public var highlight: String
  public var backgroundLine: String
  public var foreground: String
  public var background: String
  public var promptForeground: String
  public var promptBackground: String
  /// Text color of submitted message bubbles. Empty keeps the normal foreground.
  public var bubbleForeground: String
  /// Background of submitted message bubbles. Empty uses an unfilled outline.
  public var bubbleBackground: String
  /// Foreground color used for successful tool-result previews in the text REPL.
  public var toolResultForeground: String
  public var toolCallForeground: String
  public var toolResultBackground: String
  public var toolCallBackground: String
  public var toolCallBold: Bool
  public var errorForeground: String
  public var warningForeground: String
  public var successForeground: String
  public var infoForeground: String
  public var thinkingForeground: String
  public var diffAddedForeground: String
  public var diffAddedBackground: String
  public var diffRemovedForeground: String
  public var diffRemovedBackground: String
  public var diffHeaderForeground: String
  public var selectionForeground: String
  public var selectionBackground: String
  /// Optional foreground colors for Markdown emphasis; empty keeps the surrounding color.
  public var boldForeground: String
  public var italicForeground: String
  public var bold: Bool
  /// Render assistant replies as styled markdown in the REPL.
  public var markdown: Bool
  /// Draw frames and separators around terminal Markdown tables.
  public var meters: MeterMode
  public var meterStyle: MeterStyle
  public var tableBorders: Bool
  /// Show results, a fixed number of leading lines, or compact tool icons.
  public var tools: ToolResultDisplay
  /// Truncated arguments or a fixed number of complete source lines per argument.
  public var toolCalls: ToolCallDisplay
  /// Collapse consecutive tool calls into an expandable summary in buffer mode.
  public var toolGroups: Bool
  /// What the text REPL prints while child agents run.
  public var subagentOutput: SubagentOutputLevel
  /// Send unaddressed REPL messages to every active process instead of the focus.
  public var broadcast: Bool
  /// Command the REPL hands the terminal to for `/edit` and the rest. Empty
  /// falls back to `$EDITOR`, then `$VISUAL`, then vim.
  public var thinking: ThinkingDisplay
  public var editor: String

  public init(
    color: TerminalColorMode = .dark,
    mode: TerminalOutputMode = .buffer,
    line: TerminalInputLineMode = .multi,
    wrap: TerminalWrapMode = .word,
    scroll: Int = 1,
    scrollbar: Int = 0,
    usageWarningPercent: Int = UsageWarnings.defaultThreshold,
    highlight: String = "",
    backgroundLine: String = "rgb:024",
    foreground: String = "",
    background: String = "",
    promptForeground: String = "yellow",
    promptBackground: String = "",
    bubbleForeground: String = "",
    bubbleBackground: String = "rgb:123",
    toolResultForeground: String = "yellow",
    toolCallForeground: String = "green",
    toolResultBackground: String = "",
    toolCallBackground: String = "",
    toolCallBold: Bool = false,
    errorForeground: String = "red",
    warningForeground: String = "yellow",
    successForeground: String = "cyan",
    infoForeground: String = "magenta",
    thinkingForeground: String = "grey",
    diffAddedForeground: String = "#d9f7e3",
    diffAddedBackground: String = "#163a24",
    diffRemovedForeground: String = "#ffd9dd",
    diffRemovedBackground: String = "#421f24",
    diffHeaderForeground: String = "cyan",
    selectionForeground: String = "bright-white",
    selectionBackground: String = "blue",
    boldForeground: String = "cyan",
    italicForeground: String = "magenta",
    bold: Bool = false,
    markdown: Bool = true,
    meters: MeterMode = .auto,
    meterStyle: MeterStyle = .solid,
    tableBorders: Bool = false,
    tools: ToolResultDisplay = .lines(0),
    toolCalls: ToolCallDisplay = .truncate,
    toolGroups: Bool = false,
    subagentOutput: SubagentOutputLevel = .all,
    broadcast: Bool = false,
    thinking: ThinkingDisplay = .activity,
    editor: String = ""
  ) {
    self.color = color
    self.mode = mode
    self.line = line
    self.wrap = wrap
    self.scroll = max(1, scroll)
    self.scrollbar = scrollbar
    self.usageWarningPercent = min(100, max(0, usageWarningPercent))
    self.highlight = highlight
    self.backgroundLine = backgroundLine
    self.foreground = foreground
    self.background = background
    self.promptForeground = promptForeground
    self.promptBackground = promptBackground
    self.bubbleForeground = bubbleForeground
    self.bubbleBackground = bubbleBackground
    self.toolResultForeground = toolResultForeground
    self.toolCallForeground = toolCallForeground
    self.toolResultBackground = toolResultBackground
    self.toolCallBackground = toolCallBackground
    self.toolCallBold = toolCallBold
    self.errorForeground = errorForeground
    self.warningForeground = warningForeground
    self.successForeground = successForeground
    self.infoForeground = infoForeground
    self.thinkingForeground = thinkingForeground
    self.diffAddedForeground = diffAddedForeground
    self.diffAddedBackground = diffAddedBackground
    self.diffRemovedForeground = diffRemovedForeground
    self.diffRemovedBackground = diffRemovedBackground
    self.diffHeaderForeground = diffHeaderForeground
    self.selectionForeground = selectionForeground
    self.selectionBackground = selectionBackground
    self.boldForeground = boldForeground
    self.italicForeground = italicForeground
    self.bold = bold
    self.markdown = markdown
    self.meters = meters
    self.meterStyle = meterStyle
    self.tableBorders = tableBorders
    self.tools = tools
    self.toolCalls = toolCalls
    self.toolGroups = toolGroups
    self.subagentOutput = subagentOutput
    self.broadcast = broadcast
    self.thinking = thinking
    self.editor = editor
  }

  private enum CodingKeys: String, CodingKey {
    case color
    case mode
    case line
    case wrap
    case scroll
    case scrollbar
    case usageWarningPercent = "usagewarn"
    case highlight
    case backgroundLine = "bgline"
    case foreground = "fgcolor"
    case background = "bgcolor"
    case promptForeground = "fgprompt"
    case promptBackground = "bgprompt"
    case bubbleForeground = "fgbubble"
    case bubbleBackground = "bgbubble"
    case toolResultForeground = "fgtoolresult"
    case toolCallForeground = "fgtoolcall"
    case toolResultBackground = "bgtoolresult"
    case toolCallBackground = "bgtoolcall"
    case toolCallBold = "boldtoolcall"
    case errorForeground = "fgerror"
    case warningForeground = "fgwarning"
    case successForeground = "fgsuccess"
    case infoForeground = "fginfo"
    case thinkingForeground = "fgthinking"
    case diffAddedForeground = "fgdiffadd"
    case diffAddedBackground = "bgdiffadd"
    case diffRemovedForeground = "fgdiffdel"
    case diffRemovedBackground = "bgdiffdel"
    case diffHeaderForeground = "fgdiffheader"
    case selectionForeground = "fgselection"
    case selectionBackground = "bgselection"
    case boldForeground = "fgbold"
    case italicForeground = "fgitalic"
    case bold
    case markdown
    case meters = "meters"
    case meterStyle = "meterstyle"
    case tableBorders = "tableborders"
    case tools
    case toolCalls = "toolcalls"
    case toolGroups = "toolgroups"
    case subagentOutput = "subagents"
    case broadcast
    case thinking
    case editor
  }

  private enum LegacyCodingKeys: String, CodingKey { case toolResultLines }

  public init(from decoder: Decoder) throws {
    let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      color: (try? container.decodeIfPresent(TerminalColorMode.self, forKey: .color)) ?? .dark,
      mode: (try? container.decodeIfPresent(TerminalOutputMode.self, forKey: .mode)) ?? .buffer,
      line: (try? container.decodeIfPresent(TerminalInputLineMode.self, forKey: .line)) ?? .multi,
      wrap: (try? container.decodeIfPresent(TerminalWrapMode.self, forKey: .wrap)) ?? .word,
      scroll: (try? container.decodeIfPresent(Int.self, forKey: .scroll)) ?? 1,
      scrollbar: (try? container.decodeIfPresent(Int.self, forKey: .scrollbar)) ?? 0,
      usageWarningPercent: (try? container.decodeIfPresent(Int.self, forKey: .usageWarningPercent)) ?? UsageWarnings.defaultThreshold,
      highlight: (try? container.decodeIfPresent(String.self, forKey: .highlight)) ?? "",
      backgroundLine: (try? container.decodeIfPresent(String.self, forKey: .backgroundLine))
        ?? "rgb:024",
      foreground: (try? container.decodeIfPresent(String.self, forKey: .foreground)) ?? "",
      background: (try? container.decodeIfPresent(String.self, forKey: .background)) ?? "",
      promptForeground: (try? container.decodeIfPresent(String.self, forKey: .promptForeground))
        ?? "yellow",
      promptBackground: (try? container.decodeIfPresent(String.self, forKey: .promptBackground))
        ?? "",
      bubbleForeground: (try? container.decodeIfPresent(String.self, forKey: .bubbleForeground))
        ?? "",
      bubbleBackground: (try? container.decodeIfPresent(String.self, forKey: .bubbleBackground))
        ?? "rgb:123",
      toolResultForeground: (try? container.decodeIfPresent(
        String.self, forKey: .toolResultForeground)) ?? "yellow",
      toolCallForeground: (try? container.decodeIfPresent(
        String.self, forKey: .toolCallForeground)) ?? "green",
      toolResultBackground: (try? container.decodeIfPresent(
        String.self, forKey: .toolResultBackground)) ?? "",
      toolCallBackground: (try? container.decodeIfPresent(
        String.self, forKey: .toolCallBackground)) ?? "",
      toolCallBold: (try? container.decodeIfPresent(Bool.self, forKey: .toolCallBold)) ?? false,
      errorForeground: (try? container.decodeIfPresent(String.self, forKey: .errorForeground))
        ?? "red",
      warningForeground: (try? container.decodeIfPresent(
        String.self, forKey: .warningForeground)) ?? "yellow",
      successForeground: (try? container.decodeIfPresent(
        String.self, forKey: .successForeground)) ?? "cyan",
      infoForeground: (try? container.decodeIfPresent(String.self, forKey: .infoForeground))
        ?? "magenta",
      thinkingForeground: (try? container.decodeIfPresent(
        String.self, forKey: .thinkingForeground)) ?? "grey",
      diffAddedForeground: (try? container.decodeIfPresent(
        String.self, forKey: .diffAddedForeground)) ?? "#d9f7e3",
      diffAddedBackground: (try? container.decodeIfPresent(
        String.self, forKey: .diffAddedBackground)) ?? "#163a24",
      diffRemovedForeground: (try? container.decodeIfPresent(
        String.self, forKey: .diffRemovedForeground)) ?? "#ffd9dd",
      diffRemovedBackground: (try? container.decodeIfPresent(
        String.self, forKey: .diffRemovedBackground)) ?? "#421f24",
      diffHeaderForeground: (try? container.decodeIfPresent(
        String.self, forKey: .diffHeaderForeground)) ?? "cyan",
      selectionForeground: (try? container.decodeIfPresent(
        String.self, forKey: .selectionForeground)) ?? "bright-white",
      selectionBackground: (try? container.decodeIfPresent(
        String.self, forKey: .selectionBackground)) ?? "blue",
      boldForeground: (try? container.decodeIfPresent(
        String.self, forKey: .boldForeground)) ?? "cyan",
      italicForeground: (try? container.decodeIfPresent(
        String.self, forKey: .italicForeground)) ?? "magenta",
      bold: (try? container.decodeIfPresent(Bool.self, forKey: .bold)) ?? false,
      markdown: (try? container.decodeIfPresent(Bool.self, forKey: .markdown)) ?? true,
      meters: (try? container.decodeIfPresent(MeterMode.self, forKey: .meters)) ?? .auto,
      meterStyle: (try? container.decodeIfPresent(MeterStyle.self, forKey: .meterStyle)) ?? .solid,
      tableBorders: (try? container.decodeIfPresent(Bool.self, forKey: .tableBorders)) ?? false,
      tools: (try? container.decodeIfPresent(
        ToolResultDisplay.self, forKey: .tools))
        ?? (try? legacy.decodeIfPresent(ToolResultDisplay.self, forKey: .toolResultLines)) ?? .lines(0),
      toolCalls: (try? container.decodeIfPresent(ToolCallDisplay.self, forKey: .toolCalls)) ?? .truncate,
      toolGroups: (try? container.decodeIfPresent(Bool.self, forKey: .toolGroups)) ?? false,
      subagentOutput: (try? container.decodeIfPresent(
        SubagentOutputLevel.self, forKey: .subagentOutput)) ?? .all,
      broadcast: (try? container.decodeIfPresent(Bool.self, forKey: .broadcast)) ?? false,
      thinking: (try? container.decodeIfPresent(ThinkingDisplay.self, forKey: .thinking))
        ?? Self().thinking,
      editor: (try? container.decodeIfPresent(String.self, forKey: .editor)) ?? "")
  }
}

/// Host-level prompt templates that are shared by every configured agent.
public struct ConfiguredPrompts: Codable, Equatable, Sendable {
  /// Template used by chat compaction. `{{transcript}}` is required and
  /// `{{focus}}` is replaced when `/chat compact` receives optional guidance.
  public var compact: String?
  /// Per-turn working context for `context: smart`; `{{transcript}}` is required.
  public var smart: String?
  /// Criteria for choosing the reasoning level when an agent opts into auto effort.
  public var effort: String?
  /// Read-only chat recap template. `{{transcript}}` is required.
  public var recap: String?
  /// Template that turns an `subagent_start` brief into the prompt a child agent
  /// receives. `{{task}}` is required; `{{context}}`, `{{output}}`, `{{agent}}`,
  /// and `{{cwd}}` are replaced when present. Nil keeps MaiCore's built-in text.
  public var delegation: String?
  /// Instructions for the worker MaiCore derives when a delegating agent starts
  /// a child without naming one.
  public var worker: String?
  /// Template `/memory learn` uses to fold conversations into durable notes.
  /// `{{transcript}}` is required; `{{memory}}` and `{{focus}}` are replaced
  /// when present. Nil keeps MaiCore's built-in text.
  public var memory: String?
  /// Reusable system prompts referenced by `AgentDefinition.systemPrompt`.
  public var system: [String: String]
  /// Reusable messages sent by name with `$NAME [TEXT]`; see `UserPrompt`.
  public var user: [String: String]

  public init(
    compact: String? = nil,
    smart: String? = nil,
    effort: String? = nil,
    recap: String? = nil,
    delegation: String? = nil,
    worker: String? = nil,
    memory: String? = nil,
    system: [String: String] = [:],
    user: [String: String] = [:]
  ) {
    self.compact = compact
    self.smart = smart
    self.effort = effort
    self.recap = recap
    self.delegation = delegation
    self.worker = worker
    self.memory = memory
    self.system = system
    self.user = user
  }

  private enum CodingKeys: String, CodingKey {
    case compact, smart, effort, recap, delegation, worker, memory, system, user
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      compact: try container.decodeIfPresent(String.self, forKey: .compact),
      smart: try container.decodeIfPresent(String.self, forKey: .smart),
      effort: try container.decodeIfPresent(String.self, forKey: .effort),
      recap: try container.decodeIfPresent(String.self, forKey: .recap),
      delegation: try container.decodeIfPresent(String.self, forKey: .delegation),
      worker: try container.decodeIfPresent(String.self, forKey: .worker),
      memory: try container.decodeIfPresent(String.self, forKey: .memory),
      system: try container.decodeIfPresent([String: String].self, forKey: .system) ?? [:],
      user: try container.decodeIfPresent([String: String].self, forKey: .user) ?? [:])
  }
}

/// How durable memory is used: whether it reaches the model at all, and which
/// other chats the memory tools may read.
public struct ConfiguredMemory: Codable, Equatable, Sendable {
  /// Adds the memory notes to the system prompt of top-level runs.
  public var enabled: Bool
  /// Chats the `chats_*` tools may reach. `all` crosses working directories,
  /// so it stays opt-in.
  public var scope: MemoryScope

  public init(enabled: Bool = true, scope: MemoryScope = .project) {
    self.enabled = enabled
    self.scope = scope
  }

  private enum CodingKeys: String, CodingKey { case enabled, scope }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      enabled: try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true,
      scope: try container.decodeIfPresent(MemoryScope.self, forKey: .scope) ?? .project)
  }
}

/// Optional behaviours a person switches on with `/set use.*`.
public enum AgentsMDMode: String, Codable, Sendable {
  case off, on, ask, maybe
}

public enum SubagentStrategy: String, Codable, CaseIterable, Sendable {
  case parallel, balanced
}

public struct ConfiguredUse: Codable, Equatable, Sendable {
  /// Loads applicable AGENTS.md files only when explicitly enabled.
  public var agentsmd: AgentsMDMode
  /// Asks an agent that can start children to open a request of several
  /// steps with a short numbered plan — which steps go to child agents and
  /// which of those run in parallel — before its first `subagent_start`; a
  /// single question gets no plan. Carried by the `subagent_start` description,
  /// so it costs nothing where children are not allowed. On by default.
  public var plan: Bool

  public var subagentStrategy: SubagentStrategy

  public init(agentsmd: AgentsMDMode = .off, plan: Bool = true, subagentStrategy: SubagentStrategy = .parallel) {
    self.subagentStrategy = subagentStrategy
    self.agentsmd = agentsmd
    self.plan = plan
  }

  private enum CodingKeys: String, CodingKey { case agentsmd, plan, subagentStrategy }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let agentsmd: AgentsMDMode
    // Configurations saved before the "maybe" mode used a boolean.
    if let enabled = try? container.decode(Bool.self, forKey: .agentsmd) {
      agentsmd = enabled ? .on : .off
    } else {
      agentsmd = try container.decodeIfPresent(AgentsMDMode.self, forKey: .agentsmd) ?? .off
    }
    self.init(
      agentsmd: agentsmd,
      plan: try container.decodeIfPresent(Bool.self, forKey: .plan) ?? true,
      subagentStrategy: try container.decodeIfPresent(SubagentStrategy.self, forKey: .subagentStrategy)
        ?? ConfiguredUse().subagentStrategy)
  }
}

/// Optional technical content in readable conversation documents.
/// JSON archives keep the full conversation regardless of these options.
public struct DocumentExportOptions: Codable, Equatable, Sendable {
  public var includeToolCalls: Bool
  public var includeThinking: Bool

  public init(includeToolCalls: Bool = false, includeThinking: Bool = false) {
    self.includeToolCalls = includeToolCalls
    self.includeThinking = includeThinking
  }

  private enum CodingKeys: String, CodingKey { case includeToolCalls, includeThinking }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      includeToolCalls: try container.decodeIfPresent(Bool.self, forKey: .includeToolCalls) ?? false,
      includeThinking: try container.decodeIfPresent(Bool.self, forKey: .includeThinking) ?? false)
  }
}

public struct MaiConfiguration: Codable, Equatable, Sendable {
  public var version: Int
  public var defaultAgent: String?
  public var taskAgents: TaskAgentAssignments
  public var autoModel: AutoModelSettings?
  public var voice: ConfiguredVoice
  public var plugins: [ConfiguredPlugin]
  public var providers: [ConfiguredProvider]
  public var lastModelsByProvider: [String: String]?
  public var toolSources: [ConfiguredToolSource]
  public var ocrProviders: [ConfiguredOCRProvider]
  public var mcpServers: [ConfiguredMCPServer]
  public var agents: [AgentDefinition]
  public var prompts: ConfiguredPrompts?
  public var memory: ConfiguredMemory
  public var ui: ConfiguredTerminalUI
  public var approvals: ConfiguredApprovals
  public var fileAccess: ConfiguredFileAccess?
  public var use: ConfiguredUse
  public var documentExport: DocumentExportOptions
  public var airplane: Bool
  public var awake: Bool
  public var toolsEnabled: Bool
  public var remoteTerminalTimeoutSeconds: Int
  public var redact: RedactionMode

  public init(
    version: Int = 1,
    defaultAgent: String? = nil,
    taskAgents: TaskAgentAssignments = .init(),
    autoModel: AutoModelSettings? = nil,
    voice: ConfiguredVoice = .init(),
    plugins: [ConfiguredPlugin] = [],
    providers: [ConfiguredProvider] = [],
    toolSources: [ConfiguredToolSource] = [],
    ocrProviders: [ConfiguredOCRProvider] = [],
    mcpServers: [ConfiguredMCPServer] = [],
    agents: [AgentDefinition] = [],
    prompts: ConfiguredPrompts? = nil,
    memory: ConfiguredMemory = .init(),
    ui: ConfiguredTerminalUI = .init(),
    approvals: ConfiguredApprovals = .init(),
    fileAccess: ConfiguredFileAccess? = nil,
    use: ConfiguredUse = .init(),
    documentExport: DocumentExportOptions = .init(),
    airplane: Bool = false,
    awake: Bool = false,
    toolsEnabled: Bool = true,
    remoteTerminalTimeoutSeconds: Int = 0,
    redact: RedactionMode = .off
  ) {
    self.version = version
    self.defaultAgent = defaultAgent
    self.taskAgents = taskAgents
    self.autoModel = autoModel
    self.voice = voice
    self.plugins = plugins
    self.providers = providers
    self.toolSources = toolSources
    self.ocrProviders = ocrProviders
    self.mcpServers = mcpServers
    self.agents = agents
    self.prompts = prompts
    self.memory = memory
    self.ui = ui
    self.approvals = approvals
    self.fileAccess = fileAccess
    self.use = use
    self.documentExport = documentExport
    self.airplane = airplane
    self.awake = awake
    self.toolsEnabled = toolsEnabled
    self.remoteTerminalTimeoutSeconds = max(0, remoteTerminalTimeoutSeconds)
    self.redact = redact
  }

  private enum CodingKeys: String, CodingKey {
    case version, defaultAgent, taskAgents, autoModel, voice, plugins, providers, lastModelsByProvider,
      toolSources, ocrProviders,
      mcpServers, agents,
      prompts, memory, ui,
      approvals, fileAccess, use, documentExport, airplane, awake, redact, toolsEnabled, remoteTerminalTimeoutSeconds
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      version: try container.decodeIfPresent(Int.self, forKey: .version) ?? 1,
      defaultAgent: try container.decodeIfPresent(String.self, forKey: .defaultAgent),
      taskAgents: try container.decodeIfPresent(TaskAgentAssignments.self, forKey: .taskAgents)
        ?? .init(),
      autoModel: try container.decodeIfPresent(AutoModelSettings.self, forKey: .autoModel),
      voice: try container.decodeIfPresent(ConfiguredVoice.self, forKey: .voice) ?? .init(),
      plugins: try container.decodeIfPresent([ConfiguredPlugin].self, forKey: .plugins) ?? [],
      providers: try container.decodeIfPresent([ConfiguredProvider].self, forKey: .providers) ?? [],
      toolSources: try container.decodeIfPresent([ConfiguredToolSource].self, forKey: .toolSources)
        ?? [],
      ocrProviders: try container.decodeIfPresent(
        [ConfiguredOCRProvider].self,
        forKey: .ocrProviders) ?? [],
      mcpServers: try container.decodeIfPresent([ConfiguredMCPServer].self, forKey: .mcpServers)
        ?? [],
      agents: try container.decodeIfPresent([AgentDefinition].self, forKey: .agents) ?? [],
      prompts: try container.decodeIfPresent(ConfiguredPrompts.self, forKey: .prompts),
      memory: try container.decodeIfPresent(ConfiguredMemory.self, forKey: .memory) ?? .init(),
      ui: (try? container.decodeIfPresent(ConfiguredTerminalUI.self, forKey: .ui)) ?? .init(),
      approvals: try container.decodeIfPresent(ConfiguredApprovals.self, forKey: .approvals)
        ?? .init(),
      fileAccess: try container.decodeIfPresent(ConfiguredFileAccess.self, forKey: .fileAccess),
      use: try container.decodeIfPresent(ConfiguredUse.self, forKey: .use) ?? .init(),
      documentExport: try container.decodeIfPresent(DocumentExportOptions.self, forKey: .documentExport)
        ?? .init(),
      airplane: try container.decodeIfPresent(Bool.self, forKey: .airplane) ?? false,
      awake: try container.decodeIfPresent(Bool.self, forKey: .awake) ?? false,
      toolsEnabled: try container.decodeIfPresent(Bool.self, forKey: .toolsEnabled) ?? true,
      remoteTerminalTimeoutSeconds: try container.decodeIfPresent(Int.self, forKey: .remoteTerminalTimeoutSeconds) ?? 0,
      // Older versions stored a rules filename here. Only the fixed redact.txt
      // file is supported now; obsolete values must not prevent startup.
      redact: (try? container.decodeIfPresent(RedactionMode.self, forKey: .redact)) ?? .off)
    lastModelsByProvider = try container.decodeIfPresent([String: String].self, forKey: .lastModelsByProvider)
    // Refresh saved copies of the built-in voice prompt, preserving custom text.
    if let previous = systemPrompt(named: "voice"), previous.text == VoicePrompt.previousInstructions {
      setSystemPrompt(previous.name, text: VoicePrompt.instructions)
    }
    // Earlier versions kept the speech prompt beside the audio settings.
    struct LegacyVoice: Decodable { var instructions: String? }
    if let text = try container.decodeIfPresent(LegacyVoice.self, forKey: .voice)?.instructions,
      text != VoicePrompt.instructions,
      text != VoicePrompt.previousInstructions,
      let previous = systemPrompt(named: "voice"), previous.text == VoicePrompt.instructions
    {
      setSystemPrompt(previous.name, text: text)
    }
  }

  public static func load(from url: URL) throws -> MaiConfiguration {
    let data = try Data(contentsOf: url)
    do {
      let configuration = try JSONDecoder().decode(MaiConfiguration.self, from: data)
      try configuration.validate()
      return configuration
    } catch let error as MaiConfigurationError {
      throw error
    } catch let error as DecodingError {
      let context: DecodingError.Context
      let reason: String
      switch error {
      case .keyNotFound(let key, let details):
        context = details
        reason = "Missing required field '\(key.stringValue)'."
      case .typeMismatch(_, let details), .valueNotFound(_, let details):
        context = details
        reason = "Unexpected value type."
      case .dataCorrupted(let details):
        context = details
        reason = "Invalid value or malformed JSON."
      @unknown default:
        throw MaiConfigurationError.invalidFile("Invalid JSON configuration.")
      }
      let path = context.codingPath.map(\.stringValue).joined(separator: ".")
      throw MaiConfigurationError.invalidFile("\(path.isEmpty ? "root" : path): \(reason)")
    } catch {
      throw MaiConfigurationError.invalidFile(error.localizedDescription)
    }
  }

  public func encoded(prettyPrinted: Bool = true) throws -> Data {
    let encoder = JSONEncoder()
    if prettyPrinted { encoder.outputFormatting = [.prettyPrinted, .sortedKeys] }
    return try encoder.encode(self)
  }

  public func save(to url: URL, prettyPrinted: Bool = true) throws {
    try validate()
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let data = try encoded(prettyPrinted: prettyPrinted)
    #if os(Windows)
    // Publish from the same directory through the Windows file replacement API.
    let staging = directory.appendingPathComponent(".pmai-config-\(UUID()).tmp")
    defer { try? FileManager.default.removeItem(at: staging) }
    try data.write(to: staging, options: .withoutOverwriting)
    try MaiFileReplacement.replaceItem(at: url, withItemAt: staging)
    #else
    try data.write(to: url, options: .atomic)
    #endif
  }

  public func validate() throws {
    try voice.validate()
    guard version == 1 else { throw MaiConfigurationError.unsupportedVersion(version) }
    if let smart = prompts?.smart,
      let missing = AgentCompactionPrompt.missingPlaceholder(in: smart)
    {
      throw MaiConfigurationError.missingPromptPlaceholder(prompt: "smart", placeholder: missing)
    }
    if let recap = prompts?.recap,
      let missing = AgentCompactionPrompt.missingPlaceholder(in: recap)
    {
      throw MaiConfigurationError.missingPromptPlaceholder(prompt: "recap", placeholder: missing)
    }
    if let compact = prompts?.compact?.trimmingCharacters(in: .whitespacesAndNewlines),
      !compact.isEmpty, !compact.contains("{{transcript}}")
    {
      throw MaiConfigurationError.missingPromptPlaceholder(
        prompt: "compact", placeholder: "{{transcript}}")
    }
    if let delegation = prompts?.delegation,
      let missing = AgentDelegationPrompt.missingPlaceholder(in: delegation)
    {
      throw MaiConfigurationError.missingPromptPlaceholder(
        prompt: "delegation", placeholder: missing)
    }
    if let memory = prompts?.memory,
      let missing = AgentMemoryPrompt.missingPlaceholder(in: memory)
    {
      throw MaiConfigurationError.missingPromptPlaceholder(prompt: "memory", placeholder: missing)
    }
    for name in prompts?.system.keys ?? [String: String]().keys {
      guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw MaiConfigurationError.emptyIdentifier("system prompt")
      }
    }
    for name in prompts?.user.keys ?? [String: String]().keys {
      guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw MaiConfigurationError.emptyIdentifier("user prompt")
      }
    }
    try Self.requireUnique(providers.map(\.id), kind: "provider")
    try Self.requireUnique(toolSources.map(\.id), kind: "tool source")
    try Self.requireUnique(ocrProviders.map(\.id), kind: "OCR provider")
    try Self.requireUnique(mcpServers.map(\.id), kind: "MCP server")
    try Self.requireUnique(agents.map(\.id), kind: "agent")
    let providerIDs = Set(providers.map(\.id))
    let agentIDs = Set(agents.map(\.id))
    if let defaultAgent, !agentIDs.contains(defaultAgent) {
      throw MaiConfigurationError.unknownAgent(defaultAgent)
    }
    for task in AgentTask.allCases {
      if let id = taskAgents[task] {
        guard let agent = agents.first(where: { $0.id == id }) else {
          throw MaiConfigurationError.unknownAgent(id)
        }
        guard agent.isEnabled else { throw MaiConfigurationError.disabledTaskAgent(id) }
      }
    }
    for agent in agents {
      guard providerIDs.contains(agent.provider.rawValue) else {
        throw MaiConfigurationError.unknownProvider(agent.provider.rawValue)
      }
      if let prompt = agent.systemPrompt,
        systemPrompt(named: prompt) == nil
      {
        throw MaiConfigurationError.unknownPrompt(prompt)
      }
      for child in agent.subagentNames where !agentIDs.contains(child) {
        throw MaiConfigurationError.unknownAgent(child)
      }
    }
  }

  /// Gives legacy inline-instruction agents a reusable, same-named system
  /// prompt and refreshes associated agents from the prompt catalog.
  @discardableResult
  public mutating func associateSystemPrompts() -> Bool {
    let originalPrompts = prompts
    var configured = prompts ?? ConfiguredPrompts()
    let previousAgents = agents
    for index in agents.indices {
      let name = agents[index].systemPrompt ?? agents[index].id
      if let text = configured.system[name] {
        agents[index].instructions = text
      } else {
        configured.system[name] = agents[index].instructions
      }
      agents[index].systemPrompt = name
    }
    prompts = originalPrompts == nil && configured == ConfiguredPrompts() ? nil : configured
    normalizeTaskPromptNames()
    return originalPrompts != prompts || previousAgents != agents
  }

  // MARK: - Catalog edits

  public mutating func rememberModel(_ model: String, for provider: ProviderID) {
    guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      providers.contains(where: { $0.id == provider.rawValue })
    else { return }
    if lastModelsByProvider == nil { lastModelsByProvider = [:] }
    lastModelsByProvider?[provider.rawValue] = model
  }

  /// Removes an unused connection without discarding saved agent settings.
  public mutating func removeProvider(_ id: String) throws {
    guard let index = providers.firstIndex(where: { $0.id == id }) else {
      throw MaiConfigurationError.unknownProvider(id)
    }
    let users = agents.filter { $0.provider.rawValue == id }.map(\.id).sorted()
    guard users.isEmpty else {
      throw MaiConfigurationError.invalidFile(
        "Provider '\(id)' is used by agents: \(users.joined(separator: ", ")). "
          + "Reassign each with /agent provider ID OTHER, or remove it with /agent del ID first.")
    }
    providers.remove(at: index)
    lastModelsByProvider?[id] = nil
  }

  /// Renames the connection and every configured agent that uses it, including
  /// task agents. The complete provider record and task assignments survive.
  public mutating func renameProvider(_ id: String, to newID: String) throws {
    guard let index = providers.firstIndex(where: { $0.id == id }) else {
      throw MaiConfigurationError.unknownProvider(id)
    }
    guard !newID.isEmpty, !newID.contains(where: \.isWhitespace), !newID.contains("::") else {
      throw MaiConfigurationError.invalidFile(
        "Provider IDs must be nonempty, without spaces or '::'.")
    }
    guard newID != id else { return }
    guard !providers.contains(where: { $0.id == newID }) else {
      throw MaiConfigurationError.duplicateIdentifier(kind: "provider", id: newID)
    }
    providers[index].id = newID
    if let model = lastModelsByProvider?.removeValue(forKey: id) {
      lastModelsByProvider?[newID] = model
    }
    for index in agents.indices where agents[index].provider.rawValue == id {
      agents[index].provider = ProviderID(newID)
    }
  }

  /// The ids of the agents whose instructions come from the named prompt.
  public func agentsUsingSystemPrompt(_ name: String) -> [String] {
    agents.filter { $0.systemPrompt == name }.map(\.id).sorted()
  }

  /// Creates or replaces a named system prompt and refreshes every agent
  /// that uses it, so the catalog and the agents never disagree. Returns the
  /// ids of the agents refreshed.
  @discardableResult
  public mutating func setSystemPrompt(_ name: String, text: String) -> [String] {
    var configured = prompts ?? ConfiguredPrompts()
    configured.system[name] = text
    prompts = configured
    for index in agents.indices where agents[index].systemPrompt == name {
      agents[index].instructions = text
    }
    return agentsUsingSystemPrompt(name)
  }

  /// Drops a named system prompt nobody uses. Answers false when it is
  /// unknown or still referenced, so the caller can say which agents to move.
  @discardableResult
  public mutating func removeSystemPrompt(_ name: String) -> Bool {
    guard prompts?.system[name] != nil, agentsUsingSystemPrompt(name).isEmpty else {
      return false
    }
    prompts?.system[name] = nil
    return true
  }

  /// Points an agent at a named prompt and copies its text into the agent's
  /// instructions. Answers false when either is unknown.
  @discardableResult
  public mutating func assignSystemPrompt(_ name: String, to agentID: String) -> Bool {
    guard let prompt = systemPrompt(named: name),
      let index = agents.firstIndex(where: { $0.id == agentID })
    else { return false }
    setSystemPrompt(prompt.name, text: prompt.text)
    agents[index].systemPrompt = prompt.name
    agents[index].instructions = prompt.text
    return true
  }

  /// Inserts or replaces an agent. Its instructions become the text of its
  /// named prompt, and every other agent sharing that prompt is refreshed.
  /// The first agent saved becomes the default. Returns the ids of every
  /// agent whose definition changed, the saved one included.
  @discardableResult
  public mutating func upsertAgent(_ definition: AgentDefinition) -> [String] {
    var changed = Set([definition.id])
    if let name = definition.systemPrompt {
      changed.formUnion(setSystemPrompt(name, text: definition.instructions))
    }
    if let index = agents.firstIndex(where: { $0.id == definition.id }) {
      agents[index] = definition
    } else {
      agents.append(definition)
    }
    if defaultAgent == nil { defaultAgent = definition.id }
    return changed.sorted()
  }

  /// Removes an agent and every reference to it, so the file still validates:
  /// other agents stop offering it as a subagent, and the default moves on
  /// when it was the default. Answers false when the id is unknown.
  @discardableResult
  public mutating func removeAgent(_ id: String) -> Bool {
    guard let index = agents.firstIndex(where: { $0.id == id }) else { return false }
    agents.remove(at: index)
    taskAgents.removeReferences(to: id)
    for other in agents.indices { agents[other].subagentNames.remove(id) }
    if defaultAgent == id { defaultAgent = agents.first?.id }
    return true
  }

  private static func requireUnique(_ values: [String], kind: String) throws {
    var seen = Set<String>()
    for rawValue in values {
      let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !value.isEmpty else { throw MaiConfigurationError.emptyIdentifier(kind) }
      guard seen.insert(value).inserted else {
        throw MaiConfigurationError.duplicateIdentifier(kind: kind, id: value)
      }
    }
  }
}

public enum MaiConfigurationError: LocalizedError, Equatable, Sendable {
  case invalidFile(String)
  case unsupportedVersion(Int)
  case emptyIdentifier(String)
  case duplicateIdentifier(kind: String, id: String)
  case providerMissingBaseURL(String)
  case mcpServerMissingURL(String)
  case mcpServerMissingCommand(String)
  case unknownProvider(String)
  case unknownAgent(String)
  case disabledTaskAgent(String)
  case unknownTool(agent: String, tool: String)
  case missingEnvironmentVariable(String)
  case unreadableAPIKeyFile(String)
  case missingPromptPlaceholder(prompt: String, placeholder: String)
  case unknownPrompt(String)

  public var errorDescription: String? {
    switch self {
    case .invalidFile(let message):
      "Invalid Mai configuration: \(message)"
    case .unsupportedVersion(let version):
      "Unsupported Mai configuration version \(version)."
    case .emptyIdentifier(let kind):
      "A \(kind) identifier is empty."
    case .duplicateIdentifier(let kind, let id):
      "Duplicate \(kind) identifier '\(id)'."
    case .providerMissingBaseURL(let id):
      "OpenAI-compatible provider '\(id)' is missing baseURL."
    case .mcpServerMissingURL(let id):
      "MCP server '\(id)' is missing a URL."
    case .mcpServerMissingCommand(let id):
      "Stdio MCP server '\(id)' is missing a command."
    case .unknownProvider(let id):
      "Configuration references unknown provider '\(id)'."
    case .disabledTaskAgent(let id):
      "Task agent '\(id)' is disabled. Enable it or clear its task assignment."
    case .unknownAgent(let id):
      "Configuration references unknown agent '\(id)'."
    case .unknownTool(let agent, let tool):
      "Agent '\(agent)' references unknown tool '\(tool)'."
    case .unreadableAPIKeyFile(let path):
      "API key file '\(path)' cannot be read."
    case .missingEnvironmentVariable(let name):
      "Required environment variable '\(name)' is not set."
    case .missingPromptPlaceholder(let prompt, let placeholder):
      "The \(prompt) prompt must contain \(placeholder)."
    case .unknownPrompt(let prompt):
      "Unknown system prompt '\(prompt)'."
    }
  }
}
