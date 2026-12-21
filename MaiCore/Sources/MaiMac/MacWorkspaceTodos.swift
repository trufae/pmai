import MaiACP
import MaiCore
import SwiftUI

struct MacWorkspaceTodos: View {
  let location: MacWorkspaceLocation
  let home: AgentHome
  let conversation: MacConversation?
  @State private var scope = AgentTodoScope.local
  @State private var localTitle = ""
  @State private var globalTitle = ""

  var body: some View {
    VStack(spacing: 0) {
      Picker("Todos", selection: $scope) {
        Text("Local").tag(AgentTodoScope.local)
        Text("Global").tag(AgentTodoScope.global)
      }
      .labelsHidden().pickerStyle(.segmented).padding([.horizontal, .top], 12)
      MacTodoList(location: location, home: home, conversation: conversation,
        scope: scope, title: scope == .local ? $localTitle : $globalTitle)
        .id(scope)
    }
    .frame(maxHeight: .infinity, alignment: .top)
  }
}

private struct MacTodoList: View {
  let location: MacWorkspaceLocation
  let home: AgentHome
  let conversation: MacConversation?
  let scope: AgentTodoScope
  @Binding var title: String
  @State private var snapshot: ACPWorkspaceTodos?
  @State private var action = Action(request: .init(.list))
  @State private var editing = false
  @State private var error: String?
  @State private var deletion: Deletion?

  private struct Action: Identifiable {
    let request: ACPWorkspaceTodoRequest
    let id = UUID()
  }

  private struct Deletion: Identifiable {
    let item: AgentTodoItem
    let index: Int
    let revision: String
    var id: UUID { item.id }
  }

  private var enteredTitle: String {
    title.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        if snapshot?.canAdd == true {
          TextField("New todo", text: $title).textFieldStyle(.roundedBorder).onSubmit(add)
          Button("Add Todo", systemImage: "plus", action: add)
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .disabled(enteredTitle.isEmpty || editing)
            .help("Add Todo")
        } else {
          Spacer()
        }
        MacWorkspaceRefresh(title: "Refresh Todos") { perform(.init(.list)) }.disabled(editing)
      }
      .padding(12)
      if let error { MacWorkspaceError(message: error) }
      if let snapshot {
        if snapshot.items.isEmpty {
          ContentUnavailableView("No Todos", systemImage: "checklist")
        } else {
          List {
            rows(snapshot, done: false)
            rows(snapshot, done: true)
          }
          .listStyle(.plain)
        }
      } else if error == nil {
        ProgressView("Loading todos…").frame(maxHeight: .infinity)
      }
    }
    .frame(maxHeight: .infinity, alignment: .top)
    .task(id: action.id) { await update(action) }
    .onChange(of: conversation?.busy) { wasBusy, busy in
      if wasBusy == true, busy == false, !editing { perform(.init(.list)) }
    }
    .confirmationDialog("Delete this todo?", isPresented: Binding(
      get: { deletion != nil }, set: { if !$0 { deletion = nil } }
    ), titleVisibility: .visible, presenting: deletion) { deletion in
      Button("Delete Todo", role: .destructive) {
        perform(.init(.delete, index: deletion.index, revision: deletion.revision))
      }
    } message: { deletion in
      Text(deletion.item.title)
    }
  }

  @ViewBuilder private func rows(_ snapshot: ACPWorkspaceTodos, done: Bool) -> some View {
    let items = snapshot.items.enumerated().filter { $0.element.isDone == done }
    if !items.isEmpty {
      Section(done ? "Done" : "Pending") {
        ForEach(items, id: \.element.id) { index, item in
          HStack {
            Button(done ? "Mark Pending" : "Mark Done", systemImage: done ? "checkmark.circle.fill" : "circle") {
              perform(.init(.setDone, index: index, isDone: !done, revision: snapshot.revision))
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(!snapshot.canEdit || editing)
            Text(item.title).strikethrough(done).foregroundStyle(done ? .secondary : .primary)
          }
          .contextMenu {
            if let conversation {
              Button("Insert in Chat", systemImage: "text.insert") { conversation.appendToDraft(item.title) }
            }
            if snapshot.canEdit {
              Button("Delete Todo…", systemImage: "trash", role: .destructive) {
                deletion = Deletion(item: item, index: index, revision: snapshot.revision)
              }
              .disabled(editing)
            }
          }
        }
      }
    }
  }

  private func add() {
    guard !enteredTitle.isEmpty else { return }
    perform(.init(.add, title: enteredTitle))
  }

  private func perform(_ request: ACPWorkspaceTodoRequest) {
    guard !editing else { return }
    editing = true
    action = Action(request: request)
  }

  private func update(_ action: Action) async {
    editing = true
    defer { if !Task.isCancelled { editing = false } }
    error = nil
    do {
      var request = action.request
      if scope == .global { request.scope = .global }
      let result: ACPWorkspaceTodos
      if location.isRemote {
        if let conversation, conversation.cwd == location.cwd, conversation.connected,
          let client = conversation.client as? ACPClient {
          result = try await client.workspaceTodos(cwd: location.cwd, request: request, inChat: true)
        } else {
          result = try await location.use { try await $0.todos(request) }
        }
      } else {
        result = try await ACPWorkspaceTodos.local(home: home, cwd: URL(fileURLWithPath: location.cwd), request: request)
      }
      try Task.checkCancellation()
      snapshot = result
      if request.action == .add, request.title == enteredTitle { title = "" }
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
  }
}
