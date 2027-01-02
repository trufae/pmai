import SwiftUI

struct PromptSettings: View {
  @Environment(Desk.self) private var desk
  @State private var draft: Draft?
  @AppStorage("chat.resourcePrompt") private var resourcePrompt = Shortcut.ask.rawValue

  private struct Draft: Identifiable {
    let id: String
    let body: String
  }

  var body: some View {
    List {
      Section {
        Picker("Default for Ask AI", selection: $resourcePrompt) {
          ForEach(Shortcut.allCases) { action in
            Text(action.rawValue).tag(action.rawValue)
          }
          ForEach(desk.prompts.keys.sorted(), id: \.self) { name in
            Text("/" + name).tag("/" + name)
          }
        }
      } footer: {
        Text("Start with a blank message or an editable prompt when asking about an issue, commit or pull request.")
      }
      Section {
        ForEach(desk.prompts.keys.sorted(), id: \.self) { name in
          let text = desk.prompts[name] ?? ""
          Button {
            draft = Draft(id: name, body: text)
          } label: {
            VStack(alignment: .leading, spacing: 4) {
              Text("/" + name).font(.headline)
              Text(verbatim: text).foregroundStyle(.secondary).lineLimit(2)
            }
          }
          .swipeActions(allowsFullSwipe: false) {
            Button("Delete", role: .destructive) {
              var prompts = desk.prompts
              if resourcePrompt == "/" + name { resourcePrompt = Shortcut.ask.rawValue }
              prompts[name] = nil
              desk.savePrompts(prompts)
            }
          }
        }
        Button("Add prompt", systemImage: "plus") { draft = Draft(id: "", body: "") }
      } footer: {
        Text("Type / in a chat to insert a saved prompt. Prompts are shared across projects on this device.")
      }
    }
    .navigationTitle("Chat prompts")
    .sheet(item: $draft) { item in
      PromptEditor(original: item.id, name: item.id, text: item.body, resourcePrompt: $resourcePrompt)
    }
  }
}

private struct PromptEditor: View {
  let original: String
  @State var name: String
  @State var text: String
  @Binding var resourcePrompt: String
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss

  private var changed: Bool { name != original || text != (desk.prompts[original] ?? "") }

  private var duplicate: Bool {
    desk.prompts.keys.contains { $0 != original && $0.caseInsensitiveCompare(name) == .orderedSame }
  }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        HStack(spacing: 2) {
          Text("/").foregroundStyle(.secondary)
          TextField("Prompt name", text: $name)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
        }.padding(.horizontal).frame(minHeight: 44)
        Text(duplicate ? "This prompt name is already in use." : "Use letters, numbers, hyphens or underscores.")
          .font(.footnote).foregroundStyle(duplicate ? Color.red : Color.secondary)
          .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
        MarkdownEditor(project: nil, title: "Instructions to insert", text: $text, autofocus: !original.isEmpty)
      }
      .interactiveDismissDisabled(changed)
      .navigationTitle(original.isEmpty ? "New prompt" : "Edit prompt")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { CancelEdit(changed: changed) { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            var prompts = desk.prompts
            prompts[original] = nil
            prompts[name] = text
            desk.savePrompts(prompts)
            if resourcePrompt == "/" + original { resourcePrompt = "/" + name }
            dismiss()
          }
          .disabled(name.isEmpty || duplicate || !name.allSatisfy { $0.isLetter || $0.isNumber || "-_".contains($0) }
            || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }
  }
}
