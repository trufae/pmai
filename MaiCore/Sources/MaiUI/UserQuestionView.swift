import MaiCore
import SwiftUI

@MainActor @Observable public final class UserQuestions {
  @MainActor @Observable fileprivate final class Draft {
    var choices: Set<Int> = []
    var text = ""
  }

  @MainActor fileprivate struct Pending {
    let draft = Draft()
    let id: UUID
    let question: UserQuestion
    let reply: CheckedContinuation<UserQuestion.Answer, Error>
  }
  fileprivate var pending: [Pending] = []
  public var waiting: Bool { !pending.isEmpty }
  public init() {}

  public func ask(_ question: UserQuestion) async throws -> UserQuestion.Answer {
    let id = UUID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { reply in
        if Task.isCancelled { reply.resume(throwing: CancellationError()); return }
        pending.append(.init(id: id, question: question, reply: reply))
      }
    } onCancel: { Task { @MainActor in self.finish(id, nil) } }
  }

  fileprivate func finish(_ id: UUID, _ answer: UserQuestion.Answer?) {
    guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
    let item = pending.remove(at: index)
    if let answer { item.reply.resume(returning: answer) }
    else { item.reply.resume(throwing: CancellationError()) }
  }

  public func cancelAll() {
    for item in pending { finish(item.id, nil) }
  }
}

extension View {
  public func userQuestions(_ queue: UserQuestions) -> some View {
    sheet(isPresented: .constant(queue.waiting)) {
      PendingUserQuestion(queue).interactiveDismissDisabled()
    }
  }
}

/// Can be embedded in a conversation so the user can navigate away while answering.
public struct PendingUserQuestion: View {
  private let queue: UserQuestions
  public init(_ queue: UserQuestions) { self.queue = queue }

  public var body: some View {
    if let item = queue.pending.first {
      QuestionForm(question: item.question, draft: item.draft) { queue.finish(item.id, $0) }
        .id(item.id)
    }
  }
}

private struct QuestionForm: View {
  let question: UserQuestion
  @Bindable var draft: UserQuestions.Draft
  @ScaledMetric var lineHeight: CGFloat = 22
  let submit: (UserQuestion.Answer?) -> Void

  var body: some View {
    GeometryReader { space in
      VStack(alignment: .leading, spacing: 10) {
        ScrollView { choices }
          #if os(iOS)
          .scrollDismissesKeyboard(.interactively)
          #endif
        if question.type != .confirm {
          let lines = max(1, min(7, Int(space.size.height / (3 * lineHeight))))
          TextField(question.type == .text ? "Your answer" : "Other", text: $draft.text, axis: .vertical)
            .lineLimit(min(4, lines)...lines)
            .textFieldStyle(.roundedBorder)
            .onChange(of: draft.text) { if !draft.text.isEmpty { draft.choices.removeAll() } }
        }
        actions
      }
      .padding(.horizontal, 14).padding(.vertical, 10)
    }
    #if os(macOS)
    .frame(width: 460, height: 410)
    #endif
  }

  private var choices: some View {
    VStack(alignment: .leading, spacing: 14) {
      if let title = question.title { Text(verbatim: title).font(.headline) }
      Text(verbatim: question.question).font(.title3)
      ForEach(question.choices.indices, id: \.self) { index in
        let option = question.choices[index]
        let multi = question.type == .multi
        let selected = draft.choices.contains(index)
        Button {
          draft.text = ""
          if multi && selected { draft.choices.remove(index) }
          else if multi { draft.choices.insert(index) }
          else { draft.choices = [index] }
        } label: {
          HStack(alignment: .firstTextBaseline) {
            Image(systemName: multi ? (selected ? "checkmark.square.fill" : "square")
              : (selected ? "largecircle.fill.circle" : "circle")).foregroundStyle(.tint)
            VStack(alignment: .leading) {
              Text(verbatim: option.label).bold()
              if question.recommended == index { Text("Recommended").foregroundStyle(.tint) }
              if let detail = option.description { Text(verbatim: detail).foregroundStyle(.secondary) }
            }
            Spacer()
          }.frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  private var actions: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 12) {
        Button(role: .destructive) { submit(nil) } label: {
          Text("Cancel run").frame(minHeight: 44).contentShape(Rectangle())
        }
        Spacer(minLength: 0)
        Button { submit(.skipped) } label: {
          Text("Skip").frame(minWidth: 52, minHeight: 44).contentShape(Rectangle())
        }
        submitButton
      }
      HStack {
        Menu {
          Button("Skip") { submit(.skipped) }
          Button("Cancel run", role: .destructive) { submit(nil) }
        } label: {
          Label("More actions", systemImage: "ellipsis.circle")
            .labelStyle(.iconOnly).frame(width: 44, height: 44)
        }
        Spacer()
        submitButton
      }
    }
  }

  private var submitButton: some View {
    Button("Submit") { submit(draft.choices.isEmpty ? .text(draft.text) : .selected(draft.choices.sorted())) }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .disabled(draft.choices.isEmpty && draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }
}
