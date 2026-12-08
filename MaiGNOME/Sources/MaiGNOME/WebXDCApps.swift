import CGNOME
import Foundation
import MaiDocuments

final class GNOMEWebXDCApps {
  private let store: WebXDCStore
  private let window = gtk_window_new()!
  private let apps = gtk_box_new(GTK_ORIENTATION_VERTICAL, 5)!
  private let status = label("")
  private let launch: (WebXDCAppInfo) -> Void

  init(store: WebXDCStore, parent: Widget, launch: @escaping (WebXDCAppInfo) -> Void,
    onClose: @escaping () -> Void)
  {
    self.store = store
    self.launch = launch
    let header = adw_header_bar_new()!
    adw_header_bar_set_title_widget(OpaquePointer(header), label("Webxdc Apps", wrap: false))
    let open = gtk_button_new_with_label("Import .xdc…")!
    adw_header_bar_pack_start(OpaquePointer(header), open)
    signal(open, "clicked") { [weak self] in self?.importApp() }

    let body = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8)!
    let scroll = gtk_scrolled_window_new()!
    gtk_widget_set_vexpand(scroll, 1)
    gtk_scrolled_window_set_child(OpaquePointer(scroll), apps)
    margins(body, 12)
    append(body, scroll)
    gtk_widget_add_css_class(status, "error")
    append(body, status)

    let nativeWindow = cast(window, GtkWindow.self)
    gtk_window_set_title(nativeWindow, "Webxdc Apps")
    gtk_window_set_titlebar(nativeWindow, header)
    gtk_window_set_child(nativeWindow, body)
    gtk_window_set_transient_for(nativeWindow, cast(parent, GtkWindow.self))
    gtk_window_set_destroy_with_parent(nativeWindow, 1)
    gtk_window_set_modal(nativeWindow, 1)
    gtk_window_set_default_size(nativeWindow, 600, 440)
    closeRequest(window, closeOnEscape: true) {
      gtk_window_destroy(nativeWindow)
      onClose()
    }
  }

  func present() {
    render()
    gtk_window_present(cast(window, GtkWindow.self))
  }

  func close() { gtk_window_close(cast(window, GtkWindow.self)) }

  private func render() {
    clear(apps)
    let installed = store.listApps()
    if installed.isEmpty {
      append(apps, label("No apps yet. Import a .xdc archive."))
    }
    for app in installed {
      let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12)!
      let title = label(app.name)
      gtk_widget_set_hexpand(title, 1)
      append(row, title)
      let start = gtk_button_new_with_label("Start")!
      gtk_widget_set_sensitive(start, GNOMEWebXDCRunner.isAvailable ? 1 : 0)
      signal(start, "clicked") { [weak self] in self?.launch(app) }
      append(row, start)
      append(apps, row)
    }
  }

  private func importApp() {
    chooseWebXDCFile(window: window) { [weak self] url in
      guard let self else { return }
      do {
        _ = try store.withLibraryLock {
          try store.importXDC(from: url, fallbackName: url.deletingPathExtension().lastPathComponent)
        }
        setLabel(status, "")
        render()
      } catch {
        setLabel(status, error.localizedDescription)
      }
    }
  }
}
