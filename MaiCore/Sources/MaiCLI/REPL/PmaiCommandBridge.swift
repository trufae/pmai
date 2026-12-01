import Foundation
import MaiCore

extension MaiCLI {
  struct PmaiToolChanges {
    var profile: SessionProfile?
    var configuration: MaiConfiguration?
    var configurationChanged: Bool
    var catalogs: [MCPServerCatalog]?

    func apply(
      to session: inout REPLSession, configuration: inout MaiConfiguration?,
      catalogs: inout [MCPServerCatalog]
    ) {
      if let profile { session.profile = profile }
      if configurationChanged { configuration = self.configuration }
      if let updated = self.catalogs { catalogs = updated }
    }
  }

  /// Profile changes from a model belong to its own chat. Provider
  /// configuration and MCP catalogs are shared across the terminal.
  final class PmaiCommandBridge: @unchecked Sendable {
    struct State {
      var session: REPLSession
      var configuration: MaiConfiguration?
      var catalogs: [MCPServerCatalog]
      var chatProcess: AgentPID?
    }

    private let lock = NSLock()
    private var sessions: [UUID: (REPLSession, AgentPID?)] = [:]
    private var latestChat: UUID?
    private var configuration: MaiConfiguration?
    private var catalogs: [MCPServerCatalog] = []
    private var profiles: [UUID: SessionProfile] = [:]
    private var configurationChanged = false
    private var catalogsChanged = false

    func begin() -> State? {
      lock.withLock {
        let id = REPLChatScope.id ?? sessions.first {
          $0.value.0.sessionID == AgentExecutionScope.current?.sessionID
        }?.key ?? latestChat
        guard let id, let (savedSession, process) = sessions[id] else { return nil }
        var session = savedSession
        if let profile = profiles[id] { session.profile = profile }
        return State(session: session, configuration: configuration, catalogs: catalogs, chatProcess: process)
      }
    }

    func finish(
      from original: State, session: REPLSession, configuration: MaiConfiguration?,
      catalogs: [MCPServerCatalog]
    ) {
      lock.withLock {
        let id = original.session.id
        if original.session.profile.agentDefinition != session.profile.agentDefinition {
          profiles[id] = session.profile
          if var existing = sessions[id]?.0 {
            existing.profile = session.profile
            sessions[id]?.0 = existing
          }
        }
        if configuration != original.configuration {
          self.configuration = configuration
          configurationChanged = true
        }
        if catalogs != original.catalogs {
          self.catalogs = catalogs
          catalogsChanged = true
        }
      }
    }

    func sync(
      session: REPLSession, configuration: MaiConfiguration?, catalogs: [MCPServerCatalog],
      chatProcess: AgentPID?
    ) {
      lock.withLock {
        sessions[session.id] = (session, chatProcess)
        latestChat = session.id
        if !configurationChanged { self.configuration = configuration }
        if !catalogsChanged { self.catalogs = catalogs }
      }
    }

    func takeChanges(for id: UUID) -> PmaiToolChanges? {
      lock.withLock {
        let profile = profiles.removeValue(forKey: id)
        guard profile != nil || configurationChanged || catalogsChanged else { return nil }
        defer {
          configurationChanged = false
          catalogsChanged = false
        }
        return PmaiToolChanges(profile: profile, configuration: configuration,
          configurationChanged: configurationChanged, catalogs: catalogsChanged ? catalogs : nil)
      }
    }
  }
}
