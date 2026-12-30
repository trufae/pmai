import Foundation

extension Forge {
  /// Only creates private drafts. Never fall back to a public issue.
  public func draftAdvisory(title: String, description: String, severity: String,
    package: String, ecosystem: String = "other", affected: String = "", patched: String = "") async throws -> Ticket {
    if gitlab { return try await create(title: title, body: description, confidential: true) }
    guard kind == .github else { throw ForgeError.unsupported }
    var product: Object = ["package": ["name": package, "ecosystem": ecosystem]]
    if !affected.isEmpty { product["vulnerable_version_range"] = affected }
    if !patched.isEmpty { product["patched_versions"] = patched }
    let body: Object = ["summary": title, "description": description,
      "severity": severity, "vulnerabilities": [product]]
    return try ticket(object(await send(route(.advisories), "POST", body)), board: .advisories)
  }

  public func editDraft(_ item: Ticket, title: String, description: String) async throws {
    guard item.board == .advisories else { throw ForgeError.unsupported }
    if gitlab {
      _ = try await detail(item)
      try await update(item, title: title, body: description)
      return
    }
    guard kind == .github, try await detail(item).state == "draft" else { throw ForgeError.unsupported }
    _ = try await send(route(.advisories, item.id), "PATCH", ["summary": title, "description": description])
  }
}
