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
