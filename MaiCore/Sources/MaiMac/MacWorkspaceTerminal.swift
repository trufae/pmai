import AppKit
import MaiACP
import MaiCore
import MaiStandardTools
import Observation
import SwiftTerm
import SwiftUI

struct MacWorkspaceTerminal: View {
  let location: MacWorkspaceLocation
  let home: AgentHome
  let visible: Bool
  @State private var terminal = MacWorkspaceTerminalSession()

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text(terminal.status).font(.caption).foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer()
        if terminal.active {
          Button("End Session") { terminal.stop() }
        } else {
          Button("Open Terminal") { terminal.start(location, home: home) }
        }
      }
      .padding(.horizontal, 12).padding(.vertical, 8)
      if let error = terminal.error { MacWorkspaceError(message: error) }
      MacWorkspaceTerminalView(session: terminal, local: !location.isRemote, visible: visible)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .task { if visible { terminal.start(location, home: home) } }
    .onDisappear { terminal.stop() }
  }
}

private struct MacWorkspaceTerminalView: NSViewRepresentable {
  let session: MacWorkspaceTerminalSession
  let local: Bool
  let visible: Bool

  func makeCoordinator() -> LocalTerminalDelegate { LocalTerminalDelegate(session) }

  func makeNSView(context: Context) -> TerminalView {
    let view: TerminalView
    if local {
      let processView = LocalProcessTerminalView(frame: .zero)
      processView.processDelegate = context.coordinator
      view = processView
    } else {
      view = TerminalView(frame: .zero, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
      view.terminalDelegate = session
    }
    view.configureNativeColors()
    view.setAccessibilityLabel("Workspace Terminal")
    session.view = view
    return view
  }

  func updateNSView(_ view: TerminalView, context: Context) {
    view.isHidden = !visible
    if !visible, let window = view.window, window.firstResponder === view {
      window.makeFirstResponder(nil)
    }
  }
}

@MainActor
private final class LocalTerminalDelegate: LocalProcessTerminalViewDelegate {
  let session: MacWorkspaceTerminalSession
  init(_ session: MacWorkspaceTerminalSession) { self.session = session }

  func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
  func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
  func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
  func processTerminated(source: TerminalView, exitCode: Int32?) {
    session.active = false
    session.status = exitCode.map { "Terminal exited (\($0))" } ?? "Terminal closed"
  }

  func processFailedToStart(source: TerminalView, error: LocalProcessError) {
    session.active = false
    session.status = "Terminal closed"
    session.error = error.localizedDescription
  }
}

@MainActor @Observable
private final class MacWorkspaceTerminalSession: TerminalViewDelegate {
  private struct Size: Equatable {
    let columns: Int
    let rows: Int

    init(columns: Int, rows: Int) {
      self.columns = min(max(columns, 2), 1000)
      self.rows = min(max(rows, 2), 1000)
    }
  }

  var status = "Terminal closed"
  var error: String?
  var active = false

  @ObservationIgnored weak var view: TerminalView?
  @ObservationIgnored private var run: Task<Void, Never>?
  @ObservationIgnored private var writer: Task<Void, Never>?
  @ObservationIgnored private var wakeup: AsyncStream<Void>.Continuation?
  @ObservationIgnored private var pendingInput = Data()
  @ObservationIgnored private var size = Size(columns: 80, rows: 24)

  func start(_ location: MacWorkspaceLocation, home: AgentHome) {
    guard !active, let view else { return }
    status = "Connecting…"
    error = nil
    active = true
    let dimensions = view.terminalDimensions
    size = Size(columns: dimensions.cols, rows: dimensions.rows)
    view.resetToInitialState()
    view.window?.makeFirstResponder(view)
    if location.isRemote {
      run = Task { await runTerminal(location) }
      return
    }
    guard let local = view as? LocalProcessTerminalView else { active = false; return }
    do {
      let cwd = URL(fileURLWithPath: location.cwd, isDirectory: true)
      var environment = MacCLI.environment
      environment["TERM"] = "xterm-256color"
      environment["COLORTERM"] = "truecolor"
      environment["PWD"] = cwd.path
      let boxes = ProjectBoxes(home: home, environment: environment)
      let executable: String
      let arguments: [String]
      if let box = try boxes.find(at: cwd), box.enabled {
        let launch = try boxes.shellCommand(box, cwd: cwd)
        executable = launch.command
        arguments = launch.arguments
        status = "Project Box"
      } else {
        executable = environment["SHELL"] ?? "/bin/zsh"
        arguments = ["-l"]
        status = "This Mac"
      }
      local.startProcess(executable: executable, args: arguments,
        environment: environment.map { "\($0.key)=\($0.value)" }, currentDirectory: cwd.path)
    } catch {
      active = false
      status = "Terminal closed"
      self.error = error.localizedDescription
    }
  }

  func stop() {
    guard active else { return }
    (view as? LocalProcessTerminalView)?.terminate()
    run?.cancel()
    writer?.cancel()
  }

  private func runTerminal(_ location: MacWorkspaceLocation) async {
    defer {
      run = nil
      active = false
      if Task.isCancelled, error == nil { status = "Terminal closed" }
    }
    do {
      try await location.use { connection in
        guard try await connection.supportsInteractiveTerminal() else {
          throw WorkspaceFileError("Update the remote pmai host to use an interactive terminal.")
        }
        try Task.checkCancellation()
        let initialSize = size
        let shell = try await connection.openTerminal(columns: initialSize.columns, rows: initialSize.rows)
        // Explicit close also ends the shell on gateways that can resume it.
        await interact(shell, initialSize: initialSize)
        await Task { await shell.close() }.value
      }
    } catch {
      if !Task.isCancelled {
        status = "Terminal closed"
        self.error = error.localizedDescription
      }
    }
  }

  private func interact(_ shell: RemoteTerminalSession, initialSize: Size) async {
    guard !Task.isCancelled else { return }
    let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    wakeup = continuation
    status = "Connected"
    writer = Task {
      var lastSize = initialSize
      do {
        for await _ in events {
          try Task.checkCancellation()
          if lastSize != size {
            lastSize = size
            try await shell.resize(columns: lastSize.columns, rows: lastSize.rows)
          }
          if !pendingInput.isEmpty {
            let input = pendingInput
            pendingInput.removeAll(keepingCapacity: true)
            try await shell.send(input)
          }
        }
      } catch {
        if !Task.isCancelled {
          self.error = error.localizedDescription
          status = "Terminal closed"
          run?.cancel()
        }
      }
    }
    continuation.yield(())
    defer {
      continuation.finish()
      writer?.cancel()
      writer = nil
      wakeup = nil
      pendingInput.removeAll()
      view?.endProgressReport()
    }

    do {
      while !Task.isCancelled {
        let chunk = try await shell.read()
        try Task.checkCancellation()
        if !chunk.data.isEmpty { view?.feed(byteArray: Array(chunk.data)[...]) }
        if let code = chunk.exitCode {
          status = "Terminal exited (\(code))"
          break
        }
      }
    } catch {
      if !Task.isCancelled {
        self.error = error.localizedDescription
        status = "Terminal closed"
      }
    }
  }

  func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
    size = Size(columns: newCols, rows: newRows)
    wakeup?.yield(())
  }

  func send(source: TerminalView, data: ArraySlice<UInt8>) {
    guard let wakeup else { return }
    guard data.count <= 1024 * 1024 - pendingInput.count else {
      error = "Terminal input is too large. Paste a smaller amount."
      return
    }
    pendingInput.append(contentsOf: data)
    wakeup.yield(())
  }

  func setTerminalTitle(source: TerminalView, title: String) {}
  func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
  func scrolled(source: TerminalView, position: Double) {}
  func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
    guard let url = URL(string: link), ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return }
    NSWorkspace.shared.open(url)
  }
  func bell(source: TerminalView) { source.playDefaultBell() }
  func clipboardCopy(source: TerminalView, content: Data) {}
  func clipboardRead(source: TerminalView) -> Data? { nil }
  func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
  func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

struct MacWorkspaceCommandView: View {
  let location: MacWorkspaceLocation
  @State private var command = ""
  @State private var request: Command?
  @State private var output: String?
  @State private var error: String?

  private struct Command: Identifiable {
    let line: String
    let id = UUID()
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        TextField("Shell command", text: $command).textFieldStyle(.roundedBorder).onSubmit(run)
          .disabled(request != nil)
        if request != nil {
          Button("Stop") { request = nil }
        } else {
          Button("Run", action: run).disabled(command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      .padding(12)
      Divider()
      if let error { MacWorkspaceError(message: error) }
      if let output {
        ScrollView([.horizontal, .vertical]) {
          Text(output.isEmpty ? "No output" : output)
            .font(.system(.body, design: .monospaced)).textSelection(.enabled).padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      } else {
        ContentUnavailableView(request == nil ? "Run a Shell Command" : "Running Command…",
          systemImage: "terminal", description: Text("Runs one command at a time in this folder on the host."))
      }
    }
    .task(id: request?.id) {
      guard let request else { return }
      do {
        let result = try await location.use { try await $0.run(request.line) }
        try Task.checkCancellation()
        output = result.text
        if result.isError { error = "The command failed." }
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
      if !Task.isCancelled { self.request = nil }
    }
  }

  private func run() {
    guard request == nil, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    output = nil
    error = nil
    request = Command(line: command)
  }
}
