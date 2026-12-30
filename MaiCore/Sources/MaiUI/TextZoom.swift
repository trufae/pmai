import SwiftUI

/// Keep the committed size separate so each pinch scales from its starting point.
@MainActor public struct TextZoom: DynamicProperty {
  @GestureState private var scale: CGFloat = 1
  @State private var base: CGFloat

  public init(_ points: CGFloat) {
    _base = State(initialValue: points)
  }

  private func points(_ scale: CGFloat) -> CGFloat {
    min(36, max(8, (base * scale).rounded()))
  }

  public var size: CGFloat { points(scale) }

  public var gesture: some Gesture {
    MagnifyGesture()
      .updating($scale) { value, scale, _ in scale = value.magnification }
      .onEnded { value in base = points(value.magnification) }
  }
}
