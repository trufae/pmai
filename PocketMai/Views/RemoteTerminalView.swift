import MaiTerminalUI
import SwiftUI

struct RemoteTerminalLocation: Identifiable {
  let host: RemoteAgentBookmark
  let cwd: String
  var id: String { [host.id.uuidString, host.revision?.uuidString ?? "", cwd].joined(separator: ":") }
  var title: String { "\(host.name) · \(URL(fileURLWithPath: cwd).lastPathComponent)" }
}

struct RemoteTerminalView: View {
  @EnvironmentObject private var appStore: AppStore
  let location: RemoteTerminalLocation
  var embedded = false
  var isVisible = true

  var body: some View {
    let host = location.host
    WorkspaceTerminal(hostID: host.id, endpoint: host.url, name: host.name, cwd: location.cwd,
      offline: appStore.settings.isOffline, airplaneMode: appStore.settings.airplaneModeEnabled,
      embedded: embedded, isVisible: isVisible) { resumeID in
        try await host.workspaceConnection(cwd: location.cwd, resumeID: resumeID)
      }
  }
}
