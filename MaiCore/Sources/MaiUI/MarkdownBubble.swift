import SwiftUI

/// The caller can keep a lazy transcript keyed by message ID. Only a changed
/// message has to rebuild its Markdown when the next chunk arrives.
public struct MarkdownBubble: View, Equatable {
  private let role: String
  private let text: String
  private let streaming: Bool
  private let userColor: Color

  public init(role: String, text: String, streaming: Bool = false, userColor: Color = .accentColor) {
    self.role = role
    self.text = text
    self.streaming = streaming
    self.userColor = userColor
  }

  public var body: some View {
    let user = role == "user"
    ConversationBubble(role: role, userColor: userColor) {
      if streaming {
        StreamingMarkdown(text: text)
      } else {
        MarkdownBody(text: text)
      }
    }
    .frame(maxWidth: 720, alignment: user ? .trailing : .leading)
    .padding(.leading, user ? 36 : 0)
    .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
  }
}

private struct StreamingMarkdown: View {
  let text: String
  @State private var displayed: String
  @State private var pending: String?

  init(text: String) {
    self.text = text
    _displayed = State(initialValue: text)
  }

  var body: some View {
    Rendered(text: displayed).equatable()
      .onChange(of: text) { pending = text }
      .task(id: pending != nil) {
        guard pending != nil else { return }
        do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
        if let pending { displayed = pending }
        pending = nil
      }
  }

  private struct Rendered: View, Equatable {
    let text: String
    var body: some View { MarkdownBody(text: text) }
  }
}
