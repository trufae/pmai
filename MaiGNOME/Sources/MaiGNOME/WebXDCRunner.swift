import CGNOME
import Foundation
import MaiCore
import MaiDocuments

#if canImport(CWebKitGTK)
import CWebKitGTK
#endif

final class GNOMEWebXDCRunner {
  static let isAvailable = {
    #if canImport(CWebKitGTK)
    true
    #else
    false
    #endif
  }()

  private let window: Widget
  let appID: UUID

  init(store: WebXDCStore, app: WebXDCAppInfo, parent: Widget,
    sendToChat: @escaping (String) -> Void, onClose: @escaping () -> Void) throws
  {
    appID = app.id
    #if canImport(CWebKitGTK)
    let storage = store.appURL(app.id).appendingPathComponent("webkit", isDirectory: true)
    try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
    window = gtk_window_new()!
    let errorLabel = label("")
    gtk_widget_add_css_class(errorLabel, "error")
    margins(errorLabel, 8)
    gtk_widget_set_visible(errorLabel, 0)
    let bridge = WebXDCBridge.script(selfAddr: "you@pmai", selfName: "You")
    let resources = Resources(root: store.currentRevisionURL(app).resolvingSymlinksInPath(),
      store: store, bridge: Data(bridge.utf8))
    let callbacks = Callbacks(store: store, app: app, sendToChat: sendToChat) { message in
      setLabel(errorLabel, message)
      gtk_widget_set_visible(errorLabel, 1)
    }
    let browser = mai_webxdc_browser(storage.appendingPathComponent("data").path,
      storage.appendingPathComponent("cache").path, bridge, { request, data in
        if let request, let data {
          Unmanaged<Resources>.fromOpaque(data).takeUnretainedValue().serve(request)
        }
      }, Unmanaged.passRetained(resources).toOpaque(), { data in
        if let data { Unmanaged<Resources>.fromOpaque(data).release() }
      }, { json, data in
        if let json, let data {
          Unmanaged<Callbacks>.fromOpaque(data).takeUnretainedValue().receive(String(cString: json))
        }
      }, { message, data in
        if let message, let data {
          Unmanaged<Callbacks>.fromOpaque(data).takeUnretainedValue().report(String(cString: message))
        }
      }, Unmanaged.passRetained(callbacks).toOpaque(), { data in
        if let data { Unmanaged<Callbacks>.fromOpaque(data).release() }
      })!
    callbacks.browser = browser
    let body = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
    append(body, errorLabel)
    gtk_widget_set_vexpand(browser, 1)
    append(body, browser)
    let header = adw_header_bar_new()!
    adw_header_bar_set_title_widget(OpaquePointer(header), label(app.name, wrap: false))
    let nativeWindow = cast(window, GtkWindow.self)
    gtk_window_set_title(nativeWindow, app.name)
    gtk_window_set_titlebar(nativeWindow, header)
    gtk_window_set_child(nativeWindow, body)
    gtk_window_set_transient_for(nativeWindow, cast(parent, GtkWindow.self))
    gtk_window_set_destroy_with_parent(nativeWindow, 1)
    gtk_window_set_default_size(nativeWindow, 720, 560)
    closeRequest(window, closeOnEscape: true) {
      gtk_window_destroy(nativeWindow)
      onClose()
    }
    mai_webxdc_load(browser)
    #else
    throw WebXDCError.message("Running Webxdc apps requires WebKitGTK on Linux.")
    #endif
  }

  func present() { gtk_window_present(cast(window, GtkWindow.self)) }
  func close() { gtk_window_close(cast(window, GtkWindow.self)) }
}

#if canImport(CWebKitGTK)
private final class Resources {
  let root: URL
  let store: WebXDCStore
  let bridge: Data

  init(root: URL, store: WebXDCStore, bridge: Data) {
    self.root = root
    self.store = store
    self.bridge = bridge
  }

  func serve(_ request: OpaquePointer) {
    do {
      guard let uri = webkit_uri_scheme_request_get_uri(request),
        let url = URLComponents(string: String(cString: uri)),
        url.scheme == "xdc", url.host == "app", url.user == nil, url.port == nil,
        let path = url.percentEncodedPath.removingPercentEncoding
      else { throw URLError(.badURL) }
      let relative = try store.validatedRelativePath(path.isEmpty || path == "/" ? "index.html" : String(path.dropFirst()))
      let file = root.appendingPathComponent(relative).resolvingSymlinksInPath()
      guard file.path.hasPrefix(root.path + "/") else { throw URLError(.noPermissionsToReadFile) }
      let data = relative == "webxdc.js" ? bridge : try Data(contentsOf: file)
      let mime = mimeType(for: relative)
      data.withUnsafeBytes { bytes in
        mai_webxdc_finish(request, bytes.baseAddress, UInt(bytes.count), mime)
      }
    } catch {
      mai_webxdc_missing(request)
    }
  }

  private func mimeType(for path: String) -> String {
    if path.hasSuffix(".js") || path.hasSuffix(".mjs") { return "text/javascript" }
    let type = g_content_type_guess(path, nil, 0, nil)
    defer { g_free(type) }
    guard let type, let mime = g_content_type_get_mime_type(type) else { return "application/octet-stream" }
    defer { g_free(mime) }
    return String(cString: mime)
  }
}

private struct AppMessage: Decodable {
  let type: String
  let serial: Int?
  let payload: String?
  let info: String?
  let document: String?
  let summary: String?
  let text: String?
}

private struct AppUpdate: Codable {
  let serial: Int
  let payloadJSON: String
  let info: String?
  let document: String?
  let summary: String?
}

private final class Callbacks {
  let store: WebXDCStore
  let app: WebXDCAppInfo
  let sendToChat: (String) -> Void
  let report: (String) -> Void
  var browser: Widget?

  init(store: WebXDCStore, app: WebXDCAppInfo, sendToChat: @escaping (String) -> Void,
    report: @escaping (String) -> Void)
  {
    self.store = store
    self.app = app
    self.sendToChat = sendToChat
    self.report = report
  }

  private var logURL: URL { store.appURL(app.id).appendingPathComponent("updates.json") }

  private func history() -> [AppUpdate] {
    (try? JSONDecoder().decode([AppUpdate].self, from: Data(contentsOf: logURL))) ?? []
  }

  func receive(_ json: String) {
    guard json.utf8.count <= store.maxFileBytes,
      let message = try? JSONDecoder().decode(AppMessage.self, from: Data(json.utf8))
    else { return }
    do {
      switch message.type {
      case "ready":
        try deliver(history().filter { $0.serial > (message.serial ?? 0) })
      case "sendUpdate":
        let update = try store.withLibraryLock {
          var updates = history()
          let payload = message.payload ?? "null"
          _ = try JSONSerialization.jsonObject(with: Data(payload.utf8), options: .fragmentsAllowed)
          let update = AppUpdate(serial: (updates.last?.serial ?? 0) + 1, payloadJSON: payload,
            info: message.info, document: message.document, summary: message.summary)
          updates.append(update)
          try JSONEncoder().encode(Array(updates.suffix(500))).write(to: logURL, options: .atomic)
          return update
        }
        try deliver([update])
      case "sendToChat":
        if let text = message.text, !text.isEmpty { sendToChat(text) }
      default:
        break
      }
    } catch {
      report(error.localizedDescription)
    }
  }

  private func deliver(_ updates: [AppUpdate]) throws {
    guard let browser, !updates.isEmpty else { return }
    let json = String(decoding: try JSONEncoder().encode(updates), as: UTF8.self)
    mai_webxdc_evaluate(browser, "window.__webxdcDeliver?.(" + json + ")")
  }
}
#endif
