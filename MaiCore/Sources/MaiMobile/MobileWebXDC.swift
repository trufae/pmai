import Foundation
import MaiCore
import MaiDocuments
import Observation

@MainActor @Observable final class MobileWebXDC {
  static let builderID = UUID(uuidString: "A9D971AB-7EEE-47C4-BDBD-795DFC2441C6")!
  private let store: WebXDCStore
  private var apps: [WebXDCAppInfo]

  init(directory: URL) {
    let store = WebXDCStore(rootURL: directory.appendingPathComponent("webxdc", isDirectory: true))
    self.store = store
    self.apps = store.listApps()
  }

  private static let appParameter = ToolParameterDef(name: "app", type: "string",
    description: "Exact app ID returned by webxdc_create or webxdc_list.", required: true)
  private static let pathParameter = ToolParameterDef(name: "path", type: "string",
    description: "Relative app file path, such as index.html.", required: true)
  private static let definitions = [
    ToolDefinition(name: "webxdc_list", description: "List WebXDC apps created in PocketMai.", parameters: []),
    ToolDefinition(name: "webxdc_create",
      description: "Create a WebXDC app in Apps. Put a complete standalone HTML page in index_html, or fill in index.html later using webxdc_write. PocketMai provides webxdc.js.",
      parameters: [
        .init(name: "name", type: "string", description: "App name.", required: true),
        .init(name: "description", type: "string", description: "Optional app description.", required: false),
        .init(name: "index_html", type: "string", description: "Complete index.html source.", required: false),
      ]),
    ToolDefinition(name: "webxdc_files", description: "List the files in an app's current revision.",
      parameters: [appParameter]),
    ToolDefinition(name: "webxdc_read", description: "Read a UTF-8 text file from an app.",
      parameters: [appParameter, pathParameter]),
    ToolDefinition(name: "webxdc_write", description: "Write a UTF-8 text file in an app and publish its new revision in Apps.",
      parameters: [appParameter, pathParameter,
        .init(name: "content", type: "string", description: "Complete file contents.", required: true)]),
  ]

  static var toolNames: Set<String> { Set(definitions.map(\.name)) }

  var snapshot: [[String: Any]] {
    apps.map {
      ["id": $0.id.uuidString, "name": $0.name, "description": $0.appDescription, "revision": $0.currentRevision,
        "revisions": $0.revisions.map { ["number": $0.number, "note": $0.note, "date": $0.date.timeIntervalSince1970] }]
    }
  }

  func selectRevision(_ revision: Int, appID: UUID) throws {
    let updated = try store.withLibraryLock {
      guard let app = store.app(id: appID) else { throw WebXDCError.message("This app is no longer installed.") }
      return try store.selectRevision(app, revision: revision)
    }
    if let index = apps.firstIndex(where: { $0.id == appID }) { apps[index] = updated }
  }

  func remove(_ id: UUID) throws {
    try store.deleteApp(id: id)
    apps.removeAll { $0.id == id }
  }

  func authoringTools() -> [any AgentTool] {
    Self.definitions.map { definition in
      ClosureTool(definition: definition) { arguments, _ in
        do {
          let text = try await self.execute(definition.name, arguments: arguments)
          return ToolOutput(text: text)
        } catch {
          return ToolOutput(text: error.localizedDescription, isError: true)
        }
      }
    }
  }

  private func execute(_ name: String, arguments: JSONValue) throws -> String {
    let fields = arguments.objectValue ?? [:]
    if name == "webxdc_list" {
      return apps.isEmpty ? "No WebXDC apps yet." : apps.map { "\($0.id.uuidString)  \($0.name)" }.joined(separator: "\n")
    }
    if name == "webxdc_create" {
      let html = fields["index_html"]?.stringValue
      guard (html?.utf8.count ?? 0) <= store.maxFileBytes else {
        throw WebXDCError.message("index.html exceeds the file size limit.")
      }
      let app = try store.createApp(name: fields["name"]?.stringValue ?? "",
        description: fields["description"]?.stringValue ?? "", indexHTML: html)
      apps.insert(app, at: 0)
      return "Created \(app.name) in Apps. App ID: \(app.id.uuidString)."
    }
    guard let id = fields["app"]?.stringValue.flatMap(UUID.init(uuidString:)), let app = store.app(id: id) else {
      throw WebXDCError.message("Use an app ID from webxdc_list.")
    }
    if name == "webxdc_files" { return store.listFiles(app).joined(separator: "\n") }
    let path = try store.validatedRelativePath(fields["path"]?.stringValue ?? "")
    if name == "webxdc_read" {
      guard let text = String(data: try store.readFile(app, path: path), encoding: .utf8) else {
        throw WebXDCError.message("This file is not UTF-8 text.")
      }
      return text
    }
    guard name == "webxdc_write", let text = fields["content"]?.stringValue else {
      throw WebXDCError.message("Provide the complete file contents.")
    }
    guard path != "webxdc.js" else { throw WebXDCError.message("PocketMai provides webxdc.js.") }
    let updated = try store.writeFile(app, path: path, data: Data(text.utf8))
    if let index = apps.firstIndex(where: { $0.id == updated.id }) { apps[index] = updated }
    return "Saved \(path) in \(app.name), revision \(updated.currentRevision)."
  }
}
