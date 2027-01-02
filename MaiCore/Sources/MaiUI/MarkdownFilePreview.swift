import MaiMarkdown
import SwiftUI

public struct MarkdownFilePreview: View {
  private let content: MarkdownBody

  public init(text: String, size: CGFloat, navigable: Bool = false) {
    content = MarkdownBody(text: text, size: size, navigable: navigable)
  }

  public var body: some View {
    ScrollView { content.padding() }
  }
}

public struct MarkdownBody: View {
  @AppStorage("markdown.wrapCode") private var wrapCode = false
  @ScaledMetric private var bodySize: CGFloat = 16
  private let blocks: [MarkdownBlock]
  private let anchors: [Int: String]
  private let design: Font.Design
  private let fixedSize: CGFloat?
  @Environment(\.markdownZoomPoints) private var sharedZoom: CGFloat?
  private var zoom = TextZoom(16)
  private var size: CGFloat { fixedSize ?? (bodySize * (sharedZoom ?? zoom.size) / 16) }

  public init(text: String, size: CGFloat? = nil, design: Font.Design = .default, navigable: Bool = false) {
    self.design = design
    self.blocks = MarkdownBlockParser.blocks(from: text.replacingOccurrences(of: "\r\n", with: "\n"))
    fixedSize = size
    var ids: [Int: String] = [:]
    if navigable {
      var slugs = MarkdownAnchors()
      for (index, block) in blocks.enumerated() {
        if case .heading(_, let title) = block { ids[index] = slugs.next(MarkdownInlineParser.plainText(title)) }
      }
    }
    anchors = ids
  }

  public var body: some View {
    Group {
      if fixedSize != nil && anchors.isEmpty {
        LazyVStack(alignment: .leading, spacing: 12) { content }
      } else if sharedZoom != nil || fixedSize != nil {
        VStack(alignment: .leading, spacing: 12) { content }
      } else {
        VStack(alignment: .leading, spacing: 12) { content }.textZoom(zoom)
      }
    }
    .font(.system(size: size, design: design))
    .textSelection(.enabled)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var content: some View {
    ForEach(blocks.indices, id: \.self) { index in
      if let id = anchors[index] { block(blocks[index]).id(id) }
      else { block(blocks[index]) }
    }
  }

  @ViewBuilder private func block(_ block: MarkdownBlock) -> some View {
    switch block {
    case .heading(let level, let text):
      InlineMarkdown(text, heading: level).font(.system(size: size + CGFloat(max(1, 4 - level)) * 4, weight: .bold, design: design))
        .accessibilityAddTraits(.isHeader)
    case .paragraph(let text): InlineMarkdown(text)
    case .quote(let text):
      InlineMarkdown(text).foregroundStyle(.secondary).padding(.leading, 12)
        .overlay(alignment: .leading) { Rectangle().fill(.tertiary).frame(width: 3) }
    case .rule: Divider()
    case .details(let details):
      MarkdownDisclosure(details) {
        MarkdownBody(text: details.body, size: size, design: design)
      }
    case .code(let language, let code):
      let snippet = Text(SyntaxHighlighter.highlight(code, language: language))
        .font(.system(size: size, design: .monospaced)).padding(12)
      Group {
        if wrapCode { snippet.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true) }
        else { ScrollView(.horizontal) { snippet.fixedSize() }.fixedSize(horizontal: false, vertical: true) }
      }.background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    case .bullets(let items):
      ForEach(items.indices, id: \.self) { i in InlineMarkdown("•  " + items[i]) }
    case .ordered(let items):
      ForEach(items.indices, id: \.self) { i in InlineMarkdown(items[i].label + "  " + items[i].text) }
    case .tasks(let items):
      ForEach(items.indices, id: \.self) { i in
        HStack(alignment: .firstTextBaseline) {
          Image(systemName: items[i].checked ? "checkmark.square" : "square")
            .font(.system(size: size))
          InlineMarkdown(items[i].text)
        }
      }
    case .footnotes(let items):
      ForEach(items.indices, id: \.self) { i in InlineMarkdown(items[i].key + "  " + items[i].text).font(.system(size: size * 0.85, design: design)) }
    case .table(let table):
      ScrollView(.horizontal) {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
          GridRow {
            ForEach(table.headers.indices, id: \.self) { i in InlineMarkdown(table.headers[i]).bold() }
          }
          Divider()
          ForEach(table.rows.indices, id: \.self) { row in
            GridRow {
              ForEach(table.rows[row].indices, id: \.self) { column in InlineMarkdown(table.rows[row][column]) }
            }
          }
        }
      }
    }
  }
}

public struct MarkdownDisclosure<Content: View>: View {
  private let details: MarkdownDetails
  private let content: () -> Content
  @State private var toggled = false

  public init(_ details: MarkdownDetails, @ViewBuilder content: @escaping () -> Content) {
    self.details = details
    self.content = content
  }

  public var body: some View {
    let expanded = details.open != toggled
    VStack(alignment: .leading, spacing: 8) {
      Button {
        withAnimation(.snappy) { toggled.toggle() }
      } label: {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Image(systemName: expanded ? "chevron.down" : "chevron.forward")
            .font(.caption.bold()).foregroundStyle(.secondary).accessibilityHidden(true)
          InlineMarkdown(details.summary).fontWeight(.semibold)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityValue(expanded ? "Expanded" : "Collapsed")
      if expanded { content() }
    }
  }
}

public struct InlineMarkdown: View {
  @Environment(\.colorScheme) private var scheme
  private let text: String
  private let heading: Int?

  public init(_ text: String, heading: Int? = nil) {
    self.text = text
    self.heading = heading
  }

  public var body: some View { Text(styled) }

  private var styled: AttributedString {
    var value = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
      ?? AttributedString(text)
    let dark = scheme == .dark
    let teal = dark ? Color(red: 0.39, green: 0.88, blue: 0.90) : Color(red: 0, green: 0.34, blue: 0.38)
    let violet = dark ? Color(red: 0.81, green: 0.71, blue: 1) : Color(red: 0.33, green: 0.19, blue: 0.66)
    let amber = dark ? Color(red: 1, green: 0.75, blue: 0.48) : Color(red: 0.55, green: 0.23, blue: 0.02)

    for run in value.runs where run.link == nil {
      let intent = run.inlinePresentationIntent ?? []
      if intent.contains(.code) {
        value[run.range].foregroundColor = teal
      } else if intent.contains(.stronglyEmphasized) {
        value[run.range].foregroundColor = violet
      } else if intent.contains(.emphasized) {
        value[run.range].foregroundColor = amber
      } else {
        switch heading {
        case 1: value[run.range].foregroundColor = violet
        case 2: value[run.range].foregroundColor = teal
        case 3: value[run.range].foregroundColor = amber
        default: break
        }
      }
    }
    return value
  }
}
