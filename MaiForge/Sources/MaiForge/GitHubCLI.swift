import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Runs the host's authenticated gh. Keep both request data and endpoints out of shell source.
public struct GitHubCLI: Sendable {
  public typealias Run = @Sendable (_ script: String, _ arguments: [String], _ stdin: String?) async throws -> String
  public typealias Transfer = @Sendable (_ path: String, _ size: Int, _ destination: URL?) async throws -> Data
  private let run: Run
  private let transfer: Transfer

  public init(run: @escaping Run, transfer: @escaping Transfer) {
    self.run = run
    self.transfer = transfer
  }

  private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

  // Small responses travel inline. Stage larger ones for ACP file reads, outside Git tracking.
  private static let script = #"""
    set -eu
    umask 077
    dir=$1
    shift
    command -v gh >/dev/null || { echo missing; exit 0; }
    tmp=$(mktemp -d)
    trap 'rm -f "$tmp/data" "$tmp/error"; rmdir "$tmp"' EXIT
    if ! GH_PROMPT_DISABLED=1 GH_PAGER=cat gh api --hostname github.com "$@" >"$tmp/data" 2>"$tmp/error"; then
      status=$(sed -n 's/.*HTTP \([0-9][0-9][0-9]\).*/\1/p' "$tmp/error" | head -1)
      printf 'failed %s:' "$status"
      if [ "$status" = 403 ]; then
        head -c 8192 "$tmp/data" | base64 | tr -d '\r\n'
      fi
      exit 0
    fi
    size=$(wc -c <"$tmp/data" | tr -d '[:space:]')
    if [ "$size" -le 12000 ]; then
      printf 'inline:%s:' "$size"
      base64 <"$tmp/data" | tr -d '\r\n'
    else
      mkdir "$dir"
      printf '*\n' >"$dir/.gitignore"
      mv "$tmp/data" "$dir/data"
      printf 'file:%s' "$size"
    fi
    """#

  func send(_ request: URLRequest, destination: URL? = nil) async throws -> Data {
    let origin = "https://api.github.com"
    guard let url = request.url?.absoluteString, url.hasPrefix(origin + "/"),
      request.value(forHTTPHeaderField: "Authorization") == nil else { throw ForgeError.invalidProject }
    let dir = ".forgemai-" + UUID().uuidString
    let accept = request.value(forHTTPHeaderField: "Accept") ?? "application/json"
    var args = [dir, "--method", request.httpMethod ?? "GET", "--header", "Accept: " + accept]
    if request.httpBody != nil { args += ["--input", "-"] }
    args.append(String(url.dropFirst(origin.count)))
    let result = try await run(Self.script, args, request.httpBody.map { String(decoding: $0, as: UTF8.self) })
    if result == "missing" { throw Failure("Install gh on the pmai host and sign in with gh auth login.") }
    if result.hasPrefix("failed") {
      let fields = result.dropFirst(7).split(separator: ":", omittingEmptySubsequences: false)
      if let first = fields.first, let status = Int(first) {
        if status == 403 {
          let data = fields.count == 2 ? Data(base64Encoded: String(fields[1])) : nil
          throw ForgeError.forbidden(data ?? Data())
        }
        throw ForgeError.http(status)
      }
      throw Failure("GitHub CLI failed. Check gh auth status and network access on the pmai host.")
    }
    let parts = result.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count >= 2, let size = Int(parts[1]), size >= 0 else { throw ForgeError.invalidResponse }
    if parts[0] == "file" {
      let result: Result<Data, Error>
      do { result = .success(try await transfer(dir + "/data", size, destination)) }
      catch { result = .failure(error) }
      let cleanup = #"rm -f "$1/data" "$1/.gitignore" && rmdir "$1""#
      _ = await Task.detached { [run] in try? await run(cleanup, [dir], nil) }.value
      return try result.get()
    }
    guard parts.count == 3, parts[0] == "inline", let data = Data(base64Encoded: String(parts[2])),
      data.count == size else { throw ForgeError.invalidResponse }
    if let destination { try data.write(to: destination) }
    return data
  }
}
