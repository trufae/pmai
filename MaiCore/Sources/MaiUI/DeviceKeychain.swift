#if os(iOS)
import Foundation
import MaiCore
import Security

/// Serialize Security calls off the main actor. Only explicitly exported profiles
/// use the app group. Host and forge credentials stay in the app's own keychain.
public actor DeviceKeychain {
  public static let shared = DeviceKeychain()
  private let group = "group.io.github.trufae.mai"

  public func profiles() throws -> [ConfiguredProvider] {
    guard let data = try read(query("providers", shared: true)) else { return [] }
    return try JSONDecoder().decode([ConfiguredProvider].self, from: data)
  }

  public func share(_ profiles: [ConfiguredProvider]) throws {
    let data = profiles.isEmpty ? nil : try JSONEncoder().encode(profiles)
    try write(data, to: query("providers", shared: true))
  }

  public func secret(_ id: UUID) throws -> Data? {
    try read(query(id.uuidString, shared: false))
  }

  public func setSecret(_ data: Data?, for id: UUID) throws {
    try write(data, to: query(id.uuidString, shared: false))
  }

  private func query(_ account: String, shared: Bool) -> [CFString: Any] {
    var fields: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
      kSecAttrService: "io.github.trufae.forgemai", kSecAttrAccount: account]
    if shared { fields[kSecAttrAccessGroup] = group }
    return fields
  }

  private func read(_ query: [CFString: Any]) throws -> Data? {
    var request = query
    request[kSecReturnData] = true
    var value: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &value)
    if status == errSecItemNotFound { return nil }
    try check(status)
    return value as? Data
  }

  private func write(_ data: Data?, to query: [CFString: Any]) throws {
    guard let data else {
      let status = SecItemDelete(query as CFDictionary)
      if status != errSecItemNotFound { try check(status) }
      return
    }
    let changes: [CFString: Any] = [kSecValueData: data,
      kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
    let status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
    if status == errSecItemNotFound {
      let fields = query.merging(changes) { _, value in value }
      try check(SecItemAdd(fields as CFDictionary, nil))
    } else { try check(status) }
  }

  private func check(_ status: OSStatus) throws {
    if status != errSecSuccess { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
  }
}
#endif
