import MaiACP
import SwiftUI

extension View {
  @ViewBuilder func syncing(_ active: Bool) -> some View {
    if #available(iOS 26, *) {
      navigationSubtitle(active ? "Syncing…" : "")
    } else {
      overlay(alignment: .top) {
        if active {
          Text("Syncing…").font(.caption2).foregroundStyle(.secondary)
            .padding(.horizontal, 8).background(.thinMaterial, in: Capsule())
            .allowsHitTesting(false)
        }
      }
    }
  }
}

extension View {
  /// Only retry reads. A timed-out mutation may have succeeded on the host.
  func offlineIndicator(_ offline: Bool, refresh: @escaping @MainActor () async -> Void) -> some View {
    modifier(OfflineIndicator(offline: offline, refresh: refresh))
  }
}

private struct OfflineIndicator: ViewModifier {
  let offline: Bool
  let refresh: @MainActor () async -> Void
  @Environment(\.scenePhase) private var phase

  func body(content: Content) -> some View {
    content
      .overlay(alignment: .top) {
        if offline {
          Label("Offline", systemImage: "wifi.slash")
            .font(.caption.weight(.medium)).foregroundStyle(.orange)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
            .allowsHitTesting(false)
        }
      }
      .task(id: offline && phase == .active) {
        guard offline, phase == .active else { return }
        var delay = 2
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(delay)) } catch { return }
          await refresh()
          delay = min(delay * 2, 30)
        }
      }
  }
}

func connectionLost(_ error: any Error) -> Bool {
  !(error is JSONRPCError) && RemoteConnectionRecovery.shouldRetry(error)
}
