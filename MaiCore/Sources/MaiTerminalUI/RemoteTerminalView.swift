#if os(iOS)
import MaiACP
import MaiCore
import SwiftTerm
import SwiftUI

private struct RemoteTerminalLocation: Sendable {
  let hostID: UUID
  let endpoint: URL
  let name: String
  let cwd: String
  let open: @MainActor @Sendable (String) async throws -> WorkspaceConnection
  var title: String { "\(name) · \(URL(fileURLWithPath: cwd).lastPathComponent)" }
}

@MainActor
private final class RemoteTerminalController: ObservableObject {
  let id: UUID
  private let archive: RemoteTerminalArchive
  private var cursor: RemoteTerminalArchive.Cursor?
  private var loadedArchive = false
  private var needsRepaint = false
  private var location: RemoteTerminalLocation?

  init(id: UUID, directory: URL) {
    self.id = id
    archive = RemoteTerminalArchive(id: id, directory: directory)
  }

  @Published var status = "Connecting…"
  @Published var error: String?
  weak var view: SwiftTerm.TerminalView?
  private var workspace: WorkspaceConnection?
  private var shell: RemoteTerminalSession?
  private var reader: Task<Void, Never>?
  private var writer: Task<Void, Never>?
  private var retry: Task<Void, Never>?
  private var command = ""
  private var historyCursor = RemoteTerminalHistoryCursor()
  private var fallback = false
  private var running = false
  private var closed = false
  private var ending = false
  private struct Size: Equatable {
    let columns: Int
    let rows: Int
  }
  private var size = Size(columns: TerminalOptions.default.cols, rows: TerminalOptions.default.rows)
  private var shellSize: Size?
  private var buffer = RemoteTerminalBuffer()
  private var historyFile: URL?
  private var outputCursor = ""

  func start(_ location: RemoteTerminalLocation, offline: Bool) {
    guard reader == nil, workspace == nil, !closed else { return }
    self.location = location
    fallback = false
    reader = Task { [self] in
      defer { reader = nil }
      do {
        if !loadedArchive {
          let (savedCursor, transcript) = try await archive.load()
          try Task.checkCancellation()
          cursor = savedCursor
          needsRepaint = savedCursor?.remoteID != nil
          if !transcript.isEmpty {
            view?.resetToInitialState()
            try await replay(transcript)
          }
          loadedArchive = true
        }
        guard !offline else { throw InternetAccessError.offline }
        let workspace = try await location.open(id.uuidString)
        try Task.checkCancellation()
        self.workspace = workspace
        if try await workspace.supportsInteractiveTerminal() {
          var remoteID = cursor?.remoteID
          if remoteID == nil { remoteID = try await workspace.terminalIDs().first }
          let initialSize = size
          let shell: RemoteTerminalSession
          if let remoteID, let attached = try await workspace.attachTerminal(id: remoteID) {
            shell = attached
            if cursor?.remoteID != remoteID { cursor = try await archive.begin(remoteID: remoteID) }
            if needsRepaint {
              // Ask full-screen programs to redraw after reconstructing the view from cached output.
              let columns = initialSize.columns == 1000 ? 999 : initialSize.columns + 1
              try await shell.resize(columns: columns, rows: initialSize.rows)
            }
            try await shell.resize(columns: initialSize.columns, rows: initialSize.rows)
          } else {
            shell = try await workspace.openTerminal(columns: initialSize.columns, rows: initialSize.rows)
            cursor = try await archive.begin(remoteID: shell.id)
            view?.resetToInitialState()
          }
          try Task.checkCancellation()
          needsRepaint = false
          self.shell = shell
          shellSize = initialSize
          status = "Connected"
          if size != initialSize { queueResize() }
          while let current = cursor, !Task.isCancelled {
            let chunk = try await shell.read(after: current.offset)
            try Task.checkCancellation()
            if let next = chunk.offset, next != current.offset + chunk.data.count {
              throw JSONRPCError.internalError("The host returned an invalid terminal output offset.")
            }
            if !chunk.data.isEmpty {
              // The next read acknowledges these bytes. Save them before advancing the cursor.
              cursor = try await archive.append(chunk.data, after: current)
              view?.feed(byteArray: Array(chunk.data)[...])
            }
            try Task.checkCancellation()
            if let code = chunk.exitCode {
              status = "Exited (\(code))"
              await shell.close()
              self.shell = nil
              break
            }
          }
        } else {
          try await loadHistory(location)
          fallback = true
          status = "Command mode"
          feed("\r\nCommand mode: each command starts in \(location.cwd).\r\nInteractive programs require a pmai host with terminal support.\r\n")
          prompt()
        }
      } catch {
        let lost = !(error is JSONRPCError) && RemoteConnectionRecovery.shouldRetry(error)
        if !closed && !Task.isCancelled {
          self.error = lost ? nil : error.localizedDescription
          status = lost ? "Offline" : "Disconnected"
        }
        await workspace?.close()
        workspace = nil
        shell = nil
        if lost && !offline && !closed && !Task.isCancelled {
          retry?.cancel()
          retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, !self.closed else { return }
            self.reconnect(offline: false)
          }
        }
      }
    }
  }

  func resize(columns: Int, rows: Int) {
    guard columns > 0, rows > 0 else { return }
    let newSize = Size(columns: min(1000, columns), rows: min(1000, rows))
    guard newSize != size else { return }
    size = newSize
    queueResize()
  }

  private func queueResize() {
    guard shell != nil else { return }
    enqueue { [weak self] in
      guard let self, let shell = self.shell else { return }
      let size = self.size
      guard size != self.shellSize else { return }
      try await shell.resize(columns: size.columns, rows: size.rows)
      self.shellSize = size
    }
  }

  func send(_ data: Data) {
    guard !closed else { return }
    if let shell { enqueue { try await shell.send(data) } }
    else if fallback { input(data) }
  }

  private func enqueue(_ action: @escaping @MainActor () async throws -> Void) {
    let previous = writer
    writer = Task { [weak self] in
      await previous?.value
      guard let self, !self.closed, !Task.isCancelled else { return }
      do { try await action() } catch {
        if !self.closed { self.error = error.localizedDescription }
      }
    }
  }

  private func input(_ data: Data) {
    if running {
      if data.contains(3) { reader?.cancel() }
      return
    }
    let text = String(decoding: data, as: UTF8.self)
      .replacingOccurrences(of: "\u{1b}[200~", with: "")
      .replacingOccurrences(of: "\u{1b}[201~", with: "")
    if text == "\u{1b}[A" || text == "\u{1b}[B" {
      command = historyCursor.move(text.hasSuffix("A") ? -1 : 1, command: command, history: buffer.history)
      redrawCommand()
      return
    }
    // This mode has no remote line discipline: unsupported control sequences
    // must never become commands, including bracketed-paste delimiters.
    if text.hasPrefix("\u{1b}") { return }
    if text.count > 1, text.contains("\n") || text.contains("\r") {
      let pasted = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
      command.append(pasted)
      feed(pasted)
      return
    }
    for character in text {
      switch character {
      case "\r", "\n":
        feed("\r\n")
        let saved = command
        command = ""
        historyCursor.reset()
        run(saved)
        return
      case "\u{7f}", "\u{8}":
        if !command.isEmpty { command.removeLast(); redrawCommand() }
      case "\u{3}": command = ""; feed("^C\r\n"); prompt()
      case "\u{15}": command = ""; redrawCommand()
      default:
        if !character.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
          command.append(character)
          feed(String(character))
        }
      }
    }
  }

  private func run(_ command: String) {
    guard let workspace, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { prompt(); return }
    let id = buffer.append(command)
    saveHistory()
    running = true
    status = "Running"
    reader = Task { [self] in
      do {
        let result = try await workspace.run(command) { [weak self] output in await self?.showOutput(output) }
        showOutput(result.text)
        buffer.update(id, output: result.text, isError: result.isError)
      } catch {
        if !closed {
          let message = Task.isCancelled ? "[stopped waiting; remote command may still be running]" : "Error: \(error.localizedDescription)"
          feed("\r\n" + message)
          buffer.update(id, output: outputCursor + "\n" + message, isError: true)
        }
      }
      guard !closed else { return }
      running = false
      outputCursor = ""
      status = "Command mode"
      saveHistory()
      feed("\r\n")
      prompt()
    }
  }

  private func showOutput(_ output: String) {
    guard !closed else { return }
    if output.hasPrefix(outputCursor) { feed(String(output.dropFirst(outputCursor.count))) }
    else { feed("\r\n" + output) }
    outputCursor = output
  }

  private func loadHistory(_ location: RemoteTerminalLocation) async throws {
    let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("RemoteTerminals", isDirectory: true)
    let file = RemoteTerminalBuffer.fileURL(hostID: location.hostID, endpoint: location.endpoint,
      cwd: location.cwd, directory: directory)
    let (buffer, transcript) = try await RemoteTerminalArchive.onDisk {
      let buffer = RemoteTerminalBuffer.load(from: file)
      let transcript = buffer.entries.map { entry in
        let output = entry.output.map { $0 + "\r\n" } ?? ""
        return Self.terminalText("$ \(entry.command)\r\n" + output)
      }.joined()
      return (buffer, Data(transcript.utf8))
    }
    try Task.checkCancellation()
    view?.resetToInitialState()
    try await replay(transcript)
    historyFile = file
    self.buffer = buffer
  }

  private func saveHistory() {
    guard let historyFile else { return }
    let snapshot = buffer
    RemoteTerminalArchive.queue.async { [weak self] in
      do { try snapshot.save(to: historyFile) } catch {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in self?.error = "Couldn’t save history: \(message)" }
      }
    }
  }

  private func replay(_ data: Data) async throws {
    let bytes = await Task.detached(priority: .userInitiated) { Array(data) }.value
    for offset in stride(from: 0, to: bytes.count, by: 8 * 1024) {
      try Task.checkCancellation()
      view?.feed(byteArray: bytes[offset..<min(offset + 8 * 1024, bytes.count)])
      await Task.yield()
    }
    try Task.checkCancellation()
  }

  nonisolated private static func terminalText(_ text: String) -> String {
    text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
  }

  private func feed(_ text: String) {
    view?.feed(text: Self.terminalText(text))
  }
  private func prompt() { feed("$ ") }
  private func redrawCommand() { feed("\r\u{1b}[2K$ " + command) }

  func reconnect(offline: Bool) {
    guard let location, !ending, !offline else { return }
    closed = false
    error = nil
    if let reader, reader.isCancelled {
      Task { [weak self] in
        await reader.value
        guard let self, !self.closed else { return }
        self.start(location, offline: offline)
      }
      return
    }
    if workspace == nil { start(location, offline: offline) }
  }

  func endSession(offline: Bool) async -> Bool {
    guard !ending else { return false }
    guard !offline, let location else { error = "Connect to the host before closing this session."; return false }
    ending = true
    defer { ending = false }
    closed = true
    retry?.cancel()
    writer?.cancel()
    reader?.cancel()
    await reader?.value
    await writer?.value
    do {
      let connection = try await location.open(id.uuidString)
      // Each tab owns a resumable worker. Closing all also covers a lost open reply.
      if case .remote(let client, _) = connection, try await client.terminalSupported() {
        _ = try await client.terminal(["action": .string("close_all")])
      }
      await connection.close()
      try await archive.remove()
      closed = false
      close()
      return true
    } catch { closed = false; self.error = error.localizedDescription; return false }
  }

  func close() {
    guard !closed, location != nil else { return }
    closed = true
    retry?.cancel()
    reader?.cancel()
    writer?.cancel()
    buffer.interruptPending()
    saveHistory()
    let workspace = workspace
    self.workspace = nil
    shell = nil
    Task { await workspace?.close() }
  }
}

@MainActor
private final class RemoteTerminalDeck: ObservableObject {
  @Published private(set) var tabs: [RemoteTerminalController] = []
  @Published private(set) var loaded = false
  @Published var error: String?
  @Published var selected = UUID() {
    didSet {
      if tabs.contains(where: { $0.id == selected }) { visited.insert(selected) }
    }
  }
  private(set) var visited: Set<UUID> = []
  private let index: URL
  private let directory: URL

  init(location: RemoteTerminalLocation) {
    directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("RemoteTerminals", isDirectory: true)
    index = RemoteTerminalBuffer.fileURL(hostID: location.hostID, endpoint: location.endpoint,
      cwd: location.cwd, directory: directory).appendingPathExtension("tabs")
  }

  func load() async {
    guard !loaded else { return }
    let index = index
    let saved = (try? await RemoteTerminalArchive.onDisk {
      try JSONDecoder().decode([UUID].self, from: Data(contentsOf: index))
    }) ?? []
    guard !Task.isCancelled, !loaded else { return }
    let ids = saved.isEmpty ? [UUID()] : Array(saved.prefix(8))
    let sessionDirectory = directory
    tabs = ids.map { RemoteTerminalController(id: $0, directory: sessionDirectory) }
    visited = [ids[0]]
    selected = ids[0]
    loaded = true
    if saved.isEmpty { save() }
  }
  func add() {
    guard loaded, tabs.count < 8 else { return }
    let controller = RemoteTerminalController(id: UUID(), directory: directory)
    tabs.append(controller)
    selected = controller.id
    save()
  }
  func remove(_ tab: RemoteTerminalController, offline: Bool) async {
    guard await tab.endSession(offline: offline) else { return }
    tabs.removeAll { $0.id == tab.id }
    if selected == tab.id { selected = tabs.first?.id ?? UUID() }
    visited.remove(tab.id)
    save()
  }
  private func save() {
    let ids = tabs.map(\.id)
    let index = index
    let directory = directory
    RemoteTerminalArchive.queue.async { [weak self] in
      do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(ids).write(to: index, options: .atomic)
      } catch {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in self?.error = "Couldn’t save terminal tabs: \(message)" }
      }
    }
  }
}

public struct WorkspaceTerminal: View {
  private let offline: Bool
  private let airplaneMode: Bool
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  private let location: RemoteTerminalLocation
  let embedded: Bool
  let isVisible: Bool
  @StateObject private var deck: RemoteTerminalDeck
  @AppStorage("terminal.fontSize") private var fontSize = 14.0
  @State private var pinchFontSize: Double?
  @State private var keyboardVisible = false
  private var active: RemoteTerminalController? { deck.tabs.first { $0.id == deck.selected } }

  public init(hostID: UUID, endpoint: URL, name: String, cwd: String, offline: Bool = false,
    airplaneMode: Bool = false, embedded: Bool = false, isVisible: Bool = true,
    open: @escaping @MainActor @Sendable (String) async throws -> WorkspaceConnection) {
    let location = RemoteTerminalLocation(hostID: hostID, endpoint: endpoint, name: name, cwd: cwd, open: open)
    self.offline = offline
    self.airplaneMode = airplaneMode
    self.location = location
    self.embedded = embedded
    self.isVisible = isVisible
    _deck = StateObject(wrappedValue: RemoteTerminalDeck(location: location))
  }

  public var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        if !embedded {
          Button("Done") { dismiss() }
          Spacer(minLength: 0)
          Text(location.title).font(.caption).lineLimit(1)
        }
        Spacer(minLength: 0)
        Menu("Terminal", systemImage: "ellipsis.circle") {
          Picker("Session", selection: $deck.selected) {
            ForEach(Array(deck.tabs.enumerated()), id: \.element.id) { index, tab in
              Text("Terminal \(index + 1)").tag(tab.id)
            }
          }
          Button("New Terminal", systemImage: "plus") { deck.add() }.disabled(deck.tabs.count >= 8)
          Button("Close Terminal", systemImage: "xmark", role: .destructive) {
            if let active { Task { await deck.remove(active, offline: offline) } }
          }.disabled(active == nil || offline)
          Divider()
          Button(keyboardVisible ? "Hide Keyboard" : "Show Keyboard", systemImage: "keyboard") {
            guard let view = active?.view else { return }
            if keyboardVisible { _ = view.resignFirstResponder() } else { _ = view.becomeFirstResponder() }
          }
        }
        .disabled(!deck.loaded)
      }
      .padding(.horizontal, 12).frame(height: 38)
      ZStack {
        if !deck.loaded {
          ProgressView("Loading terminals…")
        } else if deck.tabs.isEmpty {
          Button("New Terminal", systemImage: "plus") { deck.add() }
        }
        ForEach(deck.tabs.filter { deck.visited.contains($0.id) }, id: \.id) { tab in
          TerminalSurface(controller: tab, location: location, offline: offline,
            fontSize: pinchFontSize ?? fontSize, active: isVisible && deck.selected == tab.id)
            .allowsHitTesting(deck.selected == tab.id)
            .accessibilityHidden(deck.selected != tab.id)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .simultaneousGesture(MagnifyGesture()
        .onChanged { value in
          pinchFontSize = min(32, max(4, (fontSize * value.magnification).rounded()))
        }
        .onEnded { _ in
          if let pinchFontSize { fontSize = pinchFontSize }
          pinchFontSize = nil
        })
      if let active { TerminalStatus(controller: active) }
      if let error = deck.error { Text(error).font(.caption2).foregroundStyle(.red).padding(4) }
    }
    .background(.black).foregroundStyle(.white)
    .buttonStyle(.plain)
    .interactiveDismissDisabled(!embedded)
    .presentationDetents([.large])
    .presentationDragIndicator(.hidden)
    .task { await deck.load() }
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in keyboardVisible = true }
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in keyboardVisible = false }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { for tab in deck.tabs { tab.reconnect(offline: offline) } }
    }
    .onChange(of: airplaneMode) { _, enabled in
      if enabled { for tab in deck.tabs { tab.close() } }
    }
    .onChange(of: offline) { _, offline in
      if !offline { for tab in deck.tabs { tab.reconnect(offline: false) } }
    }
    .onDisappear { for tab in deck.tabs { tab.close() } }
  }
}

private struct TerminalStatus: View {
  @ObservedObject var controller: RemoteTerminalController
  @State private var showOffline = false
  var body: some View {
    VStack(spacing: 0) { status }
      .task(id: controller.status) {
        showOffline = false
        guard controller.status == "Offline" else { return }
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
        showOffline = true
      }
  }

  @ViewBuilder private var status: some View {
    if let error = controller.error {
      Text(error).font(.caption2).foregroundStyle(.red).padding(4)
    } else if controller.status == "Offline" {
      if showOffline { Label("Offline", systemImage: "wifi.slash").font(.caption).foregroundStyle(.orange).padding(4) }
    } else if controller.status != "Connected" {
      Text(controller.status).font(.caption2).foregroundStyle(.secondary).padding(2)
    }
  }
}

private struct TerminalSurface: UIViewRepresentable {
  let controller: RemoteTerminalController
  let location: RemoteTerminalLocation
  let offline: Bool
  let fontSize: Double
  let active: Bool
  func makeCoordinator() -> Coordinator { Coordinator(controller) }
  func makeUIView(context: Context) -> Container {
    var options = TerminalOptions.default
    options.maximumOscBytes = 1024 * 1024
    options.kittyGraphics.maximumImageBytes = 8 * 1024 * 1024
    options.kittyGraphics.storageLimitBytesPerScreen = 4 * 1024 * 1024
    options.inlineImages.maximumDecodedBytes = 8 * 1024 * 1024
    let view = SwiftTerm.TerminalView(frame: .zero,
      font: .monospacedSystemFont(ofSize: fontSize, weight: .regular), options: options)
    view.terminalDelegate = context.coordinator
    view.nativeBackgroundColor = .black
    view.nativeForegroundColor = .white
    view.inputAccessoryView = TerminalKeyBar(terminal: view)
    controller.view = view
    return Container(terminal: view)
  }

  func updateUIView(_ container: Container, context: Context) {
    let view = container.terminal
    if active {
      if view.font.pointSize != fontSize { view.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular) }
      if !container.didLayoutTerminal {
        container.onFirstLayout = { [controller, location, offline] in controller.start(location, offline: offline) }
      }
      if view.superview == nil {
        container.addSubview(view)
        container.setNeedsLayout()
      }
    } else if view.superview != nil {
      // Leaving the window suspends SwiftTerm's frame driver. Keep the emulator
      // and its grid alive while this tab's shell continues to produce output.
      _ = view.resignFirstResponder()
      view.removeFromSuperview()
    }
  }
  static func dismantleUIView(_ container: Container, coordinator: Coordinator) {
    coordinator.controller.close()
    coordinator.controller.view = nil
    container.terminal.terminalDelegate = nil
    closeRenderer(container.terminal)
  }
  private static func closeRenderer(_ view: SwiftTerm.TerminalView) {
    guard !view.updateUiClosed() else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { closeRenderer(view) }
  }

  final class Container: UIView {
    let terminal: SwiftTerm.TerminalView
    var onFirstLayout: (() -> Void)?
    private(set) var didLayoutTerminal = false

    init(terminal: SwiftTerm.TerminalView) {
      self.terminal = terminal
      super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard terminal.superview === self, bounds.width > 0, bounds.height > 0 else { return }
      if terminal.frame != bounds { terminal.frame = bounds }
      terminal.layoutIfNeeded()
      if let onFirstLayout {
        self.onFirstLayout = nil
        didLayoutTerminal = true
        onFirstLayout()
      }
    }
  }

  @MainActor final class Coordinator: NSObject, TerminalViewDelegate {
    let controller: RemoteTerminalController
    init(_ controller: RemoteTerminalController) { self.controller = controller }
    func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
      controller.resize(columns: newCols, rows: newRows)
    }
    func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) { controller.send(Data(data)) }
    func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
    func scrolled(source: SwiftTerm.TerminalView, position: Double) {}
    func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {
      guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
      UIApplication.shared.open(url)
    }
    func bell(source: SwiftTerm.TerminalView) {}
    func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {}
    func clipboardRead(source: SwiftTerm.TerminalView) -> Data? { nil }
    func iTermContent(source: SwiftTerm.TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}
  }
}

/// A single row scrolls on narrow phones rather than shrinking its touch targets.
private final class TerminalKeyBar: UIInputView {
  private weak var terminal: SwiftTerm.TerminalView?
  private final class Observation: @unchecked Sendable {
    let token: NSObjectProtocol
    init(_ token: NSObjectProtocol) { self.token = token }
    deinit { NotificationCenter.default.removeObserver(token) }
  }
  private var observers: [Observation] = []
  init(terminal: SwiftTerm.TerminalView) {
    self.terminal = terminal
    super.init(frame: CGRect(x: 0, y: 0, width: 400, height: 40), inputViewStyle: .keyboard)
    allowsSelfSizing = true
    let scroll = UIScrollView()
    let stack = UIStackView()
    stack.axis = .horizontal
    stack.spacing = 2
    scroll.showsHorizontalScrollIndicator = false
    scroll.translatesAutoresizingMaskIntoConstraints = false
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(scroll)
    scroll.addSubview(stack)
    NSLayoutConstraint.activate([
      scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
      scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
      heightAnchor.constraint(equalToConstant: 40),
      stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 3),
      stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -3),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
      stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
    ])
    func button(_ title: String, label: String, action: @escaping (UIButton) -> Void) -> UIButton {
      let button = UIButton(type: .system)
      var config = UIButton.Configuration.tinted()
      config.title = title
      config.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6)
      config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
        var result = incoming
        result.font = UIFont.preferredFont(forTextStyle: .caption1)
        return result
      }
      button.configuration = config
      button.accessibilityLabel = label
      button.widthAnchor.constraint(greaterThanOrEqualToConstant: 42).isActive = true
      button.addAction(UIAction { [weak button] _ in if let button { action(button) } }, for: .touchUpInside)
      stack.addArrangedSubview(button)
      return button
    }
    let ctrl = button("Ctrl", label: "Control modifier") { [weak terminal] button in
      terminal?.controlModifier.toggle()
      button.isSelected = terminal?.controlModifier == true
    }
    let alt = button("Alt", label: "Alt modifier") { [weak terminal] button in
      terminal?.metaModifier.toggle()
      button.isSelected = terminal?.metaModifier == true
    }
    for (title, label, bytes) in [
      ("Esc", "Escape", "\u{1b}"), ("Tab", "Tab", "\t"),
      ("←", "Left arrow", "\u{1b}[D"), ("↓", "Down arrow", "\u{1b}[B"),
      ("↑", "Up arrow", "\u{1b}[A"), ("→", "Right arrow", "\u{1b}[C"),
      ("PgUp", "Page Up", "\u{1b}[5~"), ("PgDn", "Page Down", "\u{1b}[6~"),
    ] {
      _ = button(title, label: label) { [weak terminal] _ in
        switch title {
        case "←": terminal?.sendKeyLeft()
        case "↓": terminal?.sendKeyDown()
        case "↑": terminal?.sendKeyUp()
        case "→": terminal?.sendKeyRight()
        default: terminal?.send(data: Array(bytes.utf8)[...])
        }
      }
    }
    for (name, button) in [(Notification.Name.terminalViewControlModifierReset, ctrl), (.terminalViewMetaModifierReset, alt)] {
      observers.append(Observation(NotificationCenter.default.addObserver(forName: name, object: terminal, queue: .main) { [weak button] _ in
        MainActor.assumeIsolated { button?.isSelected = false }
      }))
    }
  }
  required init?(coder: NSCoder) { nil }
}
#endif
