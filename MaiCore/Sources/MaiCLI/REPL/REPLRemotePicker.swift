import Foundation
import MaiACP

/// Keep selections tied to the IDs in the displayed snapshot, even if a peer
/// connects or leaves while the dialog is open.
struct REPLRemotePicker: Sendable {
  private enum Action: Sendable {
    case command([String])
    case menu(String, [Row], deletable: Bool = false)
    case pair
    case back
  }
  private typealias Row = (label: String, action: Action)
  private let rows: [Row]
  private let status: String

  init(server: RemoteHostingSnapshot, hosts: [ACPRemoteHost], provider: String, shell: ACPRemoteHost?) {
    status = server.status
    var items: [Row] = []
    if let shell {
      items.append(("Leave remote shell · \(shell.name)", .command(["shell", "off"])))
    }
    if provider.hasPrefix("remote.") {
      let name = hosts.first { $0.providerID == provider }?.name ?? provider
      items.append(("Disconnect chat · \(name)", .command(["disconnect"])))
    }
    if server.running {
      if server.pairingURI != nil {
        items.append(("Show pairing QR and URI", .command(["qr"])))
      }
      if !server.requests.isEmpty {
        let requests: [Row] = server.requests.map { request in
          ("\(request.label) · \(request.id)", .menu(request.name, [
            ("Keep pending", .back),
            ("Accept · \(request.id)", .command(["accept", request.id])),
            ("Reject · \(request.id)", .command(["reject", request.id])),
          ]))
        }
        items.append(("Pending requests (\(requests.count)) · Accept or reject", .menu("Pairing requests", requests)))
      }
      items.append(("Stop server", .menu("Stop server and disconnect clients?", [
        ("Keep running", .back), ("Stop server", .command(["stop"])),
      ])))
    } else {
      items.append(("Start server", .menu("Start remote server", [
        ("Forwiroh · All indexed projects", .command(["serve", "--protocol", "forwiroh"])),
        ("Local network · All indexed projects", .command(["serve", "--protocol", "local"])),
        ("Loopback only · All indexed projects", .command(["serve", "--protocol", "local", "--loopback"])),
        ("OpenTunnel · All indexed projects", .command(["serve", "--protocol", "opentunnel"])),
        ("OpenAI-compatible API · localhost", .command(["serve", "--protocol", "openai"])),
      ])))
    }
    let clients: [Row] = server.clients.map { client in
      let state = client.connections == 0 ? "Offline" : "Connected (\(client.connections))"
      return ("\(client.name) · \(state) · \(client.kind) · \(client.id)", .menu("Revoke access for \(client.name)?", [
        ("Keep access", .back), ("Revoke · \(client.id)", .command(["del", client.id])),
      ]))
    }
    items.append(("Approved clients (\(clients.count))", .menu("Approved clients",
      clients.isEmpty ? [("No approved clients · Back", .back)] : clients, deletable: !clients.isEmpty)))
    items.append(("Pair a host", .pair))
    for host in hosts {
      let id = host.id.uuidString
      let enabled = host.agentAccess == true
      let access = enabled ? "Disable agent access" : "Enable agent access"
      items.append(("Host · \(host.name) · \(host.url.host ?? "") · \(host.cwd)", .menu(host.name, [
        ("Connect chat", .command(["connect", id])),
        ("Open remote shell", .command(["shell", id])),
        ("List files", .command(["ls", id])),
        (access, .command(["tools", id, enabled ? "off" : "on"])),
      ])))
    }
    items.append(("Server status and paired hosts", .command(["list"])))
    items.append(("Remote command help", .command(["help"])))
    rows = items
  }

  func read(editor: TerminalLineEditor, screen: TerminalScreen, cancelled: @escaping () -> Bool) -> [String]? {
    func choose(_ title: String, _ items: [Row], root: Bool = false, deletable: Bool = false) -> TerminalDialogResult<[String]>? {
      var picker = TerminalListPicker(title: title, labels: items.map(\.label), selected: 0, returnsOnEscape: !root,
        deletable: deletable ? Set(items.indices) : [])
      if root { picker.feedback = TerminalListPicker.singleLine(status) }
      return editor.readListDialog(picker, on: screen, cancelled: cancelled) { choice in
        switch items[choice.index].action {
        case .back: return .back
        case .command(let fields): return .submit(fields)
        case .menu(let heading, let children, let deletable):
          return choose(heading, children, deletable: deletable)
        case .pair:
          guard let result = editor.readDialogValue(title: "Pair a host", initial: "",
            detail: "Connection URI, profile file or QR image path", on: screen, cancelled: cancelled)
          else { return nil }
          guard let profile = result.value?.trimmingCharacters(in: .whitespacesAndNewlines),
            !profile.isEmpty else { return .back }
          return .submit(["pair", profile])
        }
      }
    }
    return choose("Remote connections", rows, root: true)?.value
  }
}
