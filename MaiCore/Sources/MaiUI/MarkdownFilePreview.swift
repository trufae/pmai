import MaiMarkdown
import SwiftUI

public struct MarkdownFilePreview: View {
  private let content: MarkdownBody

  public init(text: String, size: CGFloat) {
    content = MarkdownBody(text: text, size: size)
  }

  public var body: some View {
    ScrollView { content.padding() }
  }
}

public struct MarkdownBody: View {
  @AppStorage("markdown.wrapCode") private var wrapCode = false
  @ScaledMetric private var bodySize: CGFloat = 16
  private let blocks: [MarkdownBlock]
  private let design: Font.Design
  private let fixedSize: CGFloat?
  private var zoom = TextZoom(16)
  private var size: CGFloat { fixedSize ?? (bodySize * zoom.size / 16) }

  public init(text: String, size: CGFloat? = nil, design: Font.Design = .default) {
    self.design = design
    self.blocks = MarkdownBlockParser.blocks(from: text.replacingOccurrences(of: "\r\n", with: "\n"))
    fixedSize = size
  }

  public var body: some View {
    Group {
      if fixedSize != nil {
        LazyVStack(alignment: .leading, spacing: 12) { content }
      } else {
        VStack(alignment: .leading, spacing: 12) { content }
          .simultaneousGesture(zoom.gesture)
      }
    }
    .font(.system(size: size, design: design))
    .textSelection(.enabled)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var content: some View {
    ForEach(blocks.indices, id: \.self) { index in block(blocks[index]) }
  }

  private func inline(_ text: String) -> Text {
    let value = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    return Text(value ?? AttributedString(text))
  }

  @ViewBuilder private func block(_ block: MarkdownBlock) -> some View {
    switch block {
    case .heading(let level, let text):
      inline(text).font(.system(size: size + CGFloat(max(1, 4 - level)) * 4, weight: .bold, design: design))
        .accessibilityAddTraits(.isHeader)
    case .paragraph(let text): inline(text)
    case .quote(let text):
      inline(text).foregroundStyle(.secondary).padding(.leading, 12)
        .overlay(alignment: .leading) { Rectangle().fill(.tertiary).frame(width: 3) }
    case .rule: Divider()
    case .code(let language, let code):
      let snippet = Text(SyntaxHighlighter.highlight(code, language: language))
        .font(.system(size: size, design: .monospaced)).padding(12)
      Group {
        if wrapCode { snippet.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true) }
        else { ScrollView(.horizontal) { snippet } }
      }.background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    case .bullets(let items):
      ForEach(items.indices, id: \.self) { i in inline("•  " + items[i]) }
    case .ordered(let items):
      ForEach(items.indices, id: \.self) { i in inline(items[i].label + "  " + items[i].text) }
    case .tasks(let items):
      ForEach(items.indices, id: \.self) { i in
        HStack(alignment: .firstTextBaseline) {
          Image(systemName: items[i].checked ? "checkmark.square" : "square")
            .font(.system(size: size))
          inline(items[i].text)
        }
      }
    case .footnotes(let items):
      ForEach(items.indices, id: \.self) { i in inline(items[i].key + "  " + items[i].text).font(.system(size: size * 0.85, design: design)) }
    case .table(let table):
      ScrollView(.horizontal) {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
          GridRow {
            ForEach(table.headers.indices, id: \.self) { i in inline(table.headers[i]).bold() }
          }
          Divider()
          ForEach(table.rows.indices, id: \.self) { row in
            GridRow {
              ForEach(table.rows[row].indices, id: \.self) { column in inline(table.rows[row][column]) }
            }
          }
        }
      }
    }
  }
}
