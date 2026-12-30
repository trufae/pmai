import Foundation

public struct RepositoryLabel: Identifiable, Sendable {
  public let id: Int
  public let name: String
}

extension Forge {
  public func labels(page: Int = 1) async throws -> Page<RepositoryLabel> {
    let values = try await withGitHubFallback { try await $0.rows("labels", page: page) }
    return Page(items: try values.map { value in
      guard let id = value["id"] as? Int, let name = value["name"] as? String else {
        throw ForgeError.invalidResponse
      }
      return RepositoryLabel(id: id, name: name)
    }, hasMore: values.count == 30)
  }

  public func createLabel(_ name: String) async throws {
    _ = try await withGitHubFallback {
      try await $0.send("labels", "POST", ["name": name, "color": kind == .github ? "3366cc" : "#3366cc"])
    }
  }

  public func setLabel(_ label: RepositoryLabel, on item: Ticket, enabled: Bool) async throws {
    guard item.board != .advisories else { throw ForgeError.unsupported }
    if gitlab {
      guard !label.name.contains(",") else { throw ForgeError.unsupported }
      _ = try await send(route(item.board, item.id), "PUT",
        [enabled ? "add_labels" : "remove_labels": label.name])
      return
    }
    let path = try route(.issues, item.id) + "/labels"
    if enabled {
      let body: Object = kind == .gitea ? ["labels": [label.id]] : ["labels": [label.name]]
      _ = try await withGitHubFallback { try await $0.send(path, "POST", body) }
    } else {
      guard let name = label.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
        !name.isEmpty, label.name != ".", label.name != ".." else { throw ForgeError.invalidResponse }
      let target = path + "/" + (kind == .gitea ? String(label.id) : name)
      _ = try await withGitHubFallback { try await $0.send(target, "DELETE") }
    }
  }
}
