import MaiCoding
import MaiForge
import MaiWorkspaceUI
import SwiftUI

extension Ticket {
  func reviewReference(url: String, patch: String) -> String {
    [url, title, revision, body, patch].compactMap { $0 }.joined(separator: "\n\n")
  }
}

// Only the composer observes typing. Don't rebuild a large diff for each keystroke.
@Observable final class ReviewPrompt {
  var text = ""
  var insertion = 0

  func insert(_ reference: String) {
    if let last = text.last, !last.isWhitespace { text.append(" ") }
    text += reference + " "
    insertion += 1
  }
}

extension CodeDiff {
  func reviewReferences(_ prompt: ReviewPrompt) -> Self {
    referenceActions { reference in
      Button("Copy reference", systemImage: "doc.on.doc") { UIPasteboard.general.string = reference }
      Button("Insert into prompt", systemImage: "text.insert") { prompt.insert(reference) }
    }
  }
}

struct ReviewChatBar: View {
  let project: Project
  let title: String
  let context: String
  var pullContext: String? = nil
  @Bindable var prompt: ReviewPrompt
  var onResult: DraftAction? = nil
  let reference: () -> String
  @Environment(Desk.self) private var desk
  @FocusState private var focused: Bool
  @State private var draft = ChatDraft()
  @State private var opened: CodingRun?
  @State private var choosingProvider = false

  var body: some View {
    VStack(spacing: 0) {
      PromptChoices(project: project, focused: $focused, draft: draft).padding(.horizontal, 12)
      input
    }
    .onDisappear { focused = false }
    .onChange(of: prompt.insertion) { focused = true }
  }

  private var input: some View {
    HStack(alignment: .bottom, spacing: 8) {
      ComposerField(project: project, title: "Question",
        placeholder: context.hasPrefix("commit/") ? "Ask about this commit" : "Ask about this PR",
        text: $prompt.text, focused: $focused) {
        Menu {
          if !project.hostName.isEmpty {
            Section("Start with agent") {
              ForEach(desk.agentPresets) { preset in
                Button(preset.name, systemImage: "play") { start(preset) }
              }
            }
          }
          Section("Insert prompt") {
            ForEach([Shortcut.review, .plan, .discuss, .simplify, .explain]) { action in
              Button(action.rawValue) { prompt.insert(action.prompt) }
            }
            ForEach(desk.prompts.keys.sorted(), id: \.self) { key in
              Button("/" + key) { if let text = desk.prompts[key] { prompt.insert(text) } }
            }
          }
        } label: {
          Label("Review prompts and agents", systemImage: "sparkles")
            .labelStyle(.iconOnly).frame(width: 44, height: 44)
        }
      }
      Button("Start review chat", systemImage: "arrow.up.circle.fill") { start(nil) }
        .font(.title).labelStyle(.iconOnly).frame(width: 44, height: 44)
        .disabled(prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    .padding(.horizontal, 4).padding(.vertical, 2).frame(maxWidth: 640)
    .floatingSurface().padding(.horizontal, 12).padding(.vertical, 6)
    .sheet(item: $opened) { run in
      TaskComposer(project: project, title: run.record.title, resumed: run, onResult: onResult)
    }
    .sheet(isPresented: $choosingProvider) {
      TaskComposer(project: project, title: title, initialPrompt: prompt.text, context: context,
        pullContext: pullContext, source: reference(), onResult: onResult, onStarted: { prompt.text = "" })
    }
  }

  private func start(_ preset: AgentPreset?) {
    guard opened == nil else { return }
    focused = false
    guard !project.hostName.isEmpty else { choosingProvider = true; return }
    let message = [preset?.prompt, prompt.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
    opened = desk.startLinkedChat(in: project, title: preset.map { $0.name + " · " + title } ?? title,
      context: context, pullContext: pullContext, prompt: message, reference: reference(), preset: preset, draft: preset == nil ? draft : nil)
    draft = ChatDraft()
    prompt.text = ""
  }
}
