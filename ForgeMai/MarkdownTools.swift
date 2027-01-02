import SwiftUI
import UIKit

/// Keep edits in the same text view so UIKit owns selection, composition and undo.
@MainActor final class MarkdownSelection {
  weak var view: UITextView?

  func replace(_ prefix: String, _ suffix: String = "", placeholder: String = "", line: Bool = false) {
    guard let view, view.isEditable, view.markedTextRange == nil else { return }
    let source = view.text as NSString
    var range = view.selectedRange
    guard range.location != NSNotFound else { return }
    if line {
      range = source.lineRange(for: range)
      while range.length > 0 && [10, 13].contains(source.character(at: NSMaxRange(range) - 1)) {
        range.length -= 1
      }
    }
    let content = range.length == 0 ? placeholder : source.substring(with: range)
    let eol = view.text.contains("\r\n") ? "\r\n" : "\n"
    let before = prefix.replacingOccurrences(of: "\n", with: eol)
    let after = suffix.replacingOccurrences(of: "\n", with: eol)
    let body = line ? content.replacingOccurrences(of: "\n", with: "\n" + before) : content
    view.selectedRange = range
    view.insertText(before + body + after)
    view.selectedRange = NSRange(location: range.location + before.utf16.count, length: body.utf16.count)
    view.scrollRangeToVisible(view.selectedRange)
    view.becomeFirstResponder()
  }
}

struct MarkdownTools: View {
  let selection: MarkdownSelection
  var pickPage: (() -> Void)? = nil

  var body: some View {
    HStack(spacing: 0) {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 0) {
          Menu {
            ForEach(1...6, id: \.self) { level in
              Button("Heading \(level)") {
                selection.replace(String(repeating: "#", count: level) + " ", placeholder: "Heading", line: true)
              }
            }
          } label: { icon("Heading", "textformat.size") }
          tool("Bold", "bold") { selection.replace("**", "**") }
          tool("Italic", "italic") { selection.replace("*", "*") }
          tool("Inline code", "chevron.left.forwardslash.chevron.right") { selection.replace("`", "`") }
          if let pickPage { tool("Link to page", "book.pages", pickPage) }
          tool("Link", "link") { selection.replace("[", "](https://)", placeholder: "Title") }
          tool("Bullet list", "list.bullet") { selection.replace("- ", line: true) }
          tool("Checklist", "checklist") { selection.replace("- [ ] ", line: true) }
          tool("Numbered list", "list.number") { selection.replace("1. ", line: true) }
          tool("Quote", "text.quote") { selection.replace("> ", line: true) }
          tool("Code block", "curlybraces") { selection.replace("```\n", "\n```\n") }
          tool("Indent", "increase.indent") { selection.replace("  ", line: true) }
          tool("Undo", "arrow.uturn.backward") { selection.view?.undoManager?.undo() }
          tool("Redo", "arrow.uturn.forward") { selection.view?.undoManager?.redo() }
          tool("Find and replace", "magnifyingglass") {
            selection.view?.findInteraction?.presentFindNavigator(showingReplace: true)
          }
        }
      }
      Divider().frame(height: 24)
      tool("Hide keyboard", "keyboard.chevron.compact.down") { selection.view?.resignFirstResponder() }
    }.background(.bar)
  }

  private func tool(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) { icon(title, symbol) }
  }

  private func icon(_ title: String, _ symbol: String) -> some View {
    Label(title, systemImage: symbol).labelStyle(.iconOnly)
      .frame(width: 44, height: 44).contentShape(Rectangle())
  }
}
