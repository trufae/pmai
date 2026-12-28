import Foundation
import MaiCore

/// Model discovery never waits on the input thread. Tab reads the latest
/// catalog, including a /model list result that arrived while editing this line.
final class REPLModelCatalog: @unchecked Sendable {
  static let taskPrefixes = ["compact", "tool", "approval", "btw"].map { "/model -\($0) " }
  static let commandPrefixes = ["/model -chat "] + taskPrefixes + ["/model "]

  private let lock = NSLock()
  private var currentProvider: ProviderID?
  private var models: [ProviderID: [ModelDescriptor]] = [:]
  private var pending: [ProviderID: Task<[ModelDescriptor], Error>] = [:]
  private var retryAfter: [ProviderID: Date] = [:]

  func select(_ provider: ProviderID, runtime: AgentRuntime) {
    // Keep startup offline. Subsequent switches warm both Tab and the picker.
    let changed = lock.withLock {
      defer { currentProvider = provider }
      return currentProvider != nil && currentProvider != provider
    }
    if changed { prefetch(provider, runtime: runtime) }
  }

  func pickerModels(for provider: ProviderID, runtime: AgentRuntime) async throws -> [ModelDescriptor] {
    let (cached, task) = lock.withLock { (models[provider], pending[provider]) }
    if let cached { return cached }
    if let task {
      return try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        self.lock.withLock {
          if self.pending[provider] == task {
            self.pending[provider] = nil
            task.cancel()
          }
        }
      }
    }
    let catalog = try await runtime.availableModels(provider: provider)
    try Task.checkCancellation()
    store(catalog, for: provider)
    return catalog
  }

  /// Explicit listings replace the cache; an older background fetch must
  /// never overwrite the catalog the person just saw.
  func store(_ catalog: [ModelDescriptor], for provider: ProviderID) {
    lock.withLock {
      models[provider] = catalog
      pending.removeValue(forKey: provider)?.cancel()
      retryAfter[provider] = nil
    }
  }

  func model(_ id: String, provider: ProviderID) -> ModelDescriptor? {
    lock.withLock { models[provider]?.first(where: { $0.id == id }) }
  }

  func modelIDs(for provider: ProviderID) -> Set<String> {
    lock.withLock { Set(models[provider]?.map(\.id) ?? []) }
  }

  func cancel() {
    lock.withLock {
      for task in pending.values { task.cancel() }
      pending.removeAll()
    }
  }

  /// The same provider ID can point at a different endpoint in another chat.
  func invalidate() {
    lock.withLock {
      for task in pending.values { task.cancel() }
      pending.removeAll()
      models.removeAll()
      retryAfter.removeAll()
    }
  }

  func completions(for line: String, runtime: AgentRuntime) -> [String] {
    guard
      let prefix = Self.commandPrefixes.first(where: {
        line.hasPrefix($0)
      })
    else { return [] }
    guard let current = lock.withLock({ currentProvider }) else { return [] }
    let selector = String(line.dropFirst(prefix.count))
    guard !selector.hasPrefix("-"), !selector.contains(where: \.isWhitespace) else { return [] }
    let provider =
      selector.range(of: "::").map {
        ProviderID(String(selector[..<$0.lowerBound]))
      } ?? current
    prefetch(provider, runtime: runtime)
    let catalogs = lock.withLock { models }
    return catalogs.flatMap { id, catalog in
      catalog.flatMap { model in
        let qualified = prefix + id.rawValue + "::" + model.id
        return id == current ? [prefix + model.id, qualified] : [qualified]
      }
    }
  }

  private func prefetch(_ provider: ProviderID, runtime: AgentRuntime) {
    lock.withLock {
      guard models[provider] == nil, pending[provider] == nil,
        retryAfter[provider].map({ $0 <= Date() }) ?? true
      else { return }
      pending[provider] = Task { [weak self] in
        let result: Result<[ModelDescriptor], Error>
        do {
          result = .success(try await runtime.availableModels(provider: provider))
        } catch {
          result = .failure(error)
        }
        if let self {
          try self.lock.withLock {
            try Task.checkCancellation()
            self.pending[provider] = nil
            switch result {
            case .success(let catalog):
              self.models[provider] = catalog
            case .failure:
              // Silent discovery failures must not cause a request per keypress.
              self.retryAfter[provider] = Date().addingTimeInterval(30)
            }
          }
        }
        return try result.get()
      }
    }
  }
}
