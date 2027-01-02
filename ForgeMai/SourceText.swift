import SwiftUI
import UIKit

/// Color the existing text storage without replacing the user's text, selection or undo history.
struct SourceText: UIViewRepresentable {
  @Binding var text: String
  let path: String
  let size: Double
  let editing: Bool
  let line: Int?
  let wraps: Bool
  var selection: MarkdownSelection? = nil

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeUIView(context: Context) -> UITextView {
    // Use the designated initializer so Swift initializes the gutter before UIKit lays it out.
    let storage = NSTextStorage()
    let layout = NSLayoutManager()
    storage.addLayoutManager(layout)
    let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
    container.widthTracksTextView = wraps
    if !wraps { container.size.width = .greatestFiniteMagnitude }
    layout.addTextContainer(container)
    let view = NumberedTextView(frame: .zero, textContainer: container)
    view.showsHorizontalScrollIndicator = !wraps
    view.autocorrectionType = .no
    view.autocapitalizationType = .none
    view.smartQuotesType = .no
    view.smartDashesType = .no
    view.smartInsertDeleteType = .no
    view.spellCheckingType = selection == nil ? .no : .yes
    selection?.view = view
    view.isFindInteractionEnabled = true
    view.contentInsetAdjustmentBehavior = .always
    view.keyboardDismissMode = .interactive
    view.textContainerInset = UIEdgeInsets(top: 12, left: selection == nil ? 48 : 10, bottom: 20, right: 8)
    view.text = text
    view.delegate = context.coordinator
    context.coordinator.paint(view)
    if let line {
      let range = view.sourceLine(line)
      view.textStorage.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.2), range: range)
      view.selectedRange = NSRange(location: range.location, length: 0)
      DispatchQueue.main.async { view.scrollRangeToVisible(range) }
    }
    return view
  }

  func updateUIView(_ view: UITextView, context: Context) {
    let coordinator = context.coordinator
    let resize = coordinator.parent.size != size
    let focus = editing && !coordinator.parent.editing
    if coordinator.parent.wraps != wraps {
      view.textContainer.widthTracksTextView = wraps
      view.textContainer.size.width = wraps
        ? max(0, view.bounds.width - view.textContainerInset.left - view.textContainerInset.right)
        : .greatestFiniteMagnitude
      view.showsHorizontalScrollIndicator = !wraps
      if wraps { view.contentOffset.x = 0 }
      view.setNeedsLayout()
    }
    coordinator.parent = self
    if view.markedTextRange == nil && !view.text.utf8.elementsEqual(text.utf8) {
      view.text = text
      coordinator.paint(view)
    } else if resize {
      let font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
      view.textStorage.addAttribute(.font, value: font, range: NSRange(location: 0, length: view.textStorage.length))
      view.typingAttributes[.font] = font
      view.setNeedsLayout()
    }
    if view.isEditable != editing { view.isEditable = editing }
    if focus { view.becomeFirstResponder() }
    if !editing && view.isFirstResponder { view.resignFirstResponder() }
  }

  @MainActor final class Coordinator: NSObject, UITextViewDelegate {
    var parent: SourceText
    private let syntax: FileSyntax
    private var repaint: Task<Void, Never>?

    init(_ parent: SourceText) {
      self.parent = parent
      syntax = FileSyntax(path: parent.path)
    }

    func textViewDidChange(_ view: UITextView) {
      parent.text = view.text
      repaint?.cancel()
      repaint = Task { [weak self, weak view] in
        do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
        guard let view, view.markedTextRange == nil else { return }
        self?.paint(view)
      }
    }

    func paint(_ view: UITextView) {
      let storage = view.textStorage
      let range = NSRange(location: 0, length: storage.length)
      let font = UIFont.monospacedSystemFont(ofSize: parent.size, weight: .regular)
      let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.label]
      storage.beginEditing()
      storage.addAttributes(base, range: range)
      syntax.color(storage)
      storage.endEditing()
      view.typingAttributes = base
      if parent.selection == nil { (view as? NumberedTextView)?.updateLines() }
    }
  }
}

private final class NumberedTextView: UITextView {
  private var starts: [Int] = []
  private var numbers: [UILabel] = []

  func updateLines() {
    starts = [0]
    let source = textStorage.string as NSString
    var index = 0
    while index < source.length {
      index = NSMaxRange(source.lineRange(for: NSRange(location: index, length: 0)))
      if index < source.length { starts.append(index) }
    }
    setNeedsLayout()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard !starts.isEmpty else { return }
    let inset = textContainerInset
    let visible = bounds.offsetBy(dx: -inset.left, dy: -inset.top)
    let glyphs = layoutManager.glyphRange(forBoundingRect: visible, in: textContainer)
    let range = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    var low = 0
    var high = starts.count
    while low < high {
      let mid = (low + high) / 2
      if starts[mid] < range.location { low = mid + 1 } else { high = mid }
    }
    var used = 0
    while low < starts.count && starts[low] < NSMaxRange(range) && starts[low] < textStorage.length {
      if numbers.count == used {
        let label = UILabel()
        label.textColor = .secondaryLabel
        label.textAlignment = .right
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.adjustsFontSizeToFitWidth = true
        label.isAccessibilityElement = false
        addSubview(label)
        numbers.append(label)
      }
      let glyph = layoutManager.glyphIndexForCharacter(at: starts[low])
      let rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
      let label = numbers[used]
      label.frame = CGRect(x: 2, y: rect.minY + inset.top, width: 40, height: rect.height)
      label.text = String(low + 1)
      label.isHidden = false
      used += 1
      low += 1
    }
    for label in numbers.dropFirst(used) { label.isHidden = true }
  }
}

private struct FileSyntax {
  let pattern: NSRegularExpression?
  let colors: [UIColor]

  init(path: String) {
    let name = (path as NSString).lastPathComponent.lowercased()
    let ext = (name as NSString).pathExtension
    let language = ext.isEmpty ? name : ext
    var rules: [(String, UIColor)] = []
    let strings = (#""(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*'"#, UIColor.systemRed)
    let number = (#"\b(?:0x[\da-fA-F]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)\b"#, UIColor.systemOrange)
    switch language {
    case "txt", "text", "log", "license", "readme": break
    case "diff", "patch":
      rules = [(#"^@@.*"#, .systemPurple), (#"^\+.*"#, .systemGreen), (#"^-.*"#, .systemRed)]
    case "md", "mdx", "markdown", "mdown":
      rules = [(#"^#{1,6}\s.*"#, .systemPurple), (#"^\s*(?:>|[-*+]|\d+\.)\s"#, .systemOrange),
        (#"\x60[^\x60]*\x60"#, .systemRed), (#"\[[^\]\n]*\]\([^)\n]*\)"#, .systemBlue),
        (#"\*\*[^*\n]+\*\*"#, .systemIndigo)]
    case "xml", "html", "htm", "svg", "plist", "xhtml":
      rules = [(#"<!--[\s\S]*?-->"#, .secondaryLabel), (#"</?[\w:.-]+"#, .systemPurple),
        (#"\b[\w:.-]+(?=\s*=)"#, .systemTeal), strings]
    case "json", "jsonl", "jsonc", "yaml", "yml", "toml", "ini", "env", ".env", "properties":
      rules = [(#"(?:#|//|;).*"#, .secondaryLabel),
        (#""(?:\\.|[^"\\\r\n])*"(?=\s*:)|\b[\w.-]+(?=\s*[:=])|^\[[^\]\n]+\]"#, .systemBlue),
        strings, (#"\b(?:true|false|null|yes|no)\b"#, .systemPurple), number]
    default:
      let hash = ["py","pyi","rb","sh","bash","zsh","fish","pl","r","makefile","dockerfile","ps1"].contains(language)
      let dash = ["sql","lua","hs"].contains(language)
      let comment = hash ? "#.*" : dash ? "--.*" : #"//.*|/\*[\s\S]*?(?:\*/|\z)"#
      rules = [(comment, .secondaryLabel), strings, (#"\x60[^\x60]*\x60"#, .systemRed)]
      let common = "as break case continue default do else false for if in return switch true while"
      let specific: String
      switch language {
      case "swift":
        specific = """
          actor async await catch class defer enum final func guard import let nil private public self static
          struct throw throws try var extension protocol override mutating typealias some any where init get
          set weak internal open associatedtype nonisolated is super fileprivate convenience inout
          """
      case "py", "pyi":
        specific = "async await class def import from lambda yield pass raise except finally with not and or is None True False elif match try global del assert"
      case "js", "ts", "tsx", "jsx", "mjs", "cjs":
        specific = "async await catch class const enum export function import let null throw try var type of from new interface extends implements this void readonly abstract protected string boolean undefined typeof yield"
      case "go":
        specific = "func defer import nil var const type struct interface package go range map chan select fallthrough"
      case "rs":
        specific = "async await const enum let self static struct type fn impl trait match pub use mod mut ref move unsafe crate super where"
      case "sh", "bash", "zsh", "fish", "makefile":
        specific = "function then fi done echo export local esac until elif source set"
      case "rb", "lua":
        specific = "class def end nil function local then require module unless until self not and or"
      default:
        specific = """
          abstract async await auto bool boolean catch char class const double enum extends final float fun
          function implements import int interface long namespace new null object override package private
          protected public static string struct template this throw try typedef unsigned using val var void
          """
      }
      let words = (common + " " + specific).split(whereSeparator: \.isWhitespace).joined(separator: "|")
      rules += [(#"\b(?:"# + words + #")\b"#, .systemPurple), number,
        (#"[@$][\w.]+"#, .systemIndigo), (#"\b[A-Za-z_]\w*(?=\s*\()"#, .systemBlue),
        (#"\b[A-Z]\w*"#, .systemTeal)]
      if language == "sql" {
        rules.insert((#"(?i:\b(?:select|from|where|join|order|by|group|having|insert|into|values|update|delete|create|table|drop|unique|index|as|and|or|null|limit|on|set)\b)"#, .systemPurple), at: 0)
      }
    }
    colors = rules.map(\.1)
    pattern = rules.isEmpty ? nil : try? NSRegularExpression(
      pattern: rules.map { "(" + $0.0 + ")" }.joined(separator: "|"), options: .anchorsMatchLines)
  }

  func color(_ storage: NSTextStorage) {
    let range = NSRange(location: 0, length: storage.length)
    pattern?.enumerateMatches(in: storage.string, range: range) { match, _, _ in
      guard let match else { return }
      for i in colors.indices where match.range(at: i + 1).location != NSNotFound {
        storage.addAttribute(.foregroundColor, value: colors[i], range: match.range)
        break
      }
    }
  }
}

extension UITextView {
  func sourceLine(_ line: Int) -> NSRange {
    let source = text as NSString
    var index = 0
    for _ in 1..<max(1, line) where index < source.length {
      index = NSMaxRange(source.lineRange(for: NSRange(location: index, length: 0)))
    }
    return source.lineRange(for: NSRange(location: index, length: 0))
  }
}
