import Foundation
#if os(iOS)
  import UIKit
#elseif os(macOS)
  import IOKit.ps
#elseif os(Windows)
  import WinSDK
#endif

/// A point-in-time reading. External power includes a full or charge-limited battery.
public struct BatteryStatus: Sendable, Equatable, Encodable {
  public let percent: Int
  public let pluggedIn: Bool
  public var isLow: Bool { !pluggedIn && percent <= 15 }
  public var summary: String { "\(percent)% · " + (pluggedIn ? "plugged in" : "on battery") }

  public init?(percent: Int, pluggedIn: Bool) {
    guard (0...100).contains(percent) else { return nil }
    self.percent = percent
    self.pluggedIn = pluggedIn
  }

  #if os(Android)
    /// Android apps can supply BatteryManager readings when sysfs is restricted.
    @MainActor public static var androidReading: BatteryStatus?
  #endif

  @MainActor public static func current() -> BatteryStatus? {
    #if os(iOS)
      let device = UIDevice.current
      let monitoring = device.isBatteryMonitoringEnabled
      if !monitoring { device.isBatteryMonitoringEnabled = true }
      defer { if !monitoring { device.isBatteryMonitoringEnabled = false } }
      let state = device.batteryState
      guard state != .unknown, device.batteryLevel >= 0 else { return nil }
      return Self(percent: Int((device.batteryLevel * 100).rounded()), pluggedIn: state != .unplugged)
    #elseif os(macOS)
      guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
        let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
      else { return nil }
      for source in sources {
        guard let data = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
          data[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
          let level = data[kIOPSCurrentCapacityKey] as? Int,
          let max = data[kIOPSMaxCapacityKey] as? Int, max > 0,
          let state = data[kIOPSPowerSourceStateKey] as? String
        else { continue }
        return Self(percent: level * 100 / max, pluggedIn: state == kIOPSACPowerValue)
      }
      return nil
    #elseif os(Windows)
      var power = SYSTEM_POWER_STATUS()
      guard GetSystemPowerStatus(&power), power.ACLineStatus <= 1, power.BatteryFlag & 128 == 0 else { return nil }
      return Self(percent: Int(power.BatteryLifePercent), pluggedIn: power.ACLineStatus == 1)
    #elseif os(Linux) || os(Android)
      #if os(Android)
        if let androidReading { return androidReading }
      #endif
      let root = "/sys/class/power_supply"
      for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
        func read(_ key: String) -> String? {
          try? String(contentsOfFile: "\(root)/\(name)/\(key)", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard read("type") == "Battery", read("scope") != "Device",
          let level = read("capacity").flatMap(Int.init), let state = read("status"),
          ["Charging", "Discharging", "Full", "Not charging"].contains(state)
        else { continue }
        return Self(percent: level, pluggedIn: state != "Discharging")
      }
      return nil
    #else
      return nil
    #endif
  }
}
