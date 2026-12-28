import Foundation

/// Presentation and availability are separate from a tool's approval policy.
/// Direct, proxied, and hidden tools use the same validation, approvals, and executor.
public enum AgentToolMode: String, Codable, CaseIterable, Sendable {
  case direct
  case proxy
  /// Callable by name, but omitted from schemas and tool discovery.
  case hidden
  case disabled

  public var displayName: String { rawValue.capitalized }
}

/// Per-agent overrides. Exact tool names win over groups; qualified group
/// identifiers win over short names. Entries survive catalog refreshes, so a
/// disabled member stays disabled when an enabled group gains new tools.
public struct AgentToolPolicy: Codable, Equatable, Sendable {
  /// Promote frequently used inherited proxy tools; explicit overrides always win.
  public var automatic: Bool
  public var groups: [String: AgentToolMode]
  public var tools: [String: AgentToolMode]
  /// Warn when a provider executes native tools outside this local allowlist.
  public var localOnly: Bool

  public init(
    automatic: Bool = true, groups: [String: AgentToolMode] = [:], tools: [String: AgentToolMode] = [:],
    localOnly: Bool = false
  ) {
    self.automatic = automatic
    self.groups = groups
    self.tools = tools
    self.localOnly = localOnly
  }

  private enum CodingKeys: String, CodingKey { case automatic, groups, tools, localOnly }

  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    automatic = try values.decodeIfPresent(Bool.self, forKey: .automatic) ?? true
    groups = try values.decodeIfPresent([String: AgentToolMode].self, forKey: .groups) ?? [:]
    tools = try values.decodeIfPresent([String: AgentToolMode].self, forKey: .tools) ?? [:]
    localOnly = try values.decodeIfPresent(Bool.self, forKey: .localOnly) ?? false
  }

  public func mode(
    for name: String,
    in catalog: [ToolGroupDefinition],
    enabled: Bool,
    useToolProxy: Bool,
    exposedTools: Set<String>? = nil
  ) -> AgentToolMode {
    if let mode = override(for: name, in: catalog) { return mode }
    guard enabled else { return .disabled }
    return Self.defaultMode(for: name, useToolProxy: useToolProxy, exposedTools: exposedTools)
  }

  public func override(for name: String, in catalog: [ToolGroupDefinition]) -> AgentToolMode? {
    if let mode = tools[name] ?? AgentProcessTools.previousName(for: name).flatMap({ tools[$0] }) {
      return mode
    }
    let membership = catalog.filter { $0.toolNames.contains(name) }.sorted {
      $0.catalogID < $1.catalogID
    }
    for group in membership {
      if let mode = groups[group.catalogID] { return mode }
    }
    for group in membership where group.sourceID != "mcp" {
      if let mode = groups[group.id] { return mode }
    }
    // `mcp` controls all servers; `mcp/SERVER` controls just one.
    if membership.contains(where: { $0.sourceID == "mcp" }), let mode = groups["mcp"] {
      return mode
    }
    return nil
  }

  public func groupMode(for group: ToolGroupDefinition) -> AgentToolMode? {
    groups[group.catalogID] ?? (group.sourceID == "mcp" ? nil : groups[group.id])
  }

  public mutating func setGroupMode(_ mode: AgentToolMode?, for group: ToolGroupDefinition) {
    let key = group.sourceID == "mcp" ? group.catalogID : group.id
    groups[group.catalogID] = nil
    groups[key] = mode
  }

  public func modes(
    for names: Set<String>, in catalog: [ToolGroupDefinition], enabledNames: Set<String>,
    useToolProxy: Bool, exposedTools: Set<String>? = nil, usage: AgentToolUsage = .init()
  ) -> [String: AgentToolMode] {
    var result = Dictionary(uniqueKeysWithValues: names.map { name in
      (name, mode(for: name, in: catalog, enabled: enabledNames.contains(name),
                  useToolProxy: useToolProxy, exposedTools: exposedTools))
    })
    if automatic && useToolProxy && exposedTools == nil {
      let eligible = Set(names.filter {
        result[$0] == .proxy && override(for: $0, in: catalog) == nil
      })
      for name in usage.promotedTools(among: eligible) { result[name] = .direct }
    }
    return result
  }

  public static func defaultMode(
    for name: String, useToolProxy: Bool, exposedTools: Set<String>? = nil
  ) -> AgentToolMode {
    let exposed = exposedTools ?? ToolProxy.defaultExposedNames
    return !useToolProxy || name == AskUserTool.name || exposed.contains(name)
      || AgentProcessTools.previousName(for: name).map(exposed.contains) == true
      ? .direct : .proxy
  }
}

extension AgentDefinition {
  /// The effective state shown by hosts. Connected MCP servers are available
  /// by default, while ordinary tools and skills follow the agent's allowlist.
  public func toolMode(
    for name: String, in groups: [ToolGroupDefinition], usage: AgentToolUsage = .init()
  ) -> AgentToolMode {
    toolModes(in: groups, usage: usage)[AgentProcessTools.canonicalName(name)] ?? .disabled
  }

  public func toolModes(
    in groups: [ToolGroupDefinition], usage: AgentToolUsage = .init()
  ) -> [String: AgentToolMode] {
    var enabled = AgentProcessTools.updatedNames(toolNames)
    for group in groups where group.sourceID == "mcp"
      || toolGroupNames.contains(group.id) || toolGroupNames.contains(group.catalogID)
    { enabled.formUnion(group.toolNames) }
    return toolPolicy.modes(
      for: Set(groups.flatMap(\.toolNames)).union(enabled), in: groups, enabledNames: enabled,
      useToolProxy: useToolProxy, exposedTools: proxyExposedTools, usage: usage)
  }

  public mutating func setToolMode(_ mode: AgentToolMode?, for name: String) {
    let name = AgentProcessTools.canonicalName(name)
    if let previous = AgentProcessTools.previousName(for: name) { toolPolicy.tools[previous] = nil }
    toolPolicy.tools[name] = mode
  }

  public mutating func setToolGroupMode(_ mode: AgentToolMode?, for group: ToolGroupDefinition) {
    // MCP IDs are qualified so a GitHub server cannot shadow the native group.
    toolPolicy.setGroupMode(mode, for: group)
  }
}

extension AgentRequest {
  public var usesToolProxy: Bool {
    useToolProxy
      || toolPolicy.tools.values.contains { $0 == .proxy || $0 == .hidden }
      || toolPolicy.groups.values.contains { $0 == .proxy || $0 == .hidden }
  }
}
