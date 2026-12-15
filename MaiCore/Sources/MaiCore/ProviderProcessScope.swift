import Foundation

/// Agent providers register their native children in the same process table.
public struct ProviderProcessScope: Sendable {
  @TaskLocal public static var current: ProviderProcessScope?
  public let supervisor: AgentSupervisor
  public let context: AgentEventContext
  public let provider: ProviderID
  public let emit: AgentEventHandler
  private let diagnostic: @Sendable (String, [String: JSONValue]) async -> Void
  private let tracksActivity: Bool

  public init(supervisor: AgentSupervisor, context: AgentEventContext, provider: ProviderID,
    emit: @escaping AgentEventHandler, tracksActivity: Bool = true,
    diagnostic: @escaping @Sendable (String, [String: JSONValue]) async -> Void = { _, _ in }) {
    self.supervisor = supervisor
    self.context = context
    self.provider = provider
    self.emit = emit
    self.tracksActivity = tracksActivity
    self.diagnostic = diagnostic
  }

  public func reportTransport(_ phase: String, details: [String: JSONValue] = [:], activity: String? = nil) async {
    await diagnostic(phase, details)
    if tracksActivity, let activity, let pid = context.pid { await supervisor.note(pid, activity: activity) }
  }
}
