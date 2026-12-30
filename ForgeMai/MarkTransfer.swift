import MaiForge
import MaiStandardTools
import SwiftUI
import UniformTypeIdentifiers

// Project IDs and alert IDs are generated independently on each device.
struct RepositoryMarks: Codable, FileDocument {
  static let readableContentTypes: [UTType] = [.json]
  let kind: ForgeKind
  let server: String
  let repo: String
  let marks: [String: ItemMark]

  init(project: Project, marks: [String: ItemMark]) {
    kind = project.kind
    server = project.server
    repo = project.repo
    self.marks = marks.filter { Self.includes($0.key, in: project) }
  }

  private static func includes(_ key: String, in project: Project) -> Bool {
    if !key.contains("/") {
      return [40, 64].contains(key.utf8.count) && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    for board in Board.allCases {
      let prefix = project.markPrefix(board)
      guard key.hasPrefix(prefix) else { continue }
      let id = key.dropFirst(prefix.count)
      if board == .advisories && project.kind == .github {
        return id.wholeMatch(of: /GHSA-[a-zA-Z0-9]{4}-[a-zA-Z0-9]{4}-[a-zA-Z0-9]{4}/) != nil
      }
      return Int(id).map { $0 > 0 && String($0) == id } ?? false
    }
    return false
  }

  func validate(for project: Project) throws {
    guard kind == project.kind, server == project.server, repo == project.repo else {
      throw WorkspaceFileError("This marks file belongs to a different repository.")
    }
    guard !marks.isEmpty, marks.allSatisfy({ key, mark in
      Self.includes(key, in: project) && mark != ItemMark()
        && (mark.emoji.map(ItemMark.choices.contains) ?? true)
    }) else { throw CocoaError(.fileReadCorruptFile) }
  }

  init(configuration: ReadConfiguration) throws {
    guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
    self = try JSONDecoder().decode(Self.self, from: data)
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: try JSONEncoder().encode(self))
  }
}

struct MarkTransfer: View {
  let project: Project
  @Environment(Desk.self) private var desk
  @State private var export: RepositoryMarks?
  @State private var exporting = false
  @State private var importing = false
  @State private var pending: RepositoryMarks?
  @State private var failure: String?

  var body: some View {
    DisclosureGroup("Private marks") {
      VStack(alignment: .leading, spacing: 10) {
        Text("Move pins, colors and emoji between devices using Files. The file includes this repository’s address and item IDs. Alerts stay on this device.")
          .font(.footnote).foregroundStyle(.secondary)
        HStack(spacing: 24) {
          Button("Export", systemImage: "square.and.arrow.up") {
            let file = RepositoryMarks(project: project, marks: desk.marks(for: project))
            guard !file.marks.isEmpty else { failure = "No repository marks to export."; return }
            export = file
            exporting = true
          }
          Button("Import", systemImage: "square.and.arrow.down") { importing = true }
        }
      }.padding(.top, 8)
    }
    .fileExporter(isPresented: $exporting, document: export, contentType: .json,
      defaultFilename: project.shortTitle + "-marks") { result in
      export = nil
      if case .failure(let error) = result { failure = error.localizedDescription }
    }
    .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
      Task {
        do {
          let url = try result.get()
          let file = try await Task.detached {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard try handle.seekToEnd() <= 16 * 1024 * 1024 else {
              throw WorkspaceFileError("Choose a marks file up to 16 MiB.")
            }
            try handle.seek(toOffset: 0)
            return try JSONDecoder().decode(RepositoryMarks.self, from: handle.readToEnd() ?? Data())
          }.value
          try file.validate(for: project)
          pending = file
        } catch { failure = error.localizedDescription }
      }
    }
    .alert("Merge marks into \(project.title)?", isPresented: Binding(
      get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending
    ) { file in
      Button("Merge") { desk.mergeMarks(file.marks, into: project) }
      Button("Cancel", role: .cancel) {}
    } message: { file in
      Text("Import marks for \(file.marks.count) items. Existing pins stay. Imported colors and emoji replace conflicting choices.")
    }
    .alert("Private marks", isPresented: Binding(
      get: { failure != nil }, set: { if !$0 { failure = nil } })
    ) { Button("OK") {} } message: { Text(failure ?? "") }
  }
}
