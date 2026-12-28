import Foundation

/// How hard a model is asked to think before it answers, as `/set effort` sets
/// it. One level serves every provider: `requestFields` turns it into the
/// fields each API family understands (`reasoning_effort` for OpenAI, `think`
/// for Ollama, `enable_thinking` for Qwen, `thinking` for DeepSeek, the
/// `reasoning` object for OpenRouter), and `promptSection` into guidance for
/// the system prompt, so a model with no reasoning control of its own still
/// hears how much care the task deserves.
public enum ReasoningEffort: String, Codable, CaseIterable, Identifiable, Sendable {
  case automatic
  case disabled
  case minimal
  case low
  case medium
  case high
  case xhigh
  case max

  /// The names a command completes to, from the least effort to the most.
  public static let names = allCases.map(\.rawValue)

  /// The level for a name as people type it: the raw names, `x-high`,
  /// `extra-high`, `maximum`, and the first letters.
  public init?(name: String) {
    let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      .replacingOccurrences(of: "-", with: "")
      .replacingOccurrences(of: "_", with: "")
    switch key {
    case "auto", "automatic", "default", "clear": self = .automatic
    case "off", "none", "disabled", "nothink": self = .disabled
    case "minimal", "min": self = .minimal
    case "low", "l": self = .low
    case "medium", "med", "m": self = .medium
    case "high", "h": self = .high
    case "xhigh", "extrahigh", "veryhigh", "xh": self = .xhigh
    case "max", "maximum", "ultra": self = .max
    default: return nil
    }
  }

  public var displayName: String {
    switch self {
    case .automatic: "Auto"
    case .disabled: "Off"
    case .minimal: "Minimal"
    case .low: "low"
    case .medium: "medium"
    case .high: "high"
    case .xhigh: "very high"
    case .max: "maximum"
    }
  }

  /// What the system prompt asks for at this level.
  public var guidance: String {
    switch self {
    case .automatic: ""
    case .disabled: "Answer directly without a thinking block or extended deliberation."
    case .minimal: "Use only the minimum reasoning needed to answer accurately."
    case .low:
      "Use a short, direct approach. Resolve the specific question or change with the evidence needed for accuracy, then finish. Avoid unrelated investigation and repeated verification unless new evidence requires it."
    case .medium:
      "Think briefly before answering: plan the steps, check the main assumptions, and keep the reasoning proportionate to the task."
    case .high:
      "Think the problem through before answering: consider the alternatives, work through the tricky cases and the edge cases, and verify the result before presenting it."
    case .xhigh:
      "Reason thoroughly before answering: examine relevant alternatives, question consequential assumptions, work through significant edge cases, and verify material conclusions. Keep the investigation within the user's requested scope."
    case .max:
      "Take all the reasoning the task needs: examine relevant alternatives, test consequential assumptions, verify the result, and revisit conclusions when new evidence does not fit. Correctness matters more than speed or brevity; stop when the requested work is supported by sufficient evidence."
    }
  }

  // MARK: - System prompt

  /// The system prompt section for a level and the extra guidance a person
  /// set with it; nil when there is neither.
  public static func promptSection(effort: ReasoningEffort?, guidance: String?) -> String? {
    let extra = guidance?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let effort = effort == .automatic ? nil : effort
    guard effort != nil || !extra.isEmpty else { return nil }
    var parts: [String] = []
    if let effort {
      parts.append("Reasoning effort: \(effort.displayName). \(effort.guidance)")
    }
    if !extra.isEmpty { parts.append(extra) }
    return parts.joined(separator: "\n\n")
  }

  /// The section for a request's options: the level `reasoningEffort` names
  /// when it is one of ours (an unknown provider-specific value adds
  /// no section) and `reasoningGuidance`.
  public static func promptSection(for options: GenerationOptions) -> String? {
    promptSection(
      effort: options.effectiveReasoningEffort.flatMap(ReasoningEffort.init(name:)),
      guidance: options.reasoningGuidance)
  }

  // MARK: - Provider request fields

  /// The API family an endpoint belongs to, told from the model name, the
  /// provider's id and name, and its base URL.
  public enum APIFamily: Equatable, Sendable {
    case openAI
    case openRouter
    case deepSeek
    case qwen
    case ollama
    case kimi, kimiLocal, minimax, gemma, gemini
    case generic, vllm

    public static func detect(model: String, provider: String = "", baseURL: String = "")
      -> APIFamily
    {
      let text = "\(model) \(provider) \(baseURL)".lowercased()
      switch ThinkingBudgetSupport(provider: provider, baseURL: baseURL) {
      case .openRouter: return .openRouter
      case .vllm: return .vllm
      case .dashScope: return .qwen
      case .cfllm: if text.contains("gpt-oss") { return .generic }
      case .unavailable: break
      }
      if text.contains("ollama") || text.contains(":11434") { return .ollama }
      if text.contains("api.moonshot.") || text.contains("api.kimi.") { return .kimi }
      if text.contains("minimax") { return .minimax }
      if text.contains("generativelanguage.googleapis.com") { return .gemini }
      if text.contains("kimi") { return .kimiLocal }
      if text.contains("gemma") { return .gemma }
      if text.contains("dashscope") || text.contains("aliyuncs") || text.contains("qwen") {
        return .qwen
      }
      if text.contains("deepseek") { return .deepSeek }
      if text.contains("api.openai.com") || text.contains("openai.azure.com") { return .openAI }
      return .generic
    }
  }

  /// The request body fields that ask an endpoint for this level, detected
  /// from the model, provider, and base URL. A caller merges them under its
  /// own explicit fields, so a configured `additional` value always wins.
  public func requestFields(model: String, provider: String = "", baseURL: String = "")
    -> [String: JSONValue]
  {
    requestFields(
      family: .detect(model: model, provider: provider, baseURL: baseURL), model: model)
  }

  public func requestFields(family: APIFamily, model: String) -> [String: JSONValue] {
    if self == .automatic {
      // DeepSeek Flash otherwise enables thinking at high effort. Keep the
      // normal pmai path fast and bounded; an explicit effort turns it back on.
      guard Self.isDeepSeekFlash(model) else { return [:] }
      if family == .deepSeek {
        return ["thinking": .object(["type": .string("disabled")])]
      }
      if family == .ollama, model.lowercased().contains("deepseek") {
        return ["think": .bool(false), "reasoning_effort": .string("none")]
      }
      return [:]
    }
    let enabled = self != .disabled
    switch family {
    case .kimi:
      let name = model.lowercased()
      if name.contains("kimi-k3") {
        return [
          "reasoning_effort": .string(
            self == .max
              ? "max" : self == .disabled || self == .minimal || self == .low ? "low" : "high")
        ]
      }
      if name.contains("k2.5") || name.contains("k2.6") {
        return ["thinking": .object(["type": .string(enabled ? "enabled" : "disabled")])]
      }
      // K2 Thinking and K2.7 are always on; older K2 Instruct has no switch.
      return [:]
    case .kimiLocal:
      guard model.contains("2.5") || model.contains("2.6") else { return [:] }
      return ["chat_template_kwargs": .object(["thinking": .bool(enabled)])]
    case .minimax:
      guard model.lowercased().contains("minimax-m3") else { return [:] }
      return ["thinking": .object(["type": .string(enabled ? "adaptive" : "disabled")])]
    case .gemma:
      guard Self.isGemma4(model) else { return [:] }
      return ["chat_template_kwargs": .object(["enable_thinking": .bool(enabled)])]
    case .gemini:
      let name = model.lowercased()
      guard name.contains("gemini-2.5") || name.contains("gemini-3") else { return [:] }
      let canDisable = name.contains("gemini-2.5") && !name.contains("pro")
      return [
        "reasoning_effort": .string(
          self == .disabled
            ? (canDisable ? "none" : "low") : effortName(allowingXHigh: false))
      ]
    case .openRouter:
      return [
        "reasoning": .object([
          "effort": .string(effortName(allowingXHigh: true)),
          "enabled": .bool(enabled),
          "exclude": .bool(!enabled),
        ])
      ]
    case .deepSeek:
      var fields: [String: JSONValue] = [
        "thinking": .object(["type": .string(enabled ? "enabled" : "disabled")])
      ]
      if enabled {
        fields["reasoning_effort"] = .string(deepSeekEffort)
      }
      return fields
    case .qwen:
      return [
        "enable_thinking": .bool(enabled),
        "chat_template_kwargs": .object(["enable_thinking": .bool(enabled)]),
      ]
    case .ollama:
      if model.lowercased().contains("deepseek") && Self.isDeepSeekFlash(model) {
        return [
          "think": enabled ? .string(deepSeekEffort) : .bool(false),
          "reasoning_effort": .string(enabled ? deepSeekEffort : "none"),
        ]
      }
      let effort = self == .disabled || self == .minimal ? "low" : effortName(allowingXHigh: false)
      if model.lowercased().contains("gpt-oss") {
        return ["think": .string(effort), "reasoning_effort": .string(effort)]
      }
      return [
        "think": .bool(enabled),
        "reasoning_effort": .string(enabled ? effort : "none"),
        "chat_template_kwargs": .object(["enable_thinking": .bool(enabled)]),
      ]
    case .openAI:
      guard Self.isOpenAIReasoningModel(model) else { return [:] }
      let name: String
      if self == .disabled || self == .minimal {
        let text = model.lowercased()
        if self == .disabled && Self.supportsOpenAINone(text) {
          name = "none"
        } else {
          name =
            text.contains("pro")
            ? "medium"
            : text == "gpt-5" || text.hasPrefix("gpt-5-2025")
              || text.hasPrefix("gpt-5-mini") || text.hasPrefix("gpt-5-nano") ? "minimal" : "low"
        }
      } else {
        name = effortName(allowingXHigh: Self.supportsOpenAIXHigh(model))
      }
      return ["reasoning_effort": .string(name)]
    case .generic, .vllm:
      if self == .minimal && model.lowercased().contains("gpt-oss") {
        return ["reasoning_effort": .string("low")]
      }
      return ["reasoning_effort": .string(effortName(allowingXHigh: false))]
    }
  }

  /// Match the guidance and reported automatic choice to the GPT-OSS
  /// template. Switching between aliases also invalidates the prompt cache.
  func automaticLevel(for model: String) -> Self {
    guard model.lowercased().contains("gpt-oss") else { return self }
    switch self {
    case .minimal: return .low
    case .xhigh, .max: return .high
    default: return self
    }
  }

  /// DeepSeek's named tiers differ from the OpenAI low/medium/high scale.
  private var deepSeekEffort: String {
    self == .max ? "max" : self == .low || self == .minimal ? "low" : "high"
  }

  /// The `reasoning_effort` value: `low`, `medium`, `high`, and `xhigh` where
  /// the endpoint knows it; `max` is the most an endpoint offers.
  public func effortName(allowingXHigh: Bool) -> String {
    switch self {
    case .automatic: "auto"
    case .disabled: "none"
    case .xhigh, .max: allowingXHigh ? "xhigh" : "high"
    default: rawValue
    }
  }

  /// Local chat-template controls, used by MLX without a provider-specific UI.
  public func templateContext(model: String) -> [String: any Sendable]? {
    guard self != .automatic else { return nil }
    if model.lowercased().contains("qwen3") || Self.isGemma4(model) {
      return ["enable_thinking": self != .disabled]
    }
    if model.lowercased().contains("kimi-k2.5") || model.lowercased().contains("kimi-k2.6") {
      return ["thinking": self != .disabled]
    }
    if model.lowercased().contains("gpt-oss") {
      return [
        "reasoning_effort": self == .disabled || self == .minimal
          ? "low" : effortName(allowingXHigh: false)
      ]
    }
    return nil
  }

  public var optionValue: String? { self == .automatic ? nil : rawValue }

  public var id: String { rawValue }

  public func limitation(model: String, provider: String = "", baseURL: String = "") -> String? {
    let family = APIFamily.detect(model: model, provider: provider, baseURL: baseURL)
    let name = model.lowercased()
    if self == .automatic {
      return Self.isDeepSeekFlash(model)
        && (family == .deepSeek || family == .ollama && name.contains("deepseek"))
        ? "Thinking is off by default for DeepSeek Flash; choose Low or higher to enable it."
        : nil
    }
    if self != .disabled {
      if family == .minimax || family == .gemma
        || ((family == .kimi || family == .kimiLocal) && !name.contains("kimi-k3"))
      {
        return "This model has no numeric effort control; the level is sent as prompt guidance."
      }
      return nil
    }
    if (family == .minimax && name.contains("minimax-m2"))
      || (name.contains("kimi") && (name.contains("thinking") || name.contains("k2.7")))
    {
      return "This model always thinks; its API has no off switch or effort control."
    }
    if name.contains("gpt-oss") {
      if ThinkingBudgetSupport(provider: provider, baseURL: baseURL) == .cfllm { return nil }
      if family == .ollama { return "Ollama runs GPT-OSS at low effort when thinking is off." }
      if family == .generic && !provider.lowercased().contains("mlx") {
        return "Requesting no reasoning. GPT-OSS support depends on the endpoint."
      }
    }
    if name.contains("kimi-k3")
      || (family == .gemini
        && (name.contains("gemini-3") || name.contains("gemini-2.5-pro")))
      || name.contains("gpt-oss")
      || (family == .openAI && Self.isOpenAIReasoningModel(model)
        && !Self.supportsOpenAINone(model))
    {
      return "This model cannot disable thinking; the lowest supported effort is requested."
    }
    return nil
  }

  /// Apply at the provider boundary so direct iOS requests and runtime requests agree.
  public static func messages(
    _ messages: [AgentMessage], options: GenerationOptions, model: String
  ) -> [AgentMessage] {
    var result = messages
    if let section = promptSection(for: options),
      !result.contains(where: { $0.role == .system && $0.text.contains(section) })
    {
      result.insert(.system(section), at: result.first?.role == .system ? 1 : 0)
    }
    if options.effectiveReasoningEffort.flatMap(Self.init(name:)) == .disabled,
      model.lowercased().contains("qwen3"),
      let index = result.lastIndex(where: { $0.role == .user })
    {
      result[index].appendText("\n/no_think")
    }
    return result
  }

  static func isGemma4(_ model: String) -> Bool {
    let name = model.lowercased().replacingOccurrences(of: "-", with: "")
    return name.contains("gemma4")
  }

  static func isDeepSeekFlash(_ model: String) -> Bool {
    model.lowercased().contains("flash")
  }

  /// These APIs require reasoning history independently of display. DeepSeek
  /// consumes it only when the request carries `tools`; without tools it is
  /// ignored and needlessly enlarges the request.
  public static func requiresReasoningHistory(
    model: String, provider: String = "", baseURL: String = "", hasTools: Bool = true
  ) -> Bool {
    switch APIFamily.detect(model: model, provider: provider, baseURL: baseURL) {
    case .deepSeek: hasTools
    case .kimi, .kimiLocal, .minimax: true
    default: false
    }
  }

  static func supportsOpenAINone(_ model: String) -> Bool {
    let text = model.lowercased()
    guard !text.contains("codex"), !text.contains("pro") else { return false }
    return text.hasPrefix("gpt-5.1") || supportsOpenAIXHigh(text)
  }

  /// OpenAI rejects `reasoning_effort` on models without reasoning, so it is
  /// only sent to the ones known to have it: gpt-5 and later, and the o-series.
  static func isOpenAIReasoningModel(_ model: String) -> Bool {
    let text = model.lowercased()
    if text.hasPrefix("gpt-"), let generation = text.dropFirst(4).first?.wholeNumberValue {
      return generation >= 5
    }
    if text.count >= 2, text.first == "o", text.dropFirst().first?.isNumber == true {
      return true
    }
    return false
  }

  /// `xhigh` arrived with gpt-5.1-codex-max and is accepted from gpt-5.2 on.
  static func supportsOpenAIXHigh(_ model: String) -> Bool {
    let text = model.lowercased()
    if text.contains("codex-max") { return true }
    guard text.hasPrefix("gpt-") else { return false }
    let version = text.dropFirst(4).prefix { $0.isNumber || $0 == "." }
    let parts = version.split(separator: ".").compactMap { Int($0) }
    guard let major = parts.first else { return false }
    if major > 5 { return true }
    return major == 5 && (parts.count > 1 ? parts[1] : 0) >= 2
  }
}

/// The serving endpoint determines budget support, independently of the model name.
public enum ThinkingBudgetSupport: Sendable, Equatable {
  case unavailable, dashScope, openRouter, vllm, cfllm

  public init(provider: String, baseURL: String) {
    let endpoint = "\(provider) \(baseURL)".lowercased()
    if endpoint.contains("openrouter.ai") { self = .openRouter }
    else if endpoint.contains("dashscope") || endpoint.contains("aliyuncs.com") { self = .dashScope }
    else if endpoint.contains("vllm") { self = .vllm }
    else if endpoint.contains("cfllm") { self = .cfllm }
    else { self = .unavailable }
  }

  public var hint: String {
    switch self {
    case .unavailable: "No thinking budget is available for this endpoint."
    case .openRouter: "A token budget takes priority over effort on OpenRouter."
    case .vllm: "The server needs a compatible reasoning parser to enforce this limit."
    case .dashScope: "A token budget enables thinking on supported Qwen models."
    case .cfllm: "CFLLM limits GPT-OSS reasoning separately from the total output."
    }
  }

  /// Parse text controls and CLI flags identically. -1 clears a saved override.
  public static func parse(_ input: String) -> Int? {
    let value = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch value {
    case "default", "clear", "-1": return -1
    case "off", "none": return 0
    default:
      guard value.utf8.allSatisfy({ (48...57).contains($0) }), let tokens = Int(value),
        tokens <= Int32.max else { return nil }
      return tokens
    }
  }
}

extension GenerationOptions {
  public var effectiveReasoningEffort: String? {
    thinkingBudget == 0 ? ReasoningEffort.disabled.rawValue : reasoningEffort
  }

  /// Resolve only the outgoing request. Explicit provider fields win.
  public func reasoningFields(model: String, family: ReasoningEffort.APIFamily,
    budgetSupport: ThinkingBudgetSupport, explicit: [String: JSONValue]) -> [String: JSONValue]
  {
    let raw = effectiveReasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let effort = ReasoningEffort(name: raw.isEmpty ? "automatic" : raw)
    var fields: [String: JSONValue] = [:]
    let hasOverride = ["think", "thinking", "reasoning_effort", "reasoning",
      "enable_thinking", "chat_template_kwargs", "thinking_budget", "thinking_token_budget",
      "max_reasoning_tokens"]
      .contains { explicit[$0] != nil }
    if let effort {
      if effort != .automatic || !hasOverride {
        fields = effort.requestFields(family: family, model: model)
      }
    } else {
      fields["reasoning_effort"] = .string(raw)
    }
    if let tokens = thinkingBudget, tokens > 0, effort != .disabled {
      switch budgetSupport {
      case .openRouter:
        fields["reasoning"] = .object(["max_tokens": .integer(tokens)])
      case .dashScope:
        if explicit["enable_thinking"] != .bool(false) {
          fields["enable_thinking"] = .bool(true)
          fields["thinking_budget"] = .integer(tokens)
        }
      case .vllm: fields["thinking_token_budget"] = .integer(tokens)
      case .cfllm:
        if model.lowercased().contains("gpt-oss"),
          explicit["reasoning_effort"] != .string("none"), explicit["reasoning_effort"] != .string("off")
        {
          fields["max_reasoning_tokens"] = .integer(tokens)
        }
      case .unavailable: break
      }
    }
    return fields.filter { explicit[$0.key] == nil }
  }
}
