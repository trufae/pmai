import Crypto
import Foundation
import MaiCore

public struct ACPWorkspaceTodoRequest: Codable, Sendable {
  public enum Action: String, Codable, Sendable {
    case list, add, setDone, delete, clearCompleted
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
    case .setDone, .delete, .clearCompleted:
      // Markdown items are numbered on read. A concurrent change can move a
      // different task into the same row between display and a long press.
      guard revision == ACPWorkspaceTodos.revision(of: list) else {
        throw JSONRPCError.invalidParams("The todo list changed. Refresh it before editing.")
      }
      if action == .clearCompleted {
        guard scope == .local else { throw JSONRPCError.invalidParams("Choose a project todo list") }
        list.removeCompleted()
        return
      }
      guard let index, list.items.indices.contains(index) else {
        throw JSONRPCError.invalidParams("Invalid todo index")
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
  public let supportsClearCompleted: Bool?

  init(list: AgentTodoList, canAdd: Bool, canEdit: Bool) {
    items = list.items
    revision = Self.revision(of: list)
    self.canAdd = canAdd
    self.canEdit = canEdit
    supportsClearCompleted = true
  }

  /// Use a single locked edit when available. Older hosts number rows on each
  /// read, so delete backwards and chain revisions, never retrying a stale row.
  public func clearCompleted(using send: @Sendable (ACPWorkspaceTodoRequest) async throws -> Self) async throws -> Self {
    guard canEdit else { throw JSONRPCError.invalidParams("This todo list is read-only") }
    if supportsClearCompleted == true {
      var request = ACPWorkspaceTodoRequest(.clearCompleted, revision: revision)
      request.scope = .local
      return try await send(request)
    }
    var current = self
    for index in items.indices.reversed() where items[index].isDone {
      try Task.checkCancellation()
      var request = ACPWorkspaceTodoRequest(.delete, index: index, revision: current.revision)
      request.scope = .local
      current = try await send(request)
    }
    return current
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
