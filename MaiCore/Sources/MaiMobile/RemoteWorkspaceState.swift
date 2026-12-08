import Foundation
import MaiACP
import MaiStandardTools
import Observation

enum MobileRemoteDisk {
  static let queue = DispatchQueue(label: "io.github.trufae.mai.mobile-remote-cache", qos: .utility)

  static func run<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      queue.async { continuation.resume(with: Result(catching: operation)) }
    }
  }

  static func remove(_ path: String) {
    guard !path.isEmpty else { return }
    queue.async { try? FileManager.default.removeItem(atPath: path) }
  }
}

struct MobileWorkspaceLocation: Equatable {
  let hostID: String
  let cwd: String
  let chatID: String
}

/// File/console work has its own connection and cancellation scope; chat stays usable.
@MainActor @Observable final class RemoteWorkspaceState {
  private let directory: URL
  private var key = ""
  private(set) var location: MobileWorkspaceLocation?
  private var profile: RemoteHostConnection?
  private var preparation: Task<Void, Error>?
  private var connection: WorkspaceConnection?
  private var console: WorkspaceConnection?
  private var fileOperation: Task<Void, Never>?
  private var terminalOperation: Task<Void, Never>?
  private var generation = 0
  private var terminalURL: URL?
  private var terminalLoad: Task<Void, Never>?
  private var buffer = RemoteTerminalBuffer()
  private var entries: [WorkspaceFileEntry] = []
  private var root = ""
  private var path = "."
  private var nextOffset: Int?
  private var writeEnabled = false
  private var filePath = ""
  private var previewPath = ""
  private var previewText: String?
  private var downloadPath = ""
  var busy = false
  var running = false
  var error = ""
  var showHidden = false
  private var consoleVisible = false
  private var filesVisible = false
  let review = RemoteWorkspaceReview()

  init(directory: URL) { self.directory = directory }

  func configure(_ location: MobileWorkspaceLocation, profile: RemoteHostConnection, preparation: Task<Void, Error>? = nil) {
    let hostID = location.hostID, cwd = location.cwd
    let nextKey = [hostID, profile.url.absoluteString, cwd].joined(separator: "\n")
    if key == nextKey {
      self.location = location
      return
    }
    close()
    key = nextKey
    self.location = location
    var profile = profile
    profile.cwd = cwd
    self.profile = profile
    self.preparation = preparation
    root = cwd
    path = cwd
    if let id = UUID(uuidString: hostID) {
      let url = RemoteTerminalBuffer.fileURL(hostID: id, endpoint: profile.url, cwd: cwd,
        directory: directory.appendingPathComponent("terminals"))
      terminalURL = url
      let attempt = generation
      terminalLoad = Task { [weak self] in
        let history = try? await MobileRemoteDisk.run { RemoteTerminalBuffer.load(from: url) }
        guard let self, generation == attempt, !Task.isCancelled else { return }
        if let history { buffer = history }
        terminalLoad = nil
      }
    }
  }

  private func load(_ directory: String, append: Bool = false, connection: WorkspaceConnection) async throws {
    let result = try await connection.request(.init(.list, path: directory,
      offset: append ? nextOffset ?? 0 : 0, limit: 200, showHidden: showHidden))
    try Task.checkCancellation()
    guard let listing = result.listing else { throw WorkspaceFileError("Invalid directory listing.") }
    entries = append ? entries + listing.entries : listing.entries
    root = listing.root
    path = listing.path
    nextOffset = listing.nextOffset
    writeEnabled = listing.writeEnabled
  }

  func browse(_ directory: String, append: Bool = false) {
    run { connection in
      try await self.load(directory, append: append, connection: connection)
      self.previewPath = ""
      self.previewText = nil
      MobileRemoteDisk.remove(self.filePath)
      self.filePath = ""
    }
  }

  func more() { if nextOffset != nil { browse(path, append: true) } }
  func up() { if !root.isEmpty, path != root { browse(URL(fileURLWithPath: path).deletingLastPathComponent().path) } }
  func hidden(_ enabled: Bool) { showHidden = enabled; browse(path) }

  func open(_ path: String, archive: Bool = false) {
    run { connection in
      if archive && !path.lowercased().hasSuffix(".xdc") { throw WorkspaceFileError("Choose a .xdc archive.") }
      let data = try await connection.read(path, maximumSize: 32_000_000)
      try Task.checkCancellation()
      let folder = self.directory.appendingPathComponent("downloads")
      let name = URL(fileURLWithPath: path).lastPathComponent
      guard !name.isEmpty, name != ".", name != "..", !name.contains("\\") else {
        throw WorkspaceFileError("Invalid filename.")
      }
      let output = folder.appendingPathComponent(UUID().uuidString + "-" + name)
      let preview = try await MobileRemoteDisk.run {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: output, options: .atomic)
        return archive || data.count > 1_000_000 || data.contains(0) ? nil : String(data: data, encoding: .utf8)
      }
      if Task.isCancelled {
        MobileRemoteDisk.remove(output.path)
        throw CancellationError()
      }
      if archive { self.downloadPath = output.path }
      else {
        MobileRemoteDisk.remove(self.filePath)
        self.filePath = output.path
        self.previewPath = path
        self.previewText = preview
      }
    }
  }

  func save(_ text: String) {
    guard writeEnabled, previewText != nil, !previewPath.isEmpty else { return }
    let path = previewPath
    let url = URL(fileURLWithPath: filePath)
    run { connection in
      let data = await Task.detached { Data(text.utf8) }.value
      try await connection.write(path, data: data)
      try Task.checkCancellation()
      try await MobileRemoteDisk.run { try data.write(to: url, options: .atomic) }
      try Task.checkCancellation()
      self.previewText = text
    }
  }

  func mkdir(_ name: String) {
    guard writeEnabled, !name.isEmpty, name != ".", name != "..",
      !name.contains("/"), !name.contains("\\"), !name.contains("\0") else { return }
    let destination = URL(fileURLWithPath: path).appendingPathComponent(name).path
    run { connection in
      _ = try await connection.request(.init(.mkdir, path: destination))
      try await self.load(self.path, connection: connection)
    }
  }

  func upload(_ source: String, name: String, destinationDirectory: String) {
    let rejection: String?
    if path != destinationDirectory || profile == nil {
      rejection = "The destination folder changed. Choose the file again from the folder you want."
    } else if busy {
      rejection = "Wait for the current file operation to finish, then choose the file again."
    } else if !writeEnabled {
      rejection = "This workspace is read only."
    } else if name.isEmpty || name == "." || name == ".." ||
      name.contains("/") || name.contains("\\") || name.contains("\0") {
      rejection = "Choose a file with a valid name."
    } else {
      rejection = nil
    }
    if let rejection {
      MobileRemoteDisk.remove(source)
      error = rejection
      return
    }
    let destination = URL(fileURLWithPath: destinationDirectory).appendingPathComponent(name).path
    run(onFinish: { MobileRemoteDisk.remove(source) }) { connection in
      let url = URL(fileURLWithPath: source)
      let data = try await MobileRemoteDisk.run {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
        guard size <= 32_000_000 else { throw WorkspaceFileError("Files are limited to 32 MB.") }
        return try Data(contentsOf: url)
      }
      try await connection.write(destination, data: data, overwrite: false)
      try await self.load(self.path, connection: connection)
    }
  }

  func consumeDownload() {
    MobileRemoteDisk.remove(downloadPath)
    downloadPath = ""
  }

  private func run(onFinish: (() -> Void)? = nil, _ body: @escaping @MainActor (WorkspaceConnection) async throws -> Void) {
    guard !busy, let profile else { return }
    busy = true
    error = ""
    let attempt = generation
    fileOperation = Task {
      defer { onFinish?() }
      do {
        if profile.backend != .openCode { try await preparation?.value }
        try Task.checkCancellation()
        if connection == nil { connection = try profile.workspace() }
        try await body(connection!)
      } catch {
        guard generation == attempt else { return }
        if !Task.isCancelled { self.error = error.localizedDescription }
        let old = connection
        connection = nil
        await old?.close()
      }
      guard generation == attempt else { return }
      busy = false
      fileOperation = nil
    }
  }

  func execute(_ command: String) {
    let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !running, !command.isEmpty, let profile else { return }
    running = true
    error = ""
    let attempt = generation
    terminalOperation = Task { [self] in
      await waitForTerminalHistory()
      guard generation == attempt else { return }
      if Task.isCancelled {
        running = false
        terminalOperation = nil
        return
      }
      let id = buffer.append(command)
      persist()
      do {
        if profile.backend != .openCode { try await preparation?.value }
        try Task.checkCancellation()
        if console == nil { console = try profile.workspace() }
        let result = try await console!.run(command) { [weak self] output in
          await self?.output(id, text: output, generation: attempt)
        }
        try Task.checkCancellation()
        guard generation == attempt else { return }
        buffer.update(id, output: result.text, isError: result.isError)
      } catch {
        guard generation == attempt else { return }
        let partial = buffer.entries.last?.output ?? ""
        buffer.update(id, output: partial + "\n" + (Task.isCancelled
          ? "[stopped; remote command may still be running]" : error.localizedDescription), isError: true)
        let old = console
        console = nil
        await old?.close()
      }
      guard generation == attempt else { return }
      running = false
      terminalOperation = nil
      persist()
    }
  }

  func waitForTerminalHistory() async { await terminalLoad?.value }

  private func output(_ id: UUID, text: String, generation attempt: Int) {
    guard generation == attempt else { return }
    buffer.update(id, output: text, isError: false, isComplete: false)
  }

  func show(console: Bool) {
    consoleVisible = console
    filesVisible = !console
    review.reset()
  }

  func showReview(_ pane: RemoteWorkspaceReview.Pane) {
    guard let profile else { return }
    filesVisible = false
    consoleVisible = false
    review.load(pane, profile: profile, preparation: preparation)
  }

  func updateTodos(_ request: ACPWorkspaceTodoRequest, requestID: String, chatID: String, client: ACPClient?) {
    guard let profile else { return }
    filesVisible = false
    consoleVisible = false
    review.updateTodos(request, requestID: requestID, chatID: chatID, profile: profile,
      preparation: preparation, client: client)
  }

  func reviewHistory(query: String?) {
    guard let profile else { return }
    review.history(query: query, profile: profile, preparation: preparation)
  }

  func reviewCommit(_ id: String) {
    guard let profile else { return }
    review.showCommit(id, profile: profile, preparation: preparation)
  }

  func reviewWorktree(_ path: String) {
    guard let profile else { return }
    review.showWorktree(path, profile: profile, preparation: preparation)
  }

  func hide() {
    consoleVisible = false
    filesVisible = false
    review.reset()
    stop()
  }

  func stop() { terminalOperation?.cancel() }
  func clear(history: Bool) {
    if let terminalLoad {
      let attempt = generation
      Task {
        await terminalLoad.value
        if generation == attempt { clear(history: history) }
      }
      return
    }
    if history { buffer.clearHistory() }
    else if !running { buffer.clearScrollback() }
    persist()
  }

  private func persist() {
    guard let terminalURL, terminalLoad == nil else { return }
    let snapshot = buffer
    let attempt = generation
    MobileRemoteDisk.queue.async { [weak self] in
      do { try snapshot.save(to: terminalURL) } catch {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
          guard let self, self.generation == attempt else { return }
          self.error = "Could not save terminal history: \(message)"
        }
      }
    }
  }

  func close() {
    generation += 1
    review.reset()
    fileOperation?.cancel()
    terminalOperation?.cancel()
    buffer.interruptPending()
    persist()
    terminalLoad?.cancel()
    terminalLoad = nil
    let files = connection, terminal = console, operation = terminalOperation
    Task {
      await files?.close()
      // Let OpenCode's cancellation handler delete its shell before closing HTTP.
      await operation?.value
      await terminal?.close()
    }
    connection = nil
    console = nil
    fileOperation = nil
    terminalOperation = nil
    profile = nil
    preparation = nil
    key = ""
    location = nil
    terminalURL = nil
    buffer = .init()
    entries = []
    path = "."
    root = ""
    writeEnabled = false
    nextOffset = nil
    previewPath = ""
    previewText = nil
    MobileRemoteDisk.remove(filePath)
    filePath = ""
    busy = false
    running = false
    consoleVisible = false
    filesVisible = false
    error = ""
  }

  var snapshot: [String: Any] {
    ["workspaceHostID": location?.hostID ?? "", "workspaceCwd": location?.cwd ?? "", "workspaceChatID": location?.chatID ?? "",
      "browserPath": path, "browserRoot": root, "workspaceBusy": busy,
      "workspaceError": error, "writeEnabled": writeEnabled, "showHidden": showHidden,
      "workspaceChanges": review.changesSnapshot, "workspaceGit": review.gitSnapshot, "workspaceTodos": review.todosSnapshot,
      "hasMoreFiles": nextOffset != nil, "filePath": filePath,
      "previewPath": previewPath, "previewText": (filesVisible ? previewText : nil) as Any? ?? NSNull(),
      "downloadPath": downloadPath, "terminalRunning": running,
      "terminalHistory": consoleVisible ? buffer.history : [],
      "terminalEntries": (consoleVisible ? buffer.entries : []).map {
        ["id": $0.id.uuidString, "command": $0.command, "output": $0.output ?? "",
          "isError": $0.isError, "isComplete": $0.isComplete] as [String: Any]
      },
      "files": entries.map { ["path": $0.path, "name": $0.name, "directory": $0.isDirectory,
        "size": $0.size] as [String: Any] },
    ]
  }
}
