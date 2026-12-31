import Foundation
import MaiACP
import MaiForge

/// Session-only snapshots. Each key includes the checkout, forge and credential identities.
@MainActor final class RecentReads {
  enum Resource: Hashable {
    case repository, history(String, Int), historyStats([String]), authors(String), commit(String), changes
    case folder(String, Bool, Int), text(String)
    case pinnedTicket(Board, String)
    case board(Board, TicketState, Int), detail(Ticket), replies(Ticket, Int), reviews(Ticket, Bool, Int)
    case pinnedCommits([String])
    case githubLogin, labels, chatOptions, chatCatalog
    case commitStats(String)
    case pullCommits(String, String?, Int)
    case patch(String, String, String?)
  }

  private struct Key: Hashable {
    let project: Project
    let resource: Resource
  }
  private struct Entry {
    let value: Any
    let expires: ContinuousClock.Instant
    var used = ContinuousClock.now
    let cost: Int
  }
  private var entries: [Key: Entry] = [:]
  private var generation = UUID()
  private var pending: [Key: (id: UUID, task: Any)] = [:]

  // Keep the last host defaults visible while a stale read refreshes.
  func chatOptions(in project: Project) -> [RemoteSessionOption] {
    let key = Key(project: project.navigationIdentity, resource: .chatOptions)
    return entries[key]?.value as? [RemoteSessionOption] ?? []
  }

  // A different conversation can reuse the lists but not the selected values.
  func rememberChoices(_ options: [RemoteSessionOption], in project: Project) {
    let key = Key(project: project.navigationIdentity, resource: .chatCatalog)
    store(catalog(options), key: key, age: .zero, bytes: 128 * 1024)
  }

  func cachedChoices(in project: Project) -> [RemoteSessionOption] {
    let key = Key(project: project.navigationIdentity, resource: .chatCatalog)
    return entries[key]?.value as? [RemoteSessionOption] ?? catalog(chatOptions(in: project))
  }

  private func catalog(_ options: [RemoteSessionOption]) -> [RemoteSessionOption] {
    options.filter { ["provider", "model", "reasoning", "variant"].contains($0.id) }.map {
      var option = $0
      option.currentValue = .null
      return option
    }
  }

  /// A PR can have several readers before the first response reaches the cache.
  func sharedRead<T: Sendable>(_ resource: Resource, in project: Project,
    cost: @escaping (T) -> Int = { _ in 128 * 1024 },
    fetch: @escaping @MainActor () async throws -> T) async throws -> T {
    try Task.checkCancellation()
    let key = Key(project: project.navigationIdentity, resource: resource)
    let task: Task<T, Error>
    if let current = pending[key]?.task as? Task<T, Error> {
      task = current
    } else {
      let id = UUID()
      task = Task { @MainActor in
        defer { if pending[key]?.id == id { pending[key] = nil } }
        return try await read(resource, in: project, cost: cost, fetch: fetch)
      }
      pending[key] = (id, task)
    }
    let value = try await task.value
    try Task.checkCancellation()
    return value
  }

  func invalidate(_ project: Project) {
    generation = UUID()
    pending = pending.filter { $0.key.project.id != project.id }
    // Ticket changes do not affect labels, account identity or the model catalog.
    entries = entries.filter {
      $0.key.project.id != project.id || [.labels, .githubLogin, .chatOptions, .chatCatalog].contains($0.key.resource)
    }
  }

  func invalidateLabels(_ project: Project) {
    entries[Key(project: project.navigationIdentity, resource: .labels)] = nil
  }

  func read<T: Sendable>(_ resource: Resource, in project: Project, for age: Duration = .seconds(20),
    refresh: Bool = false, cost: (T) -> Int = { _ in 128 * 1024 },
    fetch: @MainActor () async throws -> T) async throws -> T {
    let key = Key(project: project.navigationIdentity, resource: resource)
    if !refresh, let entry = entries[key], entry.expires > .now, let hit = entry.value as? T {
      entries[key]?.used = .now
      return hit
    }
    let started = generation
    let result = try await fetch()
    try Task.checkCancellation()
    guard started == generation else { return result }
    store(result, key: key, age: age, bytes: cost(result))
    return result
  }

  private func store(_ result: Any, key: Key, age: Duration, bytes: Int) {
    entries = entries.filter { $0.value.expires > .now || [.chatOptions, .chatCatalog].contains($0.key.resource) }
    entries[key] = bytes > 24 * 1024 * 1024 ? nil : Entry(value: result, expires: .now + age, cost: bytes)
    var size = entries.values.reduce(0) { $0 + $1.cost }
    while size > 24 * 1024 * 1024 || entries.count > 96 {
      guard let first = entries.min(by: { $0.value.used < $1.value.used }) else { break }
      size -= first.value.cost
      entries[first.key] = nil
    }
  }

  static func patchCost(_ diff: WorkspaceChanges) -> Int {
    diff.patch.utf8.count * 3 + diff.files.reduce(0) { $0 + $1.lines.count * 128 }
  }
}
