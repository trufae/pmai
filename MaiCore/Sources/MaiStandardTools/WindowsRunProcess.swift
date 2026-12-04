#if os(Windows)
import Foundation
import MaiCore
import WinSDK

/// Launches a native process with an explicit list of inherited handles.
package final class WindowsRunProcess: @unchecked Sendable {
  private static let launchLock = NSLock()
  private let lock = NSLock()
  private let executable: URL
  private let arguments: [String]
  private let environment: [String: String]
  let currentDirectoryURL: URL?
  private let input: FileHandle
  private let output: FileHandle
  private let errors: FileHandle
  private let parentHandles: [FileHandle]
  private let manageProcessTree: Bool
  private let quoteCmdCommand: Bool
  private var handle: HANDLE?
  private var job: WindowsRunJob?
  private var pid: Int32 = 0
  private var status: Int32 = -1
  private var running = false
  var terminationHandler: (@Sendable (WindowsRunProcess) -> Void)?

  package init(executable: URL, arguments: [String], directory: URL, environment: [String: String],
    input: FileHandle, output: FileHandle, errors: FileHandle, parentHandles: [FileHandle],
    manageProcessTree: Bool = true, quoteCmdCommand: Bool = true) {
    self.executable = executable
    self.arguments = arguments
    self.currentDirectoryURL = directory
    self.environment = LocalProcess.mergedEnvironment(environment)
    self.input = input
    self.output = output
    self.errors = errors
    self.parentHandles = parentHandles
    self.manageProcessTree = manageProcessTree
    self.quoteCmdCommand = quoteCmdCommand
  }

  deinit { if let handle { CloseHandle(handle) } }

  var processIdentifier: Int32 { lock.withLock { pid } }
  var terminationStatus: Int32 { lock.withLock { status } }
  package var isRunning: Bool { lock.withLock { running } }

  package func terminate() {
    lock.withLock {
      if let job { job.terminate() }
      else if running, let handle {
        _ = TerminateProcess(handle, 143)  // Match the CLI's exit status for SIGTERM.
      }
    }
  }

  package func run() throws {
    let job = manageProcessTree ? try WindowsRunJob() : nil
    let info: PROCESS_INFORMATION = try Self.launchLock.withLock {
      let null = "NUL".withCString(encodedAs: UTF16.self) {
        CreateFileW($0, DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE),
          nil, DWORD(OPEN_EXISTING), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
      }
      guard let null, null != INVALID_HANDLE_VALUE else { throw Self.lastError() }
      defer { CloseHandle(null) }
      let handles = [input, output, errors].map { file in
        if file === FileHandle.nullDevice { return null }
        let handle = file._handle
        return handle == INVALID_HANDLE_VALUE || Int(bitPattern: handle) == -2 ? null : handle
      }
      var inherited = Array(Set(handles))
      var originalFlags: [(HANDLE, DWORD)] = []
      defer { for (handle, flags) in originalFlags { _ = SetHandleInformation(handle, DWORD(HANDLE_FLAG_INHERIT), flags) } }
      for handle in inherited {
        var flags: DWORD = 0
        guard GetHandleInformation(handle, &flags) else { throw Self.lastError() }
        originalFlags.append((handle, flags))
        guard SetHandleInformation(handle, DWORD(HANDLE_FLAG_INHERIT), DWORD(HANDLE_FLAG_INHERIT)) else {
          throw Self.lastError()
        }
      }
      var bytes: SIZE_T = 0
      _ = InitializeProcThreadAttributeList(nil, 1, 0, &bytes)
      let attributes = UnsafeMutableRawPointer.allocate(byteCount: Int(bytes), alignment: MemoryLayout<UInt>.alignment)
      defer { attributes.deallocate() }
      var startup = STARTUPINFOEXW()
      startup.StartupInfo.cb = DWORD(MemoryLayout<STARTUPINFOEXW>.size)
      startup.StartupInfo.dwFlags = DWORD(STARTF_USESTDHANDLES)
      startup.StartupInfo.hStdInput = handles[0]
      startup.StartupInfo.hStdOutput = handles[1]
      startup.StartupInfo.hStdError = handles[2]
      startup.lpAttributeList = OpaquePointer(attributes)
      guard InitializeProcThreadAttributeList(startup.lpAttributeList, 1, 0, &bytes) else { throw Self.lastError() }
      return try inherited.withUnsafeMutableBufferPointer { allowed in
        defer { DeleteProcThreadAttributeList(startup.lpAttributeList) }
        guard UpdateProcThreadAttribute(startup.lpAttributeList, 0, 0x20002, // PROC_THREAD_ATTRIBUTE_HANDLE_LIST
          allowed.baseAddress, SIZE_T(allowed.count * MemoryLayout<HANDLE>.stride), nil, nil) else {
          throw Self.lastError()
        }
        let path = Self.path(executable)
        var command = Array(Self.commandLine(path, arguments: arguments, quoteCmdCommand: quoteCmdCommand).utf16) + [0]
        var variables = Array(environment.keys.sorted { $0.uppercased() < $1.uppercased() }
          .map { "\($0)=\(environment[$0]!)\0" }.joined().utf16) + [0]
        let directory = currentDirectoryURL.map(Self.path) ?? FileManager.default.currentDirectoryPath
        var info = PROCESS_INFORMATION()
        let success = path.withCString(encodedAs: UTF16.self) { executable in
          command.withUnsafeMutableBufferPointer { command in
            variables.withUnsafeMutableBufferPointer { variables in
              directory.withCString(encodedAs: UTF16.self) { directory in
                CreateProcessW(executable, command.baseAddress, nil, nil, true,
                  DWORD(CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT | EXTENDED_STARTUPINFO_PRESENT),
                  UnsafeMutableRawPointer(variables.baseAddress!), directory, &startup.StartupInfo, &info)
              }
            }
          }
        }
        guard success else { throw Self.lastError() }
        return info
      }
    }
    let processHandle = info.hProcess!
    let threadHandle = info.hThread!
    defer { CloseHandle(threadHandle) }
    do {
      // Attach before resuming so the child cannot spawn descendants outside the job.
      try job?.attach(process: processHandle)
      lock.withLock {
        self.job = job
        handle = processHandle
        pid = Int32(bitPattern: info.dwProcessId)
        running = true
      }
      guard ResumeThread(threadHandle) != DWORD.max else { throw Self.lastError() }
    } catch {
      _ = TerminateProcess(processHandle, 1)
      _ = WaitForSingleObject(processHandle, DWORD(INFINITE))
      if handle == nil { CloseHandle(processHandle) }
      throw error
    }
    for parent in parentHandles { try? parent.close() }
    if let terminationHandler {
      let thread = Thread { [self] in
        _ = waitForExit()
        terminationHandler(self)
      }
      thread.name = "pmai-run-wait"
      thread.start()
    }
  }

  package func waitForExit() -> Int32 {
    let process = lock.withLock { handle! }
    _ = WaitForSingleObject(process, DWORD(INFINITE))
    var code: DWORD = 1
    _ = GetExitCodeProcess(process, &code)
    return lock.withLock {
      status = Int32(bitPattern: code)
      running = false
      return status
    }
  }

  private static func path(_ url: URL) -> String {
    url.withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? url.path
  }

  private static func lastError() -> NSError {
    NSError(domain: "NSWin32ErrorDomain", code: Int(GetLastError()))
  }

  private static func commandLine(_ executable: String, arguments: [String], quoteCmdCommand: Bool) -> String {
    // cmd parses the text after /c itself, using outer quotes rather than the
    // C runtime's backslash-quote escaping used by native executable arguments.
    if quoteCmdCommand,
      URL(fileURLWithPath: executable).deletingPathExtension().lastPathComponent.lowercased() == "cmd",
      let index = arguments.firstIndex(where: { $0.lowercased() == "/c" }) {
      let command = Array(arguments.dropFirst(index + 1))
      let source = command.count == 1 && !FileManager.default.fileExists(atPath: command[0])
        ? command[0] : command.map(quote).joined(separator: " ")
      return ([executable] + Array(arguments[...index])).map(quote).joined(separator: " ")
        + " \"" + source + "\""
    }
    return ([executable] + arguments).map(quote).joined(separator: " ")
  }

  private static func quote(_ value: String) -> String {
    if !value.isEmpty, !value.contains(where: { " \t\n\"".contains($0) }) { return value }
    var result = "\""
    var backslashes = 0
    for character in value {
      if character == "\\" { backslashes += 1; continue }
      result += String(repeating: "\\", count: backslashes * (character == "\"" ? 2 : 1))
      if character == "\"" { result += "\\" }
      result.append(character)
      backslashes = 0
    }
    return result + String(repeating: "\\", count: backslashes * 2) + "\""
  }
}
#endif
