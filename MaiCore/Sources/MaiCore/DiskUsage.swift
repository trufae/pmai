import Foundation

#if canImport(Android)
  import Android
#elseif canImport(Musl)
  import Musl
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

public enum DiskUsage {
  /// Count allocated blocks without following symlinks or counting hard
  /// links to the same file more than once.
  public static func allocatedBytes(at directory: URL, skipping directories: Set<String> = []) -> Int64? {
    let manager = FileManager.default
    guard let attributes = try? manager.attributesOfItem(atPath: directory.path) else { return nil }
    var bytes: Int64 = 0
    var seen = Set<String>()
    func add(_ url: URL) -> Bool {
      #if os(Windows)
        guard let values = try? url.resourceValues(forKeys: [
          .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey,
        ]), let size = values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize
        else { return false }
        bytes += Int64(size)
      #else
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        if info.st_nlink > 1,
          !seen.insert("\(info.st_dev):\(info.st_ino)").inserted { return true }
        bytes += Int64(info.st_blocks) * 512
      #endif
      return true
    }
    guard add(directory) else { return nil }
    if attributes[.type] as? FileAttributeType == .typeDirectory {
      var failed = false
      guard let entries = manager.enumerator(
        at: directory, includingPropertiesForKeys: nil,
        errorHandler: { _, _ in failed = true; return false }) else { return nil }
      for case let url as URL in entries {
        guard !Task.isCancelled else { return nil }
        if directories.contains(url.path) { entries.skipDescendants() }
        else if !add(url) { return nil }
      }
      guard !failed else { return nil }
    }
    return bytes
  }
}
