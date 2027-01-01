import SwiftUI

/// Keep the committed size separate so each pinch scales from its starting point.
@MainActor public struct TextZoom: DynamicProperty {
  @GestureState private var scale: CGFloat = 1
  @State fileprivate var base: CGFloat

  public init(_ points: CGFloat) {
    _base = State(initialValue: points)
  }

  fileprivate static func scaled(_ base: CGFloat, by scale: CGFloat) -> CGFloat {
    min(36, max(8, (base * scale).rounded()))
  }

  public var size: CGFloat { Self.scaled(base, by: scale) }

  public var gesture: some Gesture {
    MagnifyGesture()
      .updating($scale) { value, scale, _ in scale = value.magnification }
      .onEnded { value in base = Self.scaled(base, by: value.magnification) }
  }
}

extension EnvironmentValues {
  @Entry var markdownZoomPoints: CGFloat? = nil
}

private struct MarkdownZoom: ViewModifier {
  private var zoom = TextZoom(16)

  func body(content: Content) -> some View {
    content.environment(\.markdownZoomPoints, zoom.size).textZoom(zoom)
  }
}

extension View {
  /// One pinch target for the entire reading surface, including gaps between messages.
  @MainActor public func markdownZoom() -> some View { modifier(MarkdownZoom()) }

  @MainActor public func textZoom(_ zoom: TextZoom) -> some View {
    #if os(iOS)
    contentShape(Rectangle()).gesture(TextPinch(points: zoom.$base))
    #else
    simultaneousGesture(zoom.gesture)
    #endif
  }
}

#if os(iOS)
import UIKit

private struct TextPinch: UIGestureRecognizerRepresentable {
  @Binding var points: CGFloat

  func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

  func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer {
    let pinch = UIPinchGestureRecognizer()
    pinch.delegate = context.coordinator
    return pinch
  }

  func handleUIGestureRecognizerAction(_ pinch: UIPinchGestureRecognizer, context: Context) {
    let state = context.coordinator
    switch pinch.state {
    case .began: state.start = points
    case .changed, .ended: break
    case .cancelled: points = state.start; return
    default: return
    }
    let next = TextZoom.scaled(state.start, by: pinch.scale)
    if next != points { points = next }
  }

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    var start: CGFloat = 16

    // A code block's horizontal scroll view can start panning before the second finger lands.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
      other is UIPanGestureRecognizer
    }
  }
}
#endif
