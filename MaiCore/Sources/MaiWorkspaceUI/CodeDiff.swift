import MaiACP
import MaiUI
import SwiftUI

public struct DiffRow: View {
  let line: WorkspaceChanges.Line
  let language: String
  let numbers: Bool
  let minWidth: CGFloat
  let wraps: Bool
  let size: CGFloat?

  public init(_ line: WorkspaceChanges.Line, language: String, numbers: Bool = false, minWidth: CGFloat = 0, wraps: Bool = false, size: CGFloat? = nil) {
    self.line = line
    self.language = language
    self.numbers = numbers
    self.minWidth = minWidth
    self.wraps = wraps
    self.size = size
  }

  private var changeColor: Color {
    switch line.kind {
    case .addition: .green
    case .deletion: .red
    default: .clear
    }
  }

  private var tint: Color {
    switch line.kind {
    case .fileHeader: .accentColor.opacity(0.10)
    case .hunk: .blue.opacity(0.12)
    case .addition, .deletion: changeColor.opacity(0.23)
    default: .clear
    }
  }

  public var body: some View {
    let minimum: CGFloat = numbers ? (size ?? 13) * 1.5 : 18
    HStack(alignment: wraps ? .firstTextBaseline : .center, spacing: 0) {
      if let code = line.code {
        HStack(spacing: 0) {
          if numbers {
            number(line.oldNumber)
            number(line.newNumber)
          }
          // Diff prefixes are ASCII, including combined merge markers.
          let markers = line.raw.utf8.count - code.utf8.count
          Text(String(line.raw.prefix(markers))).bold()
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.leading, 8).padding(.trailing, 4)
        .frame(minHeight: minimum)
        .background(changeColor.opacity(0.17))
        HighlightedCode(code: code, language: language, ranges: line.changedRanges, color: changeColor)
          .equatable()
      } else {
        Text(line.raw).foregroundStyle(line.kind == .fileHeader ? Color.accentColor : .secondary).padding(.leading, 8)
      }
    }
    .fixedSize(horizontal: !wraps, vertical: true)
    .padding(.trailing, 8)
    .frame(minWidth: minWidth, maxWidth: .infinity, minHeight: minimum, alignment: .leading)
    .background(tint)
    .overlay(alignment: .leading) { changeColor.frame(width: 3) }
    .contentShape(Rectangle())
  }

  private func number(_ number: Int?) -> some View {
    let points = (size ?? 13) * 11 / 13
    return Text(number.map { String($0) } ?? "")
      .font(.system(size: points, design: .monospaced))
      .foregroundStyle(.secondary).frame(minWidth: points * 2, alignment: .trailing).padding(.trailing, 5)
  }
}

// Font size is inherited, not an input to tokenization.
private struct HighlightedCode: View, Equatable {
  let code: String
  let language: String
  let ranges: [Range<String.Index>]
  let color: Color

  var body: some View {
    var text = SyntaxHighlighter.highlight(code, language: language)
    for range in ranges {
      if let span = Range(range, in: text) {
        text[span].backgroundColor = color.opacity(0.42)
      }
    }
    return Text(text)
  }
}

public struct CodeDiff: View {
  public typealias File = WorkspaceChanges.File
  public typealias Line = WorkspaceChanges.Line
  let changes: WorkspaceChanges
  let note: (File, Line) -> String?
  let select: (File, Line) -> Void
  @State private var folded = Set<Int>()
  private var zoom = TextZoom(13)
  @AppStorage("diff.wrapLines") private var wraps = false
  @State private var width: CGFloat = 0
  @State private var filter = ""
  private var title: AnyView?

  public init(_ changes: WorkspaceChanges, note: @escaping (File, Line) -> String? = { _, _ in nil },
    select: @escaping (File, Line) -> Void) {
    self.changes = changes
    self.note = note
    self.select = select
  }

  /// Use the same options on the navigation title and pinned file headers.
  public func diffTitle<Title: View>(@ViewBuilder _ content: () -> Title) -> Self {
    var copy = self
    copy.title = AnyView(content())
    return copy
  }

  public var body: some View {
    ScrollView(.vertical) {
      LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
        ForEach(changes.files) { file in
          if filter.isEmpty || filter == file.path {
            Section {
              if !folded.contains(file.id) {
                // Wrapped rows belong to the pinned stack, not a second height estimator.
                if wraps {
                  lines(file)
                } else {
                  ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 0) { lines(file) }
                  }
                }
              }
            } header: {
              Button {
                if !folded.insert(file.id).inserted { folded.remove(file.id) }
              } label: {
                HStack {
                  Image(systemName: folded.contains(file.id) ? "chevron.right" : "chevron.down")
                  Text(file.path ?? "Patch").lineLimit(1).truncationMode(.middle)
                  Spacer()
                  Text("+\(file.lines.count { $0.kind == .addition })").foregroundStyle(.green)
                  Text("−\(file.lines.count { $0.kind == .deletion })").foregroundStyle(.red)
                }
                .font(.system(.footnote, design: .monospaced).weight(.semibold))
                .padding(10).background(.regularMaterial)
              }
              .buttonStyle(.plain)
              .contextMenu { options }
              .accessibilityHint("Tap to fold or expand. Touch and hold for files and line wrapping.")
            }
          }
        }
      }
    }
    .simultaneousGesture(zoom.gesture)
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    .toolbar {
      if let title {
        ToolbarItem(placement: .principal) {
          title
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .contextMenu { options }
            .accessibilityHint("Touch and hold for files and line wrapping.")
        }
      }
    }
    .onChange(of: changes.files.map(\.path)) {
      if !filter.isEmpty && !changes.files.contains(where: { $0.path == filter }) { filter = "" }
    }
  }

  @ViewBuilder private var options: some View {
    Menu {
      Picker("Files", selection: $filter) {
        Text("All files").tag("")
        ForEach(changes.files) { file in
          if let path = file.path { Text(verbatim: path).tag(path) }
        }
      }.pickerStyle(.inline)
    } label: {
      Label("\(changes.files.count) files", systemImage: "doc.on.doc")
    }
    if !filter.isEmpty {
      Button("Show all files", systemImage: "line.3.horizontal.decrease.circle") { filter = "" }
    }
    Picker("Long lines", selection: $wraps) {
      Label("Wrap lines", systemImage: "text.wrap").tag(true)
      Label("Scroll horizontally", systemImage: "arrow.left.and.right").tag(false)
    }.pickerStyle(.inline)
  }

  private func lines(_ file: File) -> some View {
    let language = (file.path as NSString?)?.pathExtension ?? ""
    return ForEach(file.lines) { line in
      if visible(file, line) { row(file, line, language: language) }
    }
  }

  private func visible(_ file: File, _ line: Line) -> Bool {
    if line.kind == .fileHeader { return false }
    if line.kind == .metadata, file.path != nil, file.oldPath == file.newPath {
      return !line.raw.hasPrefix("--- ") && !line.raw.hasPrefix("+++ ")
    }
    return true
  }

  @ViewBuilder private func row(_ file: File, _ line: Line, language: String) -> some View {
    DiffRow(line, language: language, numbers: true, minWidth: wraps ? 0 : width, wraps: wraps, size: zoom.size)
      .font(.system(size: zoom.size, design: .monospaced))
      .onTapGesture { if line.code != nil { select(file, line) } }
      .contextMenu {
        if line.code != nil { Button("Select line") { select(file, line) } }
        ShareLink(item: line.raw)
      }
    if let body = note(file, line) {
      MarkdownBody(text: body, size: zoom.size + 2).padding(10).frame(width: 300, alignment: .leading)
        .background(.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 12)).padding(8)
        .onTapGesture { select(file, line) }
    }
  }
}
