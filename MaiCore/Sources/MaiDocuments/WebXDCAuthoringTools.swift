import Foundation
import MaiCore

/// Authoring tools for a local desktop chat worker. Browser content has no
/// access to this catalog. Writes use the same revision store as the Apps UI.
public enum WebXDCAuthoringTools {
  public static let workerEnvironmentKey = "PMAI_DESKTOP_WEBXDC"
  public static let createName = "webxdc_create"

  public static func store(in home: AgentHome) -> WebXDCStore {
    WebXDCStore(rootURL: home.rootURL.appendingPathComponent("WebXDCApps", isDirectory: true))
  }

  public static func builderDraft(_ draft: String) -> String {
    if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return WebXDCStore.helloWorldPrompt }
    return draft + "\n\nUse the WebXDC tools to save the app in Apps."
  }

  public static func makeTools(store: WebXDCStore) -> [any AgentTool] {
    [
      tool("webxdc_list", "List installed WebXDC apps with their IDs and current revisions.", readOnly: true) { _ in
        let apps = store.listApps()
        return apps.isEmpty ? "No WebXDC apps yet." : apps.map {
          "\($0.id.uuidString)  \($0.name)  revision \($0.currentRevision)"
        }.joined(separator: "\n")
      },
      tool(createName, """
        Create a WebXDC app in Apps. Put the complete offline page in index_html, with HTML, CSS and JavaScript.         Load webxdc.js for the host API. Use webxdc_write for extra files.
        """, [
          parameter("name", "App name."),
          parameter("description", "App description.", required: false),
          parameter("index_html", "Complete index.html source.", required: false),
        ]) { args in
        let html = args["index_html"]?.stringValue
        guard (html?.utf8.count ?? 0) <= store.maxFileBytes else {
          throw WebXDCError.message("index.html exceeds the file size limit.")
        }
        let app = try store.withLibraryLock {
          try store.createApp(name: args["name"]?.stringValue ?? "",
            description: args["description"]?.stringValue ?? "", indexHTML: html)
        }
        return "Created \(app.name) in Apps at revision \(app.currentRevision). App ID: \(app.id.uuidString)."
      },
      tool("webxdc_files", "List files in the current revision of a WebXDC app.", [appParameter], readOnly: true) { args in
        try store.withLibraryLock {
          store.listFiles(try app(from: args, store: store)).joined(separator: "\n")
        }
      },
      tool("webxdc_read", "Read a UTF-8 source file from the current revision.", [appParameter, pathParameter],
        readOnly: true) { args in
        try store.withLibraryLock {
          let data = try store.readFile(app(from: args, store: store), path: args["path"]?.stringValue ?? "")
          guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw WebXDCError.message("This file is not UTF-8 text.")
          }
          return text
        }
      },
      tool("webxdc_write", "Write a UTF-8 source file and save it as a new revision.",
        [appParameter, pathParameter, parameter("content", "Complete file contents.")]) { args in
        guard let content = args["content"]?.stringValue else {
          throw WebXDCError.message("Provide the complete file contents.")
        }
        let path = try store.validatedRelativePath(args["path"]?.stringValue ?? "")
        guard path != "webxdc.js" else { throw WebXDCError.message("PocketMai provides webxdc.js.") }
        let updated = try store.withLibraryLock {
          try store.writeFile(app(from: args, store: store), path: path, data: Data(content.utf8))
        }
        return "Saved \(path) in \(updated.name), revision \(updated.currentRevision)."
      },
    ]
  }

  private static func app(from args: [String: JSONValue], store: WebXDCStore) throws -> WebXDCAppInfo {
    guard let id = args["app"]?.stringValue.flatMap(UUID.init(uuidString:)),
      let app = store.app(id: id)
    else { throw WebXDCError.message("Use an app ID from webxdc_list or webxdc_create.") }
    return app
  }

  private static let appParameter = parameter("app", "App ID from webxdc_list or webxdc_create.")
  private static let pathParameter = parameter("path", "Relative app file path, such as index.html.")

  private static func parameter(_ name: String, _ description: String, required: Bool = true) -> ToolParameterDef {
    ToolParameterDef(name: name, type: "string", description: description, required: required)
  }

  private static func tool(_ name: String, _ description: String, _ parameters: [ToolParameterDef] = [],
    readOnly: Bool = false, operation: @escaping @Sendable ([String: JSONValue]) throws -> String
  ) -> ClosureTool {
    let definition = ToolDefinition(name: name, description: description, parameters: parameters,
      annotations: .init(readOnly: readOnly, openWorld: false, approval: readOnly ? .automatic : .confirm))
    return ClosureTool(definition: definition) { arguments, _ in
      ToolOutput(text: try operation(arguments.objectValue ?? [:]))
    }
  }
}
