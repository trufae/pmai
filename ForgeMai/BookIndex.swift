import Foundation
import MaiACP
import MaiCoding
import MaiMarkdown
import MaiStandardTools
import Observation

/// Keep the table of contents and link metadata while following pages. Never cache file bodies here.
@MainActor @Observable final class BookIndex {
  private(set) var paths: [String] = []
  private(set) var summary: String?
  private(set) var pages: [String: MarkdownPage] = [:]
  private(set) var writable = false
  private(set) var skipped = 0
  private(set) var listed = false
  private(set) var failure = ""
  private var failed = Set<String>()

  var chapters: [MarkdownPage.Link] { summary.flatMap { pages[$0]?.links } ?? [] }
  var scanned: Int { pages.count + failed.count }

  func saved(_ path: String, text: String) {
    pages[path] = MarkdownPage(path: path, text: text)
    failed.remove(path)
    if !paths.contains(path) { paths.append(path) }
  }

  func create(_ path: String, title: String, connection: WorkspaceConnection, root: String) async throws {
    guard writable, MarkdownPage.isPage(path), !path.contains("\\"), !path.contains(":"),
      !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." || $0.isEmpty }),
      let file = RemoteWorkspacePath.resolve(path, relativeTo: root) else {
      throw WorkspaceFileError("Choose a Markdown filename relative to the project folder.")
    }
    let body = "# \(title)\n\n"
    try await connection.write(file, data: Data(body.utf8), overwrite: false)
    saved(path, text: body)
  }

  func appendChapter(_ path: String, title: String, connection: WorkspaceConnection, root: String) async throws {
    guard let summary, let file = RemoteWorkspacePath.resolve(summary, relativeTo: root) else {
      throw WorkspaceFileError("No book summary found.")
    }
    let (source, version) = try await CodingWorkspace.open(file, on: connection)
    if MarkdownPage(path: summary, text: source).links.contains(where: { $0.target.path == path }) {
      saved(summary, text: source)
      return
    }
    let label = title.replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
    let eol = source.contains("\r\n") ? "\r\n" : "\n"
    let separator = source.isEmpty || source.last?.isNewline == true ? "" : eol
    let link = MarkdownPage.destination(to: path, from: summary)
    let updated = source + separator + "* [\(label)](\(link))" + eol
    try await connection.write(file, data: Data(updated.utf8), expectedVersion: version)
    saved(summary, text: updated)
  }

  func refresh() {
    paths.removeAll()
    pages.removeAll()
    failed.removeAll()
    summary = nil
    listed = false
    skipped = 0
    failure = ""
  }

  func load(_ connection: WorkspaceConnection, root: String, backlinks: Bool) async {
    do {
      failure = ""
      if !listed { try await discover(connection, root: root) }
      if backlinks { try await indexLinks(connection, root: root) }
    } catch {
      if !Task.isCancelled { failure = error.localizedDescription }
    }
  }

  private func discover(_ connection: WorkspaceConnection, root: String) async throws {
    var folders = [""]
    var found = Set<String>()
    var missed = 0
    var i = 0
    while i < folders.count {
      let folder = folders[i]
      i += 1
      guard let absolute = RemoteWorkspacePath.resolve(folder, relativeTo: root) else {
        throw WorkspaceFileError("Invalid checkout path.")
      }
      var offset: Int? = 0
      do {
        while let start = offset {
          let request = WorkspaceFileRequest(.list, path: absolute, offset: start, limit: 500, showHidden: false)
          guard let listing = try await connection.request(request).listing else {
            throw WorkspaceFileError("No directory listing.")
          }
          try Task.checkCancellation()
          if folder.isEmpty { writable = listing.writeEnabled }
          for file in listing.entries where !file.isSymbolicLink {
            let path = folder + file.name
            if file.isDirectory {
              if ["node_modules", "DerivedData", "Pods", "build", "target"].contains(file.name) { continue }
              if folders.count < 1500 { folders.append(path + "/") } else { missed += 1 }
            } else if MarkdownPage.isPage(path) {
              if found.count < 2000 { found.insert(path) } else { missed += 1 }
            }
          }
          offset = listing.nextOffset
        }
      } catch {
        if folder.isEmpty || Task.isCancelled || connectionLost(error) { throw error }
        missed += 1
      }
      if folder.isEmpty {
        folders[1...].sort { ["src/", "docs/"].contains($0) && !["src/", "docs/"].contains($1) }
      }
      if i <= 3 || i % 20 == 0 { paths = found.sorted() }
      if summary == nil, let path = ["src/SUMMARY.md", "SUMMARY.md", "docs/SUMMARY.md"].first(where: found.contains) {
        try await readSummary(path, connection, root: root)
      }
    }
    paths = found.sorted()
    if summary == nil, let other = paths.first(where: { $0.hasSuffix("/SUMMARY.md") }) {
      try await readSummary(other, connection, root: root)
    }
    skipped = missed
    listed = true
  }

  private func readSummary(_ path: String, _ connection: WorkspaceConnection, root: String) async throws {
    guard let absolute = RemoteWorkspacePath.resolve(path, relativeTo: root) else { return }
    let (text, _) = try await CodingWorkspace.open(absolute, on: connection)
    try Task.checkCancellation()
    saved(path, text: text)
    summary = path
  }

  private func indexLinks(_ connection: WorkspaceConnection, root: String) async throws {
    let pending = paths.filter { pages[$0] == nil && !failed.contains($0) }
    try await withThrowingTaskGroup(of: (String, MarkdownPage?).self) { group in
      var remaining = pending.makeIterator()
      for _ in 0..<min(4, pending.count) {
        if let next = remaining.next() { group.addTask { try await Self.read(next, connection, root) } }
      }
      for try await (path, page) in group {
        try Task.checkCancellation()
        if let page { pages[path] = page }
        else { failed.insert(path); skipped += 1 }
        if let next = remaining.next() { group.addTask { try await Self.read(next, connection, root) } }
      }
    }
  }

  nonisolated private static func read(_ path: String, _ connection: WorkspaceConnection, _ root: String)
    async throws -> (String, MarkdownPage?) {
    guard let absolute = RemoteWorkspacePath.resolve(path, relativeTo: root) else { return (path, nil) }
    do {
      let (text, _) = try await CodingWorkspace.open(absolute, on: connection)
      try Task.checkCancellation()
      return (path, MarkdownPage(path: path, text: text))
    } catch {
      if Task.isCancelled || connectionLost(error) { throw error }
      return (path, nil)
    }
  }
}
