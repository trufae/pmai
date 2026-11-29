import Foundation
import MaiCore

/// Model discovery never waits on the input thread. Tab reads the latest
/// catalog, including a /models result that arrived while editing this line.
final class REPLModelCatalog: @unchecked Sendable {
  static let taskPrefixes = ["compact", "tool", "approval", "btw"].map { "/model -\($0) " }
  static let commandPrefixes = ["/model -chat "] + taskPrefixes + ["/model "]

  private let lock = NSLock()
  private var currentProvider: ProviderID = .openAI
  private var models: [ProviderID: [ModelDescriptor]] = [:]
  private var pending: [ProviderID: Task<Void, Never>] = [:]
  private var retryAfter: [ProviderID: Date] = [:]

  func select(_ provider: ProviderID) {
    lock.withLock { currentProvider = provider }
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
    let current = lock.withLock { currentProvider }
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
        let catalog = try? await runtime.availableModels(provider: provider)
        guard !Task.isCancelled, let self else { return }
        self.lock.withLock {
          guard self.pending.removeValue(forKey: provider) != nil else { return }
          if let catalog {
            self.models[provider] = catalog
          } else {
            // Silent discovery failures must not cause a request per keypress.
            self.retryAfter[provider] = Date().addingTimeInterval(30)
          }
        }
      }
    }
  }
}
