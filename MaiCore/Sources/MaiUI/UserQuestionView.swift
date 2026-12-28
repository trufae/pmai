import MaiCore
import SwiftUI

@MainActor @Observable public final class UserQuestions {
  fileprivate struct Pending {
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
      if let item = queue.pending.first {
        QuestionForm(question: item.question) { queue.finish(item.id, $0) }
          .id(item.id)
          .interactiveDismissDisabled()
      }
    }
  }
}

private struct QuestionForm: View {
  let question: UserQuestion
  let submit: (UserQuestion.Answer?) -> Void
  @State private var choices: Set<Int> = []
  @State private var text = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      if let title = question.title { Text(verbatim: title).font(.headline) }
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          Text(verbatim: question.question).font(.title3)
          ForEach(question.choices.indices, id: \.self) { index in
            let option = question.choices[index]
            let multi = question.type == .multi
            let selected = choices.contains(index)
            Button {
              text = ""
              if multi && selected { choices.remove(index) }
              else if multi { choices.insert(index) }
              else { choices = [index] }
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
              }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
          }
          if question.type != .confirm {
            TextField(question.type == .text ? "Your answer" : "Other", text: $text, axis: .vertical)
              .textFieldStyle(.roundedBorder)
              .onChange(of: text) { if !text.isEmpty { choices.removeAll() } }
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
      HStack {
        Button("Cancel run", role: .destructive) { submit(nil) }
        Spacer()
        Button("Skip") { submit(.skipped) }
        Button("Submit") { submit(choices.isEmpty ? .text(text) : .selected(choices.sorted())) }
          .buttonStyle(.borderedProminent)
          .disabled(choices.isEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding()
    #if os(macOS)
    .frame(width: 460, height: 410)
    #endif
  }
}
