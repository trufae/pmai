import Foundation
import MaiCore

public struct WorkspaceGitActivity: Codable, Identifiable, Sendable {
  public let id: UUID
  public let checkout: String
  public let agent: String
  public let title: String
  public let conversationID: String
}

#if !os(iOS)
/// Git stores separate administrative directories for linked worktrees.
/// Keeping the lease there makes it common to CLI and ACP workers on the host.
public final class WorkspaceGitRun: @unchecked Sendable {
  private let file: URL
  private let lockFile: URL
  // Only released explicitly during deinit, so the sidecar can be deleted on Windows.
  private var recordLease: MaiFileLock?
  private let checkoutLease: MaiFileLock

  fileprivate init(file: URL, lockFile: URL, recordLease: MaiFileLock, checkoutLease: MaiFileLock) {
    self.file = file
    self.lockFile = lockFile
    self.recordLease = recordLease
    self.checkoutLease = checkoutLease
  }

  deinit {
    try? FileManager.default.removeItem(at: file)
    recordLease = nil
    try? FileManager.default.removeItem(at: lockFile)
  }
}

extension LocalGitWorkspace {
  public func registerRun(agent: String, title: String, conversationID: String) throws -> WorkspaceGitRun? {
    guard let metadata = try? administrativeDirectory(), let root = try? checkoutRoot() else { return nil }
    let checkoutLease: MaiFileLock
    do { checkoutLease = try MaiFileLock(url: metadata.appendingPathComponent("pmai-checkout.lock"), wait: false, shared: true) }
    catch MaiFileLockError.busy { throw JSONRPCError.invalidParams("A Git operation is updating this checkout. Try again when it finishes.") }
    catch { return nil }
    let directory = metadata.appendingPathComponent("pmai-activity", isDirectory: true)
    let activity = WorkspaceGitActivity(id: UUID(), checkout: root, agent: agent,
      title: AgentProcessInfo.oneLine(title, limit: 80), conversationID: conversationID)
    let file = directory.appendingPathComponent(activity.id.uuidString + ".json")
    let lockFile = file.appendingPathExtension("lock")
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let recordLease = try MaiFileLock(url: lockFile, wait: false)
      try ACPStateFiles.write(activity, to: file)
      return WorkspaceGitRun(file: file, lockFile: lockFile, recordLease: recordLease, checkoutLease: checkoutLease)
    } catch {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: lockFile)
      return nil
    }
  }

  package func checkoutChangeLease(activityError: String, removing: Bool = false) throws -> MaiFileLock {
    guard let metadata = try administrativeDirectory() else {
      throw JSONRPCError.invalidParams("Choose a Git checkout.")
    }
    do {
      return try MaiFileLock(url: metadata.appendingPathComponent("pmai-checkout.lock"), wait: false,
        allowDeletion: removing)
    }
    catch MaiFileLockError.busy {
      throw JSONRPCError.invalidParams(activityError)
    }
  }

  public func activeRuns() throws -> [WorkspaceGitActivity] {
    guard let metadata = try administrativeDirectory() else { return [] }
    let directory = metadata.appendingPathComponent("pmai-activity", isDirectory: true)
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      .compactMap { file in
        guard file.pathExtension == "json",
          let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { return nil }
        let lockFile = file.appendingPathExtension("lock")
        do {
          do {
            let expired = try MaiFileLock(url: lockFile, wait: false)
            withExtendedLifetime(expired) {
              try? FileManager.default.removeItem(at: file)
            }
          }
          try? FileManager.default.removeItem(at: lockFile)
          return nil
        } catch MaiFileLockError.busy {
          guard let data = try? Data(contentsOf: file),
            let activity = try? JSONDecoder().decode(WorkspaceGitActivity.self, from: data),
            activity.id == id else { return nil }
          return activity
        }
      }
  }
}
#endif
