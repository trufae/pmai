import Foundation

/// A host can pause before automatic summarization without exposing a fake tool.
public struct AutocompactionRequest: Equatable, Sendable {
  public var run: AgentEventContext
  public var estimatedTokens: Int
  public var threshold: Int
  /// Expected savings from shortening old tool output without model inference.
  public var pruning: AgentTranscriptEditReport?

  public init(
    run: AgentEventContext, estimatedTokens: Int, threshold: Int,
    pruning: AgentTranscriptEditReport? = nil
  ) {
    self.run = run
    self.estimatedTokens = estimatedTokens
    self.threshold = threshold
    self.pruning = pruning
  }
}

public enum AutocompactionDecision: Equatable, Sendable {
  case compact
  case pruneToolOutput
  /// Clear conversation history, keeping the latest user message, and continue the run.
  case clearChat
  /// Keep the transcript for the rest of this run, including subsequent tool turns.
  case continueWithoutCompacting
  case cancelRun
}

/// The prompt that folds a stretch of conversation into durable context.
/// `/chat compact` and the runtime's autocompact both render it, so a summary
/// reads the same however it was asked for. Overridable per installation
/// through `ConfiguredPrompts.compact`, like the delegation and memory prompts.
public enum AgentCompactionPrompt {
  public static let transcriptPlaceholder = "{{transcript}}"
  public static let focusPlaceholder = "{{focus}}"

  public static let template = """
    Compact the transcript below into durable context for continuing the same chat.

    Output only the compacted context. Do not include hidden reasoning, XML tags, prompt scaffolding, or commentary about the task.

    Preserve:
    - User goals, preferences, constraints, and decisions
    - Important names, projects, files, commands, code snippets, errors, and results
    - Current state, unresolved questions, and next steps

    Drop greetings, filler, repeated text, tool protocol blocks, and implementation details that no longer matter. Write concise bullets grouped by topic when useful.
    {{focus}}

    Transcript:

    {{transcript}}
    """

  /// The focus autocompact supplies: the run is in the middle of a task and
  /// what matters is whatever lets it finish without starting over.
  public static let automaticFocus = """
    This compaction runs automatically in the middle of a task the assistant is still working on. Keep everything needed to finish it without re-reading: the goal as the user stated it, decisions and constraints, what has been done and what remains, the files, paths, commands, identifiers, and values found so far, and every error or result that is still relevant. Leave out tool protocol details and outputs that later steps superseded.
    """

  /// Renders the template with a transcript and an optional focus. A custom
  /// template without `{{focus}}` gets the focus appended, so guidance is
  /// never silently dropped.
  public static func render(
    transcript: String,
    focus: String = "",
    template: String? = nil
  ) -> String {
    let source = template?.trimmingCharacters(in: .whitespacesAndNewlines)
    let text = source?.isEmpty == false ? source! : Self.template
    let focusInstructions =
      focus.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? ""
      : """
      The user supplied this focus for compaction:

      <compaction-focus>
      \(focus.trimmingCharacters(in: .whitespacesAndNewlines))
      </compaction-focus>

      Prioritize context relevant to that focus while retaining essential state needed to continue the work.
      """
    var prompt = text.replacingOccurrences(of: focusPlaceholder, with: focusInstructions)
    prompt = prompt.replacingOccurrences(of: transcriptPlaceholder, with: transcript)
    if !focusInstructions.isEmpty, !text.contains(focusPlaceholder) {
      prompt += "\n\n" + focusInstructions
    }
    return prompt
  }

  /// The transcript the template is given. Prose travels whole; a tool call
  /// is one line of name and arguments; tool results and file/resource bodies
  /// are cut to `resultLimit` characters, since what the model did with them
  /// is in the prose that follows. System messages are not included: the
  /// instructions survive compaction as they are.
  public static func transcript(of messages: [AgentMessage], resultLimit: Int = 4_000) -> String {
    var entries: [String] = []
    for message in AgentPromptContext(messages: messages).summaryConversation {
      switch message.role {
      case .system, .developer:
        continue
      case .user, .assistant, .tool:
        break
      }
      var lines: [String] = []
      // AgentMessage.text also flattens file and resource bodies. Only prose
      // belongs here; attachments are rendered once, with their limit, below.
      let text = message.content.compactMap { part -> String? in
        guard case .text(let value) = part else { return nil }
        return value
      }.joined(separator: "\n")
      let prose = MessageContentFilter.textWithoutReasoning(from: text)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if !prose.isEmpty, message.role != .tool { lines.append(prose) }
      for part in message.content {
        switch part {
        case .toolCall(let call):
          lines.append("[tool call \(call.name) \(call.arguments.compactJSONString)]")
        case .toolResult(let result):
          let status = result.isError ? " error" : ""
          var text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
          if let structured = result.structuredContent?.compactJSONString, structured != text {
            if !text.isEmpty { text += "\n" }
            text += "[structured result] " + structured
          }
          // Commands and test runs often put their outcome on the last line.
          lines.append(text.isEmpty ? "[tool result\(status)]"
            : "[tool result\(status)] " + truncated(text, limit: resultLimit, keepEnd: true))
        case .file(let file) where file.text != nil:
          lines.append("[file \(file.name)] \(truncated(file.text ?? "", limit: resultLimit))")
        case .file(let file):
          lines.append("[file \(file.name)]")
        case .resource(let resource):
          let text = resource.text ?? ""
          lines.append(
            text.isEmpty
              ? "[resource \(resource.uri)]"
              : "[resource \(resource.uri)] \(truncated(text, limit: resultLimit))")
        case .image(let image):
          lines.append("[image \(image.name ?? image.mimeType)]")
        default:
          continue
        }
      }
      guard !lines.isEmpty else { continue }
      let label =
        switch message.role {
        case .user: "User"
        case .assistant: "Assistant"
        default: "Tool"
        }
      entries.append("\(label):\n" + lines.joined(separator: "\n"))
    }
    return entries.joined(separator: "\n\n---\n\n")
  }

  /// The placeholder a custom template must keep, or nil when it is usable.
  public static func missingPlaceholder(in template: String) -> String? {
    let trimmed = template.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return trimmed.contains(transcriptPlaceholder) ? nil : transcriptPlaceholder
  }

  private static func truncated(_ text: String, limit: Int, keepEnd: Bool = false) -> String {
    guard limit > 0, text.count > limit else { return text }
    let tail = keepEnd ? limit / 2 : 0
    let marker = "\n[... truncated, \(text.count - limit) characters omitted ...]"
    return text.prefix(limit - tail) + marker + (tail > 0 ? "\n" + text.suffix(tail) : "")
  }
}

/// How the runtime decides that a conversation needs compacting and which
/// part of it to fold. Instructions, the latest user request, and a budgeted
/// tail of complete exchanges stay verbatim.
public enum AgentAutocompaction {
  /// The smallest stretch worth summarizing: one message would only be
  /// rewritten, and a summary of a summary gains nothing.
  static let minimumMessages = 2

  /// How much of the transcript's text the compactable stretch must hold
  /// before a summary is attempted. Below this the bulk is in the newest
  /// exchange, which cannot be folded yet; the next turn will move it into
  /// reach.
  static let minimumShare = 0.3

  /// What the conversation is estimated to cost the model next turn. The
  /// provider's own count from the last call is exact for the messages it
  /// saw; the character estimate covers what was appended since, and stands
  /// in entirely when the provider reports nothing.
  public static func estimatedTokens(
    of messages: [AgentMessage], lastUsage: TokenUsage?, lastUsageMessageCount: Int? = nil
  ) -> Int {
    let estimated = ModelCallStats.estimatedTokenCount(
      forCharacterCount: AgentTranscriptEditor.characterCount(of: messages))
    guard let lastUsage else { return estimated }
    // The usage covers the last request and its reply, but not tool results
    // or queued user input appended afterwards. A max alone loses that growth
    // whenever the provider's tokenizer counts more than our text estimate.
    let added = lastUsageMessageCount.map {
      ModelCallStats.estimatedTokenCount(forCharacterCount:
        AgentTranscriptEditor.characterCount(of: Array(messages.dropFirst(max(0, $0)))))
    } ?? 0
    return max(estimated, lastUsage.inputTokens + lastUsage.outputTokens + added)
  }

  /// The IDs of the messages to fold into one summary, or nil when there is
  /// too little to gain.
  public static func selection(
    in messages: [AgentMessage], preservingRecentTokens: Int = 8_000, activeTaskID: String? = nil
  ) -> [String]? {
    selection(in: messages, preservingRecentTokens: preservingRecentTokens,
      activeTaskID: activeTaskID, requireSubstantialSavings: true)
  }

  static func selection(
    in messages: [AgentMessage], preservingRecentTokens: Int, activeTaskID: String?,
    requireSubstantialSavings: Bool, keepLatestToolExchange: Bool = false
  ) -> [String]? {
    guard var tailStart = messages.lastIndex(where: { $0.role == .user || $0.role == .assistant })
    else { return nil }
    let latestUser = messages.lastIndex { $0.role == .user }
    let budget = min(max(0, preservingRecentTokens), Int.max / 4) * 4
    var retained = AgentTranscriptEditor.characterCount(of: Array(messages[tailStart...]))
    // Split a long current task at assistant/tool boundaries. Earlier user
    // turns are kept whole, so an answer is not detached from its question.
    for index in (0..<tailStart).reversed() {
      retained += AgentTranscriptEditor.characterCount(of: messages[index])
      if retained > budget { break }
      if messages[index].role == .user
        || (messages[index].role == .assistant && index > (latestUser ?? -1))
      {
        tailStart = index
      }
    }
    if keepLatestToolExchange,
      let taskStart = messages.firstIndex(where: { $0.id == activeTaskID }),
      let lastCall = messages.indices.last(where: { $0 > taskStart && !messages[$0].toolCalls.isEmpty })
    {
      // Steering can append a new user message after the most recent batch.
      // The next request still needs to see that batch before summarizing it.
      tailStart = min(tailStart, lastCall)
    }
    let protected = AgentPromptContext.protectedInstructionMessageIDs(
      in: messages, activeTaskID: activeTaskID)
    let candidates = messages[..<tailStart].enumerated().compactMap { index, message in
      index != latestUser && !AgentPromptContext.isInstruction(message)
        && !protected.contains(message.id) ? message : nil
    }
    if !requireSubstantialSavings { return candidates.map(\.id) }
    guard candidates.count >= minimumMessages else { return nil }
    let total = AgentTranscriptEditor.characterCount(of: messages)
    let compactable = AgentTranscriptEditor.characterCount(of: Array(candidates))
    guard total == 0 || Double(compactable) / Double(total) >= minimumShare else { return nil }
    return candidates.map(\.id)
  }
}

/// The cheap half of keeping a conversation small: files read while answering
/// an earlier prompt have been acted on, so their bodies are replaced with a
/// line that says what was there and how to get it back. Runs in
/// `AgentContextMode.size` before each model call.
///
/// Everything read for the prompt in progress stays. Pruning inside a run was
/// measured to cost more than it saved: a model asked to describe four files
/// re-read the ones already collapsed when it came to write the answer
/// (10 calls and 27k tokens instead of 7 and 18k).
public enum AgentContextPruning {
  static func pruneCacheSuffix(
    _ messages: inout [AgentMessage]
  ) -> AgentTranscriptEditReport? {
    let before = messages.count
    let charactersBefore = AgentTranscriptEditor.characterCount(of: messages)
    while let last = messages.last, last.role == .assistant, !last.isPinned,
      last.providerState?.isEmpty != false,
      last.content.allSatisfy({ part in
        guard case .text(let text) = part else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      })
    {
      messages.removeLast()
    }
    guard messages.count < before else { return nil }
    return AgentTranscriptEditReport(removed: before - messages.count,
      charactersBefore: charactersBefore,
      charactersAfter: AgentTranscriptEditor.characterCount(of: messages))
  }

  /// Bodies shorter than this are left alone; the reference would not be smaller.
  public static let minimumCharacters = 400

  /// An explicit user choice: shorten successful tool output of any kind,
  /// including searches and shell commands. Preserve the newest exchange,
  /// errors, call arguments and all conversation text. Unlike read pruning,
  /// this loses the middle of an output, so it never runs automatically.
  public static func pruneToolOutput(
    _ messages: inout [AgentMessage], activeTaskID: String? = nil
  ) -> AgentTranscriptEditReport? {
    guard let tail = messages.lastIndex(where: { $0.role == .user || $0.role == .assistant })
    else { return nil }
    var report = AgentTranscriptEditReport(
      charactersBefore: AgentTranscriptEditor.characterCount(of: messages))
    let protected = AgentPromptContext.protectedInstructionMessageIDs(
      in: messages, activeTaskID: activeTaskID)
    for index in messages.indices
    where index < tail && messages[index].role == .tool && !messages[index].isPinned
      && !protected.contains(messages[index].id) {
      messages[index].content = messages[index].content.map { part in
        guard case .toolResult(var result) = part, !result.isError else { return part }
        let original = result.content
        result.content = result.content.map { content in
          switch content {
          case .text(let text): return .text(shortenedOutput(text))
          case .file(var file):
            if let text = file.text { file.text = shortenedOutput(text) }
            return .file(file)
          case .resource(var resource):
            if let text = resource.text { resource.text = shortenedOutput(text) }
            return .resource(resource)
          default: return content
          }
        }
        if result.content != original { report.trimmedToolResults += 1 }
        return .toolResult(result)
      }
    }
    guard report.trimmedToolResults > 0 else { return nil }
    report.charactersAfter = AgentTranscriptEditor.characterCount(of: messages)
    return report
  }

  private static func shortenedOutput(_ text: String) -> String {
    // Keep enough of the beginning and end to identify the operation and its
    // outcome. Already-shortened outputs are below the threshold (idempotent).
    guard text.count > 1_400 else { return text }
    return text.prefix(800)
      + "\n[Earlier tool output pruned by user choice: \(text.count - 1_000) characters omitted.]\n"
      + text.suffix(200)
  }

  public static func prune(
    _ messages: inout [AgentMessage], activeTaskID: String? = nil
  ) -> AgentTranscriptEditReport? {
    guard let currentPrompt = messages.lastIndex(where: { $0.role == .user }) else { return nil }
    let original = messages
    let count = replaceReadBodies(&messages, before: currentPrompt, activeTaskID: activeTaskID)
    guard count > 0 else { return nil }
    return AgentTranscriptEditReport(pruned: count,
      charactersBefore: AgentTranscriptEditor.characterCount(of: original),
      charactersAfter: AgentTranscriptEditor.characterCount(of: messages))
  }

  /// A tool specialist can look up older sources again. Keep the latest two
  /// tool batches intact, including all sibling results of a parallel call.
  static func projectToolReads(
    _ messages: inout [AgentMessage], activeTaskID: String?, availableTools: Set<String>
  ) {
    var batches = 0
    for index in messages.indices.reversed() where messages[index].role == .assistant
      && !messages[index].toolCalls.isEmpty {
      batches += 1
      if batches == 2 {
        _ = replaceReadBodies(&messages, before: index, activeTaskID: activeTaskID, availableTools: availableTools)
        return
      }
    }
  }

  private static func replaceReadBodies(
    _ messages: inout [AgentMessage], before boundary: Int, activeTaskID: String?,
    availableTools: Set<String>? = nil
  ) -> Int {
    var calls: [String: ToolCall] = [:]
    for message in messages[..<boundary] where availableTools == nil || !message.isPinned {
      for call in message.toolCalls { calls[call.id] = call }
    }
    let protected = AgentPromptContext.protectedInstructionMessageIDs(
      in: messages, activeTaskID: activeTaskID)
    var count = 0
    for index in messages[..<boundary].indices where messages[index].role == .tool
      && !messages[index].isPinned && !protected.contains(messages[index].id) {
      var message = messages[index]
      message.content = message.content.map { part in
        guard case .toolResult(var result) = part,
          hasPrunableContent(result, call: calls[result.callID])
        else { return part }
        let reference = fileReadReference(calls[result.callID], availableTools: availableTools)
        if availableTools != nil && reference == nil { return part }
        let path = result.structuredContent?.objectValue?["path"]?.stringValue
        let sourceID = result.structuredContent?.objectValue?["source_id"]?.stringValue
        let offset = result.structuredContent?.objectValue?["offset"]?.intValue ?? 0
        result.content = result.content.map { inner in
          if case .text(let text) = inner, let reference, canPrune(text, to: reference) {
            return .text(reference)
          }
          if case .resource(let resource) = inner, let sourceID,
            let text = resource.text, text.count >= minimumCharacters {
            return .text(
              "[Web source body read earlier and removed from context; call web_fetch with source_id \(sourceID) and offset \(offset), or query it. If evicted, fetch \(resource.uri) again.]"
            )
          }
          guard case .file(let file) = inner, availableTools == nil || file.source == nil, let text = file.text,
            text.count >= minimumCharacters
          else { return inner }
          let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
          return .text(
            "[\(path ?? file.name): \(lines) lines, \(text.count) characters, read earlier and removed from the context; call files_read again if needed]"
          )
        }
        count += 1
        return .toolResult(result)
      }
      messages[index] = message
    }
    return count
  }

  private static func hasPrunableContent(_ result: ToolResult, call: ToolCall?) -> Bool {
    guard !result.isError else { return false }
    let reference = fileReadReference(call)
    return result.content.contains { part in
      if case .text(let text) = part, let reference { return canPrune(text, to: reference) }
      if case .file(let file) = part { return (file.text?.count ?? 0) >= minimumCharacters }
      if case .resource(let resource) = part,
        result.structuredContent?.objectValue?["tool"]?.stringValue == "web_fetch",
        result.structuredContent?.objectValue?["source_id"]?.stringValue != nil {
        return (resource.text?.count ?? 0) >= minimumCharacters
      }
      return false
    }
  }

  /// Range and function reads return plain text rather than FileContent. Use
  /// the linked call to identify them, never a guess based on the body or path.
  private static func fileReadReference(_ call: ToolCall?, availableTools: Set<String>? = nil) -> String? {
    guard let call else { return nil }
    var name = call.name
    var arguments = call.arguments
    if name == ToolProxy.callName, let envelope = arguments.objectValue {
      name = envelope["name"]?.stringValue ?? ""
      arguments = envelope["arguments"] ?? .null
    }
    guard availableTools?.contains(name) != false,
      ["files_read", "files_read_range", "files_get_function"].contains(name),
      arguments.objectValue?["path"]?.stringValue != nil
        || (name == "files_read" && arguments.objectValue?["reads"]?.arrayValue?.isEmpty == false)
    else { return nil }
    return "[Earlier file read removed from context; call \(name) with \(arguments.compactJSONString) to read it again.]"
  }

  private static func canPrune(_ text: String, to reference: String) -> Bool {
    text.count >= minimumCharacters && text.count > reference.count
      && !text.hasPrefix("[Earlier file read removed from context;")
  }
}
