import Crypto
import Foundation
import MaiCore

public struct ACPWorkspaceTodoRequest: Codable, Sendable {
  public enum Action: String, Codable, Sendable {
    case list, add, setDone, delete
  }

  public var scope: AgentTodoScope?
  public let action: Action
  public let title: String?
  public let index: Int?
  public let isDone: Bool?
  public let revision: String?

  public init(
    _ action: Action, title: String? = nil, index: Int? = nil, isDone: Bool? = nil,
    revision: String? = nil
  ) {
    self.action = action
    self.title = title
    self.index = index
    self.isDone = isDone
    self.revision = revision
  }

  func apply(to list: inout AgentTodoList) throws {
    switch action {
    case .list:
      break
    case .add:
      guard let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        !title.contains(where: \.isNewline)
      else { throw JSONRPCError.invalidParams("Enter one todo title") }
      guard list.add(title) != nil else {
        throw JSONRPCError.invalidParams("This todo is already pending")
      }
    case .setDone, .delete:
      // Markdown items are numbered on read. A concurrent change can move a
      // different task into the same row between display and a long press.
      guard revision == ACPWorkspaceTodos.revision(of: list),
        let index, list.items.indices.contains(index)
      else {
        throw JSONRPCError.invalidParams(
          "The todo list changed. Refresh it before editing this item.")
      }
      if action == .delete {
        list.remove(at: index)
      } else {
        guard let isDone else { throw JSONRPCError.invalidParams("Choose a todo status") }
        list.items[index].isDone = isDone
      }
    }
  }
}

public struct ACPWorkspaceTodos: Codable, Sendable {
  public let items: [AgentTodoItem]
  public let revision: String
  public let canAdd: Bool
  public let canEdit: Bool

  init(list: AgentTodoList, canAdd: Bool, canEdit: Bool) {
    items = list.items
    revision = Self.revision(of: list)
    self.canAdd = canAdd
    self.canEdit = canEdit
  }

  /// Reads or updates the same todo lists used by local CLI tools.
  public static func local(home: AgentHome, cwd: URL, request: ACPWorkspaceTodoRequest,
    canAdd: Bool = true, canEdit: Bool = true
  ) async throws -> Self {
    func todoURL(create: Bool) throws -> URL? {
      if request.scope == .global { return home.globalTodoURL }
      return try home.todoURL(atWorkingDirectory: cwd, createProject: create)
    }
    let list: AgentTodoList
    if request.action == .list {
      list = try todoURL(create: false)
        .map(AgentTodoList.load(from:)) ?? .init()
    } else {
      try Task.checkCancellation()
      guard request.action == .add ? canAdd : canEdit else {
        throw JSONRPCError.invalidParams("The requested Todo action is disabled on this host")
      }
      guard let url = try todoURL(create: request.action == .add) else {
        throw JSONRPCError.invalidParams("This workspace has no todo list")
      }
      list = try await AgentTodoList.updateFile(at: url) { list in
        try request.apply(to: &list)
        return list
      }
    }
    return Self(list: list, canAdd: canAdd, canEdit: canEdit)
  }

  fileprivate static func revision(of list: AgentTodoList) -> String {
    SHA256.hash(data: Data(list.markdown.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}
