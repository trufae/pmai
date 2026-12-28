import Foundation

/// What a host learns about the process table without polling it.
public enum AgentSupervisorEvent: Equatable, Sendable {
  case started(AgentProcessInfo)
  case changed(AgentProcessInfo)
  /// Raised when a process needs a human, and again with a nil attention when
  /// it stops needing one.
  case attention(AgentProcessInfo)
  case finished(AgentProcessInfo)
  /// The body is durable and may be evicted from presentation caches.
  case archived(AgentProcessInfo)
  case removed(AgentPID)
}

/// A user message waiting for the next model turn of one process.
public struct AgentQueuedMessage: Equatable, Sendable, Identifiable {
  public var id: UUID
  public var pid: AgentPID
  public var message: AgentMessage
  public var queuedAt: Date

  public var isUserInput: Bool {
    message.role == .user && AgentProcessTools.deliveredChildPID(of: message) == nil
  }

  public var editableText: String {
    message.content.compactMap { part in
      if case .text(let text) = part { return text }
      return nil
    }.joined(separator: "\n")
  }

  public init(id: UUID = UUID(), pid: AgentPID, message: AgentMessage, queuedAt: Date = Date()) {
    self.id = id
    self.pid = pid
    self.message = message
    self.queuedAt = queuedAt
  }
}

public enum AgentInboxError: LocalizedError {
  case mixedDelivery

  public var errorDescription: String? {
    "Some queued messages are held for a later turn. Squash them after the current turn."
  }
}

/// The process table for one session: which agents are running, how they are
/// related, what they are waiting for, and how to stop them.
///
/// `AgentRuntime` writes to it as runs progress; hosts read it for `/job`,
/// follow `events` for notifications, and call `stop` to kill a subtree.
/// Nothing here is persisted — pids are session-scoped by design. A host that
/// wants a chat's agents back after a restart saves `records(under:)` with
/// the chat and hands them to `restore(_:under:)`, which lists them again
/// under fresh pids without ever running them.
public actor AgentSupervisor {
  private struct Entry {
    var info: AgentProcessInfo
    var handle: Task<AgentResult, Error>?
    var historyReference: StoredAgentTranscript?
    var transcript: [AgentMessage] = []
    var result: AgentResult?
    var retainedByHost = false
    var forceQueue = false
    var deliverInBackground = false
    var cancelledAsBatch = false
    /// Ephemeral task boundary: queued steering remains in this active run.
    var activeTaskStartID: String?
    var exposureUsage = AgentToolUsage()
    var cancelExternal: (@Sendable () async throws -> Void)?
  }

  /// Resident transcript budget for checkpointed, collected processes. Job
  /// identities survive eviction so inspection and navigation stay stable.
  private let finishedRetention: Int
  private var shuttingDown = false
  private var entries: [AgentPID: Entry] = [:]
  private var cachedTree: AgentProcessTree?
  /// Messages posted to a process that its run has not read yet, oldest first.
  private var inboxes: [AgentPID: [AgentQueuedMessage]] = [:]
  /// Context edits a process asked for and its run has not applied yet.
  private var transcriptEdits: [AgentPID: [AgentTranscriptEdit]] = [:]
  /// Processes a person has held; their runs wait at the next turn boundary.
  private var paused: Set<AgentPID> = []
  private var pausedWhileQueued: Set<AgentPID> = []
  private var nextPID = 1
  private var subscribers: [UUID: AsyncStream<AgentSupervisorEvent>.Continuation] = [:]
  private var pendingProgress: [AgentPID: AgentProcessInfo] = [:]
  private var progressFlush: Task<Void, Never>?
  public nonisolated let changes = AgentChangeSignal()
  private var schedulingState: [AgentPID: (AgentProcessState, Int)] = [:]
  private var concurrentLimit: Int?

  /// Optional session-wide cap in addition to each parent's child limit.
  /// A descendant can borrow its ancestors' slots so nested delegation cannot
  /// deadlock while those ancestors wait for their child's result.
  public func configureConcurrencyLimit(_ maximum: Int?) {
    concurrentLimit = maximum.map { max(1, $0) }
    changes.notify()
  }

  public init(finishedRetention: Int = 32) {
    self.finishedRetention = max(1, finishedRetention)
  }

  // MARK: - Host API

  public func tree() -> AgentProcessTree {
    if let cachedTree { return cachedTree }
    let snapshot = AgentProcessTree(entries.values.map(\.info))
    cachedTree = snapshot
    return snapshot
  }

  public func processes() -> [AgentProcessInfo] {
    tree().processes
  }

  public func info(_ pid: AgentPID) -> AgentProcessInfo? {
    entries[pid]?.info
  }

  /// Processes still running or waiting, newest first.
  public func liveProcesses() -> [AgentProcessInfo] {
    processes().filter { !$0.state.isTerminal }.reversed()
  }

  /// Processes waiting on somebody, so a host can badge or announce them.
  public func processesNeedingAttention() -> [AgentProcessInfo] {
    processes().filter(\.needsAttention)
  }

  /// The child's own conversation, for `/job log`. Empty until it produces
  /// one; a finished process keeps the transcript it ended with.
  public func transcript(_ pid: AgentPID) -> [AgentMessage] {
    (try? loadTranscript(pid)) ?? []
  }

  public func loadTranscript(_ pid: AgentPID) throws -> [AgentMessage] {
    if let reference = entries[pid]?.historyReference { return try reference.loadMessages() }
    return entries[pid]?.transcript ?? []
  }

  func activeTaskStartID(_ pid: AgentPID) -> String? {
    entries[pid]?.activeTaskStartID
  }

  public func transcriptPage(_ pid: AgentPID, before: Int? = nil) async throws -> AgentTranscriptPage {
    if let reference = entries[pid]?.historyReference {
      // Keep process updates and cancellation independent of page I/O.
      return try await Task.detached(priority: .userInitiated) {
        try reference.loadPage(before: before)
      }.value
    }
    let messages = entries[pid]?.transcript ?? []
    guard messages.count > 64 || before != nil else { return AgentTranscriptPage(messages: messages) }
    let upper = min(messages.count, max(0, before ?? messages.count))
    let range = max(0, upper - 64)..<upper
    return AgentTranscriptPage(messages: Array(messages[range]), window: ChatHistoryWindow(
      range: range, totalCount: messages.count, revision: entries[pid]?.info.runID ?? UUID()))
  }

  public func releaseFinishedTranscripts(_ saved: [AgentProcessRecord]) {
    guard !saved.isEmpty else { return }
    // Archiving invalidates the process tree but never changes run IDs.
    let snapshot = tree()
    for record in saved {
      guard let reference = record.historyReference,
        let pid = snapshot.info(runID: record.runID)?.pid,
        var entry = entries[pid], entry.info.state.isTerminal, entry.info.isCollected,
        entry.info.updatedAt == record.updatedAt,
        entry.historyReference != reference || !entry.transcript.isEmpty
      else { continue }
      entry.historyReference = reference
      entry.transcript = []
      entry.result?.transcript = []
      entry.handle = nil
      entries[pid] = entry
      publish(.archived(entry.info))
    }
  }

  /// Reopening a limit-interrupted process without a new user message resumes
  /// its task. A newly appended user ID starts an independent task.
  func beginActiveTask(
    in messages: [AgentMessage], for pid: AgentPID, usage: AgentToolUsage
  ) -> (startID: String?, exposure: AgentToolUsage) {
    let latest = messages.last(where: { $0.role == .user })?.id
    guard var entry = entries[pid] else { return (latest, usage.exposureSnapshot) }
    if let boundary = entry.activeTaskStartID,
      messages.contains(where: { $0.id == boundary }),
      entry.transcript.contains(where: { $0.id == latest })
    {
      return (boundary, entry.exposureUsage)
    }
    entry.activeTaskStartID = latest
    entry.exposureUsage = usage.exposureSnapshot
    entries[pid] = entry
    return (latest, entry.exposureUsage)
  }

  public func result(_ pid: AgentPID) -> AgentResult? {
    guard var result = entries[pid]?.result else { return nil }
    if entries[pid]?.historyReference != nil {
      guard let messages = try? loadTranscript(pid) else { return nil }
      result.transcript = messages
    }
    return result
  }

  /// A stream of table changes. Each subscriber gets its own buffered stream;
  /// dropping it unsubscribes.
  public func events() -> AsyncStream<AgentSupervisorEvent> {
    let id = UUID()
    // Lifecycle events are acknowledgements, not replaceable animation frames.
    // A slow host must still receive every completion and attention change.
    return AsyncStream(bufferingPolicy: .unbounded) { continuation in
      subscribers[id] = continuation
      continuation.onTermination = { [weak self] _ in
        Task { await self?.unsubscribe(id) }
      }
    }
  }

  /// Cancels a process and everything under it, so no orphan keeps running
  /// with nobody waiting for its answer. Returns what was stopped.
  @discardableResult
  public func stop(_ pid: AgentPID, reason: String = "Stopped") async -> [AgentPID] {
    if let entry = entries[pid], entry.info.externalSessionID != nil {
      guard !entry.info.state.isTerminal, let cancel = entry.cancelExternal else { return [] }
      do {
        try await cancel()
        if entries[pid]?.info.state.isTerminal == false { note(pid, activity: "cancelling") }
        return [pid]
      } catch {
        note(pid, activity: "Cancellation failed: \(error.localizedDescription)")
        return []
      }
    }
    let doomed = tree().subtree(of: pid).map(\.pid)
    for victim in doomed.reversed() {
      guard var entry = entries[victim] else { continue }
      if entry.info.externalSessionID != nil {
        _ = await stop(victim, reason: reason)
        continue
      }
      entry.handle?.cancel()
      entry.handle = nil
      entries[victim] = entry
      paused.remove(victim)
      guard !entry.info.state.isTerminal else { continue }
      transition(victim, to: .cancelled, failure: reason, attention: nil, finished: true)
    }
    return doomed
  }

  /// Holds a process and everything under it, the way SIGSTOP holds a Unix
  /// process. Each run finishes the model call or tool it is in, then waits
  /// at its next turn boundary until `resume`, keeping its transcript, its
  /// children, and its inbox; messages posted meanwhile are read when it
  /// continues. A process already waiting on a person keeps showing that and
  /// pauses once they have answered. Returns what was held.
  @discardableResult
  public func pause(_ pid: AgentPID) -> [AgentPID] {
    var held: [AgentPID] = []
    for process in tree().subtree(of: pid)
    where process.externalSessionID == nil && !process.state.isTerminal && !paused.contains(process.pid) {
      paused.insert(process.pid)
      if process.state == .queued { pausedWhileQueued.insert(process.pid) }
      held.append(process.pid)
      guard var entry = entries[process.pid] else { continue }
      entry.info.pauseRequested = true
      if entry.info.attention == nil { entry.info.state = .paused }
      entry.info.updatedAt = Date()
      entries[process.pid] = entry
      publish(.changed(entry.info))
    }
    return held
  }

  /// Lets a paused process and everything under it carry on from where they
  /// stopped. Returns what was released.
  @discardableResult
  public func resume(_ pid: AgentPID) -> [AgentPID] {
    var released: [AgentPID] = []
    for process in tree().subtree(of: pid) where paused.contains(process.pid) {
      paused.remove(process.pid)
      released.append(process.pid)
      guard var entry = entries[process.pid] else { continue }
      entry.info.pauseRequested = false
      let queued = pausedWhileQueued.remove(process.pid) != nil
      if entry.info.state == .paused { entry.info.state = queued ? .queued : .running }
      entry.info.updatedAt = Date()
      entries[process.pid] = entry
      publish(.changed(entry.info))
    }
    return released
  }

  public func isPaused(_ pid: AgentPID) -> Bool {
    paused.contains(pid)
  }

  /// Forgets terminal processes that nothing depends on any more.
  public func prune() {
    pruneFinished()
  }

  /// Keep an ongoing host session and its parents addressable between turns.
  package func setRetainedByHost(_ pid: AgentPID, _ retained: Bool) {
    entries[pid]?.retainedByHost = retained
  }

  /// Forgets finished subtrees with no queued messages or host sessions.
  /// Returns the pids dropped, lowest first. A host that kept one of them
  /// for a chat gets a fresh process at that chat's next turn, the way it
  /// does for any stale pid.
  @discardableResult
  public func clearFinished() -> [AgentPID] {
    let removable = removableFinished()
    for process in removable { forget(process.pid) }
    return removable.map(\.pid)
  }

  /// Forgets the finished processes under `pid` that nothing depends on any
  /// more, keeping `pid` itself, so a chat whose conversation was cleared
  /// lists only what still runs for it. Returns the pids dropped.
  @discardableResult
  public func clearFinished(under pid: AgentPID) -> [AgentPID] {
    let within = Set(tree().subtree(of: pid).dropFirst().map(\.pid))
    let removable = removableFinished().filter { within.contains($0.pid) }
    for process in removable { forget(process.pid) }
    return removable.map(\.pid)
  }

  /// Archive keeps durable results addressable and hides them from default lists.
  @discardableResult
  public func archiveFinished(under pid: AgentPID? = nil, includingRoot: Bool = false) -> [AgentPID] {
    let within = pid.map { Set(tree().subtree(of: $0).map(\.pid)) }
    let candidates = removableFinished().filter {
      !$0.isArchived && (within?.contains($0.pid) ?? true)
        && ($0.depth > 0 || includingRoot) && (includingRoot || $0.pid != pid)
    }
    return candidates.map(\.pid).filter { archiveProcess($0) }
  }

  /// Hide one process from default lists while retaining its transcript and identity.
  @discardableResult
  package func archiveProcess(_ pid: AgentPID) -> Bool {
    guard var entry = entries[pid], !entry.info.isArchived else { return false }
    entry.info.isArchived = true
    entry.info.updatedAt = Date()
    entries[pid] = entry
    publish(.changed(entry.info))
    return true
  }

  // MARK: - Saving and restoring

  /// The processes under `pid`, parents before children, as records a host
  /// saves with its chat: what the table knows of each, plus its transcript.
  /// `parentRunID` names a record's parent among them; nil marks a direct
  /// child of `pid`, whose own run id changes with every turn.
  public func records(under pid: AgentPID) -> [AgentProcessRecord] {
    let snapshot = tree()
    return snapshot.subtree(of: pid).dropFirst().map { process in
      let parentRunID = process.parent.flatMap { $0 == pid ? nil : snapshot.info($0)?.runID }
      var record = AgentProcessRecord(
        process: process,
        messages: entries[process.pid]?.transcript ?? [],
        parentRunID: parentRunID)
      record.historyReference = entries[process.pid]?.historyReference
      return record
    }
  }

  /// What a restored process that was still running when its record was
  /// written says for itself: the session that ran it is gone.
  public static let restoredWhileRunning = "its run ended with the session that started it"

  /// Puts records a host saved back in the table under `parent` — a chat's
  /// own process — with fresh pids, so they are listed, read, and exported
  /// like the processes of this session. Records may arrive in any order,
  /// and a child whose `parentRunID` is not among them hangs off
  /// `parent`. A process that was still running when it was saved is listed
  /// as cancelled, with `restoredWhileRunning` as its reason, since the run
  /// that owned it is gone; nothing restored is ever run again. Answers the
  /// pids given, in the records' order; an unknown `parent` restores nothing.
  @discardableResult
  public func restore(_ records: [AgentProcessRecord], under parent: AgentPID) -> [AgentPID] {
    guard let root = entries[parent] else { return [] }
    var pidsByRunID: [UUID: AgentPID] = [:]
    for process in tree().subtree(of: parent).dropFirst() {
      pidsByRunID[process.runID] = process.pid
    }
    var pending = records.filter { pidsByRunID[$0.runID] == nil }
    let savedRunIDs = Set(records.map(\.runID))
    while !pending.isEmpty {
      // If every remaining record depends on another remaining record, the
      // file has a cycle. Attach one to the root to break it deterministically.
      let index =
        pending.firstIndex { record in
          guard let parentID = record.parentRunID else { return true }
          return pidsByRunID[parentID] != nil || !savedRunIDs.contains(parentID)
        } ?? pending.startIndex
      let record = pending.remove(at: index)
      guard pidsByRunID[record.runID] == nil else { continue }
      let pid = AgentPID(nextPID)
      nextPID += 1
      let parentPID = record.parentRunID.flatMap { pidsByRunID[$0] } ?? parent
      let depth = (entries[parentPID]?.info.depth ?? root.info.depth) + 1
      let ended = record.state.isTerminal
      var info = AgentProcessInfo(
        pid: pid,
        parent: parentPID,
        runID: record.runID,
        agentID: record.agentID,
        displayName: record.displayName,
        task: record.task,
        state: ended ? record.state : .cancelled,
        depth: depth,
        startedAt: record.startedAt,
        runStartedAt: record.startedAt,
        updatedAt: record.updatedAt,
        finishedAt: record.finishedAt ?? record.updatedAt,
        modelTurns: record.modelTurns,
        toolCalls: record.toolCalls,
        usage: record.usage,
        failure: ended ? record.failure : Self.restoredWhileRunning,
        isCollected: true)
      info.isArchived = record.isArchived
      info.externalSessionID = record.externalSessionID
      info.supportsCancellation = record.externalSessionID == nil
      info.provider = record.provider
      info.model = record.model
      info.reasoningEffort = record.reasoningEffort
      entries[pid] = Entry(
        info: info, historyReference: record.historyReference, transcript: record.messages)
      pidsByRunID[record.runID] = pid
      publish(.started(info))
    }
    pruneFinished()
    return records.compactMap { pidsByRunID[$0.runID] }
  }

  // MARK: - Inbox

  /// Queues a message for a process. The run reads it at its next model turn —
  /// in the middle of a tool loop if that is where it is — so a person can
  /// steer a running agent instead of waiting for it to finish. A message for
  /// an idle top-level process stays queued until its host starts the next
  /// turn. Returns nil when the pid is unknown.
  @discardableResult
  public func post(_ message: AgentMessage, to pid: AgentPID) -> AgentQueuedMessage? {
    guard let entry = entries[pid], entry.info.externalSessionID == nil else { return nil }
    let queued = AgentQueuedMessage(pid: pid, message: message)
    inboxes[pid, default: []].append(queued)
    noteInboxChanged(pid)
    return queued
  }

  /// Interactive steering must not accept a message after its run has ended.
  public func postIfRunning(_ message: AgentMessage, to pid: AgentPID) -> AgentQueuedMessage? {
    guard let info = entries[pid]?.info, !info.state.isTerminal else { return nil }
    return post(message, to: pid)
  }

  /// What is waiting for one process, oldest first.
  public func queuedMessages(for pid: AgentPID) -> [AgentQueuedMessage] {
    inboxes[pid] ?? []
  }

  /// Everything waiting for any process, oldest first.
  public func queuedMessages() -> [AgentQueuedMessage] {
    inboxes.values.flatMap { $0 }.sorted { $0.queuedAt < $1.queuedAt }
  }

  public func hasQueuedMessages(_ pid: AgentPID) -> Bool {
    !(inboxes[pid]?.isEmpty ?? true)
  }

  /// Mark the inbox so a blocking child wait can switch to background delivery.
  func requestQueueDelivery(_ pid: AgentPID, excluding held: Set<UUID>) -> Bool {
    guard let entry = entries[pid], !entry.info.state.isTerminal,
      inboxes[pid]?.contains(where: { $0.isUserInput && !held.contains($0.id) }) == true
    else { return false }
    entries[pid]?.forceQueue = true
    if paused.contains(pid) { resume(pid) }
    return true
  }

  /// Edits an inbox entry in place if the version opened by the editor is still waiting.
  public func editQueuedMessage(_ original: AgentQueuedMessage, text: String) -> AgentQueuedMessage? {
    guard let index = inboxes[original.pid]?.firstIndex(of: original), original.isUserInput else { return nil }
    var edited = original
    edited.message.replaceEditableText(with: text)
    inboxes[original.pid]?[index] = edited
    return edited
  }

  /// Merges user input for one recipient at the position of its oldest entry.
  public func squashQueuedMessages(for pid: AgentPID, held: Set<UUID> = []) throws
    -> (entry: AgentQueuedMessage, count: Int)?
  {
    guard let queue = inboxes[pid] else { return nil }
    let indexes = queue.indices.filter { queue[$0].isUserInput }
    guard indexes.count > 1, let first = indexes.first else { return nil }
    let isHeld = held.contains(queue[first].id)
    guard indexes.allSatisfy({ held.contains(queue[$0].id) == isHeld }) else {
      throw AgentInboxError.mixedDelivery
    }
    var merged = queue[first]
    for index in indexes.dropFirst() {
      let parts = queue[index].message.content
      if case .text(let previous) = merged.message.content.last, case .text(let next) = parts.first {
        merged.message.content[merged.message.content.count - 1] = .text(previous + "\n\n" + next)
        merged.message.content.append(contentsOf: parts.dropFirst())
      } else {
        merged.message.content.append(contentsOf: parts)
      }
    }
    let removed = Set(indexes.dropFirst())
    inboxes[pid] = queue.enumerated().compactMap { index, entry in
      if index == first { return merged }
      return removed.contains(index) ? nil : entry
    }
    noteInboxChanged(pid)
    return (merged, indexes.count)
  }

  /// Drops one queued message before the run reads it.
  @discardableResult
  public func discardQueuedMessage(id: UUID) -> AgentQueuedMessage? {
    for (pid, queue) in inboxes {
      guard let index = queue.firstIndex(where: { $0.id == id }) else { continue }
      let removed = queue[index]
      inboxes[pid]?.remove(at: index)
      noteInboxChanged(pid)
      return removed
    }
    return nil
  }

  /// Drops the most recently queued message of a process — or of any process
  /// when no pid is given — before the run reads it.
  @discardableResult
  public func discardLastQueuedMessage(for pid: AgentPID? = nil) -> AgentQueuedMessage? {
    let target = pid ?? queuedMessages().last?.pid
    guard let target, let removed = inboxes[target]?.popLast() else { return nil }
    noteInboxChanged(target)
    return removed
  }

  /// Empties the inbox of one process, or of every process when no pid is
  /// given. Returns what was dropped.
  @discardableResult
  public func clearQueuedMessages(for pid: AgentPID? = nil) -> [AgentQueuedMessage] {
    let targets = pid.map { [$0] } ?? Array(inboxes.keys)
    var dropped: [AgentQueuedMessage] = []
    for target in targets {
      guard let queue = inboxes.removeValue(forKey: target), !queue.isEmpty else { continue }
      dropped.append(contentsOf: queue)
      noteInboxChanged(target)
    }
    return dropped.sorted { $0.queuedAt < $1.queuedAt }
  }

  /// Takes everything queued for a process, for the run to append to its
  /// transcript. Hosts that start a turn themselves use this to fold queued
  /// messages into the request.
  public func drainInbox(_ pid: AgentPID, excluding held: Set<UUID> = []) -> [AgentMessage] {
    entries[pid]?.forceQueue = false
    // Cancellation can arrive while the caller is waiting to enter this actor.
    guard !Task.isCancelled, let queue = inboxes[pid], !queue.isEmpty else { return [] }
    let delivered = queue.filter { !held.contains($0.id) }
    inboxes[pid] = queue.filter { held.contains($0.id) }
    noteInboxChanged(pid)
    return delivered.map(\.message)
  }

  // MARK: - Context edits

  /// Queues an edit of a process's own transcript, applied by its run before
  /// the next model turn. Returns false when the pid is unknown.
  @discardableResult
  public func post(edit: AgentTranscriptEdit, to pid: AgentPID) -> Bool {
    guard entries[pid] != nil else { return false }
    transcriptEdits[pid, default: []].append(edit)
    return true
  }

  public func pendingTranscriptEdits(_ pid: AgentPID) -> [AgentTranscriptEdit] {
    transcriptEdits[pid] ?? []
  }

  /// Takes the queued edits, for the run to apply.
  public func drainTranscriptEdits(_ pid: AgentPID) -> [AgentTranscriptEdit] {
    transcriptEdits.removeValue(forKey: pid) ?? []
  }

  private func noteInboxChanged(_ pid: AgentPID) {
    guard var entry = entries[pid] else { return }
    let count = inboxes[pid]?.count ?? 0
    guard entry.info.queuedMessages != count else { return }
    entry.info.queuedMessages = count
    entry.info.updatedAt = Date()
    entries[pid] = entry
    publish(.changed(entry.info))
  }

  // MARK: - Run API

  // What a run reports as it goes. `AgentRuntime` calls these for the runs it
  // drives; a host with a tool loop of its own calls them the same way, so
  // its processes are listed, stopped, and steered like any other.

  public func register(
    runID: UUID,
    parent: AgentPID?,
    agentID: String,
    displayName: String? = nil,
    task: String = "",
    depth: Int,
    externalSessionID: String? = nil
  ) -> AgentPID {
    let pid = AgentPID(nextPID)
    nextPID += 1
    var info = AgentProcessInfo(
      pid: pid,
      parent: parent,
      runID: runID,
      agentID: agentID,
      displayName: displayName,
      task: task,
      state: .starting,
      depth: depth)
    info.externalSessionID = externalSessionID
    info.supportsCancellation = externalSessionID == nil
    entries[pid] = Entry(info: info)
    publish(.started(info))
    pruneFinished()
    return pid
  }

  /// Puts an existing process back to work for another turn, keeping its pid
  /// and its children. A chat is one process across its whole life, so a
  /// background child started three turns ago is still addressable by the run
  /// that started it. Answers false when the pid is gone.
  public func reopen(_ pid: AgentPID, runID: UUID, task: String) -> Bool {
    guard var entry = entries[pid] else { return false }
    entry.cancelledAsBatch = false
    entry.info.runID = runID
    entry.info.isArchived = false
    entry.info.task = task
    entry.info.state = effectiveState(.running, for: pid)
    entry.info.attention = nil
    entry.info.failure = nil
    entry.info.finishedAt = nil
    entry.info.runStartedAt = Date()
    entry.info.isCollected = false
    entry.info.modelTurns = 0
    entry.info.toolCalls = 0
    entry.info.contextSize = nil
    entry.info.activity = ""
    entry.info.updatedAt = Date()
    entry.result = nil
    entries[pid] = entry
    publish(.changed(entry.info))
    return true
  }

  /// Terminal shutdown of this host. Cancel the whole local forest in one
  /// pass, including children whose parents already returned. Remote sessions
  /// have their own lifetime and may outlive this client.
  public func shutdownLocalProcesses() {
    shuttingDown = true
    let live = entries.values.compactMap { entry in
      entry.info.externalSessionID == nil && !entry.info.state.isTerminal ? entry.info.pid : nil
    }
    for pid in live {
      entries[pid]?.handle?.cancel()
      fail(pid, state: .cancelled, message: "Host exiting", announce: false)
    }
  }

  // Stop the whole batch before a freed slot can start another queued request.
  func cancelWorkers(_ workers: [AgentPID], reason: String) {
    for pid in workers where entries[pid]?.info.state.isTerminal == false {
      entries[pid]?.handle?.cancel()
      entries[pid]?.cancelledAsBatch = true
      paused.remove(pid)
      fail(pid, state: .cancelled, message: reason, announce: false)
    }
  }

  public func attach(_ handle: Task<AgentResult, Error>, to pid: AgentPID) {
    // A worker can be cancelled between registration and task creation.
    if entries[pid]?.info.state == .cancelled {
      handle.cancel()
      return
    }
    attachForNextTurn(handle, to: pid)
  }

  // A new conversation turn can attach before AgentRuntime.run reopens
  // the PID. Cancellation of the previous turn does not apply to it.
  package func attachForNextTurn(_ handle: Task<AgentResult, Error>, to pid: AgentPID) {
    if shuttingDown && entries[pid]?.info.externalSessionID == nil {
      handle.cancel()
      fail(pid, state: .cancelled, message: "Host exiting", announce: false)
      return
    }
    entries[pid]?.handle = handle
  }

  public func configureExternalProcess(
    _ pid: AgentPID, sessionID: String, title: String, task: String,
    model: String?, reasoningEffort: String?,
    provider: ProviderID? = nil,
    cancel: (@Sendable () async throws -> Void)?
  ) {
    guard var entry = entries[pid] else { return }
    entry.info.externalSessionID = sessionID
    entry.info.supportsCancellation = cancel != nil
    entry.info.displayName = title
    entry.info.task = task
    entry.info.model = model
    entry.info.provider = provider
    entry.info.reasoningEffort = reasoningEffort
    entry.info.updatedAt = Date()
    entry.cancelExternal = cancel
    entries[pid] = entry
    publish(.changed(entry.info))
  }

  /// Lets a registered child run when fewer than `limit` of its parent
  /// agent's other children are running and no older sibling is still
  /// waiting; otherwise marks it `queued` and answers false. The runtime asks
  /// again after an admission notification. Slots are taken in sibling PID
  /// order, and paused queued children retain their place without running.
  public func admit(_ pid: AgentPID, limit: Int) -> Bool {
    guard var entry = entries[pid], !entry.info.state.isTerminal else { return false }
    guard !paused.contains(pid) else { return false }
    guard let parent = entry.info.parent else {
      return true
    }
    var ancestors = Set<AgentPID>()
    var ancestor: AgentPID? = concurrentLimit == nil ? nil : parent
    while let current = ancestor, ancestors.insert(current).inserted {
      ancestor = entries[current]?.info.parent
    }
    // Recursive instances have separate sibling slots. Ancestors do not
    // consume the session slots needed by their own descendants.
    var running = 0
    var sessionRunning = 0
    var olderWaiting = false
    for candidate in entries.values {
      let info = candidate.info
      guard info.externalSessionID == nil, let owner = info.parent,
        info.pid != pid, !info.state.isTerminal
      else { continue }
      if info.state == .queued {
        if owner == parent && info.pid < pid { olderWaiting = true }
        continue
      }
      if pausedWhileQueued.contains(info.pid) { continue }
      if owner == parent { running += 1 }
      if concurrentLimit != nil && !ancestors.contains(info.pid) { sessionRunning += 1 }
    }
    let sessionFull = concurrentLimit.map { sessionRunning >= $0 } ?? false
    if running < limit, !olderWaiting, !sessionFull {
      guard entry.info.state == .queued else { return true }
      entry.info.state = .starting
      // The wait was not the run; what a listing shows as elapsed starts now.
      entry.info.runStartedAt = Date()
      entry.info.updatedAt = Date()
      entries[pid] = entry
      publish(.changed(entry.info))
      return true
    }
    guard entry.info.state != .queued else { return false }
    entry.info.state = .queued
    entry.info.updatedAt = Date()
    entries[pid] = entry
    publish(.changed(entry.info))
    return false
  }

  /// The task running one process, so a caller can await it without holding
  /// the supervisor for the whole run.
  public func handle(_ pid: AgentPID) -> Task<AgentResult, Error>? {
    entries[pid]?.handle
  }

  /// A forced prompt releases a blocking wait. Switch the child to inbox
  /// delivery before it can finish, so the parent still gets its answer once.
  func waitForChild(_ child: AgentPID, caller: AgentPID) async throws -> Bool {
    while let entry = entries[child], !entry.info.state.isTerminal {
      let revision = changes.revision
      if entries[caller]?.forceQueue == true {
        if entry.info.parent == caller { entries[child]?.deliverInBackground = true }
        return false
      }
      try await changes.wait(after: revision)
    }
    return true
  }

  func cancelledAsBatch(_ pid: AgentPID) -> Bool {
    entries[pid]?.cancelledAsBatch == true
  }

  func deliversInBackground(_ pid: AgentPID) -> Bool {
    entries[pid]?.deliverInBackground == true
  }

  /// Records progress. Every argument is optional so callers update only what
  /// they know, and an unchanged table publishes nothing.
  public func note(
    _ pid: AgentPID,
    state: AgentProcessState? = nil,
    modelTurns: Int? = nil,
    toolCalls: Int? = nil,
    usage: TokenUsage? = nil,
    activity: String? = nil,
    transcript: [AgentMessage]? = nil,
    contextSize: AgentContextSize? = nil
  ) {
    guard var entry = entries[pid] else { return }
    let previous = entry.info
    if let state, !entry.info.state.isTerminal {
      entry.info.state = effectiveState(state, for: pid)
    }
    if let modelTurns { entry.info.modelTurns = modelTurns }
    if let toolCalls { entry.info.toolCalls = toolCalls }
    if let usage { entry.info.usage = usage }
    if let activity { entry.info.activity = activity }
    if let transcript {
      entry.transcript = transcript
      entry.historyReference = nil
      entry.info.transcriptRevision &+= 1
    }
    if let contextSize {
      entry.info.contextSize = contextSize
    } else if let transcript {
      entry.info.contextSize = AgentContextSize(messages: transcript)
    }
    entry.info.updatedAt = Date()
    entries[pid] = entry
    if previous != entry.info { publish(.changed(entry.info)) }
  }

  /// Marks a process as needing a human. The matching state follows from the
  /// kind of attention, so a run blocked on a synchronous approval prompt still
  /// shows as `approve?` in a listing.
  public func raise(_ attention: AgentAttention, for pid: AgentPID) {
    guard var entry = entries[pid] else { return }
    entry.info.attention = attention
    if let state = attention.implicitState, !entry.info.state.isTerminal {
      entry.info.state = state
    }
    entry.info.updatedAt = Date()
    entries[pid] = entry
    publish(.attention(entry.info))
  }

  public func clearAttention(for pid: AgentPID, resuming state: AgentProcessState? = .running) {
    guard var entry = entries[pid], entry.info.attention != nil else { return }
    entry.info.attention = nil
    if let state, !entry.info.state.isTerminal {
      entry.info.state = effectiveState(state, for: pid)
    }
    entry.info.updatedAt = Date()
    entries[pid] = entry
    publish(.attention(entry.info))
  }

  public func finish(_ pid: AgentPID, result: AgentResult, announce: Bool) {
    guard var entry = entries[pid] else { return }
    entry.transcript = result.transcript
    entry.info.transcriptRevision &+= 1
    entry.info.contextSize = entry.info.contextSize ?? AgentContextSize(messages: result.transcript)
    entry.result = result
    entry.info.modelTurns = result.modelTurns
    entry.info.toolCalls = result.toolCalls
    entry.info.usage = result.usage ?? entry.info.usage
    entry.handle = nil
    entries[pid] = entry
    // A process somebody stopped keeps saying so, whatever its run reports
    // on the way out; the transcript it ended with is kept for inspection.
    guard !entry.info.state.isTerminal else { return }
    // A run a limit paused is listed as stopped, with the limit as its reason,
    // so a person can tell it from one that answered.
    if let interruption = result.interruption {
      transition(
        pid,
        to: .interrupted,
        failure: interruption.summary,
        attention: announce ? .error(interruption.summary) : nil,
        finished: true)
      return
    }
    // A background answer nobody asked for yet is exactly the case a host
    // should surface; a blocking child's answer goes straight to its parent.
    let attention: AgentAttention? =
      announce ? .finished(AgentProcessInfo.oneLine(result.response.text, limit: 80)) : nil
    transition(pid, to: .completed, failure: nil, attention: attention, finished: true)
  }

  public func fail(_ pid: AgentPID, state: AgentProcessState, message: String, announce: Bool) {
    entries[pid]?.handle = nil
    // A stop's reason outlives the run's own cancellation report.
    guard let entry = entries[pid], !entry.info.state.isTerminal else { return }
    transition(
      pid,
      to: state,
      failure: message,
      attention: announce ? .error(message) : nil,
      finished: true)
  }

  /// Ends a turn of a process a host runs itself, when there is no
  /// `AgentResult` to finish it with: the process shows as completed, keeps
  /// its children and its inbox, and `reopen` puts it back to work for the
  /// next turn.
  public func complete(_ pid: AgentPID) {
    guard let entry = entries[pid], !entry.info.state.isTerminal else { return }
    entries[pid]?.handle = nil
    transition(pid, to: .completed, failure: nil, attention: nil, finished: true)
  }

  /// Marks the answer as taken, so it stops asking for attention.
  public func collect(_ pid: AgentPID) {
    guard var entry = entries[pid] else { return }
    entry.info.isCollected = true
    entry.info.attention = nil
    entries[pid] = entry
    publish(.changed(entry.info))
    pruneFinished()
  }

  public func forget(_ pid: AgentPID) {
    guard entries[pid] != nil else { return }
    cachedTree = nil
    schedulingState[pid] = nil
    pendingProgress[pid] = nil
    changes.notify()
    entries[pid] = nil
    inboxes[pid] = nil
    transcriptEdits[pid] = nil
    paused.remove(pid)
    pausedWhileQueued.remove(pid)
    publish(.removed(pid))
  }

  // MARK: - Internals

  private func transition(
    _ pid: AgentPID,
    to state: AgentProcessState,
    failure: String?,
    attention: AgentAttention?,
    finished: Bool
  ) {
    guard var entry = entries[pid] else { return }
    entry.info.state = state
    entry.info.failure = failure ?? entry.info.failure
    entry.info.attention = attention
    entry.info.updatedAt = Date()
    if finished {
      entry.forceQueue = false
      entry.deliverInBackground = false
      entry.info.pauseRequested = false
      entry.info.finishedAt = Date()
      // "thinking" or a tool name describes a run in progress, not one that ended.
      entry.info.activity = ""
    }
    if state.isTerminal { paused.remove(pid); pausedWhileQueued.remove(pid) }
    entries[pid] = entry
    publish(finished ? .finished(entry.info) : .changed(entry.info))
    if attention != nil { publish(.attention(entry.info)) }
    pruneFinished()
  }

  /// A run reports itself running as it makes progress; while a person holds
  /// it, that progress is the last step before it waits, so the process keeps
  /// showing as paused until `resume`.
  private func effectiveState(_ state: AgentProcessState, for pid: AgentPID)
    -> AgentProcessState
  {
    state == .running && paused.contains(pid) ? .paused : state
  }

  private func publish(_ event: AgentSupervisorEvent) {
    cachedTree = nil
    if case .removed = event {
      for continuation in subscribers.values { continuation.yield(event) }
      return
    }
    let info: AgentProcessInfo
    switch event {
    case .started(let value), .changed(let value), .attention(let value), .finished(let value), .archived(let value):
      info = value
    case .removed: return
    }
    let previous = schedulingState[info.pid]
    if previous?.0 != info.state || previous?.1 != info.queuedMessages {
      schedulingState[info.pid] = (info.state, info.queuedMessages)
      changes.notify()
    }
    if case .changed = event {
      pendingProgress[info.pid] = info
      if progressFlush == nil {
        progressFlush = Task { [weak self] in
          do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
          await self?.flushProgress()
        }
      }
    } else {
      // A lifecycle record carries the latest full state and supersedes any
      // older replaceable progress for the same process.
      pendingProgress[info.pid] = nil
      for continuation in subscribers.values { continuation.yield(event) }
    }
  }

  private func flushProgress() {
    progressFlush = nil
    let updates = pendingProgress.values.sorted { $0.pid < $1.pid }
    pendingProgress.removeAll(keepingCapacity: true)
    for info in updates {
      for continuation in subscribers.values { continuation.yield(.changed(info)) }
    }
  }

  private func unsubscribe(_ id: UUID) {
    subscribers[id] = nil
  }

  /// Drops the oldest terminal processes past the retention limit, never one
  /// that still has a live descendant hanging off it.
  private func pruneFinished() {
    guard !shuttingDown, entries.count > finishedRetention else { return }
    let removable = removableFinished().filter {
      $0.isCollected && entries[$0.pid]?.historyReference != nil
    }
    guard removable.count > finishedRetention else { return }
    let ordered = removable.sorted {
      ($0.finishedAt ?? $0.updatedAt) < ($1.finishedAt ?? $1.updatedAt)
    }
    for process in ordered.prefix(removable.count - finishedRetention) {
      entries[process.pid]?.transcript = []
      entries[process.pid]?.result?.transcript = []
      entries[process.pid]?.handle = nil
    }
  }

  /// Live, queued and host-retained processes protect their whole parent chain.
  private func removableFinished() -> [AgentProcessInfo] {
    let snapshot = tree()
    var protected = Set<AgentPID>()
    for process in snapshot.processes
    where !process.state.isTerminal || !(inboxes[process.pid]?.isEmpty ?? true)
      || entries[process.pid]?.retainedByHost == true {
      var current: AgentPID? = process.pid
      while let pid = current, protected.insert(pid).inserted {
        current = snapshot.info(pid)?.parent
      }
    }
    return snapshot.processes.filter { !protected.contains($0.pid) }
  }

}
