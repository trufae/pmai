import Foundation
import MaiCore

public struct MaiStandardToolsPlugin: MaiPlugin {
  public static let factoryKind = "standard-tools"

  public let manifest = PluginManifest(
    id: "org.mai.standard-tools",
    displayName: "Mai standard tools",
    version: "1.0.0",
    capabilities: [.agentTool])

  private let configureFiles: MaiStandardToolFactory.FileConfiguration?

  public init(configureFiles: MaiStandardToolFactory.FileConfiguration? = nil) {
    self.configureFiles = configureFiles
  }

  public func register(in registry: PluginRegistry) async throws {
    try await registry.register(
      toolFactory: MaiStandardToolFactory(configureFiles: configureFiles), from: manifest.id)
  }
}

public struct MaiStandardToolFactory: ConfiguredToolFactory {
  public let kind = MaiStandardToolsPlugin.factoryKind
  /// A host can retain its live Files policy when tools are rebuilt from settings.
  public typealias FileConfiguration =
    @Sendable (MaiFileWorkspaceConfiguration) async -> MaiFileWorkspaceConfiguration
  private let configureFiles: FileConfiguration?
  private let reminders: ReminderStore?

  public init(configureFiles: FileConfiguration? = nil, reminders: ReminderStore? = nil) {
    self.configureFiles = configureFiles
    self.reminders = reminders
  }

  /// The Files tools can retain the workspace while a host adds explicitly
  /// approved external paths for one conversation.
  public static func fileWorkspaceConfiguration(
    context: PluginFactoryContext,
    additionalAllowedURLs: [URL] = []
  ) -> MaiFileWorkspaceConfiguration {
    let configuredFilesRoot =
      context.options["filesRoot"]?.stringValue
      ?? context.environment["PMAI_FILES_ROOT"]
    let followsWorkingDirectory = configuredFilesRoot == nil || configuredFilesRoot == "."
    let filesRoot = NSString(
      string: context.string(
        "filesRoot",
        environment: "PMAI_FILES_ROOT",
        default: FileManager.default.currentDirectoryPath)
    )
    .expandingTildeInPath
    return MaiFileWorkspaceConfiguration(
      rootURL: URL(fileURLWithPath: filesRoot),
      displayName: context.options["filesDisplayName"]?.stringValue,
      writeEnabled: context.options["filesWriteEnabled"]?.boolValue ?? true,
      followsProcessWorkingDirectory: followsWorkingDirectory,
      additionalAllowedURLs: additionalAllowedURLs)
  }

  public static func githubAPIKey(context: PluginFactoryContext) -> String {
    context.secret("githubAPIKey", environmentOption: "githubAPIKeyEnvironment", defaultEnvironment: "GITHUB_TOKEN")
  }

  public func makeTools(context: PluginFactoryContext) async throws -> [any AgentTool] {
    var fileConfiguration = Self.fileWorkspaceConfiguration(context: context)
    if let configureFiles { fileConfiguration = await configureFiles(fileConfiguration) }
    let webSearchProvider =
      context.options["webSearchProvider"]?.stringValue
      .flatMap(MaiWebSearchProvider.init(rawValue:)) ?? .exa
    let latitude = context.options["weatherLatitude"]?.numberValue
    let longitude = context.options["weatherLongitude"]?.numberValue
    let coordinate = latitude.flatMap { latitude in
      longitude.map { MaiCoordinate(latitude: latitude, longitude: $0) }
    }
    let runConfiguration = MaiRunConfiguration(
      shell: context.string("runShell", environment: "PMAI_RUN_SHELL"),
      defaultTimeout: context.options["runTimeoutSeconds"]?.numberValue
        ?? MaiRunConfiguration.defaultTimeout)
    // Whether these may change anything is the group's own setting, so the
    // tools are offered off and a person turns them on per agent with
    // /tools enable pmai.
    let pmaiPolicy = PmaiCommandPolicy(
      options: context.options, environment: context.environment)
    var tools: [any AgentTool] =
      MaiPmaiCommands.makeTools(policy: pmaiPolicy)
      + ReminderTools.makeTools(
        store: reminders ?? ReminderStore(directory: AgentHome.resolve(environment: context.environment).rootURL),
        writeEnabled: context.options[ReminderTools.writeOption]?.boolValue ?? true)
      + [
        MaiCurrentTimeTool(),
        MaiCalculatorTool(),
        MaiWeatherTool(
          configuration: MaiWeatherConfiguration(
            location: context.string("weatherLocation", environment: "MAI_WEATHER_LOCATION"),
            coordinate: coordinate)),
        MaiWebSearchTool(
          configuration: MaiWebSearchConfiguration(
            provider: webSearchProvider,
            searXNGURL: context.string("searXNGURL", environment: "SEARXNG_URL"),
            searXNGUsername: context.string(
              "searXNGUsername", environment: "SEARXNG_USERNAME"),
            searXNGPassword: context.secret(
              "searXNGPassword", environmentOption: "searXNGPasswordEnvironment",
              defaultEnvironment: "SEARXNG_PASSWORD"),
            ollamaAPIKey: context.secret(
              "ollamaAPIKey", environmentOption: "ollamaAPIKeyEnvironment",
              defaultEnvironment: "OLLAMA_API_KEY"))),
        MaiWebFetchTool(),
        MaiVectorDatabaseTool(configuration: fileConfiguration),
        MaiMastodonTool(
          configuration: MaiMastodonConfiguration(
            instance: context.string(
              "mastodonInstance", environment: "MASTODON_INSTANCE", default: "mastodon.social"),
            apiKey: context.secret(
              "mastodonAPIKey", environmentOption: "mastodonAPIKeyEnvironment",
              defaultEnvironment: "MASTODON_API_KEY"),
            writeEnabled: context.options["mastodonWriteEnabled"]?.boolValue ?? false)),
      ]
      + MaiFileWorkspaceTool.makeTools(configuration: fileConfiguration)
      + MaiRunTool.makeTools(configuration: runConfiguration)
      + MaiGitHubTool.makeTools(apiKey: Self.githubAPIKey(context: context))
    if context.options["webSearchFetchingEnabled"]?.boolValue == false {
      tools.removeAll { $0.definition.name == MaiWebFetchTool.name }
    }
    #if os(macOS) || os(Linux) || os(Android) || os(Windows)
    tools.append(MaiGitDiffTool(configuration: fileConfiguration))
    #endif
    guard let names = context.options["tools"]?.arrayValue else { return tools }
    let enabled = Set(names.compactMap(\.stringValue))
    return tools.filter { enabled.contains($0.definition.name) }
  }

  public func toolGroups(context: PluginFactoryContext) async throws -> [ToolGroupDefinition] {
    let available = Set(try await makeTools(context: context).map(\.definition.name))
    return [
      ReminderTools.group,
      ToolGroupDefinition(
        id: "datetime",
        displayName: "Date & Time",
        description:
          "Tell the model what day it is: current_time returns the current date and time as ISO-8601, "
          + "so answers about today, deadlines, and elapsed time do not rely on the model's training date.",
        toolNames: [MaiCurrentTimeTool.name]),
      ToolGroupDefinition(
        id: "calc",
        displayName: "Calculator",
        description:
          "Exact arithmetic: calc evaluates a numeric expression with +, -, *, /, and parentheses and "
          + "returns the result, so sums, percentages, and conversions are computed instead of guessed.",
        toolNames: [MaiCalculatorTool.name]),
      ToolGroupDefinition(
        id: "files",
        displayName: "Files",
        description:
          "Work with the files of one workspace folder, confined to it. files_list and files_find locate "
          + "files, files_grep searches their text, files_read returns text with optional Markdown "
          + "conversion for PDF, DOCX, EPUB, HTML and images (OCR). files_read_range reads line ranges, "
          + "files_read_index and files_get_function navigate code by symbol, and "
          + "files_set_function, files_patch, and files_write change it; files_mkdir creates directories "
          + "including missing parents, files_rename moves entries, and files_delete removes files or "
          + "directories (recursive=true for non-empty folders). files_zip and files_unzip pack and extract ZIP/XDC archives without a shell. Read before editing. Prefer literal files_patch replacements for small "
          + "edits, with enough surrounding text to match exactly once. Batch related changes with files_patch edits:[{path,find,replace},…] instead of one call per replacement; all matches are validated before writing. Use short unique literals for renames to avoid copying indentation. Use files_set_function for "
          + "complete function bodies. With file changes disallowed the group is read-only.",
        toolNames: Set(MaiFileWorkspaceTool.toolNames),
        options: [
          .init(
            id: "filesRoot",
            label: "Workspace folder",
            help: "All relative tool paths are confined to this folder."),
          .init(id: "filesDisplayName", label: "Workspace name"),
          .init(
            id: "filesWriteEnabled",
            label: "Allow file changes",
            kind: .boolean,
            defaultValue: .bool(true)),
        ]),
      ToolGroupDefinition(
        id: "vdb",
        displayName: "Local documentation",
        description:
          "Index documentation and source code in the Files workspace, then retrieve relevant passages "
          + "with vdb for RAG. Works offline with small or large collections. The index persists in "
          + "project storage as vdb.json; reindex a folder to refresh changed and deleted files. Source files are never changed.",
        toolNames: [MaiVectorDatabaseTool.name]),
      ToolGroupDefinition(
        id: "run",
        displayName: "Run",
        description:
          "Run programs on this computer: run_shell executes a shell command line or script with the "
          + "configured shell and returns its output and exit status, killing it after the default "
          + "timeout unless the call sets one. Use it for builds, tests, git, and anything a person "
          + "would type in a terminal. For vim, pagers, or REPLs the person will use, set "
          + "interactive=true to hand over the CLI terminal until they exit.",
        toolNames: Set(MaiRunTool.toolNames),
        options: [
          .init(
            id: "runShell",
            label: "Shell",
            help: "Runs run_shell scripts; a name found in PATH or a full path, optionally with leading arguments.",
            defaultValue: .string(MaiRunConfiguration.defaultShell)),
          .init(
            id: "runTimeoutSeconds",
            label: "Default timeout (seconds)",
            help: "Processes are killed after this long unless a call sets timeout_seconds.",
            kind: .number,
            defaultValue: .integer(Int(MaiRunConfiguration.defaultTimeout))),
        ]),
      ToolGroupDefinition(
        id: "weather",
        displayName: "Weather",
        description:
          "Current weather and a 7-day forecast: weather looks up a city, place, or coordinates, or the "
          + "configured default location when the call names none. Use it whenever the user asks about "
          + "the weather instead of guessing.",
        toolNames: [MaiWeatherTool.name],
        options: [
          .init(
            id: "weatherLocation",
            label: "Default location",
            help: "Used when a call does not provide a location."),
          .init(id: "weatherLatitude", label: "Latitude", kind: .number),
          .init(id: "weatherLongitude", label: "Longitude", kind: .number),
        ]),
      ToolGroupDefinition(
        id: "web",
        displayName: "Web Search",
        description:
          "Look things up on the web: web_search finds pages for a focused query (the configured "
          + "provider decides where) and, when fetching is allowed, web_fetch returns the readable text "
          + "of one URL. Search first, then fetch only the pages worth reading; use them for current or "
          + "external facts the model cannot know.",
        toolNames: [MaiWebSearchTool.name, MaiWebFetchTool.name],
        options: [
          .init(
            id: "webSearchProvider",
            label: "Search provider",
            kind: .choice,
            defaultValue: .string(MaiWebSearchProvider.exa.rawValue),
            choices: MaiWebSearchProvider.allCases.map(\.rawValue)),
          .init(id: "searXNGURL", label: "SearXNG URL"),
          .init(id: "searXNGUsername", label: "SearXNG username"),
          .init(id: "searXNGPassword", label: "SearXNG password", kind: .secret),
          .init(
            id: "searXNGPasswordEnvironment",
            label: "SearXNG password environment variable"),
          .init(id: "ollamaAPIKey", label: "Ollama API key", kind: .secret),
          .init(id: "ollamaAPIKeyEnvironment", label: "Ollama API key environment variable"),
          .init(
            id: "webSearchFetchingEnabled",
            label: "Allow fetching pages",
            kind: .boolean,
            defaultValue: .bool(true)),
        ]),
      ToolGroupDefinition(
        id: "pmai",
        displayName: "pmai commands",
        description:
          "Run pmai's own slash commands — the ones the person types at the prompt — and read back "
          + "what they printed. pmai_run runs one (`/set tool.approval smart`, `/mcp add …`, "
          + "`/model gpt-5`, `/theme use NAME`, `/tools enable …`); pmai_help returns a command's "
          + "usage without running it. Use them to read and change this installation. Ask the person "
          + "before running one that changes something, and check pmai_help first when unsure of the "
          + "syntax. Every call needs approval.",
        toolNames: Set(MaiPmaiCommands.toolNames),
        options: [
          .init(
            id: PmaiCommandPolicy.blockedCommandsOption,
            label: "Blocked commands",
            help:
              "Commands pmai_run refuses, as names or as /regex/. The default holds back the few that "
              + "cannot work away from the prompt. Empty allows everything.",
            defaultValue: .string(PmaiCommandPolicy.defaultBlockedCommands)),
          .init(
            id: PmaiCommandPolicy.readOnlyOption,
            label: "Read-only",
            help: "When on, pmai_run only runs the commands in the allowlist below.",
            kind: .boolean,
            defaultValue: .bool(false)),
          .init(
            id: PmaiCommandPolicy.readOnlyCommandsOption,
            label: "Read-only allowlist",
            help: "The commands a read-only pmai_run may run, as names or as /regex/.",
            defaultValue: .string(PmaiCommandPolicy.defaultReadOnlyCommands)),
        ]),
      ToolGroupDefinition(
        id: "mastodon",
        displayName: "Mastodon",
        description:
          "Use Mastodon through the configured instance: the mastodon tool searches posts by keyword "
          + "(toot_search), lists a user's recent posts (user_posts), and, when posting is allowed, "
          + "publishes a status or a reply (post). The instance and API key are settings of this group.",
        toolNames: [MaiMastodonTool.name],
        options: [
          .init(
            id: "mastodonInstance",
            label: "Instance",
            defaultValue: .string("mastodon.social")),
          .init(id: "mastodonAPIKey", label: "API key", kind: .secret),
          .init(id: "mastodonAPIKeyEnvironment", label: "API key environment variable"),
          .init(
            id: "mastodonWriteEnabled",
            label: "Allow posting and replying",
            kind: .boolean,
            defaultValue: .bool(false)),
        ]),
      ToolGroupDefinition(
        id: "git",
        displayName: "Local Git",
        description: "Inspect staged and unstaged diffs for tracked files in the workspace.",
        toolNames: [MaiGitDiffTool.name]),
      ToolGroupDefinition(
        id: "github",
        displayName: "GitHub",
        description:
          "List and search GitHub repositories, and browse them without cloning: read files, commits, pull "
          + "requests with their diffs, issues, releases, and CI runs with their logs. Use it to review "
          + "a change, answer a question about a project, or fetch one file. An optional token enables "
          + "private repositories and higher rate limits. With a writable token, post issue/PR comments, "
          + "submit reviews with inline code suggestions, and create PRs from pushed branches.",
        toolNames: Set(MaiGitHubTool.toolNames),
        options: [
          .init(id: "githubAPIKey", label: "Personal access token", kind: .secret),
          .init(
            id: "githubAPIKeyEnvironment", label: "Token environment variable",
            defaultValue: .string("GITHUB_TOKEN")),
        ]),
    ].compactMap { group in
      let names = group.toolNames.intersection(available)
      guard !names.isEmpty else { return nil }
      var group = group
      group.toolNames = names
      return group
    }
  }
}

extension PluginFactoryContext {
  fileprivate func string(
    _ option: String,
    environment name: String,
    default defaultValue: String = ""
  ) -> String {
    options[option]?.stringValue ?? environment[name] ?? defaultValue
  }

  fileprivate func secret(
    _ option: String,
    environmentOption: String,
    defaultEnvironment: String
  ) -> String {
    let environmentName = options[environmentOption]?.stringValue ?? defaultEnvironment
    return environment[environmentName] ?? options[option]?.stringValue ?? ""
  }
}

public struct MaiCurrentTimeTool: AgentTool {
  public static let name = "current_time"
  public static let toolDefinition = ToolDefinition(
    name: name,
    description: "Return the current ISO-8601 date and time.",
    inputSchema: objectSchema(properties: [:], required: []),
    annotations: ToolAnnotations(
      readOnly: true,
      idempotent: false,
      openWorld: false,
      approval: .automatic))

  public let definition = Self.toolDefinition

  public init() {}

  public func call(arguments: JSONValue, context: ToolExecutionContext) async throws -> ToolOutput {
    ToolOutput(text: ISO8601DateFormatter().string(from: Date()))
  }
}

public struct MaiCalculatorTool: AgentTool {
  public static let name = "calc"
  public static let toolDefinition = ToolDefinition(
    name: name,
    description:
      "Evaluate a numeric math expression with parentheses using +, -, *, /, and unary signs.",
    inputSchema: objectSchema(
      properties: [
        "expression": .object([
          "type": .string("string"),
          "description": .string("Math expression to evaluate, such as (2 + 3) * 4 / 5."),
        ])
      ],
      required: ["expression"]),
    annotations: ToolAnnotations(
      readOnly: true,
      idempotent: true,
      openWorld: false,
      approval: .automatic))

  public let definition = Self.toolDefinition

  public init() {}

  public func call(arguments: JSONValue, context: ToolExecutionContext) async throws -> ToolOutput {
    Self.evaluate(arguments.objectValue ?? [:])
  }

  public static func evaluate(_ arguments: [String: JSONValue]) -> ToolOutput {
    let expression =
      arguments["expression"]?.stringValue ?? arguments["expr"]?.stringValue
      ?? arguments["input"]?.stringValue ?? ""
    let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return ToolOutput(text: "Error: expression is required.", isError: true)
    }

    do {
      var parser = CalculatorParser(trimmed)
      return ToolOutput(text: format(try parser.parse()))
    } catch {
      return ToolOutput(
        text: "Error: invalid expression: \(error.localizedDescription)",
        isError: true)
    }
  }

  private static func format(_ value: Double) -> String {
    guard value.isFinite else { return "Error: calculation result is not finite." }
    if value.rounded() == value && value <= Double(Int64.max) && value >= Double(Int64.min) {
      return String(Int64(value))
    }
    return String(format: "%.15g", value)
  }
}

private struct CalculatorParser {
  private let text: String
  private var index: String.Index

  init(_ text: String) {
    self.text = text
    self.index = text.startIndex
  }

  mutating func parse() throws -> Double {
    let value = try parseExpression()
    skipWhitespace()
    guard index == text.endIndex else {
      throw CalculatorParserError("unexpected '\(text[index])'")
    }
    guard value.isFinite else { throw CalculatorParserError("result is not finite") }
    return value
  }

  private mutating func parseExpression() throws -> Double {
    var value = try parseTerm()
    while true {
      if consume("+") {
        value += try parseTerm()
      } else if consume("-") {
        value -= try parseTerm()
      } else {
        return value
      }
    }
  }

  private mutating func parseTerm() throws -> Double {
    var value = try parseFactor()
    while true {
      if consume("*") {
        value *= try parseFactor()
      } else if consume("/") {
        let divisor = try parseFactor()
        guard divisor != 0 else { throw CalculatorParserError("division by zero") }
        value /= divisor
      } else {
        return value
      }
    }
  }

  private mutating func parseFactor() throws -> Double {
    skipWhitespace()
    if consume("+") { return try parseFactor() }
    if consume("-") { return -(try parseFactor()) }
    if consume("(") {
      let value = try parseExpression()
      guard consume(")") else { throw CalculatorParserError("expected ')'") }
      return value
    }
    return try parseNumber()
  }

  private mutating func parseNumber() throws -> Double {
    skipWhitespace()
    let start = index
    var hasDigit = false
    while let char = current, char.isNumber {
      hasDigit = true
      advance()
    }
    if consumeRaw(".") {
      while let char = current, char.isNumber {
        hasDigit = true
        advance()
      }
    }
    guard hasDigit else { throw CalculatorParserError("expected number") }

    if let char = current, char == "e" || char == "E" {
      advance()
      _ = consumeRaw("+") || consumeRaw("-")
      var hasExponentDigit = false
      while let char = current, char.isNumber {
        hasExponentDigit = true
        advance()
      }
      guard hasExponentDigit else { throw CalculatorParserError("expected exponent digits") }
    }

    let raw = String(text[start..<index])
    guard let value = Double(raw), value.isFinite else {
      throw CalculatorParserError("invalid number '\(raw)'")
    }
    return value
  }

  private var current: Character? { index < text.endIndex ? text[index] : nil }

  private mutating func skipWhitespace() {
    while current?.isWhitespace == true { advance() }
  }

  private mutating func consume(_ char: Character) -> Bool {
    skipWhitespace()
    return consumeRaw(char)
  }

  private mutating func consumeRaw(_ char: Character) -> Bool {
    guard current == char else { return false }
    advance()
    return true
  }

  private mutating func advance() {
    index = text.index(after: index)
  }
}

private struct CalculatorParserError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

func objectSchema(
  properties: [String: JSONValue],
  required: [String]
) -> JSONValue {
  .object([
    "type": .string("object"),
    "properties": .object(properties),
    "required": .array(required.map(JSONValue.string)),
    "additionalProperties": .bool(false),
  ])
}
