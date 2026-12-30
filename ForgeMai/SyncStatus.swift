import MaiACP
import SwiftUI

extension View {
  func syncing(_ active: Bool) -> some View {
    modifier(SyncSubtitle(active: active))
  }
}

private struct SyncSubtitle: ViewModifier {
  let active: Bool
  @State private var visible = false

  func body(content: Content) -> some View {
    subtitle(content)
      .task(id: active) {
        if active {
          do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
        }
        visible = active
      }
  }

  @ViewBuilder private func subtitle(_ content: Content) -> some View {
    if #available(iOS 26, *) {
      content.navigationSubtitle(visible ? "Syncing…" : "")
    } else {
      content.overlay(alignment: .top) {
        if visible {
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
  func offlineIndicator(_ offline: Bool, refresh: (@MainActor () async -> Void)? = nil) -> some View {
    modifier(OfflineIndicator(offline: offline, refresh: refresh))
  }
}

private struct OfflineIndicator: ViewModifier {
  let offline: Bool
  let refresh: (@MainActor () async -> Void)?
  @State private var visible = false
  @Environment(\.scenePhase) private var phase

  func body(content: Content) -> some View {
    content
      .overlay(alignment: .top) {
        if visible && offline {
          Label("Offline", systemImage: "wifi.slash")
            .font(.caption.weight(.medium)).foregroundStyle(.orange)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
            .allowsHitTesting(false)
        }
      }
      .task(id: offline && phase == .active) {
        visible = false
        guard offline, phase == .active else { return }
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
        visible = true
      }
      .task(id: offline && phase == .active) {
        guard offline, phase == .active, let refresh else { return }
        var delay = 1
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
