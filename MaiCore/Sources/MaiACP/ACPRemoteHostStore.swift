import Foundation
import MaiCore

/// Portable host bookmarks. Credentials are separate private files, so the
/// ordinary agent configuration contains only a token-file reference.
public struct ACPRemoteHost: Codable, Identifiable, Equatable, Sendable {
  public var id: UUID
  public var name: String
  public var url: URL
  public var cwd: String
  public var connectionProtocol: ACPRemoteProtocol?
  public var backend: RemoteAgentBackend?
  public var agentAccess: Bool?
  public var providerID: String { "remote." + id.uuidString.lowercased() }
}

public struct ACPRemoteHostStore: Sendable {
  public let directory: URL
  public init(directory: URL) { self.directory = directory }
  private var index: URL { directory.appendingPathComponent("hosts.json") }

  public func hosts() throws -> [ACPRemoteHost] {
    guard FileManager.default.fileExists(atPath: index.path) else { return [] }
    return try JSONDecoder().decode([ACPRemoteHost].self, from: Data(contentsOf: index))
  }

  public func host(_ name: String) throws -> ACPRemoteHost {
    let matches = try hosts().filter {
      $0.name.caseInsensitiveCompare(name) == .orderedSame
        || $0.id.uuidString.caseInsensitiveCompare(name) == .orderedSame
    }
    guard matches.count == 1, let host = matches.first else {
      throw JSONRPCError.invalidParams(
        "Unknown remote host '\(name)'. /remote list shows paired hosts.")
    }
    return host
  }

  public func tokenFile(for host: ACPRemoteHost) -> URL {
    directory.appendingPathComponent(host.id.uuidString.lowercased() + ".token")
  }

  public func setAgentAccess(_ enabled: Bool, for host: ACPRemoteHost) throws {
    let lock = try ACPFileLock(url: directory.appendingPathComponent("hosts.lock"), wait: true)
    defer { withExtendedLifetime(lock) {} }
    var hosts = try hosts()
    guard let index = hosts.firstIndex(where: { $0.id == host.id }) else {
      throw JSONRPCError.invalidParams("Unknown remote host")
    }
    hosts[index].agentAccess = enabled
    try ACPStateFiles.write(hosts, to: self.index)
  }

  public func sessionFile(for host: ACPRemoteHost) -> URL {
    directory.appendingPathComponent(host.id.uuidString.lowercased() + ".sessions.json")
  }

  public func rename(_ host: ACPRemoteHost, to name: String) throws {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
      throw JSONRPCError.invalidParams("Enter a host name without control characters")
    }
    let lock = try ACPFileLock(url: directory.appendingPathComponent("hosts.lock"), wait: true)
    defer { withExtendedLifetime(lock) {} }
    var hosts = try hosts()
    guard let index = hosts.firstIndex(where: { $0.id == host.id }) else {
      throw JSONRPCError.invalidParams("Unknown remote host")
    }
    guard !hosts.contains(where: { $0.id != host.id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
      throw JSONRPCError.invalidParams("A different host is already named '\(name)'")
    }
    hosts[index].name = name
    try ACPStateFiles.write(hosts, to: self.index)
  }

  /// Edit a saved connection without changing its identity or credentials.
  public func update(_ host: ACPRemoteHost, name: String, url: URL, cwd: String, agentAccess: Bool) throws {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
      throw JSONRPCError.invalidParams("Enter a host name without control characters")
    }
    let lock = try ACPFileLock(url: directory.appendingPathComponent("hosts.lock"), wait: true)
    defer { withExtendedLifetime(lock) {} }
    var hosts = try hosts()
    guard let position = hosts.firstIndex(where: { $0.id == host.id }) else {
      throw JSONRPCError.invalidParams("Unknown remote host")
    }
    guard !hosts.contains(where: { $0.id != host.id && ($0.name.caseInsensitiveCompare(name) == .orderedSame || $0.url == url) }) else {
      throw JSONRPCError.invalidParams("A different host already uses this name or endpoint")
    }
    var connection = try self.connection(for: hosts[position])
    connection.name = name
    connection.url = url
    connection.cwd = cwd
    _ = try connection.makeSession()
    hosts[position].name = name
    hosts[position].url = url
    hosts[position].cwd = cwd
    hosts[position].agentAccess = agentAccess
    try ACPStateFiles.write(hosts, to: index)
  }

  /// Forgets this client's bookmark and credentials, without deleting remote data.
  public func remove(_ host: ACPRemoteHost) throws {
    let lock = try ACPFileLock(url: directory.appendingPathComponent("hosts.lock"), wait: true)
    defer { withExtendedLifetime(lock) {} }
    var hosts = try hosts()
    hosts.removeAll { $0.id == host.id }
    try ACPStateFiles.write(hosts, to: index)
    for file in [tokenFile(for: host), sessionFile(for: host)] where FileManager.default.fileExists(atPath: file.path) {
      try FileManager.default.removeItem(at: file)
    }
  }

  @discardableResult
  public func pair(_ profile: ACPRemoteConnection, name: String? = nil) throws -> ACPRemoteHost {
    try profile.validate()
    return try pair(RemoteHostConnection(profile), name: name)
  }

  @discardableResult
  public func pair(_ profile: RemoteHostConnection, name requestedName: String? = nil) throws -> ACPRemoteHost {
    _ = try profile.makeSession()
    var name = (requestedName ?? profile.name).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty,
      !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else {
      throw JSONRPCError.invalidParams("Enter a host name without control characters")
    }
    try ACPStateFiles.createDirectory(directory)
    let lock = try ACPFileLock(url: directory.appendingPathComponent("hosts.lock"), wait: true)
    defer { withExtendedLifetime(lock) {} }
    var hosts = try hosts()
    let existing = hosts.firstIndex { $0.url == profile.url }
    func taken(_ candidate: String) -> Bool {
      hosts.contains { $0.url != profile.url && $0.name.caseInsensitiveCompare(candidate) == .orderedSame }
    }
    // A Forwiroh peer ID identifies the machine. Its advertised name may be shared.
    if requestedName == nil, profile.url.scheme == "forwiroh" {
      if let existing {
        name = hosts[existing].name
      } else {
        let base = name
        var suffix = 2
        while taken(name) {
          name = "\(base)-\(suffix)"
          suffix += 1
        }
      }
    }
    guard !taken(name) else {
      throw JSONRPCError.invalidParams(
        "A different host is already named '\(name)'. Supply another name after the profile.")
    }
    let host = ACPRemoteHost(
      id: existing.map { hosts[$0].id } ?? UUID(), name: name,
      url: profile.url, cwd: profile.cwd, connectionProtocol: profile.connectionProtocol, backend: profile.backend,
      agentAccess: existing.map { hosts[$0].agentAccess } ?? nil)
    try Data(profile.token.utf8).write(to: tokenFile(for: host), options: .atomic)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: tokenFile(for: host).path)
    if let existing { hosts[existing] = host } else { hosts.append(host) }
    try ACPStateFiles.write(hosts, to: index)
    return host
  }

  public func connection(for host: ACPRemoteHost) throws -> RemoteHostConnection {
    let token = try String(contentsOf: tokenFile(for: host), encoding: .utf8)
    if host.backend == .openCode {
      return .init(try OpenCodeConnection(name: host.name, url: host.url, token: token, cwd: host.cwd))
    }
    return .init(try ACPRemoteConnection(name: host.name, url: host.url, token: token, cwd: host.cwd,
      connectionProtocol: host.connectionProtocol))
  }

  public func provider(for host: ACPRemoteHost) -> ConfiguredProvider {
    .init(
      id: host.providerID, kind: "acp", displayName: host.name,
      options: [
        "backend": .string((host.backend ?? .acp).rawValue),
        "url": .string(host.url.absoluteString), "remoteCwd": .string(host.cwd),
        "tokenFile": .string(tokenFile(for: host).path),
        "sessionFile": .string(sessionFile(for: host).path),
        "permission": .string("reject"), "readClientFiles": .bool(false),
      ])
  }
}
