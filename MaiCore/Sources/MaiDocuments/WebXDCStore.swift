import Foundation
import MaiCore

public struct WebXDCRevision: Codable, Identifiable, Sendable, Equatable {
  public var number: Int
  public var date: Date
  public var note: String

  public var id: Int { number }
}

public struct WebXDCAppInfo: Codable, Identifiable, Sendable, Equatable {
  public var id: UUID
  public var name: String
  public var appDescription: String
  public enum Origin: String, Codable, Sendable {
    case created, imported
  }

  public var origin: Origin?
  public var createdAt: Date
  public var revisions: [WebXDCRevision]
  public var currentRevision: Int

  public var currentRevisionInfo: WebXDCRevision? {
    revisions.first { $0.number == currentRevision }
  }
}

public struct WebXDCImportResult: Identifiable, Sendable, Equatable {
  public let id = UUID()
  public let app: WebXDCAppInfo
  public let alreadyImported: Bool

  public var title: String { alreadyImported ? "Already Imported" : "App Imported" }
  public var message: String {
    alreadyImported
      ? "\(app.name) is already in Apps. Your app data and permissions have been kept."
      : "\(app.name) was added to Apps."
  }
}

public enum WebXDCError: LocalizedError {
  case message(String)

  public var errorDescription: String? {
    switch self {
    case .message(let text): return text
    }
  }
}

public struct WebXDCStore: Sendable {
  public static let helloWorldPrompt =
    "Create a WebXDC app called Hello World that displays “Hello, world!”. Use the WebXDC tools to save it in Apps."

  public let rootURL: URL

  public init(rootURL: URL) { self.rootURL = rootURL }

  public let maxFileBytes = 4_000_000
  public let maxAppFiles = 200
  private let metadataFilename = "app.json"
  private let revisionPrefix = "rev-"

  private var encoder: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }

  private var decoder: JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }

  // MARK: - Locations

  @discardableResult
  public func ensureRoot() throws -> URL {
    let url = rootURL
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// Coordinates desktop library changes with local chat workers.
  public func withLibraryLock<T>(_ body: () throws -> T) throws -> T {
    let lock = try MaiFileLock(url: ensureRoot().appendingPathComponent(".library.lock"))
    return try withExtendedLifetime(lock, body)
  }

  public func appURL(_ id: UUID) -> URL {
    rootURL.appendingPathComponent(id.uuidString, isDirectory: true)
  }

  public func revisionURL(_ app: WebXDCAppInfo, revision: Int) -> URL {
    appURL(app.id).appendingPathComponent("\(revisionPrefix)\(revision)", isDirectory: true)
  }

  public func currentRevisionURL(_ app: WebXDCAppInfo) -> URL {
    revisionURL(app, revision: app.currentRevision)
  }

  // MARK: - App metadata

  public func listApps() -> [WebXDCAppInfo] {
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: rootURL,
        includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles])
    else { return [] }
    return entries.compactMap { loadApp(at: $0) }.sorted { $0.createdAt > $1.createdAt }
  }

  public func app(id: UUID) -> WebXDCAppInfo? {
    loadApp(at: appURL(id))
  }

  private func loadApp(at directory: URL) -> WebXDCAppInfo? {
    guard let data = try? Data(contentsOf: directory.appendingPathComponent(metadataFilename)),
      var info = try? decoder.decode(WebXDCAppInfo.self, from: data)
    else { return nil }
    // Older apps only recorded their origin in the initial revision.
    if info.origin == nil, let first = info.revisions.first, first.number == 1 {
      info.origin = WebXDCAppInfo.Origin(rawValue: first.note)
    }
    return info
  }

  public func findApp(matching query: String) -> WebXDCAppInfo? {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let lower = trimmed.lowercased()
    let apps = listApps()
    if let byID = apps.first(where: { $0.id.uuidString.lowercased().hasPrefix(lower) }) {
      return byID
    }
    if let exact = apps.first(where: { $0.name.lowercased() == lower }) {
      return exact
    }
    return apps.first { $0.name.lowercased().contains(lower) }
  }

  public func save(_ app: WebXDCAppInfo) throws {
    let data = try encoder.encode(app)
    try data.write(
      to: appURL(app.id).appendingPathComponent(metadataFilename), options: [.atomic])
  }

  public func deleteApp(id: UUID) throws {
    try FileManager.default.removeItem(at: appURL(id))
  }

  // MARK: - Creation and revisions

  @discardableResult
  public func createApp(name: String, description: String, indexHTML: String? = nil) throws
    -> WebXDCAppInfo
  {
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else { throw WebXDCError.message("App name is required.") }
    try ensureRoot()
    var app = WebXDCAppInfo(
      id: UUID(),
      name: trimmedName,
      appDescription: description.trimmingCharacters(in: .whitespacesAndNewlines),
      origin: .created,
      createdAt: Date(),
      revisions: [WebXDCRevision(number: 1, date: Date(), note: "created")],
      currentRevision: 1)
    let revURL = revisionURL(app, revision: 1)
    try FileManager.default.createDirectory(at: revURL, withIntermediateDirectories: true)
    var installed = false
    defer { if !installed { try? FileManager.default.removeItem(at: appURL(app.id)) } }
    let html = indexHTML ?? templateIndexHTML(name: trimmedName)
    try Data(html.utf8).write(to: revURL.appendingPathComponent("index.html"))
    let manifest = "name = \"\(trimmedName.replacingOccurrences(of: "\"", with: "'"))\"\n"
    try Data(manifest.utf8).write(to: revURL.appendingPathComponent("manifest.toml"))
    app.revisions[0].date = Date()
    try save(app)
    installed = true
    return app
  }

  /// Copies the current revision into a new numbered revision directory and
  /// returns the updated app whose currentRevision points at the copy.
  @discardableResult
  public func beginRevision(_ app: WebXDCAppInfo, note: String, from source: Int? = nil) throws
    -> WebXDCAppInfo
  {
    try beginRevision(app, note: note, from: source) { _ in }
  }

  private func beginRevision(_ app: WebXDCAppInfo, note: String, from source: Int? = nil,
    prepare: (URL) throws -> Void
  ) throws -> WebXDCAppInfo
  {
    var app = app
    let sourceNumber = source ?? app.currentRevision
    guard app.revisions.contains(where: { $0.number == sourceNumber }) else {
      throw WebXDCError.message("Revision \(sourceNumber) does not exist.")
    }
    let files = FileManager.default
    var next = (app.revisions.map(\.number).max() ?? 0) + 1
    while files.fileExists(atPath: revisionURL(app, revision: next).path) { next += 1 }
    let sourceURL = revisionURL(app, revision: sourceNumber)
    let destinationURL = revisionURL(app, revision: next)
    let staging = appURL(app.id).appendingPathComponent(".revision-\(UUID().uuidString)", isDirectory: true)
    defer { try? files.removeItem(at: staging) }
    try files.copyItem(at: sourceURL, to: staging)
    try prepare(staging)
    try files.moveItem(at: staging, to: destinationURL)
    app.revisions.append(WebXDCRevision(number: next, date: Date(), note: note))
    app.currentRevision = next
    do { try save(app) } catch {
      try? files.removeItem(at: destinationURL)
      throw error
    }
    return app
  }

  @discardableResult
  public func rollback(_ app: WebXDCAppInfo, to revision: Int) throws -> WebXDCAppInfo {
    try beginRevision(app, note: "rollback to revision \(revision)", from: revision)
  }

  @discardableResult
  public func selectRevision(_ app: WebXDCAppInfo, revision: Int) throws -> WebXDCAppInfo {
    var app = app
    guard app.revisions.contains(where: { $0.number == revision }) else {
      throw WebXDCError.message("Revision \(revision) does not exist.")
    }
    app.currentRevision = revision
    try save(app)
    return app
  }

  @discardableResult
  public func deleteRevision(_ app: WebXDCAppInfo, revision: Int) throws -> WebXDCAppInfo {
    var app = app
    guard app.revisions.count > 1 else {
      throw WebXDCError.message("Cannot delete the only revision.")
    }
    guard let index = app.revisions.firstIndex(where: { $0.number == revision }) else {
      throw WebXDCError.message("Revision \(revision) does not exist.")
    }
    let revisionDirectory = revisionURL(app, revision: revision)
    app.revisions.remove(at: index)
    if app.currentRevision == revision {
      app.currentRevision = app.revisions.map(\.number).max() ?? 1
    }
    try save(app)
    try? FileManager.default.removeItem(at: revisionDirectory)
    return app
  }

  @discardableResult
  public func deleteOtherRevisions(_ app: WebXDCAppInfo, keeping revision: Int) throws
    -> WebXDCAppInfo
  {
    var app = app
    guard let keptRevision = app.revisions.first(where: { $0.number == revision }) else {
      throw WebXDCError.message("Revision \(revision) does not exist.")
    }

    let files = FileManager.default
    let keptURL = revisionURL(app, revision: revision)
    guard files.fileExists(atPath: keptURL.path) else {
      throw WebXDCError.message("Revision \(revision) is missing.")
    }
    let canonicalURL = revisionURL(app, revision: 1)
    let backup = appURL(app.id).appendingPathComponent(".rev-1-\(UUID().uuidString)")
    let oldRevisions = app.revisions
    app.revisions = [WebXDCRevision(number: 1, date: keptRevision.date, note: keptRevision.note)]
    app.currentRevision = 1

    // Keep the old directories recoverable until app.json commits the change.
    let replaceFirst = revision != 1 && files.fileExists(atPath: canonicalURL.path)
    if replaceFirst { try files.moveItem(at: canonicalURL, to: backup) }
    do {
      if revision != 1 { try files.moveItem(at: keptURL, to: canonicalURL) }
      do { try save(app) } catch {
        if revision != 1 { try files.moveItem(at: canonicalURL, to: keptURL) }
        throw error
      }
    } catch {
      if replaceFirst { try files.moveItem(at: backup, to: canonicalURL) }
      throw error
    }
    if replaceFirst { try? files.removeItem(at: backup) }
    for old in oldRevisions where old.number != 1 && old.number != revision {
      try? files.removeItem(at: revisionURL(app, revision: old.number))
    }
    return app
  }

  // MARK: - Files

  public func validatedRelativePath(_ rawPath: String) throws -> String {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw WebXDCError.message("Path is required.") }
    guard !trimmed.contains("\\"), !trimmed.contains("\0"), !(trimmed as NSString).isAbsolutePath
    else { throw WebXDCError.message("Path must be relative with forward slashes.") }
    let components = trimmed.split(separator: "/").map(String.init)
    guard !components.isEmpty,
      components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0 != metadataFilename })
    else { throw WebXDCError.message("Path contains an invalid component.") }
    return components.joined(separator: "/")
  }

  public func listFiles(_ app: WebXDCAppInfo, revision: Int? = nil) -> [String] {
    let root = revisionURL(app, revision: revision ?? app.currentRevision)
    guard
      let enumerator = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [])
    else { return [] }
    var paths: [String] = []
    for case let url as URL in enumerator {
      guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
        continue
      }
      let full = url.standardizedFileURL.path
      let rootPath = root.standardizedFileURL.path
      guard full.hasPrefix(rootPath + "/") else { continue }
      paths.append(String(full.dropFirst(rootPath.count + 1)))
    }
    return paths.sorted()
  }

  public func readFile(_ app: WebXDCAppInfo, path: String, revision: Int? = nil) throws -> Data {
    let relative = try validatedRelativePath(path)
    let url = revisionURL(app, revision: revision ?? app.currentRevision)
      .appendingPathComponent(relative)
    guard FileManager.default.fileExists(atPath: url.path) else {
      throw WebXDCError.message("File '\(relative)' does not exist.")
    }
    return try Data(contentsOf: url)
  }

  /// Writes a file into a fresh revision copied from the current one.
  @discardableResult
  public func writeFile(_ app: WebXDCAppInfo, path: String, data: Data, overwrite: Bool = true) throws
    -> WebXDCAppInfo
  {
    let relative = try validatedRelativePath(path)
    guard data.count <= maxFileBytes else {
      throw WebXDCError.message("Files are limited to \(maxFileBytes) bytes.")
    }
    let isNew = !FileManager.default.fileExists(
      atPath: currentRevisionURL(app).appendingPathComponent(relative).path)
    guard isNew || overwrite else {
      throw WebXDCError.message("File '\(relative)' already exists.")
    }
    if isNew, listFiles(app).count >= maxAppFiles {
      throw WebXDCError.message("An app is limited to \(maxAppFiles) files.")
    }
    return try beginRevision(app, note: "\(isNew ? "add" : "edit") \(relative)") { revision in
      let url = revision.appendingPathComponent(relative)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url, options: [.atomic])
    }
  }

  /// Writes a file in place after the editor UI explicitly created a revision.
  public func writeFileInPlace(_ app: WebXDCAppInfo, path: String, data: Data) throws {
    let relative = try validatedRelativePath(path)
    guard data.count <= maxFileBytes else {
      throw WebXDCError.message("Files are limited to \(maxFileBytes) bytes.")
    }
    let url = currentRevisionURL(app).appendingPathComponent(relative)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: [.atomic])
  }

  @discardableResult
  public func deleteFile(_ app: WebXDCAppInfo, path: String) throws -> WebXDCAppInfo {
    let relative = try validatedRelativePath(path)
    guard relative != "index.html" else {
      throw WebXDCError.message("index.html cannot be deleted.")
    }
    guard FileManager.default.fileExists(
      atPath: currentRevisionURL(app).appendingPathComponent(relative).path)
    else { throw WebXDCError.message("File '\(relative)' does not exist.") }
    return try beginRevision(app, note: "delete \(relative)") { revision in
      try FileManager.default.removeItem(at: revision.appendingPathComponent(relative))
    }
  }

  public func iconData(_ app: WebXDCAppInfo, revision: Int? = nil) -> Data? {
    let root = revisionURL(app, revision: revision ?? app.currentRevision)
    for name in ["icon.png", "icon.jpg", "icon.svg"] {
      if let data = try? Data(contentsOf: root.appendingPathComponent(name)) {
        return data
      }
    }
    return nil
  }

  // MARK: - Export / import

  public func exportXDC(_ app: WebXDCAppInfo, revision: Int? = nil) throws -> URL {
    let exportDirectory = FileManager.default.temporaryDirectory
      .appendingPathComponent("webxdc-export", isDirectory: true)
    try FileManager.default.createDirectory(
      at: exportDirectory, withIntermediateDirectories: true)
    let url = exportDirectory.appendingPathComponent(exportFilename(app, revision: revision))
    try exportXDC(app, revision: revision, to: url)
    return url
  }

  public func exportFilename(_ app: WebXDCAppInfo, revision: Int? = nil) -> String {
    let safeName = app.name.replacingOccurrences(
      of: "[^A-Za-z0-9._-]+", with: "-", options: .regularExpression)
    return "\(safeName.isEmpty ? "app" : safeName)-r\(revision ?? app.currentRevision).xdc"
  }

  public func exportXDC(_ app: WebXDCAppInfo, revision: Int? = nil, to url: URL) throws {
    let revisionNumber = revision ?? app.currentRevision
    let root = revisionURL(app, revision: revisionNumber)
    var entries: [(path: String, data: Data)] = []
    for path in listFiles(app, revision: revisionNumber) {
      let data = try Data(contentsOf: root.appendingPathComponent(path))
      entries.append((path, data))
    }
    guard entries.contains(where: { $0.path == "index.html" }) else {
      throw WebXDCError.message("The app has no index.html to export.")
    }
    if !entries.contains(where: { $0.path == "manifest.toml" }) {
      let manifest = "name = \"\(app.name.replacingOccurrences(of: "\"", with: "'"))\"\n"
      entries.append(("manifest.toml", Data(manifest.utf8)))
    }
    try ZipArchiveWriter.write(entries: entries, to: url)
  }

  @discardableResult
  public func importXDC(from url: URL, fallbackName: String) throws -> WebXDCImportResult {
    let entries = try ZipArchiveReader.entries(at: url)
    guard entries.contains(where: { $0.path == "index.html" }) else {
      throw WebXDCError.message("The .xdc file has no index.html.")
    }
    guard entries.count <= maxAppFiles else {
      throw WebXDCError.message("The .xdc file has more than \(maxAppFiles) files.")
    }
    var files: [String: Data] = [:]
    for entry in entries {
      guard let relative = try? validatedRelativePath(entry.path) else { continue }
      guard entry.data.count <= maxFileBytes else {
        throw WebXDCError.message("File '\(relative)' exceeds the \(maxFileBytes) byte limit.")
      }
      guard files.updateValue(entry.data, forKey: relative) == nil else {
        throw WebXDCError.message("The .xdc file repeats '\(relative)'.")
      }
    }
    let apps = listApps()
    // Compare extracted files, so ZIP timestamps, compression and entry order
    // do not turn an identical app into a second installation.
    let paths = Set(files.keys)
    if let existing = apps.first(where: { app in
      Set(listFiles(app)) == paths
        && files.allSatisfy { (try? readFile(app, path: $0.key)) == $0.value }
    }) {
      return WebXDCImportResult(app: existing, alreadyImported: true)
    }
    var name = fallbackName
    var description = ""
    if let manifest = entries.first(where: { $0.path == "manifest.toml" }),
      let text = String(data: manifest.data, encoding: .utf8)
    {
      if let parsed = tomlValue(text, key: "name") { name = parsed }
      if let parsed = tomlValue(text, key: "description") { description = parsed }
    }
    name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if name.isEmpty { name = "App" }
    let baseName = name
    let names = Set(apps.map { $0.name.lowercased() })
    var suffix = 2
    while names.contains(name.lowercased()) {
      name = "\(baseName) (\(suffix))"
      suffix += 1
    }
    try ensureRoot()
    var app = WebXDCAppInfo(
      id: UUID(),
      name: name,
      appDescription: description,
      origin: .imported,
      createdAt: Date(),
      revisions: [WebXDCRevision(number: 1, date: Date(), note: "imported")],
      currentRevision: 1)
    let revURL = revisionURL(app, revision: 1)
    try FileManager.default.createDirectory(at: revURL, withIntermediateDirectories: true)
    var installed = false
    defer { if !installed { try? FileManager.default.removeItem(at: appURL(app.id)) } }
    for (relative, data) in files {
      let destination = revURL.appendingPathComponent(relative)
      try FileManager.default.createDirectory(
        at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: destination)
    }
    app.revisions[0].date = Date()
    try save(app)
    installed = true
    return WebXDCImportResult(app: app, alreadyImported: false)
  }

  private func tomlValue(_ text: String, key: String) -> String? {
    for line in text.split(separator: "\n") {
      let parts = line.split(separator: "=", maxSplits: 1)
      guard parts.count == 2,
        parts[0].trimmingCharacters(in: .whitespaces) == key
      else { continue }
      var value = parts[1].trimmingCharacters(in: .whitespaces)
      if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
        value = String(value.dropFirst().dropLast())
      }
      return value.isEmpty ? nil : value
    }
    return nil
  }

  public func templateIndexHTML(name: String) -> String {
    """
    <!DOCTYPE html>
    <html>
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>\(name)</title>
    <style>
    body { font-family: -apple-system, sans-serif; margin: 2em; }
    </style>
    </head>
    <body>
    <h1>\(name)</h1>
    <p>Hello from webxdc.</p>
    <script src="webxdc.js"></script>
    <script>
    window.webxdc.setUpdateListener(function (update) {
      console.log("update", update.payload);
    });
    </script>
    </body>
    </html>
    """
  }
}
