import Crypto
import Foundation
import MaiCore

public struct ACPWorkspaceTodoRequest: Codable, Sendable {
  public enum Action: String, Codable, Sendable {
    case list, add, setDone, delete
  }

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

  fileprivate static func revision(of list: AgentTodoList) -> String {
    SHA256.hash(data: Data(list.markdown.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}
