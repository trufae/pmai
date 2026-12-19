import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MessageSelectionLocation: Hashable {
  var path: [Int] = []
  var tableCell: TableCell?
  var heading: Int?
  var isCode = false
  var prefix = ""

  struct TableCell: Hashable {
    let table: [Int]
    let row: Int
    let column: Int
  }
}

extension EnvironmentValues {
  @Entry var inlineMessageSelection: InlineMessageSelection?
  @Entry var messageSelectionLocation = MessageSelectionLocation()
}

extension View {
  func messageSelectionOrder(_ index: Int) -> some View {
    transformEnvironment(\.messageSelectionLocation) { $0.path.append(index) }
  }
}

/// Selection spans the TextKit views that actually draw the message, including
/// cells, list items and code. Positions are UTF-16 offsets in those views.
@MainActor
final class InlineMessageSelection {
  struct Position: Equatable, Comparable {
    let path: [Int]
    let offset: Int

    static func < (lhs: Self, rhs: Self) -> Bool {
      lhs.path == rhs.path ? lhs.offset < rhs.offset : lhs.path.lexicographicallyPrecedes(rhs.path)
    }
  }

  private let fragments = NSMapTable<LinkHitTestingTextView, Fragment>(
    keyOptions: .weakMemory, valueOptions: .strongMemory)
  private var selection: Range<Position>?
  private var draggingStart: Bool?
  private var beforeDrag: Range<Position>?
  private static weak var activeSelection: InlineMessageSelection?
  fileprivate weak var overlay: MessageSelectionOverlay.Surface?
  private var scrollObservations: [NSKeyValueObservation] = []
  var hasSelection: Bool { selection != nil }
  var hasVisibleText: Bool {
    visibleFragments.contains { view, fragment in
      !view.visibleBoundsInWindow.isEmpty
        && !fragment.text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  static func isActive(in window: UIWindow) -> Bool {
    activeSelection?.overlay?.window === window
  }

  private final class Fragment {
    let location: MessageSelectionLocation
    let text: NSAttributedString

    init(location: MessageSelectionLocation, text: NSAttributedString) {
      self.location = location
      self.text = text
    }
  }

  func register(_ view: LinkHitTestingTextView, location: MessageSelectionLocation) {
    let text = view.attributedText ?? NSAttributedString()
    if let previous = fragments.object(forKey: view) {
      if previous.location == location, previous.text.isEqual(to: text) { return }
      if let range = selectedRange(in: previous) {
        let length = NSMaxRange(range)
        if previous.location != location || text.length < length
          || (previous.text.string as NSString).substring(to: length) != (text.string as NSString).substring(to: length)
        {
          clear()
        }
      }
    }
    fragments.setObject(Fragment(location: location, text: text), forKey: view)
  }

  func unregister(_ view: LinkHitTestingTextView) {
    if let fragment = fragments.object(forKey: view) {
      let path = fragment.location.path
      if path == selection?.lowerBound.path || path == selection?.upperBound.path
        || selectedRange(in: fragment) != nil
      {
        clear()
      }
    }
    fragments.removeObject(forKey: view)
  }

  private var visibleFragments: [(LinkHitTestingTextView, Fragment)] {
    fragments.keyEnumerator().allObjects.compactMap { key in
      guard let view = key as? LinkHitTestingTextView, view.window != nil,
        let fragment = fragments.object(forKey: view), fragment.text.length > 0 else { return nil }
      return (view, fragment)
    }.sorted { $0.1.location.path.lexicographicallyPrecedes($1.1.location.path) }
  }

  @discardableResult
  func begin(in view: LinkHitTestingTextView, at point: CGPoint) -> Bool {
    guard let fragment = fragments.object(forKey: view),
      let range = view.wordRange(at: point) else { return false }
    select(range, in: fragment)
    showCopyMenu()
    return true
  }

  @discardableResult
  func beginFromMenu(at windowPoint: CGPoint?) -> Bool {
    // Keep the search in the viewport. In a long bubble the first mounted
    // paragraph can be far above the point where its menu was opened.
    let candidates = visibleFragments.compactMap { view, fragment -> (LinkHitTestingTextView, Fragment, CGRect)? in
      let bounds = view.visibleBoundsInWindow
      return bounds.isEmpty ? nil : (view, fragment, bounds)
    }
    let ordered = windowPoint.map { point in
      candidates.sorted { $0.2.distance(to: point) < $1.2.distance(to: point) }
    } ?? candidates
    for (view, fragment, bounds) in ordered {
      let point = windowPoint ?? CGPoint(x: bounds.minX, y: bounds.minY)
      if let range = view.nearestVisibleWord(
        to: view.convert(point, from: nil), visible: view.convert(bounds, from: nil))
      {
        select(range, in: fragment)
        return true
      }
    }
    return false
  }

  func showCopyMenu() { overlay?.showMenu() }

  private func select(_ range: NSRange, in fragment: Fragment) {
    if Self.activeSelection !== self { Self.activeSelection?.clear() }
    Self.activeSelection = self
    let path = fragment.location.path
    selection = Position(path: path, offset: range.location)..<Position(path: path, offset: NSMaxRange(range))
    observeScrolling()
    overlay?.refresh()
  }

  func clear() {
    guard selection != nil else { return }
    selection = nil
    draggingStart = nil
    beforeDrag = nil
    scrollObservations.removeAll()
    if Self.activeSelection === self { Self.activeSelection = nil }
    overlay?.dismissMenu()
    overlay?.refresh()
  }

  private func observeScrolling() {
    var observed = Set<ObjectIdentifier>()
    scrollObservations.removeAll()
    for (view, _) in visibleFragments {
      var ancestor = view.superview
      while let current = ancestor {
        if let scroll = current as? UIScrollView, observed.insert(ObjectIdentifier(scroll)).inserted {
          scrollObservations.append(scroll.observe(\.contentOffset) { [weak self] _, _ in
            Task { @MainActor in self?.overlay?.refresh() }
          })
        }
        ancestor = current.superview
      }
    }
  }

  func moveHandle(start: Bool, to point: CGPoint, state: UIGestureRecognizer.State) {
    if state == .began {
      beforeDrag = selection
      draggingStart = start
      overlay?.dismissMenu()
    } else if state == .cancelled || state == .failed {
      selection = beforeDrag
    } else if let selection, let draggingStart, let position = closestPosition(to: point) {
      if draggingStart, position < selection.upperBound {
        self.selection = position..<selection.upperBound
      } else if !draggingStart, position > selection.lowerBound {
        self.selection = selection.lowerBound..<position
      }
    }
    overlay?.refresh()
    if state == .ended || state == .cancelled || state == .failed {
      beforeDrag = nil
      draggingStart = nil
      overlay?.showMenu()
    }
  }

  private func closestPosition(to point: CGPoint) -> Position? {
    var best: (distance: CGFloat, position: Position)?
    for (view, fragment) in visibleFragments {
      let bounds = view.visibleBoundsInWindow
      guard !bounds.isEmpty else { continue }
      let candidate = CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX),
        y: min(max(point.y, bounds.minY), bounds.maxY))
      let distance = hypot(point.x - candidate.x, point.y - candidate.y)
      guard best.map({ distance < $0.distance }) ?? true,
        let position = view.closestPosition(to: view.convert(candidate, from: nil)) else { continue }
      best = (distance, Position(path: fragment.location.path,
        offset: view.offset(from: view.beginningOfDocument, to: position)))
    }
    return best?.position
  }

  private func selectedFragments() -> [(LinkHitTestingTextView, Fragment, NSRange)] {
    guard let selection else { return [] }
    return visibleFragments.compactMap { view, fragment in
      selectedRange(in: fragment, selection: selection).map { (view, fragment, $0) }
    }
  }

  private func selectedRange(in fragment: Fragment, selection: Range<Position>? = nil) -> NSRange? {
    guard let selection = selection ?? self.selection else { return nil }
    let path = fragment.location.path
    let start = Position(path: path, offset: 0)
    let end = Position(path: path, offset: fragment.text.length)
    guard start < selection.upperBound, end > selection.lowerBound else { return nil }
    let lower = max(start, selection.lowerBound).offset
    let upper = min(end, selection.upperBound).offset
    return NSRange(location: lower, length: upper - lower)
  }

  fileprivate func geometry(in surface: UIView) -> (rects: [CGRect], start: CGRect?, end: CGRect?) {
    guard let selection else { return ([], nil, nil) }
    var rects: [CGRect] = []
    var start: CGRect?
    var end: CGRect?
    for (view, fragment) in visibleFragments {
      let range = selectedRange(in: fragment, selection: selection)
      guard range != nil || fragment.location.path == selection.lowerBound.path
        || fragment.location.path == selection.upperBound.path else { continue }
      let visible = surface.convert(view.visibleBoundsInWindow, from: nil)
      guard !visible.isEmpty else { continue }
      if let range,
        let lower = view.position(from: view.beginningOfDocument, offset: range.location),
        let upper = view.position(from: lower, offset: range.length),
        let textRange = view.textRange(from: lower, to: upper)
      {
        for selectionRect in view.selectionRects(for: textRange) {
          let rect = view.convert(selectionRect.rect, to: surface).intersection(visible)
          if !rect.isEmpty { rects.append(rect) }
        }
      }
      func caret(at endpoint: Position) -> CGRect? {
        guard fragment.location.path == endpoint.path,
          let position = view.position(from: view.beginningOfDocument, offset: endpoint.offset)
        else { return nil }
        let rect = view.convert(view.caretRect(for: position), to: surface)
        return visible.insetBy(dx: -2, dy: -2).intersects(rect) ? rect : nil
      }
      start = start ?? caret(at: selection.lowerBound)
      end = end ?? caret(at: selection.upperBound)
    }
    return (rects, start, end)
  }

  func contents(formatted: Bool) -> (text: String, html: String?)? {
    let fragments = selectedFragments()
    guard !fragments.isEmpty else { return nil }
    var plain = ""
    var html = ""
    var previousCell: MessageSelectionLocation.TableCell?
    for (index, (view, fragment, range)) in fragments.enumerated() {
      let location = fragment.location
      let cell = location.tableCell
      let attributed = fragment.text.attributedSubstring(from: range)
      if index > 0 {
        if let cell, let previousCell, cell.table == previousCell.table {
          plain += cell.row == previousCell.row ? (cell == previousCell ? "\n" : "\t") : "\n"
        } else {
          plain += "\n"
        }
      }
      let prefix = index > 0 && range.location == 0 ? location.prefix : ""
      plain += prefix + attributed.string
      if formatted {
        if previousCell != cell, let previousCell {
          html += previousCell.row == 0 ? "</th>" : "</td>"
          if previousCell.table != cell?.table || previousCell.row != cell?.row { html += "</tr>" }
          if previousCell.table != cell?.table { html += "</table>" }
        }
        if let cell {
          if previousCell?.table != cell.table { html += "<table style=\"border-collapse:collapse\">" }
          if previousCell?.table != cell.table || previousCell?.row != cell.row { html += "<tr>" }
          if previousCell != cell {
            html += "<\(cell.row == 0 ? "th" : "td") style=\"border:1px solid #888;padding:4px 8px\">"
          } else {
            html += "<br>"
          }
          html += Self.inlineHTML(attributed)
        } else if location.isCode {
          html += "<pre><code>\(Self.inlineHTML(attributed, codeTraits: view.traitCollection))</code></pre>"
        } else {
          let tag = location.heading.map { "h\(min(max($0, 1), 6))" } ?? "div"
          html += "<\(tag)>\(Self.escape(prefix))\(Self.inlineHTML(attributed))</\(tag)>"
        }
      }
      previousCell = cell
    }
    if formatted, let previousCell { html += previousCell.row == 0 ? "</th></tr></table>" : "</td></tr></table>" }
    return (plain, formatted ? "<div style=\"white-space:pre-wrap\">\(html)</div>" : nil)
  }

  fileprivate func copy(formatted: Bool) {
    guard let content = contents(formatted: formatted) else { return }
    if let html = content.html {
      UIPasteboard.general.items = [[
        UTType.utf8PlainText.identifier: content.text,
        UTType.html.identifier: Data(html.utf8),
      ]]
    } else {
      UIPasteboard.general.string = content.text
    }
    clear()
  }

  private static func inlineHTML(_ value: NSAttributedString, codeTraits: UITraitCollection? = nil) -> String {
    let text = value.string as NSString
    var html = ""
    value.enumerateAttributes(in: NSRange(location: 0, length: value.length)) { attributes, range, _ in
      var span = escape(text.substring(with: range))
      if let font = attributes[.font] as? UIFont {
        let traits = font.fontDescriptor.symbolicTraits
        if traits.contains(.traitBold) { span = "<strong>\(span)</strong>" }
        if traits.contains(.traitItalic) { span = "<em>\(span)</em>" }
        if codeTraits == nil, traits.contains(.traitMonoSpace) { span = "<code>\(span)</code>" }
      }
      if let codeTraits {
        var css = ""
        if let color = attributes[.foregroundColor] as? UIColor, color != .label,
          let value = cssColor(color.resolvedColor(with: codeTraits))
        {
          css += "color:\(value);"
        }
        if let color = attributes[.backgroundColor] as? UIColor,
          let value = cssColor(color.resolvedColor(with: codeTraits))
        {
          css += "background-color:\(value);"
        }
        if !css.isEmpty { span = "<span style=\"\(css)\">\(span)</span>" }
      }
      if let strike = attributes[.strikethroughStyle] as? Int, strike != 0 { span = "<del>\(span)</del>" }
      if let link = attributes[.link],
        let url = MarkdownWebURL.normalizedString(from: (link as? URL)?.absoluteString ?? (link as? String ?? ""))
      {
        span = "<a href=\"\(escape(url))\">\(span)</a>"
      }
      html += span
    }
    return html
  }

  private static func cssColor(_ color: UIColor) -> String? {
    var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
    guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
    return "rgba(\(Int(red * 255)),\(Int(green * 255)),\(Int(blue * 255)),\(alpha))"
  }

  private static func escape(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
  }
}

struct MessageSelectionOverlay: UIViewRepresentable {
  let selection: InlineMessageSelection

  func makeUIView(context: Context) -> Surface { Surface(selection: selection) }
  func updateUIView(_ view: Surface, context: Context) {}

  final class Surface: UIView, @preconcurrency UIEditMenuInteractionDelegate, UIGestureRecognizerDelegate {
    private let selection: InlineMessageSelection
    private let highlights = CAShapeLayer()
    private let startHandle = Handle(isStart: true)
    private let endHandle = Handle(isStart: false)
    private var selectedRects: [CGRect] = []
    private var dragOffset = CGPoint.zero
    private weak var activePan: UIPanGestureRecognizer?
    private var dragScroll: CADisplayLink?
    private lazy var editMenu = UIEditMenuInteraction(delegate: self)
    private lazy var outsideTap: UITapGestureRecognizer = {
      let gesture = UITapGestureRecognizer(target: self, action: #selector(tapWhileSelecting(_:)))
      gesture.cancelsTouchesInView = false
      gesture.delegate = self
      return gesture
    }()

    init(selection: InlineMessageSelection) {
      self.selection = selection
      super.init(frame: .zero)
      selection.overlay = self
      layer.addSublayer(highlights)
      for handle in [startHandle, endHandle] {
        handle.isHidden = true
        addSubview(handle)
        handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragHandle(_:))))
      }
      addInteraction(editMenu)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func willMove(toWindow newWindow: UIWindow?) {
      if newWindow !== window {
        window?.removeGestureRecognizer(outsideTap)
        stopDragScroll()
        selection.clear()
      }
      super.willMove(toWindow: newWindow)
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      refresh()
    }

    override func tintColorDidChange() {
      super.tintColorDidChange()
      refresh()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
      [startHandle, endHandle].filter {
        !$0.isHidden && abs($0.knobCenter.x - point.x) <= 18
          && abs($0.knobCenter.y - point.y) <= 11
      }.min {
        hypot($0.knobCenter.x - point.x, $0.knobCenter.y - point.y)
          < hypot($1.knobCenter.x - point.x, $1.knobCenter.y - point.y)
      }
    }

    func refresh() {
      let geometry = selection.geometry(in: self)
      let rectsChanged = selectedRects != geometry.rects
      selectedRects = geometry.rects
      let path = CGMutablePath()
      path.addRects(selectedRects)
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      highlights.fillColor = tintColor.withAlphaComponent(0.26).cgColor
      highlights.path = path
      CATransaction.commit()
      startHandle.place(at: geometry.start)
      endHandle.place(at: geometry.end)
      if !selection.hasSelection {
        outsideTap.view?.removeGestureRecognizer(outsideTap)
      } else if outsideTap.view == nil {
        window?.addGestureRecognizer(outsideTap)
      }
      if rectsChanged {
        if selectedRects.isEmpty { dismissMenu() } else { editMenu.updateVisibleMenuPosition(animated: false) }
      }
    }

    func showMenu() {
      guard let rect = selectedRects.first else { return }
      editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil,
        sourcePoint: CGPoint(x: rect.midX, y: rect.midY)))
    }

    func dismissMenu() { editMenu.dismissMenu() }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction,
      menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu?
    {
      UIMenu(children: [
        UIAction(title: "Copy with Formatting", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
          self?.selection.copy(formatted: true)
        },
        UIAction(title: "Copy as Plain Text") { [weak self] _ in self?.selection.copy(formatted: false) },
      ])
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction,
      targetRectFor configuration: UIEditMenuConfiguration) -> CGRect
    {
      selectedRects.first ?? .null
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
      guard let root = window?.rootViewController?.view,
        touch.view?.isDescendant(of: root) == true else { return false }
      return hitTest(touch.location(in: self), with: nil) == nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
      shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool
    {
      otherGestureRecognizer is LinkHitTestingTextView.WordSelectionTap
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

    @objc private func tapWhileSelecting(_ gesture: UITapGestureRecognizer) {
      if selectedRects.contains(where: { $0.contains(gesture.location(in: self)) }) {
        showMenu()
      } else {
        selection.clear()
      }
    }

    @objc private func dragHandle(_ gesture: UIPanGestureRecognizer) {
      guard let handle = gesture.view as? Handle else { return }
      let point = gesture.location(in: nil)
      if gesture.state == .began {
        let caret = convert(handle.caretCenter, to: nil)
        dragOffset = CGPoint(x: caret.x - point.x, y: caret.y - point.y)
        activePan = gesture
        let displayLink = CADisplayLink(target: self, selector: #selector(scrollDuringDrag(_:)))
        displayLink.add(to: .main, forMode: .common)
        dragScroll = displayLink
      }
      selection.moveHandle(start: handle.isStart, to: pointWithDragOffset(point), state: gesture.state)
      if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
        stopDragScroll()
      }
    }

    private func pointWithDragOffset(_ point: CGPoint) -> CGPoint {
      CGPoint(x: point.x + dragOffset.x, y: point.y + dragOffset.y)
    }

    private func stopDragScroll() {
      dragScroll?.invalidate()
      dragScroll = nil
      activePan = nil
    }

    @objc private func scrollDuringDrag(_ displayLink: CADisplayLink) {
      guard let activePan, let handle = activePan.view as? Handle else { return }
      var ancestor = superview
      while let view = ancestor {
        defer { ancestor = view.superview }
        guard let scroll = view as? UIScrollView, scroll.isScrollEnabled else { continue }
        let inset = scroll.adjustedContentInset
        let first = -inset.top
        let last = scroll.contentSize.height - scroll.bounds.height + inset.bottom
        guard last > first else { continue }
        let point = activePan.location(in: scroll)
        let distanceFromTop = point.y - scroll.bounds.minY - inset.top
        let distanceFromBottom = scroll.bounds.maxY - point.y - inset.bottom
        let edge: CGFloat = 38
        let direction = min(max(edge - distanceFromBottom, 0), edge)
          - min(max(edge - distanceFromTop, 0), edge)
        let delta = direction * CGFloat(displayLink.targetTimestamp - displayLink.timestamp) * 10
        guard delta != 0 else { return }
        let y = min(max(scroll.contentOffset.y + delta, first), last)
        if y != scroll.contentOffset.y {
          scroll.contentOffset.y = y
          selection.moveHandle(start: handle.isStart,
            to: pointWithDragOffset(activePan.location(in: nil)), state: .changed)
        }
        return
      }
    }
  }

  private final class Handle: UIView {
    let isStart: Bool
    private var caretHeight: CGFloat = 0
    var knobCenter: CGPoint {
      CGPoint(x: frame.midX, y: frame.minY + (isStart ? 7.5 : 16.5 + caretHeight))
    }
    var caretCenter: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    init(isStart: Bool) {
      self.isStart = isStart
      super.init(frame: .zero)
      backgroundColor = .clear
      isOpaque = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func place(at caret: CGRect?) {
      isHidden = caret == nil
      guard let caret else { return }
      caretHeight = caret.height
      frame = CGRect(x: caret.midX - 18, y: caret.minY - 12, width: 36, height: caret.height + 24)
      setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
      tintColor.setFill()
      let center = bounds.midX
      UIBezierPath(rect: CGRect(x: center - 1, y: 12, width: 2, height: caretHeight)).fill()
      let knobTop = isStart ? 3 : 12 + caretHeight
      UIBezierPath(ovalIn: CGRect(x: center - 4.5, y: knobTop, width: 9, height: 9)).fill()
    }
  }
}

extension CGRect {
  func distance(to point: CGPoint) -> CGFloat {
    hypot(max(minX - point.x, point.x - maxX, 0), max(minY - point.y, point.y - maxY, 0))
  }
}
