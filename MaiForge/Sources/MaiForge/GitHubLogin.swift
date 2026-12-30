import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// GitHub OAuth Device Flow. Only the public OAuth app client ID is needed.
public struct GitHubLogin: Sendable {
  public let clientID: String
  private let session: URLSession
  public init(clientID: String, session: URLSession = .shared) {
    self.clientID = clientID
    self.session = session
  }

  public struct Challenge: Sendable {
    public let code: String
    public var verificationURL: URL { URL(string: "https://github.com/login/device")! }
    fileprivate let device: String
    fileprivate let interval: Int
    fileprivate let deadline: ContinuousClock.Instant
  }

  public enum Failure: String, LocalizedError {
    case refused = "GitHub authorization was denied."
    case expired = "The code expired. Sign in again."
    case configuration = "Check your GitHub OAuth client ID and enable device flow in GitHub."
    public var errorDescription: String? { rawValue }
  }

  private func post(_ path: String, _ fields: [String: String]) async throws -> Object {
    var request = URLRequest(url: URL(string: "https://github.com/login/" + path)!)
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    var body = fields
    body["client_id"] = clientID
    request.httpBody = try JSONEncoder().encode(body)
    let (data, response) = try await session.data(for: request, delegate: NoRedirect())
    guard let http = response as? HTTPURLResponse else { throw ForgeError.invalidResponse }
    guard http.statusCode == 200 else { throw ForgeError.http(http.statusCode) }
    guard let result = try JSONSerialization.jsonObject(with: data) as? Object else { throw ForgeError.invalidResponse }
    return result
  }

  public func start(privateRepos: Bool) async throws -> Challenge {
    let value = try await post("device/code", ["scope": privateRepos ? "repo" : "public_repo"])
    guard let code = value["user_code"] as? String, let device = value["device_code"] as? String,
      let lifetime = value["expires_in"] as? Int, lifetime > 0 else { throw Failure.configuration }
    return Challenge(code: code, device: device, interval: max(1, value["interval"] as? Int ?? 5),
      deadline: .now.advanced(by: .seconds(lifetime)))
  }

  public func authorize(_ challenge: Challenge) async throws -> String {
    var delay = challenge.interval
    while true {
      try await Task.sleep(for: .seconds(delay))
      guard ContinuousClock.now < challenge.deadline else { throw Failure.expired }
      let response = try await post("oauth/access_token", ["device_code": challenge.device,
        "grant_type": "urn:ietf:params:oauth:grant-type:device_code"])
      try Task.checkCancellation()
      if let token = response["access_token"] as? String, !token.isEmpty { return token }
      switch response["error"] as? String {
      case "authorization_pending": continue
      case "slow_down": delay = max(delay + 5, response["interval"] as? Int ?? 0)
      case "access_denied": throw Failure.refused
      case "expired_token": throw Failure.expired
      default: throw Failure.configuration
      }
    }
  }
}
