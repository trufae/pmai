import Foundation
import MaiCore

extension MaiCLI {
  /// `/todo` in full: the same list the `todo_*` tools drive, for the person
  /// at the keyboard. Every action reads the file afresh, so the list an
  /// agent just changed is what gets shown or edited.
  static func handleTodoCommand(
    _ argument: String,
    todo: TodoState,
    terminal: TerminalWriter
  ) async {
    let tokens = argument.split(maxSplits: 1, whereSeparator: \Character.isWhitespace)
    let explicitScope = tokens.first.flatMap { AgentTodoScope(rawValue: $0.lowercased()) }
    let scope = explicitScope ?? .local
    let command = explicitScope == nil ? argument[...] : tokens.dropFirst().first ?? ""
    let fields = command.split(maxSplits: 1, whereSeparator: \Character.isWhitespace).map(
      String.init)
    let action = fields.first?.lowercased() ?? ""
    let rest = fields.count > 1 ? fields[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
    let url = todo.url(for: scope)
    switch action {
    case "", "show", "list":
      await terminal.line(await terminal.renderTodoList(todo.current(in: scope)))

    case "add", "done", "check":
      let adding = action == "add"
      guard !rest.isEmpty else {
        await terminal.line(adding ? "Usage: /todo add TEXT" : "Usage: /todo done NUMBER|TEXT")
        return
      }
      await updateTodo(at: url, terminal: terminal) { list in
        let text = MaiTodoTools.execute(
          name: adding ? MaiTodoTools.addName : MaiTodoTools.doneName,
          arguments: [adding ? "title" : "task": .string(rest)], list: &list)
        return (text, .saved)
      }

    case "del":
      guard !rest.isEmpty else {
        await terminal.line("Usage: /todo del NUMBER|TEXT")
        return
      }
      await updateTodo(at: url, terminal: terminal) { list in
        guard let index = list.index(matching: rest), let removed = list.remove(at: index) else {
          return list.isEmpty ? ("The todo list is empty.", .none) : ("No todo matched '\(rest)'.", .list)
        }
        return ("Removed: \(removed.title)", .listAndSaved)
      }

    case "sweep":
      await updateTodo(at: url, terminal: terminal) { list in
        let removed = list.removeCompleted()
        guard removed > 0 else { return ("No completed todo items.", .none) }
        return ("Removed \(removed) completed todo item\(removed == 1 ? "" : "s").", .saved)
      }

    case "edit":
      let before = url.flatMap { try? AgentTodoList.load(from: $0).markdown } ?? ""
      guard
        let edited = await editTemporaryText(
          before, suffix: AgentTodoList.filename, terminal: terminal)
      else { return }
      await updateTodo(at: url, terminal: terminal) { list in
        guard list.markdown == before else {
          return ("The todo list changed while the editor was open. Reopen /todo edit to review it.", .none)
        }
        list = AgentTodoList(markdown: edited)
        return (nil, .saved)
      }

    case "clear":
      await updateTodo(at: url, terminal: terminal) { list in
        list.removeAll()
        return (nil, .saved)
      }

    case "path":
      await terminal.line(url?.path ?? AgentTodoList.filename)

    default:
      await terminal.line(todoHelp)
    }
  }

  private enum TodoOutput: Sendable { case none, list, saved, listAndSaved }

  private static func updateTodo(
    at url: URL?,
    terminal: TerminalWriter,
    _ edit: @Sendable (inout AgentTodoList) -> (String?, TodoOutput)
  ) async {
    do {
      guard let url else { throw CLIError.noProject }
      let (message, output, list) = try await AgentTodoList.updateFile(at: url) { list in
        let (message, output) = edit(&list)
        return (message, output, list)
      }
      if let message { await terminal.line(message) }
      if output == .list || output == .listAndSaved {
        await terminal.line(await terminal.renderTodoList(list))
      }
      if output == .saved || output == .listAndSaved {
        await terminal.line(list.isEmpty ? "Todo list cleared."
          : "Todo list saved to \(url.path) (\(list.pendingCount) pending, \(list.doneCount) done).")
      }
    } catch {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
    }
  }
}
