import MaiCore

/// Shared entry point for the terminal executable and the Mac app's ACP worker.
public enum MaiCLI {
  static let version = MaiCoreRelease.version

  public static func main() async {
    await run()
  }
}
