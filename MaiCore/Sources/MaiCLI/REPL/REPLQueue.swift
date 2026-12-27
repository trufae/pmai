import Foundation
import MaiCore

/// Who a typed message is for.
enum REPLMessageTarget: Equatable {
  /// The chat's own agent.
  case main
  /// A running agent process, by pid.
  case agent(AgentPID)
}

enum REPLMessageAddress {
  case target(REPLMessageTarget)
  case active
}

struct REPLMessageError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

extension MaiCLI {
  typealias QueuePicker = (String, [(value: AgentQueuedMessage, label: String)]) async
    -> (entry: AgentQueuedMessage, action: TerminalListPicker.Action)?

  static func isQueuePush(_ input: String) -> Bool {
    let fields = input.split(maxSplits: 2, whereSeparator: \.isWhitespace)
    return fields.count == 3 && fields[0] == "/queue"
      && ["push", "add"].contains(fields[1].lowercased())
  }

  /// Leading addresses accept `@3,4`, `@3 @4`, `@*`, `@@`, and bare `@`;
  /// bare `@` is treated as broadcast. Other @words stay in the body.
  static func addressedMessage(_ text: String) throws -> (
    targets: [REPLMessageAddress], body: String
  )? {
    var body = text[...]
    var targets: [REPLMessageAddress] = []
    while body.hasPrefix("@") {
      let parts = body.split(maxSplits: 1, whereSeparator: \.isWhitespace)
      let rawAddress = parts[0]
      // @@... or bare @ means broadcast
      if rawAddress == "@@" || rawAddress == "@" {
        targets.append(.active)
        body = parts.count > 1 ? parts[1] : ""
        continue
      }
      let addresses = rawAddress.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
      let parsed: [REPLMessageAddress] = addresses.compactMap { address in
        var value = address.lowercased()
        if value.hasPrefix("@") { value.removeFirst() }
        if value == "*" { return .active }
        if ["main", "0", "chat"].contains(value) { return .target(.main) }
        if value.hasPrefix("agent") { value = String(value.dropFirst(5)) }
        return AgentPID(text: value).map { .target(.agent($0)) }
      }
      guard parsed.count == addresses.count else {
        if addresses.count > 1 {
          throw REPLMessageError(
            message: "Invalid recipients: \(parts[0]). Use @2,3 TEXT or @2 @3 TEXT.")
        }
        break
      }
      targets.append(contentsOf: parsed)
      body = parts.count > 1 ? parts[1] : ""
    }
    guard !targets.isEmpty else { return nil }
    let message = body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !message.isEmpty else {
      throw REPLMessageError(
        message: "A message is required after the recipients. Use @2,3 TEXT or @2 @3 TEXT.")
    }
    return (targets, message)
  }

  /// Validate the whole list and collapse aliases for the same pid before sending anything.
  static func messageRecipients(
    _ targets: [REPLMessageAddress], main: AgentPID, supervisor: AgentSupervisor,
    allowFinished: Bool = false
  ) async throws -> [AgentProcessInfo] {
    let snapshot = await supervisor.processes()
    let processes = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.pid, $0) })
    let pids = targets.flatMap { address -> [AgentPID] in
      switch address {
      case .target(let target): return [target.pid(main: main)]
      case .active:
        // Idle chats have a starting PID before their first run.
        return snapshot.filter {
          $0.externalSessionID == nil && !$0.state.isTerminal && ($0.depth > 0 || $0.state != .starting)
        }.map(\.pid)
      }
    }
    guard !pids.isEmpty else {
      throw REPLMessageError(message: "No active agents. /jobs tree lists the processes.")
    }
    var seen: Set<AgentPID> = []
    return try pids.compactMap { pid in
      guard seen.insert(pid).inserted else { return nil }
      guard let info = processes[pid] else {
        throw REPLMessageError(
          message: "No agent #\(pid.rawValue). /jobs tree lists the running ones.")
      }
      guard info.externalSessionID == nil else {
        throw REPLMessageError(message: "ACP subagent #\(pid.rawValue) does not support direct messages; its parent assigns work.")
      }
      guard allowFinished || info.depth == 0 || !info.state.isTerminal else {
        throw REPLMessageError(
          message:
            "agent#\(pid.rawValue) (\(info.agentID)) has finished; /jobs log \(pid.rawValue) shows what it did."
        )
      }
      return info
    }
  }

  /// A pid typed after a command: `3`, `#3`, `agent#3`, or `main`.
  static func focusTarget(_ text: String) -> REPLMessageTarget? {
    var value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if ["main", "chat", "0", "off", "none"].contains(value) { return .main }
    if value.hasPrefix("@") { value = String(value.dropFirst()) }
    if value.hasPrefix("agent") { value = String(value.dropFirst(5)) }
    guard let pid = AgentPID(text: value) else { return nil }
    return .agent(pid)
  }

  static func handleQueueCommand(
    _ argument: String,
    defaultAddress: REPLMessageAddress,
    main: AgentPID,
    focusedPID: AgentPID,
    addressedPID: AgentPID?,
    heldMessages: (AgentPID) -> Set<UUID>,
    supervisor: AgentSupervisor,
    terminal: TerminalWriter,
    forceQueue: (AgentPID) async -> Void,
    pickMessage: QueuePicker?,
    editText: (String) async -> String?
  ) async {
    let fields = argument.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
    let action = fields.first?.lowercased() ?? ""
    let rest = fields.count > 1 ? fields[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""

    func edit(_ entry: AgentQueuedMessage) async {
      let original = entry.editableText
      guard let text = await editText(original), text != original else { return }
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        await terminal.line("The edit is empty. Use /queue del to remove a message.")
        return
      }
      guard let edited = await supervisor.editQueuedMessage(entry, text: text) else {
        await terminal.line("The selected message has already been delivered or changed.")
        return
      }
      await terminal.updateQueuedMessage(edited.message)
      await terminal.line("Edited queued message for agent#\(edited.pid.rawValue).")
    }

    func drop(_ entry: AgentQueuedMessage) async {
      guard await supervisor.discardQueuedMessage(id: entry.id) != nil else {
        await terminal.line("The selected message is no longer queued.")
        return
      }
      await terminal.line("Dropped 1 queued message from agent#\(entry.pid.rawValue).")
    }

    if action.isEmpty, let pickMessage {
      while true {
        let queued = if let addressedPID { await supervisor.queuedMessages(for: addressedPID) }
          else { await supervisor.queuedMessages() }
        guard !queued.isEmpty else {
          await terminal.line("Nothing is queued.")
          return
        }
        let items = await queuePickerItems(queued, supervisor: supervisor)
        guard let selected = await pickMessage("Queued messages (\(queued.count))", items) else { return }
        if selected.action == .delete {
          await drop(selected.entry)
        } else {
          await edit(selected.entry)
        }
      }
    }

    switch action {
    case "", "list", "ls":
      let queued = await supervisor.queuedMessages()
      guard !queued.isEmpty else {
        await terminal.line(
          "Nothing is queued. A message typed while a turn runs waits here until the agent's next model turn."
        )
        return
      }
      await terminal.line("Queued messages (\(queued.count)), oldest first:")
      for (index, entry) in queued.enumerated() {
        let info = await supervisor.info(entry.pid)
        let name = info.map { $0.depth == 0 ? "main" : $0.agentID } ?? "?"
        let state = info.map { $0.state.isTerminal ? " (\($0.state.shortLabel))" : "" } ?? ""
        let text = AgentProcessInfo.oneLine(entry.message.text, limit: 100)
        await terminal.line("  \(index + 1). agent#\(entry.pid.rawValue) \(name)\(state)  \(text)")
      }
      await terminal.line(
        "Each is delivered at its agent's next model turn. /longhelp queue lists editing and deletion commands."
      )

    case "push", "add":
      guard !rest.isEmpty else {
        await terminal.line("Usage: /queue push [@PID[,PID...]|@*] TEXT")
        return
      }
      do {
        let (targets, body) = try addressedMessage(rest) ?? ([defaultAddress], rest)
        let recipients = try await messageRecipients(targets, main: main, supervisor: supervisor)
        for info in recipients {
          let recipient = describe(info.pid, main: main, info: info)
          await terminal.queueUserMessage(
            body, to: info.pid, supervisor: supervisor, label: "queued for \(recipient)")
          let count = await supervisor.queuedMessages(for: info.pid).count
          await terminal.line(
            "Queued for \(recipient) (\(count) waiting). It goes out at the agent's next model turn; /continue submits the chat queue; a new message asks what to do."
          )
        }
      } catch {
        await terminal.line(error.localizedDescription)
      }

    case "pop":
      let pid = rest.isEmpty ? nil : focusTarget(rest).map { $0.pid(main: main) }
      if !rest.isEmpty, pid == nil {
        await terminal.line("Usage: /queue pop [PID]")
        return
      }
      guard let dropped = await supervisor.discardLastQueuedMessage(for: pid) else {
        await terminal.line(pid.map { "Nothing is queued for agent#\($0.rawValue)." } ?? "Nothing is queued.")
        return
      }
      await terminal.line(
        "Dropped from agent#\(dropped.pid.rawValue): \(AgentProcessInfo.oneLine(dropped.message.text, limit: 100))"
      )

    case "edit":
      let queued = if let addressedPID { await supervisor.queuedMessages(for: addressedPID) }
        else { await supervisor.queuedMessages() }
      guard let latest = queued.last(where: \.isUserInput) else {
        await terminal.line("No queued user messages to edit.")
        return
      }
      let entry: AgentQueuedMessage
      if rest.isEmpty, let pickMessage {
        let items = await queuePickerItems(queued, supervisor: supervisor).filter { $0.value.isUserInput }
        guard let selected = await pickMessage("Select a queued message to edit", items) else { return }
        entry = selected.entry
      } else if rest.isEmpty || rest.lowercased() == "last" {
        entry = latest
      } else if let index = chatIndex(rest, count: queued.count), queued[index].isUserInput {
        entry = queued[index]
      } else {
        await terminal.line("Choose a queued user message by its /queue index, or use /queue edit last.")
        return
      }
      await edit(entry)

    case "force", "del", "delete", "rm", "clear", "squash":
      let pid = rest.isEmpty ? (action == "squash" || action == "force" ? focusedPID : nil)
        : focusTarget(rest).map { $0.pid(main: main) }
      if !rest.isEmpty, pid == nil {
        await terminal.line("Usage: /queue \(action) [PID]")
        return
      }
      if action == "force", let pid {
        await forceQueue(pid)
        return
      }
      if action == "squash", let pid {
        do {
          guard let result = try await supervisor.squashQueuedMessages(for: pid, held: heldMessages(pid)) else {
            await terminal.line("Need at least two queued user messages for agent#\(pid.rawValue).")
            return
          }
          await terminal.updateQueuedMessage(result.entry.message)
          await terminal.line("Squashed \(result.count) queued messages for agent#\(pid.rawValue).")
        } catch {
          await terminal.line(error.localizedDescription)
        }
        return
      }
      if action != "clear", let pickMessage {
        let queued = if let pid { await supervisor.queuedMessages(for: pid) }
          else { await supervisor.queuedMessages() }
        guard !queued.isEmpty else {
          await terminal.line(pid.map { "Nothing is queued for agent#\($0.rawValue)." } ?? "Nothing is queued.")
          return
        }
        let items = await queuePickerItems(queued, supervisor: supervisor)
        guard let selected = await pickMessage("Select a queued message to delete", items) else { return }
        if selected.action == .edit {
          await edit(selected.entry)
          return
        }
        await drop(selected.entry)
        return
      }
      let dropped = await supervisor.clearQueuedMessages(for: pid)
      guard !dropped.isEmpty else {
        await terminal.line(pid.map { "Nothing is queued for agent#\($0.rawValue)." } ?? "Nothing is queued.")
        return
      }
      await terminal.line("Dropped \(dropped.count) queued message\(dropped.count == 1 ? "" : "s").")

    default:
      await terminal.line(queueHelp)
    }
  }

  private static func queuePickerItems(_ queued: [AgentQueuedMessage], supervisor: AgentSupervisor) async
    -> [(value: AgentQueuedMessage, label: String)]
  {
    let processes = Dictionary(uniqueKeysWithValues: await supervisor.processes().map { ($0.pid, $0) })
    return queued.enumerated().reversed().map { index, entry in
      let name = processes[entry.pid].map { $0.depth == 0 ? "main" : $0.agentID } ?? "?"
      return (entry, "[\(index + 1)] agent#\(entry.pid.rawValue) \(name) · \(messagePreview(entry.message))")
    }
  }

  static func describe(_ pid: AgentPID, main: AgentPID, info: AgentProcessInfo?) -> String {
    guard pid != main, let info else { return "this chat (agent#\(pid.rawValue))" }
    return "agent#\(pid.rawValue) (\(info.agentID))"
  }

  static let queueHelp = """
    Queue commands. A message typed while a turn runs is queued and joins the
    conversation at the agent's next model turn — in the middle of its tool
    loop — instead of waiting for the turn to end.

      /queue                 Manage queued messages in buffer mode, otherwise list them
      /queue list            List every queued message and the agent it is for
      /queue push TEXT       Queue TEXT using the current focus or broadcast default
      /queue push @PID TEXT  Queue TEXT for one agent
      /queue push @2,3 TEXT  Queue the same TEXT for several agents (also @2 @3)
      /queue push @* TEXT    Queue TEXT for every active agent
      /queue force [PID]     Interrupt current work and continue with queued prompts
      /queue pop [PID]       Drop the newest queued message (of one agent)
      /queue edit [last|INDEX]  Edit a queued user message (alias: /edit queue)
      /queue del [PID]       Pick a queued message to drop in buffer mode
      /queue clear [PID]     Drop every queued message (of one agent)
      /queue squash [PID]    Merge the focused agent's queued user messages in order

    In buffer mode, /queue shows the newest message first. Enter or e edits a
    user message, d asks before deleting, / filters, and Esc closes the list.
    /queue edit opens a picker with the newest user message selected.
    Use last to edit it directly or INDEX from /queue to edit another. Outside
    the picker, bare /queue edit edits the newest message, and /queue del
    clears the matching queue.

    /queue force targets the focused agent by default. It keeps completed tool
    results and lets the agent keep using tools. An empty queue does nothing.
    Ctrl+C keeps undelivered messages. /continue submits the chat queue.
    If you type a new message with a nonempty queue, choose submit (queue
    first), ignore (keep it for a later turn), or clear (discard it).

    @PID TEXT sends one message to a running agent. @2,3 TEXT or @2 @3 TEXT
    sends one copy to each recipient without changing focus; @main includes
    the chat. /jobs tree lists PIDs. Unknown or finished child recipients
    reject the list; repeated PIDs receive only one copy.
    @* TEXT reaches every active process in this session, including the running
    main chat, paused agents, and children waiting for a slot. It skips idle
    chats and finished agents, and reports when no agents are active.
    @@ TEXT and bare @ TEXT are aliases for @* TEXT.
    @ alone prints usage help.
    /set ui.broadcast on makes unaddressed messages (also /queue push TEXT)
    use @* by default; off restores the current focus. Explicit @addresses
    override this saved setting. Use @main TEXT to start an idle chat.
    /jobs focus PID selects the target used when ui.broadcast is off.

    A slash command after an address runs as a command with that recipient
    focused: @3 /msg last, @3 /continue, @* /stop, or @* /hey TEXT.
    Broadcast commands use one snapshot of the active agents. Session-wide
    commands retain their normal scope. Addresses never change your focus.
    """
}

extension REPLMessageTarget {
  func pid(main: AgentPID) -> AgentPID {
    switch self {
    case .main: main
    case .agent(let pid): pid
    }
  }
}
