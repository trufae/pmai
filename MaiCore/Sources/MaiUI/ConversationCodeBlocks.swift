import MaiCore
import MaiMarkdown
import SwiftUI

public struct ConversationCodeBlock: Identifiable, Sendable {
  public let id: Int
  public let language: String
  public let code: String

  public var title: String { language.isEmpty ? "Code" : language }
  fileprivate var excerpt: String {
    String(code.prefix(120)).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  @concurrent public static func collect<Message: Sendable>(
    from messages: [Message], content: @Sendable (Message) -> (role: String, text: String)
  ) async -> [Self] {
    var result: [Self] = []
    // Newest messages first, keeping the examples in each reply in reading order.
    for message in messages.reversed() {
      if Task.isCancelled { return [] }
      let (role, text) = content(message)
      guard role == "user" || role == "assistant", text.contains("```") else { continue }
      for part in MessageContentFilter.render(text).parts {
        guard case .visible(let source) = part.kind else { continue }
        for case .code(let language, let code) in MarkdownBlockParser.codeBlocks(from: source) {
          guard code.contains(where: { !$0.isWhitespace }) else { continue }
          result.append(Self(id: result.count, language: language, code: code))
        }
      }
    }
    return result
  }
}

public struct ConversationCodeBlocks<Revision: Equatable, Preview: View>: View {
  private let revision: Revision
  private let load: @MainActor () async -> [ConversationCodeBlock]
  private let copy: @MainActor (String) -> Void
  private let preview: (ConversationCodeBlock) -> Preview
  @State private var blocks: [ConversationCodeBlock] = []
  @State private var selection: ConversationCodeBlock?
  @State private var expanded = true
  @ScaledMetric(relativeTo: .caption) private var rowHeight: CGFloat = 44

  public init(revision: Revision, load: @escaping @MainActor () async -> [ConversationCodeBlock],
    copy: @escaping @MainActor (String) -> Void, @ViewBuilder preview: @escaping (ConversationCodeBlock) -> Preview
  ) {
    self.revision = revision
    self.load = load
    self.copy = copy
    self.preview = preview
  }

  public var body: some View {
    VStack(spacing: 0) {
      if !blocks.isEmpty {
        DisclosureGroup(isExpanded: $expanded) {
          ScrollView {
            LazyVStack(spacing: 0) {
              ForEach(blocks) { block in
                HStack {
                  Button { selection = block } label: {
                    VStack(alignment: .leading, spacing: 2) {
                      Text(verbatim: block.title).font(.caption.weight(.medium))
                      Text(verbatim: block.excerpt)
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                  }
                  .buttonStyle(.plain)
                  Button { copy(block.code) } label: {
                    Image(systemName: "doc.on.doc").frame(width: 44, height: rowHeight).contentShape(Rectangle())
                  }
                  .buttonStyle(.borderless).accessibilityLabel("Copy Code").help("Copy Code")
                }
                .frame(height: rowHeight)
              }
            }
          }
          .frame(height: CGFloat(min(blocks.count, 3)) * rowHeight)
        } label: {
          Label("Code Blocks (\(blocks.count))", systemImage: "chevron.left.forwardslash.chevron.right")
            .font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        Divider()
      }
    }
    .task(id: revision) {
      let result = await load()
      if !Task.isCancelled { blocks = result }
    }
    .sheet(item: $selection, content: preview)
  }
}
