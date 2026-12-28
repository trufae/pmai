import Foundation

/// An edit an agent asked for on its own conversation. The runtime applies it
/// before the agent's next model turn, so a run can drop what no longer
/// matters — a wrong instruction, a long tool result, an aside — and go on
/// with a smaller context instead of dragging it to the end.
public enum AgentTranscriptEdit: Equatable, Sendable {
  case remove(messageIDs: [String])
  case rewrite(messageID: String, text: String)
  /// Replaces the messages with one summary at the place of the first.
  case compact(messageIDs: [String], summary: String)
  /// `compact` with the summary still to be written: the runtime asks the
  /// model for it with the compaction prompt, guided by `focus` when there is
  /// one, and applies the result as a `compact`. `AgentTranscriptEditor.apply`
  /// has no model and leaves it alone.
  case summarize(messageIDs: [String], focus: String)
}

/// What applying edits did, for hosts to show and tools to report.
public struct AgentTranscriptEditReport: Equatable, Sendable {
  public var removed: Int
  public var rewritten: Int
  public var pruned: Int
  public var trimmedToolResults: Int
  public var compacted: Int
  public var charactersBefore: Int
  public var charactersAfter: Int

  public init(
    removed: Int = 0,
    rewritten: Int = 0,
    pruned: Int = 0,
    trimmedToolResults: Int = 0,
    compacted: Int = 0,
    charactersBefore: Int = 0,
    charactersAfter: Int = 0
  ) {
    self.removed = removed
    self.rewritten = rewritten
    self.pruned = pruned
    self.trimmedToolResults = trimmedToolResults
    self.compacted = compacted
    self.charactersBefore = charactersBefore
    self.charactersAfter = charactersAfter
  }

  public var isEmpty: Bool {
    removed == 0 && rewritten == 0 && pruned == 0 && trimmedToolResults == 0 && compacted == 0
  }

  /// `removed 3 messages, compacted 4 into a summary (12.3k → 2.1k chars)`
  public var summary: String {
    var parts: [String] = []
    if removed > 0 { parts.append("removed \(removed) message\(removed == 1 ? "" : "s")") }
    if rewritten > 0 { parts.append("rewrote \(rewritten) message\(rewritten == 1 ? "" : "s")") }
    if pruned > 0 { parts.append("pruned \(pruned) old read result\(pruned == 1 ? "" : "s")") }
    if trimmedToolResults > 0 {
      parts.append("pruned \(trimmedToolResults) old tool output\(trimmedToolResults == 1 ? "" : "s")")
    }
    if compacted > 0 {
      parts.append("compacted \(compacted) message\(compacted == 1 ? "" : "s") into a summary")
    }
    guard !parts.isEmpty else { return "nothing changed" }
    let before = AgentProcessInfo.compactCount(charactersBefore)
    let after = AgentProcessInfo.compactCount(charactersAfter)
    return parts.joined(separator: ", ") + " (\(before) → \(after) chars)"
  }
}

/// Applies context edits to a transcript. Removing either side of a tool
/// exchange removes the other side too, so what is left can still be sent to
/// a provider.
public enum AgentTranscriptEditor {
  /// Apply model-context edits while retaining every original message.
  public static func applyToContext(
    _ edits: [AgentTranscriptEdit], to history: [AgentMessage], activeTaskID: String? = nil
  ) -> (messages: [AgentMessage], report: AgentTranscriptEditReport) {
    var history = history
    var report = AgentTranscriptEditReport(
      charactersBefore: characterCount(of: AgentConversationContext.messages(from: history)))
    for edit in edits {
      let applied = apply([edit], to: AgentConversationContext.messages(from: history), activeTaskID: activeTaskID)
      history = AgentConversationContext.replacing(history, with: applied.messages)
      report.removed += applied.report.removed
      report.rewritten += applied.report.rewritten
      report.compacted += applied.report.compacted
    }
    report.charactersAfter = characterCount(of: AgentConversationContext.messages(from: history))
    return (history, report)
  }

  /// A reply from a run started before a chat edit belongs only while the
  /// user message that started it is still in the chat. Clearing or compacting
  /// the chat during a run must not append an orphan assistant reply afterward.
  public static func mergeCompletedRun(
    current: [AgentMessage], sent: [AgentMessage], result: [AgentMessage]
  ) -> [AgentMessage] {
    // Pins can change while a run is in flight; they are UI metadata, not a
    // transcript edit that should duplicate the run's original messages.
    let pins = Dictionary(current.map { ($0.id, $0.isPinned) }, uniquingKeysWith: { _, last in last })
    func restoringPins(_ messages: [AgentMessage]) -> [AgentMessage] {
      messages.map { message in
        var message = message
        if let pinned = pins[message.id] { message.isPinned = pinned }
        return message
      }
    }
    let sent = restoringPins(sent)
    let result = restoringPins(result)
    if let prompt = sent.last(where: { $0.role == .user }),
      !AgentConversationContext.messages(from: current).contains(where: { $0.id == prompt.id })
    {
      return current
    }
    func appendingNewEvidence() -> [AgentMessage] {
      let known = Set(sent.map(\.id)).union(current.map(\.id))
      return current + result.filter {
        !known.contains($0.id) && $0.context?.sourceMessageIDs == nil
      }.map { message in
        var original = message
        original.context = nil
        return original
      }
    }
    let resultIDs = Set(AgentConversationContext.messages(from: result).map(\.id))
    if current.contains(where: { $0.isPinned && !resultIDs.contains($0.id) }) {
      // A pin added after a run began may arrive too late for its compaction.
      // Keep the original, valid transcript and append only the new messages.
      return appendingNewEvidence()
    }
    guard current != sent else { return result }
    // Concurrent user edits win. Keep new evidence without replaying stale
    // context edits or duplicating originals from the completed run.
    return appendingNewEvidence()
  }

  public static func apply(
    _ edits: [AgentTranscriptEdit],
    to messages: [AgentMessage],
    activeTaskID: String? = nil
  ) -> (messages: [AgentMessage], report: AgentTranscriptEditReport) {
    var transcript = AgentTranscript(messages: messages)
    var report = AgentTranscriptEditReport(charactersBefore: characterCount(of: messages))
    for edit in edits {
      let protected = Set(transcript.messages.filter { $0.isPinned || AgentPromptContext.isInstruction($0) }.map(\.id))
        .union(AgentPromptContext.protectedInstructionMessageIDs(
          in: transcript.messages, activeTaskID: activeTaskID))
      func remove(_ id: String) -> Int {
        guard !protected.contains(id) else { return 0 }
        var candidate = transcript
        guard let removed = try? candidate.removeMessage(id: id),
          !removed.contains(where: { protected.contains($0.id) })
        else { return 0 }
        transcript = candidate
        return removed.count
      }
      switch edit {
      case .remove(let ids):
        for id in ids { report.removed += remove(id) }
      case .rewrite(let id, let text):
        guard !protected.contains(id) else { continue }
        if let index = transcript.index(ofMessageID: id),
          AgentPromptContext.isLegacySummary(transcript.messages[index])
        {
          var all = transcript.messages
          all[index].role = .user
          transcript.replaceAll(with: all)
        }
        if (try? transcript.editMessage(id: id, text: text)) != nil { report.rewritten += 1 }
      case .compact(let ids, let summary):
        let before = transcript.messages
        let editable = ids.filter { !protected.contains($0) }
        guard let first = editable.compactMap({ transcript.index(ofMessageID: $0) }).min() else { continue }
        var dropped = 0
        for id in editable { dropped += remove(id) }
        guard dropped > 0 else { continue }
        report.compacted += dropped
        var all = transcript.messages
        // A summary has a user role for chat-template compatibility. Keep it
        // before the retained request so it cannot become the "latest user"
        // on the next compaction or hide the task behind synthesized context.
        let insertion = min(first, all.lastIndex(where: { $0.role == .user }) ?? all.count)
        var replacement = summaryMessage(summary)
        let retained = Set(all.map(\.id))
        replacement.context = AgentMessageContext(
          sourceMessageIDs: before.filter { !retained.contains($0.id) }.map(\.id))
        let loads = AgentPromptContext.loadIDs(in: all)
        if !loads.isEmpty { replacement.context?.packedLoadIDs = loads }
        all.insert(replacement, at: insertion)
        transcript.replaceAll(with: all)
      case .summarize:
        continue
      }
    }
    report.charactersAfter = characterCount(of: transcript.messages)
    return (transcript.messages, report)
  }

  /// Manual chat compaction follows the same rules as runtime compaction:
  /// preserve real instruction messages and the exact task/active skill state,
  /// and store the summary as conversation evidence, never a system instruction.
  public static func compactingConversation(
    _ messages: [AgentMessage], summary: String
  ) -> [AgentMessage] {
    let working = AgentConversationContext.messages(from: messages)
    let latestTask = working.last(where: { $0.role == .user })?.id
    let protected = AgentPromptContext.protectedInstructionMessageIDs(in: working)
    let ids = working.filter {
      !AgentPromptContext.isInstruction($0) && $0.id != latestTask && !protected.contains($0.id)
    }.map(\.id)
    return applyToContext([.compact(messageIDs: ids, summary: summary)], to: messages).messages
  }

  /// A transcript cut off inside a tool exchange — by Ctrl+C, a crash, a
  /// dropped connection — ends with calls nobody answered, which providers
  /// reject. This answers each with an error that says so, so the transcript
  /// can be run again and the model knows those steps did not happen.
  public static func answeringUnansweredToolCalls(
    in messages: [AgentMessage],
    reason: String
  ) -> [AgentMessage] {
    for index in messages.indices.reversed() where messages[index].role == .assistant {
      let calls = messages[index].toolCalls
      guard !calls.isEmpty else { continue }
      // Call IDs can repeat, so only this batch's results count.
      var answered = Set<String>()
      for message in messages[(index + 1)...] {
        guard message.role == .tool else { break }
        for result in message.toolResults { answered.insert(result.callID) }
      }
      let pending = calls.filter { !answered.contains($0.id) }
      guard !pending.isEmpty else { continue }
      let results = pending.map {
        ContentPart.toolResult(
          ToolResult(callID: $0.id, text: "Error: not executed; \(reason).", isError: true))
      }
      var repaired = messages
      repaired.insert(AgentMessage(role: .tool, content: results), at: index + 1)
      return repaired
    }
    return messages
  }

  /// A summary reads as something the conversation already covered, in the
  /// user's voice so every provider accepts it wherever it lands.
  static func summaryMessage(_ summary: String) -> AgentMessage {
    .user(
      "Summary of earlier parts of this conversation, written by the assistant to save context:\n\n"
        + summary.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  public static func characterCount(of messages: [AgentMessage]) -> Int {
    messages.reduce(0) { $0 + characterCount(of: $1) }
  }

  public static func characterCount(of message: AgentMessage) -> Int {
    message.content.reduce(0) { total, part in
      switch part {
      case .text(let text), .reasoning(let text): total + text.count
      case .toolCall(let call): total + call.name.count + call.arguments.compactJSONString.count
      case .toolResult(let result):
        total + result.text.count + (result.structuredContent?.compactJSONString.count ?? 0)
      case .file(let file): total + (file.text?.count ?? 0)
      case .resource(let resource): total + (resource.text?.count ?? 0)
      case .image, .audio: total + 64
      }
    }
  }
}

/// Tools an agent uses on its own context: see what is in it, drop messages,
/// rewrite one, or fold a stretch into a summary it writes itself or leaves
/// to the runtime. Each call reads the running process's transcript from the
/// supervisor and queues an edit the runtime applies before the next model
/// turn, so the following turn already runs on the smaller conversation.
///
/// The system prompt, the latest user prompt, and the turn in progress are
/// kept out of reach; a task that should start with no history at all belongs
/// in a child agent.
public enum MaiContextTools {
  public static let listName = "context_list"
  public static let recallName = "context_recall"
  public static let removeName = "context_remove"
  public static let rewriteName = "context_rewrite"
  public static let compactName = "context_compact"
  public static let groupID = "context"

  public static let toolNames = [listName, recallName, removeName, rewriteName, compactName]

  /// What `/tools` shows for the family: what it is for and how the
  /// tools work together.
  public static let group = ToolGroupDefinition(
    id: groupID,
    sourceID: "runtime",
    displayName: "Context",
    description:
      "Let the agent manage its own conversation instead of carrying every detour to the end. "
      + "context_list numbers the messages with their roles, sizes, and a preview; context_remove drops "
      + "messages by number, range, \"last N\", or \"all\" (a tool call and its result always go together); "
      + "context_recall searches retained conversation evidence or reads an exact page by message ID; "
      + "context_rewrite replaces one message's text, for example a long tool result cut to what matters; "
      + "context_compact folds a stretch into a summary the agent writes or, when it gives none, one the "
      + "runtime generates with the compaction prompt. Edits are queued and applied before the next model "
      + "turn. The system prompt, the latest user prompt, and the turn in progress are never touched.",
    toolNames: Set(toolNames))

  private static let previewLength = 90

  private static func messagesParameter(required: Bool, suffix: String = "") -> ToolParameterDef {
    ToolParameterDef(
      name: "messages", type: "string",
      description:
        "Which messages, as numbered by context_list: one (\"4\"), several (\"3, 5\"), a range (\"3-7\"), \"last N\" for the N most recent, or \"all\" for everything that can go. The system prompt, the latest user prompt, and the turn in progress are always kept."
        + suffix,
      required: required)
  }

  static let recallDefinition = ToolDefinition(
    name: recallName,
    description: "Search the current chat's retained user, assistant and tool evidence, or read a page by message ID. Use this to recover details omitted from the working context.",
    parameters: [
      ToolParameterDef(name: "query", type: "string", description: "Literal search text, case-insensitive. Returns up to five recent matches with message IDs and offsets.", required: false),
      ToolParameterDef(name: "id", type: "string", description: "Exact message ID from search results or earlier context excerpts.", required: false),
      ToolParameterDef(name: "offset", type: "integer", description: "Start at this character offset within the message evidence. Default: 0.", required: false),
      ToolParameterDef(name: "limit", type: "integer", description: "Characters to read by ID, up to 2000. Default: 1000.", required: false),
    ],
    annotations: ToolAnnotations(
      readOnly: true, idempotent: true, openWorld: false, approval: .automatic))

  static let indexedRecallDefinition: ToolDefinition = {
    var definition = recallDefinition
    definition.description += " Batch identifiers in queries to search the four most recent sources at once. Set source_id or a saved tool message id to search one. Follow references to definitions. Stop when you have the evidence."
    var schema = definition.inputSchema.objectValue ?? [:]
    var properties = schema["properties"]?.objectValue ?? [:]
    properties["source_id"] = .object([
      "type": .string("string"), "description": .string("In-memory source from a tool. Omit queries to page by character offset."),
    ])
    properties["queries"] = .object([
      "type": .string("array"), "items": .object(["type": .string("string")]),
      "minItems": .integer(1), "maxItems": .integer(8),
      "description": .string("Search up to eight identifiers or phrases together. Exact lines across recent sources, with ranked fallback for one specified source."),
    ])
    schema["properties"] = .object(properties)
    definition.inputSchema = .object(schema)
    return definition
  }()

  public static let definitions: [ToolDefinition] = [
    ToolDefinition(
      name: listName,
      description:
        "Show what this conversation holds: every message numbered, with its role, size, and a one-line preview, and the total size. Use it to decide what context_remove, context_rewrite, or context_compact should act on; their message numbers come from here.",
      parameters: [],
      annotations: ToolAnnotations(
        readOnly: true, idempotent: true, openWorld: false, approval: .automatic)),
    recallDefinition,
    ToolDefinition(
      name: removeName,
      description:
        "Drop messages from this conversation before your next turn: an aside that no longer matters, a superseded instruction, tool output you have already used. Removing a tool call removes its result and the other way round. \"last N\" drops the most recent exchanges; \"all\" keeps only the system prompt and the latest user prompt.",
      parameters: [messagesParameter(required: true)],
      annotations: ToolAnnotations(
        readOnly: false, destructive: true, idempotent: false, openWorld: false,
        approval: .confirm)),
    ToolDefinition(
      name: rewriteName,
      description:
        "Replace the text of one message before your next turn, keeping any tool calls it carries: correct a wrong instruction, or cut a long tool result down to the lines that still matter.",
      parameters: [
        ToolParameterDef(
          name: "message", type: "integer", description: "Message number from context_list.",
          required: true),
        ToolParameterDef(
          name: "text", type: "string", description: "The new text of the message.",
          required: true),
      ],
      annotations: ToolAnnotations(
        readOnly: false, destructive: true, idempotent: false, openWorld: false,
        approval: .confirm)),
    ToolDefinition(
      name: compactName,
      description:
        "Replace a stretch of messages with one summary before your next turn, keeping the facts, decisions, paths, and results still needed. Write the summary yourself, or omit it and the runtime generates one with the compaction prompt. Use it when the context has grown with details that no longer help; a task that needs no history at all belongs in a child agent (subagent_start).",
      parameters: [
        messagesParameter(required: false, suffix: " Default: \"all\"."),
        ToolParameterDef(
          name: "summary", type: "string",
          description:
            "What the messages established, in a few lines. Omit it to have the runtime summarize them with the model.",
          required: false),
        ToolParameterDef(
          name: "focus", type: "string",
          description:
            "Without summary: what the generated summary must keep, for example the decisions taken and the failing test names.",
          required: false),
      ],
      annotations: ToolAnnotations(
        readOnly: false, destructive: true, idempotent: false, openWorld: false,
        approval: .confirm)),
  ]

  /// The tools bound to a supervisor, ready to register with a runtime.
  public static func makeTools(supervisor: AgentSupervisor) -> [any AgentTool] {
    definitions.map { definition in
      ClosureTool(definition: definition) { arguments, context in
        guard let pid = context.run.pid else {
          return ToolOutput(
            text: "Error: this run has no process table, so its context cannot be edited.",
            isError: true)
        }
        if definition.name == recallName, let scope = IndexedSourceScope.current,
          let fields = arguments.objectValue, fields["source_id"] != nil || fields["queries"] != nil {
          return try await scope.recall(fields, in: supervisor.transcript(pid))
        }
        return await execute(
          name: definition.name,
          arguments: arguments.objectValue ?? [:],
          pid: pid,
          supervisor: supervisor)
      }
    }
  }

  public static func execute(
    name: String,
    arguments: [String: JSONValue],
    pid: AgentPID,
    supervisor: AgentSupervisor
  ) async -> ToolOutput {
    let transcript = await supervisor.transcript(pid)
    if name == recallName { return recall(arguments, in: transcript) }
    let activeTaskID = await supervisor.activeTaskStartID(pid)
    let view = ContextView(messages: transcript, activeTaskID: activeTaskID)
    switch name {
    case listName:
      return ToolOutput(text: view.listing)
    case removeName:
      guard let selector = arguments["messages"]?.coercedStringValue,
        !selector.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else {
        return error("messages is required.")
      }
      let selection: [Int]
      do {
        selection = try view.select(selector)
      } catch {
        return self.error(error.localizedDescription)
      }
      let edit = AgentTranscriptEdit.remove(messageIDs: view.ids(selection))
      let preview = AgentTranscriptEditor.apply([edit], to: view.messages, activeTaskID: activeTaskID).report
      await supervisor.post(edit: edit, to: pid)
      return ToolOutput(
        text:
          "Before your next turn: \(preview.summary). Tool calls and their results go together, so linked messages are included."
      )
    case rewriteName:
      guard let number = arguments["message"]?.intValue else {
        return error("message is required.")
      }
      guard let text = arguments["text"]?.stringValue, !text.isEmpty else {
        return error("text is required.")
      }
      let selection: [Int]
      do {
        selection = try view.select(String(number))
      } catch {
        return self.error(error.localizedDescription)
      }
      guard let index = selection.first else { return error("No such message.") }
      await supervisor.post(edit: .rewrite(messageID: view.messages[index].id, text: text), to: pid)
      return ToolOutput(text: "Before your next turn: message #\(number) is rewritten (\(text.count) chars).")
    case compactName:
      let selector =
        arguments["messages"]?.coercedStringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        ?? ""
      let summary =
        arguments["summary"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let focus = arguments["focus"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let selection: [Int]
      do {
        selection = try view.select(selector.isEmpty ? "all" : selector)
      } catch {
        return self.error(error.localizedDescription)
      }
      let ids = view.ids(selection)
      guard !summary.isEmpty else {
        let size = AgentProcessInfo.compactCount(
          AgentTranscriptEditor.characterCount(of: selection.map { view.messages[$0] }))
        await supervisor.post(edit: .summarize(messageIDs: ids, focus: focus), to: pid)
        return ToolOutput(
          text:
            "Before your next turn: \(selection.count) message\(selection.count == 1 ? "" : "s") (\(size) chars) are summarized by the model and replaced with the summary\(focus.isEmpty ? "" : ", keeping: \(focus)")."
        )
      }
      let edit = AgentTranscriptEdit.compact(messageIDs: ids, summary: summary)
      let preview = AgentTranscriptEditor.apply([edit], to: view.messages, activeTaskID: activeTaskID).report
      await supervisor.post(edit: edit, to: pid)
      return ToolOutput(text: "Before your next turn: \(preview.summary).")
    default:
      return error("unknown context tool '\(name)'.")
    }
  }

  private static func recall(_ arguments: [String: JSONValue], in transcript: [AgentMessage]) -> ToolOutput {
    // Include automatic projections and archived tool loops while respecting
    // manual exclusions and context reset.
    let history = AgentConversationContext.messages(from: transcript, includingArchivedEvidence: true)
    let recallCalls = recallCallIDs(in: history)
    let evidence = history.lazy.compactMap { original -> AgentMessage? in
      guard !AgentPromptContext.isInstruction(original) else { return nil }
      var message = original
      message.content.removeAll { part in
        switch part {
        case .toolCall(let call): recallCalls.contains(call.id)
        case .toolResult(let result): recallCalls.contains(result.callID)
        default: false
        }
      }
      return message.content.isEmpty ? nil : message
    }
    if let id = arguments["id"]?.stringValue, !id.isEmpty {
      guard let message = evidence.first(where: { $0.id == id }) else {
        return error("No retained conversation evidence with message ID '\(id)'.")
      }
      let text = AgentSmartContextPrompt.evidenceText(message)
      let offset = max(0, arguments["offset"]?.intValue ?? 0)
      let limit = min(2_000, max(1, arguments["limit"]?.intValue ?? 1_000))
      let start = text.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex)
      guard let start else { return error("Offset is past the end of the message.") }
      let end = text.index(start, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
      let next = end < text.endIndex ? "\nNext offset: \(offset + limit)." : "\nEnd of message."
      return ToolOutput(text: "\(message.role.rawValue) [\(id)] at offset \(offset):\n"
        + text[start..<end] + next)
    }
    guard let query = arguments["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
      !query.isEmpty
    else { return error("Supply an exact message ID or literal search text.") }
    var matches: [String] = []
    for message in evidence.reversed() {
      let text = AgentSmartContextPrompt.evidenceText(message)
      guard let match = text.range(of: query, options: [.caseInsensitive, .literal]) else { continue }
      let start = text.index(match.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
      let excerpt = text[start...].prefix(200)
      let offset = text.distance(from: text.startIndex, to: start)
      matches.append("\(message.role.rawValue) [\(message.id)] at offset \(offset): \(excerpt)")
      if matches.count == 5 { break }
    }
    return ToolOutput(text: matches.isEmpty ? "No retained conversation evidence matched." : matches.joined(separator: "\n\n"))
  }

  static func recallCallIDs(in messages: [AgentMessage]) -> Set<String> {
    Set(messages.lazy.flatMap(\.toolCalls).filter {
      $0.name == recallName || ($0.name == ToolProxy.callName
        && $0.arguments.objectValue?["name"]?.stringValue == recallName)
    }.map(\.id))
  }

  private static func error(_ message: String) -> ToolOutput {
    ToolOutput(text: "Error: \(message)", isError: true)
  }

  /// The transcript as the tools number it (from 1), with what may not be
  /// touched: the system prompt at the top, the latest user prompt, and the
  /// turn being produced.
  struct ContextView {
    let messages: [AgentMessage]
    /// Why an index is out of reach, for the ones that are.
    let protected: [Int: String]
    let currentTurnStart: Int?

    init(messages: [AgentMessage], activeTaskID: String? = nil) {
      let messages = AgentConversationContext.messages(from: messages)
      self.messages = messages
      var protected: [Int: String] = [:]
      for (index, message) in messages.enumerated() where AgentPromptContext.isInstruction(message) {
        protected[index] = message.role == .system ? "system prompt" : "developer instructions"
      }
      let skillInstructions = AgentPromptContext.protectedInstructionMessageIDs(
        in: messages, activeTaskID: activeTaskID)
      for (index, message) in messages.enumerated() where skillInstructions.contains(message.id) {
        protected[index] = "active instructions and exchange"
      }
      let currentTurn = messages.lastIndex { $0.role == .assistant }
      if let currentTurn {
        for index in currentTurn..<messages.count where protected[index] == nil {
          protected[index] = "turn in progress"
        }
      }
      if let latestUser = messages.lastIndex(where: { $0.role == .user }),
        protected[latestUser] == nil
      {
        protected[latestUser] = "latest user prompt"
      }
      self.protected = protected
      currentTurnStart = currentTurn
    }

    /// The indexes an edit may act on, in order.
    var editable: [Int] { messages.indices.filter { protected[$0] == nil } }

    func ids(_ indexes: [Int]) -> [String] {
      indexes.map { messages[$0].id }
    }

    /// Zero-based indexes for a selector, refusing protected messages.
    func select(_ selector: String) throws -> [Int] {
      let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if trimmed == "all" {
        let all = editable
        guard !all.isEmpty else { throw ContextSelectionError.nothingEditable }
        return all
      }
      if trimmed.hasPrefix("last") {
        let digits = trimmed.dropFirst(4).trimmingCharacters(in: CharacterSet(charactersIn: " :-"))
        guard let count = digits.isEmpty ? 1 : Int(digits), count >= 1 else {
          throw ContextSelectionError.invalidSelector(trimmed)
        }
        let all = editable
        guard !all.isEmpty else { throw ContextSelectionError.nothingEditable }
        return Array(all.suffix(count))
      }
      var indexes: [Int] = []
      for piece in trimmed.split(separator: ",") {
        let part = piece.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "#", with: "")
        let bounds = part.split(separator: "-", maxSplits: 1).map {
          $0.trimmingCharacters(in: .whitespaces)
        }
        guard let lower = Int(bounds.first ?? ""), let upper = Int(bounds.last ?? ""), lower >= 1,
          upper >= lower
        else { throw ContextSelectionError.invalidSelector(part) }
        for number in lower...upper {
          let index = number - 1
          guard messages.indices.contains(index) else {
            throw ContextSelectionError.outOfRange(number, messages.count)
          }
          if let label = protected[index] {
            throw ContextSelectionError.protected(number, label)
          }
          if !indexes.contains(index) { indexes.append(index) }
        }
      }
      guard !indexes.isEmpty else { throw ContextSelectionError.invalidSelector(trimmed) }
      return indexes.sorted()
    }

    var listing: String {
      let total = AgentTranscriptEditor.characterCount(of: messages)
      var lines = [
        "Context: \(messages.count) message\(messages.count == 1 ? "" : "s"), ~\(AgentProcessInfo.compactCount(total)) chars (~\(AgentProcessInfo.compactCount(total / 4)) tokens)"
      ]
      for (index, message) in messages.enumerated() {
        let size = AgentProcessInfo.compactCount(AgentTranscriptEditor.characterCount(of: message))
        let note = protected[index].map { "  [\($0), kept]" } ?? ""
        lines.append("#\(index + 1) \(message.role.rawValue) \(size) chars: \(Self.preview(message))\(note)")
      }
      let count = editable.count
      lines.append(
        "Numbers are what context_remove, context_rewrite, and context_compact take; \"last N\" and \"all\" choose among the \(count) editable message\(count == 1 ? "" : "s"). Edits apply before your next turn."
      )
      return lines.joined(separator: "\n")
    }

    private static func preview(_ message: AgentMessage) -> String {
      var pieces: [String] = []
      for part in message.content {
        switch part {
        case .text(let text): pieces.append(text)
        case .reasoning: pieces.append("(reasoning)")
        case .toolCall(let call): pieces.append("→ \(call.name) \(call.arguments.compactJSONString)")
        case .toolResult(let result): pieces.append("← \(result.isError ? "error" : "result"): \(result.text)")
        case .image(let image): pieces.append("(image \(image.name ?? image.mimeType))")
        case .file(let file): pieces.append("(file \(file.name))")
        case .audio: pieces.append("(audio)")
        case .resource(let resource): pieces.append("(resource \(resource.uri))")
        }
      }
      return AgentProcessInfo.oneLine(pieces.joined(separator: " "), limit: previewLength)
    }
  }

  enum ContextSelectionError: LocalizedError {
    case invalidSelector(String)
    case outOfRange(Int, Int)
    case protected(Int, String)
    case nothingEditable

    var errorDescription: String? {
      switch self {
      case .invalidSelector(let text):
        "'\(text)' is not a message number, list, range, \"last N\", or \"all\"; context_list shows the numbers."
      case .outOfRange(let number, let count):
        "there is no message #\(number); the conversation has \(count)."
      case .protected(let number, let label):
        "message #\(number) cannot be changed: it is the \(label)."
      case .nothingEditable:
        "nothing can be changed: only the system prompt, the latest user prompt, and the turn in progress are left."
      }
    }
  }
}
