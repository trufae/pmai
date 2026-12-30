import MaiACP
import MaiUI
import SwiftUI

public struct DiffRow: View {
  let line: WorkspaceChanges.Line
  let language: String
  let numbers: Bool
  let minWidth: CGFloat
  let wraps: Bool

  public init(_ line: WorkspaceChanges.Line, language: String, numbers: Bool = false, minWidth: CGFloat = 0, wraps: Bool = false) {
    self.line = line
    self.language = language
    self.numbers = numbers
    self.minWidth = minWidth
    self.wraps = wraps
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
    HStack(alignment: wraps ? .firstTextBaseline : .center, spacing: 0) {
      if let code = line.code {
        HStack(spacing: 0) {
          if numbers {
            number(line.oldNumber)
            number(line.newNumber)
          }
          Text(String(line.raw.prefix(line.raw.count - code.count))).bold().foregroundStyle(.primary)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.leading, 8).padding(.trailing, 4)
        .frame(minHeight: numbers ? 25 : 18)
        .background(changeColor.opacity(0.17))
        Text(SyntaxHighlighter.highlight(code, language: language))
      } else {
        Text(line.raw).foregroundStyle(line.kind == .fileHeader ? Color.accentColor : .secondary).padding(.leading, 8)
      }
    }
    .fixedSize(horizontal: !wraps, vertical: wraps)
    .padding(.trailing, 8)
    .frame(minWidth: minWidth, maxWidth: .infinity, minHeight: numbers ? 25 : 18, alignment: .leading)
    .background(tint)
    .overlay(alignment: .leading) { changeColor.frame(width: 3) }
    .contentShape(Rectangle())
  }

  private func number(_ number: Int?) -> some View {
    Text(number.map { String($0) } ?? "").font(.system(.caption2, design: .monospaced))
      .foregroundStyle(.secondary).frame(minWidth: 30, alignment: .trailing).padding(.trailing, 5)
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

  public init(_ changes: WorkspaceChanges, note: @escaping (File, Line) -> String? = { _, _ in nil },
    select: @escaping (File, Line) -> Void) {
    self.changes = changes
    self.note = note
    self.select = select
  }

  public var body: some View {
    VStack(spacing: 0) {
      ScrollView(.vertical) {
        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
          ForEach(changes.files) { file in
            if filter.isEmpty || filter == file.path {
              Section {
                if !folded.contains(file.id) {
                  if wraps { lines(file) }
                  else { ScrollView(.horizontal) { lines(file) } }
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
                }.buttonStyle(.plain)
              }
            }
          }
        }
      }
      .simultaneousGesture(zoom.gesture)
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
      HStack {
        Menu {
          Button("All files") { filter = "" }
          ForEach(changes.files) { file in
            if let path = file.path { Button(path) { filter = path } }
          }
        } label: {
          Label(filter.isEmpty ? "\(changes.files.count) files" : filter, systemImage: "doc.on.doc")
            .lineLimit(1).truncationMode(.middle)
        }
        Spacer()
        Menu {
          Picker("Long lines", selection: $wraps) {
            Label("Wrap lines", systemImage: "text.wrap").tag(true)
            Label("Scroll horizontally", systemImage: "arrow.left.and.right").tag(false)
          }
        } label: {
          Label(wraps ? "Wrap" : "Scroll", systemImage: wraps ? "text.wrap" : "arrow.left.and.right")
            .fixedSize()
        }
        .accessibilityLabel("Long lines")
        .accessibilityValue(wraps ? "Wrap lines" : "Scroll horizontally")
      }.padding(.horizontal).padding(.vertical, 6)
    }
  }

  private func lines(_ file: File) -> some View {
    LazyVStack(alignment: .leading, spacing: 0) {
      ForEach(file.lines) { line in
        if visible(file, line) { row(file, line) }
      }
    }
  }

  private func visible(_ file: File, _ line: Line) -> Bool {
    if line.kind == .fileHeader { return false }
    if line.kind == .metadata, file.path != nil, file.oldPath == file.newPath {
      return !line.raw.hasPrefix("--- ") && !line.raw.hasPrefix("+++ ")
    }
    return true
  }

  @ViewBuilder private func row(_ file: File, _ line: Line) -> some View {
    let language = (file.path as NSString?)?.pathExtension ?? ""
    DiffRow(line, language: language, numbers: true, minWidth: wraps ? 0 : width, wraps: wraps)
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
