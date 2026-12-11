import MaiUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

struct MessageSelectionAnchor {
  let partID: Int
  let blockID: Int
  let point: CGPoint

  var elementID: String { "part-\(partID)-\(blockID)" }
}

extension View {
  @ViewBuilder
  func messageTextSelectionGesture(_ action: ((Int, CGPoint) -> Void)?, blockID: Int = 0) -> some View {
    if let action {
      simultaneousGesture(SpatialTapGesture(count: 2).onEnded { action(blockID, $0.location) })
    } else {
      self
    }
  }
}

struct MessageSelectionDocument: Identifiable {
  struct Section {
    let id: Int
    let text: String
    let blocks: [MarkdownBlock]?
  }

  let id = UUID()
  let sections: [Section]
  let appearance: AppearanceSettings
  let fontFamily: AppearanceFontFamily
  let anchor: MessageSelectionAnchor?

  @MainActor
  func html(colorScheme: ColorScheme) -> String {
    let font = fontFamily.uiFont(size: appearance.fontSize)
    let cssFont: String = switch fontFamily {
    case .system: "-apple-system"
    case .serif: "ui-serif"
    case .rounded: "ui-rounded"
    case .monospaced: "ui-monospace"
    case .installed:
      "'\(font.familyName.filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" })', -apple-system"
    }
    let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
    let content = sections.map { section in
      guard let blocks = section.blocks else {
        return "<p dir=\"auto\" id=\"part-\(section.id)-0\">\(Self.escape(section.text))</p>"
      }
      return blocks.map { block in
        "<div dir=\"auto\" id=\"part-\(section.id)-\(block.id)\">\(Self.html(block, traits: traits))</div>"
      }.joined()
    }.joined()
    let layout = appearance.tableLayout.rawValue
    return """
      <!doctype html>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
      <style>
      :root { color-scheme: \(colorScheme == .dark ? "dark" : "light"); }
      body { margin: 0; background: transparent; color: CanvasText; }
      main { box-sizing: border-box; max-width: 720px; margin: auto; padding: 18px 26px;
             font-family: \(cssFont); font-size: \(font.pointSize)px;
             line-height: calc(1.2em + \(appearance.lineSpacing)px); overflow-wrap: anywhere; }
      main > * { margin: 0 0 .6em; }
      p, li, th, td { white-space: pre-wrap; }
      p, h1, h2, h3, h4, h5, h6, pre, blockquote, ul, ol { margin: 0; }
      h1 { font-size: 1.55em; } h2 { font-size: 1.32em; } h3 { font-size: 1.16em; }
      h4 { font-size: 1.04em; } h5 { font-size: .96em; } h6 { font-size: .88em; }
      h1, h2, h3, h4, h5, h6 { line-height: 1.2; }
      p.markdown { text-align: \(appearance.justifyText ? "justify" : "start"); }
      ul, ol { padding-inline-start: 1.6em; }
      blockquote { border-inline-start: 3px solid GrayText; padding-inline-start: .7em; white-space: pre-wrap; }
      pre, .table-scroll { overflow-x: auto; }
      pre { background: color-mix(in srgb, CanvasText 6%, transparent); border-radius: 8px; padding: .7em; }
      table { border-collapse: collapse; }
      th, td { border: 1px solid GrayText; padding: .45em .55em; }
      th { background: color-mix(in srgb, CanvasText 10%, transparent); }
      .compact table { width: 100%; table-layout: fixed; }
      .balanced th, .balanced td { min-width: 6em; max-width: 13em; }
      .expanded th, .expanded td { white-space: pre; }
      a { color: LinkText; }
      </style>
      <main class="\(layout)">\(content)</main>
      """
  }

  @MainActor
  private static func html(_ block: MarkdownBlock, traits: UITraitCollection) -> String {
    switch block.kind {
    case .heading(let level, let text):
      let tag = "h\(min(max(level, 1), 6))"
      return "<\(tag)>\(inline(text))</\(tag)>"
    case .text(let text):
      return "<p class=\"markdown\">\(inline(text))</p>"
    case .blockquote(let text):
      return "<blockquote>\(inline(text))</blockquote>"
    case .horizontalRule:
      return "<hr>"
    case .code(let language, let code):
      let highlighted = SyntaxHighlighter.highlight(code, language: language)
      let contents = highlighted.runs.map { run in
        let text = escape(String(highlighted.characters[run.range]))
        var styles = ""
        if let foreground = run.foregroundColor, foreground != .primary,
          let color = cssColor(foreground, traits: traits)
        {
          styles += "color:\(color);"
        }
        if let background = run.backgroundColor, let color = cssColor(background, traits: traits) {
          styles += "background-color:\(color);"
        }
        return styles.isEmpty ? text : "<span style=\"\(styles)\">\(text)</span>"
      }.joined()
      return "<pre><code>\(contents)</code></pre>"
    case .mermaid(let source):
      return "<pre><code>\(escape(source))</code></pre>"
    case .table(let headers, let rows, let alignments):
      func row(_ cells: [String], tag: String) -> String {
        "<tr>" + headers.indices.map { index in
          let alignment = alignments.indices.contains(index) ? alignments[index] : .leading
          let css = alignment == .trailing ? "end" : alignment == .center ? "center" : "start"
          let cell = cells.indices.contains(index) ? inline(cells[index]) : ""
          return "<\(tag) style=\"text-align:\(css)\">\(cell)</\(tag)>"
        }.joined() + "</tr>"
      }
      let header = row(headers, tag: "th")
      let body = rows.map { row($0, tag: "td") }.joined()
      return "<div class=\"table-scroll\"><table><thead>\(header)</thead><tbody>\(body)</tbody></table></div>"
    case .bulletList(let items):
      return "<ul>" + items.map { "<li>\(inline($0))</li>" }.joined() + "</ul>"
    case .orderedList(let items):
      return "<ol>" + items.map { item in
        "<li value=\"\(item.number)\">\(inline(item.text))</li>"
      }.joined() + "</ol>"
    case .taskList(let items):
      return "<ul>" + items.map { "<li>\($0.checked ? "☑" : "☐") \(inline($0.text))</li>" }.joined() + "</ul>"
    case .footnotes(let items):
      return "<ol>" + items.map { "<li><sup>\(escape($0.key))</sup> \(inline($0.text))</li>" }.joined() + "</ol>"
    }
  }

  @MainActor
  private static func inline(_ value: String) -> String {
    let attributed = attributedInlineMarkdown(value)
    return attributed.runs.map { run in
      var text = escape(String(attributed.characters[run.range]))
      if let intent = run.inlinePresentationIntent {
        if intent.contains(.code) { text = "<code>\(text)</code>" }
        if intent.contains(.stronglyEmphasized) { text = "<strong>\(text)</strong>" }
        if intent.contains(.emphasized) { text = "<em>\(text)</em>" }
        if intent.contains(.strikethrough) { text = "<del>\(text)</del>" }
      }
      if let url = run.link, let safeURL = MarkdownWebURL.normalizedString(from: url.absoluteString) {
        text = "<a href=\"\(escape(safeURL))\">\(text)</a>"
      }
      return text
    }.joined()
  }

  private static func escape(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
  }

  @MainActor
  private static func cssColor(_ color: Color, traits: UITraitCollection) -> String? {
    var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
    guard UIColor(color).resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
    else { return nil }
    return "rgba(\(Int(red * 255)),\(Int(green * 255)),\(Int(blue * 255)),\(alpha))"
  }

  static let selectionScript = """
    const message = document.querySelector('main');
    const currentRange = () => {
      const selection = getSelection();
      if (selection.isCollapsed || !selection.rangeCount) return null;
      const range = selection.getRangeAt(0).cloneRange();
      if (!range.intersectsNode(message)) return null;
      if (!message.contains(range.startContainer)) range.setStart(message, 0);
      if (!message.contains(range.endContainer)) range.setEnd(message, message.childNodes.length);
      return range.collapsed ? null : range;
    };
    document.addEventListener('selectionchange', () => {
      window.webkit?.messageHandlers?.selection?.postMessage(currentRange() !== null);
    });

    function selectAtTap(id, x, y) {
      const block = document.getElementById(id);
      if (!block) return;
      const blockRect = block.getBoundingClientRect();
      const offsetY = Math.min(y, blockRect.height);
      window.scrollBy(0, blockRect.top + offsetY - innerHeight / 2);
      const rect = block.getBoundingClientRect();
      const pointX = rect.left + x;
      const pointY = rect.top + offsetY;
      const range = document.caretRangeFromPoint(pointX, pointY);
      const node = range?.startContainer;
      if (node?.nodeType !== Node.TEXT_NODE || !block.contains(node)) return;
      const words = new Intl.Segmenter(undefined, { granularity: 'word' }).segment(node.data);
      const offset = range.startOffset;
      for (const index of [offset, offset - 1]) {
        const word = words.containing(index);
        if (!word?.isWordLike) continue;
        range.setStart(node, word.index);
        range.setEnd(node, word.index + word.segment.length);
        if ([...range.getClientRects()].some(rect =>
          pointX >= rect.left && pointX <= rect.right && pointY >= rect.top && pointY <= rect.bottom
        )) {
          getSelection().setBaseAndExtent(node, range.startOffset, node, range.endOffset);
          return;
        }
      }
    }

    function selectionForCopy(formatted) {
      const range = currentRange();
      if (!range) return null;
      const text = getSelection().toString();
      if (!formatted) return { text };

      // A partial range within a single run needs its enclosing emphasis,
      // link, list or table elements as well as the children cloned by Range.
      let fragment = range.cloneContents();
      let parent = range.commonAncestorContainer;
      if (parent.nodeType !== Node.ELEMENT_NODE) parent = parent.parentElement;
      while (parent !== message) {
        const wrapper = parent.cloneNode(false);
        wrapper.append(fragment);
        fragment = wrapper;
        parent = parent.parentElement;
      }
      const container = document.createElement('div');
      container.style.whiteSpace = 'pre-wrap';
      container.append(fragment);
      for (const element of container.querySelectorAll('[id]')) element.removeAttribute('id');
      for (const cell of container.querySelectorAll('td, th')) {
        cell.style.border = '1px solid #888';
        cell.style.padding = '4px 8px';
      }
      return { text, html: container.outerHTML };
    }
    """
}

struct RenderedMessageSelectionSheet: View {
  @Environment(\.dismiss) private var dismiss
  let document: MessageSelectionDocument
  @State private var selection = MessageSelectionWebView.Selection()

  var body: some View {
    NavigationStack {
      MessageSelectionWebView(document: document, selection: selection)
        .navigationTitle("Select Text")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Done") { dismiss() }
          }
          ToolbarItem(placement: .primaryAction) {
            Menu {
              Button("Copy with Formatting") { selection.copy(formatted: true) }
              Button("Copy as Plain Text") { selection.copy(formatted: false) }
            } label: {
              Label("Copy Selection", systemImage: "doc.on.doc")
            }
            .disabled(!selection.hasRange)
          }
        }
    }
    .presentationDetents([.large])
  }
}

private struct MessageSelectionWebView: UIViewRepresentable {
  @Environment(\.colorScheme) private var colorScheme
  let document: MessageSelectionDocument
  let selection: Selection

  func makeCoordinator() -> Selection { selection }

  func makeUIView(context: Context) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.defaultWebpagePreferences.allowsContentJavaScript = false
    configuration.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "selection")
    configuration.userContentController.addUserScript(WKUserScript(
      source: MessageSelectionDocument.selectionScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
    let view = WKWebView(frame: .zero, configuration: configuration)
    view.allowsLinkPreview = false
    view.navigationDelegate = context.coordinator
    view.isOpaque = false
    view.backgroundColor = .clear
    view.scrollView.backgroundColor = .clear
    context.coordinator.webView = view
    context.coordinator.anchor = document.anchor
    view.loadHTMLString(document.html(colorScheme: colorScheme), baseURL: nil)
    return view
  }

  func updateUIView(_ view: WKWebView, context: Context) {}

  static func dismantleUIView(_ view: WKWebView, coordinator: Selection) {
    view.configuration.userContentController.removeScriptMessageHandler(forName: "selection", contentWorld: .defaultClient)
  }

  @MainActor @Observable
  final class Selection: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private(set) var hasRange = false
    weak var webView: WKWebView?
    var anchor: MessageSelectionAnchor?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
      hasRange = (message.body as? Bool) == true
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
      navigationAction.request.url?.absoluteString == "about:blank" ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      guard let anchor else { return }
      self.anchor = nil
      webView.callAsyncJavaScript(
        "selectAtTap(id, x, y)",
        arguments: ["id": anchor.elementID, "x": Double(anchor.point.x), "y": Double(anchor.point.y)],
        in: nil, in: .defaultClient, completionHandler: nil)
    }

    func copy(formatted: Bool) {
      Task {
        guard let webView,
          let result = try? await webView.callAsyncJavaScript(
            "return selectionForCopy(formatted)", arguments: ["formatted": formatted],
            in: nil, contentWorld: .defaultClient) as? [String: String],
          let text = result["text"], !text.isEmpty
        else { return }
        if let html = result["html"] {
          UIPasteboard.general.items = [[
            UTType.utf8PlainText.identifier: text,
            UTType.html.identifier: Data(html.utf8),
          ]]
        } else {
          UIPasteboard.general.string = text
        }
      }
    }
  }
}
