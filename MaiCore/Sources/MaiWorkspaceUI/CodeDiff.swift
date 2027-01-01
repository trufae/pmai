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
  // Build one stable identity per visible patch line, independent of wrapping and notes.
  private struct FileSection: Identifiable {
    struct Row: Identifiable {
      let id: Int
      let index: Int
    }

    let file: File
    var id: Int { file.id }
    let language: String
    var rows: [Row] = []
    var added = 0
    var removed = 0

    init(_ file: File) {
      self.file = file
      language = (file.path as NSString?)?.pathExtension ?? ""
      let samePath = file.path != nil && file.oldPath == file.newPath
      rows.reserveCapacity(file.lines.count)
      for (index, line) in file.lines.enumerated() {
        switch line.kind {
        case .fileHeader: continue
        case .metadata where samePath && (line.raw.hasPrefix("--- ") || line.raw.hasPrefix("+++ ")): continue
        case .addition: added += 1
        case .deletion: removed += 1
        default: break
        }
        rows.append(Row(id: line.id, index: index))
      }
    }
  }

  private let sections: [FileSection]
  let note: (File, Line) -> String?
  let select: ((File, Line) -> Void)?
  private var referenceMenu: ((String) -> AnyView)?
  @State private var folded = Set<Int>()
  private var zoom = TextZoom(13)
  @AppStorage("diff.wrapLines") private var wraps = false
  @State private var width: CGFloat = 0
  @State private var filter = ""
  private var title: AnyView?

  public init(_ changes: WorkspaceChanges, note: @escaping (File, Line) -> String? = { _, _ in nil },
    select: ((File, Line) -> Void)? = nil) {
    sections = changes.files.map(FileSection.init)
    self.note = note
    self.select = select
  }

  public func referenceActions<Actions: View>(@ViewBuilder _ actions: @escaping (String) -> Actions) -> Self {
    var copy = self
    copy.referenceMenu = { AnyView(actions($0)) }
    return copy
  }

  /// Use the same options on the navigation title and pinned file headers.
  public func diffTitle<Title: View>(active: Bool = true, @ViewBuilder _ content: () -> Title) -> Self {
    var copy = self
    copy.title = active ? AnyView(content()) : nil
    return copy
  }

  public var body: some View {
    List {
      ForEach(filter.isEmpty ? sections : sections.filter { $0.file.path == filter }) { section in
        Section {
          if !folded.contains(section.id) {
            if wraps {
              lines(section)
            } else {
              ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) { lines(section) }
              }
              .listRowInsets(EdgeInsets())
              .listRowSeparator(.hidden)
            }
          }
        } header: {
          header(section).listRowInsets(EdgeInsets()).textCase(nil)
        }
      }
    }
    .listStyle(.plain)
    .environment(\.defaultMinListRowHeight, 0)
    #if os(iOS)
    .listRowSpacing(0)
    #endif
    .contentMargins(.horizontal, 0, for: .scrollContent)
    .textZoom(zoom)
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
    .onChange(of: sections.map(\.file.path)) {
      if !filter.isEmpty && !sections.contains(where: { $0.file.path == filter }) { filter = "" }
    }
  }

  @ViewBuilder private var options: some View {
    Menu {
      Picker("Files", selection: $filter) {
        Text("All files").tag("")
        ForEach(sections) { section in
          if let path = section.file.path { Text(verbatim: path).tag(path) }
        }
      }.pickerStyle(.inline)
    } label: {
      Label("\(sections.count) files", systemImage: "doc.on.doc")
    }
    if !filter.isEmpty {
      Button("Show all files", systemImage: "line.3.horizontal.decrease.circle") { filter = "" }
    }
    Picker("Long lines", selection: $wraps) {
      Label("Wrap lines", systemImage: "text.wrap").tag(true)
      Label("Scroll horizontally", systemImage: "arrow.left.and.right").tag(false)
    }.pickerStyle(.inline)
  }

  private func header(_ section: FileSection) -> some View {
    Button {
      if !folded.insert(section.id).inserted { folded.remove(section.id) }
    } label: {
      HStack {
        Image(systemName: folded.contains(section.id) ? "chevron.right" : "chevron.down")
        Text(section.file.path ?? "Patch").lineLimit(1).truncationMode(.middle)
        Spacer()
        Text("+\(section.added)").foregroundStyle(.green)
        Text("−\(section.removed)").foregroundStyle(.red)
      }
      .font(.system(.footnote, design: .monospaced).weight(.semibold))
      .padding(10).background(.regularMaterial)
    }
    .buttonStyle(.plain)
    .contextMenu { options }
    .accessibilityHint("Tap to fold or expand. Touch and hold for files and line wrapping.")
  }

  private func lines(_ section: FileSection) -> some View {
    ForEach(section.rows) { entry in
      VStack(alignment: .leading, spacing: 0) {
        row(section.file, section.file.lines[entry.index], language: section.language)
      }
      .listRowInsets(EdgeInsets())
      .listRowSeparator(.hidden)
    }
  }

  @ViewBuilder private func row(_ file: File, _ line: Line, language: String) -> some View {
    DiffRow(line, language: language, numbers: true, minWidth: wraps ? 0 : width, wraps: wraps, size: zoom.size)
      .font(.system(size: zoom.size, design: .monospaced))
      .onTapGesture { if line.code != nil { select?(file, line) } }
      .contextMenu {
        if let referenceMenu, let reference = file.reference(for: line) { referenceMenu(reference) }
        if let select, line.code != nil { Button("Select line") { select(file, line) } }
        ShareLink(item: line.raw)
      }
    if let body = note(file, line) {
      MarkdownBody(text: body, size: zoom.size + 2).padding(10).frame(width: 300, alignment: .leading)
        .background(.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 12)).padding(8)
        .onTapGesture { select?(file, line) }
    }
  }
}
