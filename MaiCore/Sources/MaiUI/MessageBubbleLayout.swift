import SwiftUI

/// Measure a user bubble's natural width before constraining it to the chat.
/// Its Markdown and metadata may still expand within that fitted width.
public struct MessageBubbleLayout: Layout {
  public var fitsContent: Bool

  public init(fitsContent: Bool) { self.fitsContent = fitsContent }

  public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let content = subviews.first else { return .zero }
    let width = fitsContent
      ? min(proposal.width ?? .infinity, content.sizeThatFits(.unspecified).width)
      : proposal.width
    return content.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
  }

  public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
  }
}

/// Shared chat presentation. Callers supply their own Markdown, attachments and actions.
public struct ConversationBubble<Content: View>: View {
  private let role: String
  private let userColor: Color
  private let content: Content

  public init(role: String, userColor: Color = .accentColor, @ViewBuilder content: () -> Content) {
    self.role = role
    self.userColor = userColor
    self.content = content()
  }

  private var background: AnyShapeStyle {
    switch role {
    case "user": AnyShapeStyle(userColor.opacity(0.22))
    case "assistant": AnyShapeStyle(Color.clear)
    case "error": AnyShapeStyle(Color.red.opacity(0.14))
    default: AnyShapeStyle(.regularMaterial)
    }
  }

  public var body: some View {
    let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
    let bubble = MessageBubbleLayout(fitsContent: role == "user") {
      content.padding(14).frame(maxWidth: .infinity, alignment: .leading)
    }
    .background(background)

    Group {
      // Assistant paragraphs can extend beyond the transparent response bounds.
      if role == "assistant" { bubble }
      else { bubble.clipShape(shape) }
    }
    .contentShape(shape)
  }
}
