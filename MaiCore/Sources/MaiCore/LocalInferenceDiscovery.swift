import Foundation
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif
#if os(Windows)
  import CMaiWinHTTP
#elseif canImport(Android)
  import Android
#elseif canImport(Musl)
  import Musl
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

public enum LocalInferenceDiscovery {
  public static let defaultPorts = [11434, 8000, 8001, 8002]

  public struct Endpoint: Identifiable, Hashable, Sendable {
    public let host: String
    public let port: Int
    public let models: [String]
    public let serverHeaders: [String: String]

    public var id: String { url }
    public let url: String
  }

  public enum ScanError: LocalizedError {
    case invalidRange(String)
    case nonLocalRange
    case rangeTooLarge
    case invalidPorts

    public var errorDescription: String? {
      switch self {
      case .invalidRange(let range):
        return "Invalid IPv4 range '\(range)'. Try 192.168.1, 192.168.1.42, or 192.168.1.0/24."
      case .nonLocalRange:
        return "Enter a private, shared, link-local, or loopback IPv4 range."
      case .rangeTooLarge:
        return "Enter an IPv4 range of /22 or smaller (up to 1024 addresses)."
      case .invalidPorts:
        return "Invalid port. Use numbers from 1 to 65535."
      }
    }
  }

  /// The active LAN interface's subnet, or loopback when none is available.
  /// On very large networks use the interface's own /24 for automatic discovery.
  public static func defaultRange(near host: String? = nil) -> String {
    let candidates = interfaces().filter { localBlock(for: $0.address) != nil }
      .sorted { $0.priority < $1.priority }
    let nearby = host.flatMap(ipv4).flatMap { ip in
      candidates.first { candidate in
        let mask = netmask(candidate.prefix)
        return ip & mask == candidate.address & mask
      }
    }
    guard let interface = nearby ?? candidates.first else { return "127.0.0.1" }
    let prefix = interface.prefix >= 22 ? interface.prefix : 24
    let address = interface.address & netmask(prefix)
    return "\(ipv4String(address))/\(prefix)"
  }

  public static func isLocalIPv4(_ host: String) -> Bool {
    ipv4(host).flatMap(localBlock) != nil
  }

  public static func scan(
    range: String? = nil,
    ports: [Int] = defaultPorts,
    basePath: String = "/v1",
    onFound: (@MainActor @Sendable (Endpoint) -> Void)? = nil
  ) async throws -> [Endpoint] {
    let range = range?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let hosts = try addresses(in: range.isEmpty ? defaultRange() : range)
    let ports = Set(ports).sorted()
    guard !ports.isEmpty, ports.allSatisfy({ (1...65535).contains($0) }) else {
      throw ScanError.invalidPorts
    }
    try Task.checkCancellation()

    let settings = URLSessionConfiguration.ephemeral
    settings.timeoutIntervalForRequest = 1
    settings.timeoutIntervalForResource = 2
    settings.requestCachePolicy = .reloadIgnoringLocalCacheData
    settings.httpShouldSetCookies = false
    settings.urlCredentialStorage = nil
    settings.connectionProxyDictionary = [
      "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
      "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
    ]
    let session = URLSession(configuration: settings, delegate: DirectProbeDelegate(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }

    let probeCount = hosts.count * ports.count
    let concurrency = min(64, probeCount)
    return try await withThrowingTaskGroup(of: (Int, Endpoint?).self) { group in
      func enqueue(_ index: Int) {
        let host = ipv4String(hosts.lowerBound + UInt32(index / ports.count))
        let port = ports[index % ports.count]
        group.addTask { (index, await probe(host: host, port: port, basePath: basePath, session: session)) }
      }

      for index in 0..<concurrency { enqueue(index) }
      var next = concurrency
      var results: [(Int, Endpoint)] = []
      while let (index, endpoint) = try await group.next() {
        try Task.checkCancellation()
        if let endpoint {
          results.append((index, endpoint))
          if let onFound { await onFound(endpoint) }
        }
        if next < probeCount {
          enqueue(next)
          next += 1
        }
      }
      try Task.checkCancellation()
      return results.sorted { $0.0 < $1.0 }.map(\.1)
    }
  }

  private struct Catalog: Decodable {
    struct Model: Decodable { let id: String }
    let data: [Model]
  }

  private static func probe(host: String, port: Int, basePath: String, session: URLSession) async -> Endpoint? {
    var components = URLComponents()
    components.scheme = "http"
    components.host = host
    components.port = port
    components.path = basePath
    guard !Task.isCancelled, let url = components.url else { return nil }
    var request = URLRequest(url: url.appendingPathComponent("models"), timeoutInterval: 1)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    do {
      let (bytes, response) = try await session.bytes(for: request)
      defer { bytes.task.cancel() }
      let limit = 512 * 1024
      guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
        response.expectedContentLength <= limit
      else { return nil }
      var data = Data()
      for try await byte in bytes {
        guard data.count < limit else { return nil }
        data.append(byte)
      }
      let catalog = try JSONDecoder().decode(Catalog.self, from: data)
      let models = catalog.data.map(\.id)
      guard models.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
        return nil
      }
      let fields = ["Server", "X-Powered-By", "X-Provider", "X-Inference-Engine", "X-LLM-Provider"]
      var headers: [String: String] = [:]
      for field in fields {
        headers[field] = http.value(forHTTPHeaderField: field)
      }
      return Endpoint(host: host, port: port, models: models, serverHeaders: headers, url: url.absoluteString)
    } catch {
      return nil
    }
  }

  private final class DirectProbeDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }
  }

  private static func addresses(in range: String) throws -> ClosedRange<UInt32> {
    let parts = range.split(separator: "/", omittingEmptySubsequences: false)
    let invalid = ScanError.invalidRange(range)
    let lower: UInt32
    let upper: UInt32
    if parts.count == 2 {
      guard let address = ipv4(parts[0]),
        let prefix = unsigned(parts[1], as: UInt8.self).map(Int.init)
          ?? ipv4(parts[1]).flatMap(prefixLength), (0...32).contains(prefix)
      else { throw invalid }
      guard prefix >= 22 else { throw ScanError.rangeTooLarge }
      let mask = netmask(prefix)
      let reserved: UInt32 = prefix <= 30 ? 1 : 0
      lower = (address & mask) + reserved
      upper = (address | ~mask) - reserved
    } else {
      let octets = range.split(separator: ".", omittingEmptySubsequences: false)
      guard parts.count == 1, (3...4).contains(octets.count),
        let base = ipv4(octets.prefix(3).joined(separator: ".") + ".0")
      else { throw invalid }
      let tail = octets.count == 4
        ? octets[3].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : ""
      if ["", "*", "x"].contains(tail) {
        (lower, upper) = (base + 1, base + 254)
      } else {
        let bounds = tail.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(bounds.count),
          let first = unsigned(bounds[0].trimmingCharacters(in: .whitespaces), as: UInt8.self),
          let last = unsigned(bounds[bounds.count - 1].trimmingCharacters(in: .whitespaces), as: UInt8.self),
          first <= last
        else { throw invalid }
        (lower, upper) = (base + UInt32(first), base + UInt32(last))
      }
    }
    guard let block = localBlock(for: lower), block.contains(upper) else {
      throw ScanError.nonLocalRange
    }
    return lower...upper
  }

  private static func ipv4<S: StringProtocol>(_ text: S) -> UInt32? {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    let octets = parts.compactMap { unsigned($0, as: UInt8.self) }
    guard parts.count == 4, octets.count == 4 else { return nil }
    return octets.reduce(0) { ($0 << 8) | UInt32($1) }
  }

  private static func unsigned<S: StringProtocol, T: FixedWidthInteger>(
    _ text: S, as type: T.Type
  ) -> T? {
    guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    return T(text)
  }

  private static func ipv4String(_ address: UInt32) -> String {
    [24, 16, 8, 0].map { String((address >> $0) & 255) }.joined(separator: ".")
  }

  private static func netmask(_ prefix: Int) -> UInt32 { UInt32.max << (32 - prefix) }

  private static func prefixLength(_ mask: UInt32) -> Int? {
    let prefix = (~mask).leadingZeroBitCount
    return mask == netmask(prefix) ? prefix : nil
  }

  private static func localBlock(for address: UInt32) -> ClosedRange<UInt32>? {
    let networks: [(UInt32, Int)] = [
      (0x0a000000, 8),  // 10.0.0.0/8
      (0xac100000, 12), // 172.16.0.0/12
      (0xc0a80000, 16), // 192.168.0.0/16
      (0x64400000, 10), // 100.64.0.0/10 (shared address space, e.g. VPNs)
      (0xa9fe0000, 16), // 169.254.0.0/16
      (0x7f000000, 8),  // 127.0.0.0/8
    ]
    for (network, prefix) in networks {
      let mask = netmask(prefix)
      if address & mask == network { return network...(network | ~mask) }
    }
    return nil
  }

  private struct Interface {
    let address: UInt32
    let prefix: Int
    let priority: Int
  }

  private static func interfaces() -> [Interface] {
    var result: [Interface] = []
    #if os(Windows)
      withUnsafeMutablePointer(to: &result) { target in
        mai_win_visit_ipv4(target) { context, address, prefix, priority in
          context?.assumingMemoryBound(to: [Interface].self).pointee.append(
            Interface(address: address, prefix: Int(prefix), priority: Int(priority)))
        }
      }
    #else
      var cursor: UnsafeMutablePointer<ifaddrs>?
      guard getifaddrs(&cursor) == 0, let first = cursor else { return [] }
      defer { freeifaddrs(first) }
      #if canImport(Android)
        let up = UInt32(IFF_UP.rawValue)
        let loopback = UInt32(IFF_LOOPBACK.rawValue)
      #else
        let up = UInt32(IFF_UP)
        let loopback = UInt32(IFF_LOOPBACK)
      #endif
      while let item = cursor {
        let interface = item.pointee
        cursor = interface.ifa_next
        guard interface.ifa_flags & up != 0, interface.ifa_flags & loopback == 0,
          let address = interface.ifa_addr, Int32(address.pointee.sa_family) == AF_INET,
          let mask = interface.ifa_netmask, let name = interface.ifa_name
        else { continue }
        let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
          UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
        }
        let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
          UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
        }
        guard let prefix = prefixLength(netmask) else { continue }
        let label = String(cString: name)
        let physical = ["en", "eth", "wl"].contains { label.hasPrefix($0) }
        let priority = (ip >> 16 == 0xa9fe ? 2 : 0) + (physical ? 0 : 1)
        result.append(Interface(address: ip, prefix: prefix, priority: priority))
      }
    #endif
    return result
  }
}
