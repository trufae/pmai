import AppKit
import MaiACP
import MaiStandardTools
import Observation
import SwiftTerm
import SwiftUI

struct MacWorkspaceTerminal: View {
  let location: MacWorkspaceLocation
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
          Button("Open Terminal") { terminal.start(location) }
        }
      }
      .padding(.horizontal, 12).padding(.vertical, 8)
      if let error = terminal.error { MacWorkspaceError(message: error) }
      MacWorkspaceTerminalView(session: terminal, visible: visible)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .onDisappear { terminal.stop() }
  }
}

private struct MacWorkspaceTerminalView: NSViewRepresentable {
  let session: MacWorkspaceTerminalSession
  let visible: Bool

  func makeNSView(context: Context) -> TerminalView {
    let view = TerminalView(frame: .zero, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
    view.configureNativeColors()
    view.setAccessibilityLabel("Remote Terminal")
    view.terminalDelegate = session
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
  private(set) var active = false

  @ObservationIgnored weak var view: TerminalView?
  @ObservationIgnored private var run: Task<Void, Never>?
  @ObservationIgnored private var writer: Task<Void, Never>?
  @ObservationIgnored private var wakeup: AsyncStream<Void>.Continuation?
  @ObservationIgnored private var pendingInput = Data()
  @ObservationIgnored private var size = Size(columns: 80, rows: 24)

  func start(_ location: MacWorkspaceLocation) {
    guard !active, let view else { return }
    status = "Connecting…"
    error = nil
    active = true
    let dimensions = view.terminalDimensions
    size = Size(columns: dimensions.cols, rows: dimensions.rows)
    view.resetToInitialState()
    view.window?.makeFirstResponder(view)
    run = Task { await runTerminal(location) }
  }

  func stop() {
    guard active else { return }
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
