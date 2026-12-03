import MaiACP
import MaiCore
import SwiftUI
import UIKit

struct WorkspaceTodosView: View {
  struct Remote {
    let host: RemoteAgentBookmark
    let cwd: String
    let chat: RemoteAgentChat?
  }

  private struct ConnectionState: Equatable {
    let isOffline: Bool
    let chatConnected: Bool
  }

  let store: AppStore
  @ObservedObject var storeObservation: AppStoreViewObservation
  let remote: Remote?
  let canInsert: Bool
  let onInsert: (String) -> Void

  @State private var title = ""
  @State private var snapshot: ACPWorkspaceTodos?
  @State private var workspace: WorkspaceConnection?
  @State private var loadError: String?
  @State private var actionError: String?
  @State private var editing = false
  @State private var editGeneration = 0
  @State private var loading = false

  private var items: [AgentTodoItem] {
    if remote == nil { return store.settings.toolSettings.todos }
    return snapshot?.items ?? []
  }
  private var canAdd: Bool { remote == nil || snapshot?.canAdd == true }
  private var canEdit: Bool { remote == nil || snapshot?.canEdit == true }
  private var enteredTitle: String {
    title.split(whereSeparator: \.isNewline).joined(separator: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var body: some View {
    VStack(spacing: 0) {
      if let remote, remote.host.requiresApproval == true {
        ContentUnavailableView(
          "Approval Required", systemImage: "lock",
          description: Text("Approve this device on the host to browse its todos."))
      } else if remote != nil && store.settings.isOffline {
        ContentUnavailableView(
          "Offline", systemImage: "wifi.slash",
          description: Text("Turn off Airplane Mode to browse remote todos."))
      } else {
        if canAdd {
          HStack(spacing: 10) {
            TextField("New todo", text: $title)
              .submitLabel(.done)
              .onSubmit(add)
            Button("Add Todo", systemImage: "plus.circle.fill", action: add)
              .labelStyle(.iconOnly)
              .font(.title2)
              .disabled(enteredTitle.isEmpty || editing)
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 10)
          Divider()
        }
        todoList
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .task(
      id: ConnectionState(
        isOffline: store.settings.isOffline, chatConnected: remote?.chat?.connected == true)
    ) {
      await watchRemote()
    }
    .alert(
      "Could Not Update Todo",
      isPresented: Binding(
        get: { actionError != nil }, set: { if !$0 { actionError = nil } }
      )
    ) {
      Button("OK") { actionError = nil }
    } message: {
      Text(actionError ?? "")
    }
  }

  private var todoList: some View {
    let rows = Array(items.enumerated())
    let revision = snapshot?.revision
    return List {
      if let loadError {
        Label(loadError, systemImage: "exclamationmark.circle")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      if !rows.isEmpty {
        let pending = rows.filter { !$0.element.isDone }
        let done = rows.filter { $0.element.isDone }
        Section("Pending (\(pending.count))") {
          ForEach(pending, id: \.element.id) { index, item in
            row(item, at: index, revision: revision)
          }
        }
        Section("Done (\(done.count))") {
          ForEach(done, id: \.element.id) { index, item in
            row(item, at: index, revision: revision)
          }
        }
      } else if loadError == nil {
        if remote != nil, snapshot == nil {
          ProgressView("Loading todos…")
        } else {
          ContentUnavailableView("No Todos", systemImage: "checklist")
        }
      }
    }
    .listStyle(.plain)
    .refreshable { await reload() }
  }

  private func row(_ item: AgentTodoItem, at index: Int, revision: String?) -> some View {
    let toggleTitle = item.isDone ? "Mark Pending" : "Mark Done"
    let toggleIcon = item.isDone ? "arrow.uturn.backward" : "checkmark.circle"
    return HStack(spacing: 10) {
      Button(toggleTitle, systemImage: item.isDone ? "checkmark.circle.fill" : "circle") {
        update(item, at: index, revision: revision, action: .setDone)
      }
      .labelStyle(.iconOnly)
      .font(.title3)
      .buttonStyle(.borderless)
      .disabled(!canEdit || editing)
      Text(item.title)
        .foregroundStyle(item.isDone ? .secondary : .primary)
        .strikethrough(item.isDone)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .contentShape(Rectangle())
    .contextMenu {
      if canEdit {
        Button(toggleTitle, systemImage: toggleIcon) {
          update(item, at: index, revision: revision, action: .setDone)
        }
        .disabled(editing)
      }
      Button("Insert in Chat", systemImage: "text.insert") { onInsert(item.title) }
        .disabled(!canInsert)
      Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.title }
      if canEdit {
        Button("Delete", systemImage: "trash", role: .destructive) {
          update(item, at: index, revision: revision, action: .delete)
        }
        .disabled(editing)
      }
    }
  }

  private func add() {
    let text = enteredTitle
    guard canAdd, !editing, !text.isEmpty else { return }
    if remote == nil {
      var list = AgentTodoList(items: items)
      guard list.add(text) != nil else {
        actionError = "This todo is already pending."
        return
      }
      store.settings.toolSettings.todos = list.items
      store.saveSettings()
      title = ""
    } else {
      let original = title
      edit(.init(.add, title: text)) {
        if title == original { title = "" }
      }
    }
  }

  private func update(
    _ item: AgentTodoItem, at index: Int, revision: String?, action: ACPWorkspaceTodoRequest.Action
  ) {
    guard canEdit, !editing else { return }
    if remote == nil {
      guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
      if action == .delete {
        store.settings.toolSettings.todos.remove(at: index)
      } else {
        store.settings.toolSettings.todos[index].isDone = !item.isDone
      }
      store.saveSettings()
    } else {
      edit(.init(action, index: index, isDone: !item.isDone, revision: revision))
    }
  }

  private func request(_ request: ACPWorkspaceTodoRequest) async throws -> ACPWorkspaceTodos {
    if let chat = remote?.chat, chat.connected { return try await chat.workspaceTodos(request) }
    guard let workspace else { throw JSONRPCTransportError.closed }
    return try await workspace.todos(request)
  }

  private func watchRemote() async {
    guard let remote, remote.host.requiresApproval != true, !store.settings.isOffline else {
      return
    }
    let connection: WorkspaceConnection?
    if remote.chat?.connected != true {
      do {
        let opened = try await remote.host.workspaceConnection(cwd: remote.cwd)
        if Task.isCancelled {
          await opened.close()
          return
        }
        connection = opened
      } catch {
        if !Task.isCancelled { loadError = error.localizedDescription }
        return
      }
    } else {
      connection = nil
    }
    workspace = connection
    defer {
      if let connection { Task { await connection.close() } }
    }
    while !Task.isCancelled {
      await reload()
      do { try await Task.sleep(for: .seconds(3)) } catch { break }
    }
  }

  private func reload() async {
    guard remote != nil, !editing, !loading else { return }
    loading = true
    let generation = editGeneration
    defer { loading = false }
    do {
      let loaded = try await request(.init(.list))
      guard !Task.isCancelled, generation == editGeneration else { return }
      if snapshot?.revision != loaded.revision || snapshot?.canEdit != loaded.canEdit
        || snapshot?.canAdd != loaded.canAdd
      {
        snapshot = loaded
      }
      if loadError != nil { loadError = nil }
    } catch {
      if !Task.isCancelled, generation == editGeneration {
        snapshot = nil
        loadError = error.localizedDescription
      }
    }
  }

  private func edit(_ request: ACPWorkspaceTodoRequest, onSuccess: @escaping () -> Void = {}) {
    editing = true
    editGeneration += 1
    Task {
      do {
        snapshot = try await self.request(request)
        loadError = nil
        onSuccess()
        editing = false
      } catch {
        actionError = error.localizedDescription
        editing = false
        await reload()
      }
    }
  }
}
