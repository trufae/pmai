#if os(iOS) || os(macOS)
  import MaiACP
  import MaiCore
  import SwiftUI

  public struct HostBatteryBadge: View {
    private let host: String
    private let client: ACPClient
    @Environment(\.scenePhase) private var phase
    @State private var reading: BatteryStatus?
    @State private var warning = false
    @State private var warned = false

    public init(_ host: String, client: ACPClient) {
      self.host = host
      self.client = client
    }

    public var body: some View {
      HStack(spacing: 3) {
        if let reading {
          let level = ((reading.percent + 12) / 25) * 25
          Image(systemName: reading.pluggedIn ? "battery.100.bolt" : "battery.\(level)")
            .foregroundStyle(reading.pluggedIn ? Color.green : reading.isLow ? .red :
              reading.percent <= 30 ? .orange : .primary)
          Text("\(reading.percent)%").monospacedDigit()
        }
      }
      .font(.caption)
      .fixedSize()
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(reading.map { "\(host) battery: \($0.summary)" } ?? "")
      .onChange(of: ObjectIdentifier(client)) {
        reading = nil
        warned = false
        warning = false
      }
      .task(id: phase == .active ? ObjectIdentifier(client) : nil) {
        guard phase == .active else { return }
        await client.monitorBattery { value in
          reading = value
          if let value {
            if value.isLow && !warned { warning = true }
            if !value.isLow { warning = false }
            warned = value.isLow
          }
        }
      }
      .alert("Low battery on \(host)", isPresented: $warning) {
        Button("OK") {}
      } message: {
        Text("Plug in \(host) to keep your remote session running.")
      }
    }
  }
#endif
