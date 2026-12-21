import AppKit
import MaiCore
import SwiftUI

struct MacComposer: View {
  @Binding var text: String
  var prompts: PromptCatalog
  var aliases: CommandAliasStore?
  var submit: () -> Void
  @State private var completion = MacPromptCompletion()

  var body: some View {
    MacComposerEditor(text: $text, prompts: prompts, aliases: aliases, completion: completion, submit: submit)
      .frame(maxWidth: .infinity)
      .overlay(alignment: .topLeading) {
        if !completion.matches.isEmpty {
          MacPromptCompletionList(completion: completion)
            // Anchor the popup's bottom above the editor without letting the
            // conditional overlay discard a custom alignment guide.
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 14)
            .frame(height: 0, alignment: .bottom)
        }
      }
  }
}

/// Keep AppKit text editing/IME behavior, with the REPL's Return-to-send rule.
private struct MacComposerEditor: NSViewRepresentable {
  @Binding var text: String
  var prompts: PromptCatalog
  var aliases: CommandAliasStore?
  var completion: MacPromptCompletion
  var submit: () -> Void
  private var typography = MacChatTypography()

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.scrollerStyle = .overlay
    scroll.drawsBackground = false
    let editor = ComposerTextView()
    editor.completion = completion
    completion.choose = { [weak editor] index in editor?.applyCompletion(at: index, finish: true) }
    editor.delegate = context.coordinator
    editor.isRichText = false
    editor.writingToolsBehavior = .none
    editor.allowsUndo = true
    editor.isAutomaticQuoteSubstitutionEnabled = false
    editor.isAutomaticDashSubstitutionEnabled = false
    editor.isAutomaticTextReplacementEnabled = false
    editor.font = typography.editorFont
    editor.textColor = .textColor
    editor.drawsBackground = false
    editor.textContainerInset = NSSize(width: 0, height: 6)
    editor.textContainer?.lineFragmentPadding = 0
    editor.isVerticallyResizable = true
    editor.isHorizontallyResizable = false
    editor.minSize = .zero
    editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    editor.autoresizingMask = [.width]
    editor.textContainer?.widthTracksTextView = true
    editor.setAccessibilityLabel("Message")
    editor.setAccessibilityHelp(aliases == nil ? "Return sends. Shift-Return adds a new line."
      : "Return sends. Shift-Return adds a new line. Type / for aliases, prompts and skills, or /alias to manage aliases; Tab completes.")
    scroll.documentView = editor
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    context.coordinator.parent = self
    guard let editor = scroll.documentView as? ComposerTextView else { return }
    editor.submit = submit
    let catalogChanged = editor.prompts != prompts
    editor.prompts = prompts
    editor.aliases = aliases
    let font = typography.editorFont
    if editor.font != font {
      editor.font = font
      editor.needsMeasurement = true
    }
    var replaced = false
    if editor.string != text, !editor.hasMarkedText() {
      editor.updatingCompletion = true
      editor.needsMeasurement = true
      editor.string = text
      editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
      editor.updatingCompletion = false
      replaced = true
    }
    if replaced || catalogChanged {
      // Publishing popup state during updateNSView would reenter SwiftUI's
      // update. Read the editor's latest state on the next main-actor turn.
      Task { @MainActor [weak editor] in editor?.refreshCompletions() }
    }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
    guard let width = proposal.width, width.isFinite, width > 0,
      let editor = scroll.documentView as? ComposerTextView else { return nil }
    return CGSize(width: width, height: editor.fittingHeight(for: width))
  }

  @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: MacComposerEditor
    init(_ parent: MacComposerEditor) { self.parent = parent }
    func textDidChange(_ notification: Notification) {
      guard let editor = notification.object as? ComposerTextView else { return }
      editor.needsMeasurement = true
      parent.text = editor.string
      editor.refreshCompletions()
    }
    func textViewDidChangeSelection(_ notification: Notification) {
      (notification.object as? ComposerTextView)?.refreshCompletions()
    }
  }
}

@MainActor private final class ComposerTextView: NSTextView {
  var submit: (() -> Void)?
  var prompts = PromptCatalog(builtins: [])
  var aliases: CommandAliasStore?
  var completion: MacPromptCompletion?
  var updatingCompletion = false

  func refreshCompletions() {
    guard !updatingCompletion else { return }
    guard !hasMarkedText(), window?.firstResponder === self else { completion?.dismiss(); return }
    completion?.update(text: string, selection: selectedRange(), catalog: prompts,
      aliases: (try? aliases?.load()) ?? [:])
  }

  func applyCompletion(at index: Int, finish: Bool) {
    guard let completion, completion.matches.indices.contains(index), !hasMarkedText() else { return }
    let range = completion.replacementRange
    guard let token = Range(range, in: string), String(string[token].prefix(1)) == completion.prefix else { return }
    var replacement = completion.prefix + completion.matches[index].commandName
    if finish, NSMaxRange(range) == (string as NSString).length { replacement += " " }
    guard shouldChangeText(in: range, replacementString: replacement) else { return }
    updatingCompletion = true
    textStorage?.replaceCharacters(in: range, with: replacement)
    setSelectedRange(NSRange(location: range.location + (replacement as NSString).length, length: 0))
    didChangeText()
    scrollRangeToVisible(selectedRange())
    updatingCompletion = false
    completion.replacementRange.length = (replacement as NSString).length
    completion.selected = index
    if finish { completion.dismiss() }
    window?.makeFirstResponder(self)
  }

  override func resignFirstResponder() -> Bool {
    let resigned = super.resignFirstResponder()
    if resigned {
      Task { @MainActor [weak self] in
        guard let self, window?.firstResponder !== self else { return }
        completion?.dismiss()
      }
    }
    return resigned
  }

  // SwiftUI probes several widths. Keep a separate, bounded layout so probes
  // never resize the live editor or rebuild TextKit for each proposed width.
  var needsMeasurement = true
  private let measurementStorage = NSTextStorage()
  private lazy var measurementContainer: NSTextContainer = {
    let layout = NSLayoutManager()
    let container = NSTextContainer(containerSize: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    container.maximumNumberOfLines = 5
    measurementStorage.addLayoutManager(layout)
    layout.addTextContainer(container)
    return container
  }()

  func fittingHeight(for width: CGFloat) -> CGFloat {
    let container = measurementContainer
    guard let font, let textStorage, let layout = container.layoutManager else { return 0 }
    if needsMeasurement {
      measurementStorage.setAttributedString(textStorage)
      needsMeasurement = false
    }
    let available = max(1, width - textContainerInset.width * 2)
    if container.size.width != available { container.size.width = available }
    layout.ensureLayout(for: container)
    let lineHeight = layout.defaultLineHeight(for: font)
    let textHeight = max(layout.usedRect(for: container).height, layout.extraLineFragmentRect.maxY)
    return ceil(min(max(textHeight, lineHeight), lineHeight * 5) + textContainerInset.height * 2)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    window?.makeFirstResponder(self)
  }

  override func keyDown(with event: NSEvent) {
    if event.keyCode == 48, !hasMarkedText(), completion?.matches.isEmpty == true,
      event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
      refreshCompletions()
    }
    if !hasMarkedText(), event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
      let completion, !completion.matches.isEmpty {
      if event.keyCode == 53 { completion.dismiss(); return }
      if event.keyCode == 48 {
        applyCompletion(at: max(0, completion.selected), finish: true)
        return
      }
      if event.keyCode == 125 || event.keyCode == 126 {
        let backwards = event.keyCode == 126
        let count = completion.matches.count
        let next = completion.selected < 0 ? (backwards ? count - 1 : 0)
          : (completion.selected + (backwards ? count - 1 : 1)) % count
        completion.selected = next
        return
      }
    }
    if (event.keyCode == 36 || event.keyCode == 76),
      !event.modifierFlags.contains(.shift), !hasMarkedText() {
      completion?.dismiss()
      submit?()
      return
    }
    super.keyDown(with: event)
  }
}
