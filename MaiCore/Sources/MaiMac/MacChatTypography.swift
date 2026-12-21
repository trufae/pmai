import AppKit
import SwiftUI

/// Saved message fonts and a shared size for Markdown and the composer.
struct MacChatTypography: DynamicProperty {
  // Match PocketMai's AppearanceSettings defaults.
  static let defaultSize = 17.0
  static let sizeRange = 10.0...36.0
  @AppStorage("mac.chat.fontSize") var size = defaultSize
  @AppStorage("mac.chat.userFont") var userFont = MacChatFont.rounded
  @AppStorage("mac.chat.assistantFont") var assistantFont = MacChatFont.serif

  private var scale: CGFloat {
    Self.clamped(size)
      / NSFont.preferredFont(forTextStyle: .body).pointSize
  }

  func font(_ style: NSFont.TextStyle = .body, design: Font.Design = .default) -> Font {
    .system(size: NSFont.preferredFont(forTextStyle: style).pointSize * scale, design: design)
  }

  func messageFont(for role: String, style: NSFont.TextStyle = .body) -> Font {
    let family = role == "user" ? userFont : assistantFont
    return family.font(size: NSFont.preferredFont(forTextStyle: style).pointSize * scale)
  }

  var editorFont: NSFont {
    userFont.nsFont(size: NSFont.preferredFont(forTextStyle: .body).pointSize * scale)
  }

  func resize(by delta: Double) {
    resize(to: size + delta)
  }

  static func clamped(_ size: Double) -> Double {
    min(sizeRange.upperBound, max(sizeRange.lowerBound, size))
  }

  static func stepped(_ size: Double) -> Double {
    clamped((size * 2).rounded() / 2)
  }

  func resize(to newSize: Double) {
    guard newSize.isFinite else { return }
    let target = Self.stepped(newSize)
    if size != target { size = target }
  }
}

struct MacChatFontCommands: Commands {
  private var typography = MacChatTypography()

  var body: some Commands {
    CommandGroup(after: .sidebar) {
      Divider()
      Button("Bigger Chat Text") { typography.resize(by: 1) }
        .keyboardShortcut("+", modifiers: .command)
        .disabled(typography.size >= MacChatTypography.sizeRange.upperBound)
      Button("Smaller Chat Text") { typography.resize(by: -1) }
        .keyboardShortcut("-", modifiers: .command)
        .disabled(typography.size <= MacChatTypography.sizeRange.lowerBound)
      Button("Actual Chat Text Size") { typography.size = MacChatTypography.defaultSize }
        .keyboardShortcut("0", modifiers: .command)
    }
  }
}

// Keep per-frame state outside MacChatView. Like PocketMai's tiled zoom,
// preview the gesture without reflowing Markdown or publishing font changes.
struct MacChatZoom: ViewModifier {
  let size: Double
  @Binding var isPinching: Bool
  let commit: (Double, CGFloat) -> Void
  @GestureState private var pinch: MagnifyGesture.Value?

  func body(content: Content) -> some View {
    let base = MacChatTypography.clamped(size)
    let preview = MacChatTypography.clamped(base * (pinch?.magnification ?? 1))
    content
      .scaleEffect(preview / base, anchor: pinch?.startAnchor ?? .center)
      .clipped()
      .simultaneousGesture(
        MagnifyGesture()
          .updating($pinch) { value, state, transaction in
            transaction.disablesAnimations = true
            state = value
          }
          .onEnded { value in
            let target = MacChatTypography.stepped(base * value.magnification)
            isPinching = false
            guard target != size else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { commit(target, value.startAnchor.y) }
          }
      )
      .onChange(of: pinch != nil) { _, active in isPinching = active }
  }
}
