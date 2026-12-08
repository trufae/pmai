import CGNOME
import Foundation
import MaiDocuments

final class GNOMEWebXDCApps {
  private let store: WebXDCStore
  private let window = gtk_window_new()!
  private let apps = gtk_box_new(GTK_ORIENTATION_VERTICAL, 5)!
  private let status = label("")
  private let isRunning: (UUID) -> Bool
  private let launch: (WebXDCAppInfo) -> Void
  private var selectedID: UUID?

  init(store: WebXDCStore, parent: Widget, isRunning: @escaping (UUID) -> Bool,
    buildInChat: (() -> Void)?,
    launch: @escaping (WebXDCAppInfo) -> Void,
    onClose: @escaping () -> Void)
  {
    self.store = store
    self.isRunning = isRunning
    self.launch = launch
    let header = adw_header_bar_new()!
    adw_header_bar_set_title_widget(OpaquePointer(header), label("Webxdc Apps", wrap: false))
    let open = gtk_button_new_with_label("Import .xdc…")!
    let create = gtk_button_new_with_label("New App…")!
    adw_header_bar_pack_start(OpaquePointer(header), open)
    adw_header_bar_pack_start(OpaquePointer(header), create)
    signal(open, "clicked") { [weak self] in self?.importApp() }
    signal(create, "clicked") { [weak self] in self?.createApp() }
    if let buildInChat {
      let build = gtk_button_new_with_label("Build in Chat")!
      adw_header_bar_pack_end(OpaquePointer(header), build)
      signal(build, "clicked", buildInChat)
    }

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
    gtk_window_set_default_size(nativeWindow, 690, 480)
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
    if let app = installed.first(where: { $0.id == selectedID }) {
      renderDetails(app)
      return
    }
    if installed.isEmpty {
      append(apps, label("Create an app or import a .xdc archive."))
    }
    for app in installed {
      let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12)!
      let title = label("\(app.name) · r\(app.currentRevision)")
      gtk_widget_set_hexpand(title, 1)
      append(row, title)
      addButton("Manage", to: row) { [weak self] in self?.show(app.id) }
      addButton("Start", to: row, enabled: GNOMEWebXDCRunner.isAvailable) { [weak self] in self?.launch(app) }
      append(apps, row)
    }
  }

  private func show(_ id: UUID?) {
    selectedID = id
    setLabel(status, "")
    render()
  }

  private func renderDetails(_ app: WebXDCAppInfo) {
    let heading = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
    addButton("Back", to: heading) { [weak self] in self?.show(nil) }
    let title = label(app.name)
    gtk_widget_add_css_class(title, "heading")
    gtk_widget_set_hexpand(title, 1)
    append(heading, title)
    addButton("Start", to: heading, enabled: GNOMEWebXDCRunner.isAvailable) { [weak self] in self?.launch(app) }
    append(apps, heading)
    if !app.appDescription.isEmpty { append(apps, label(app.appDescription)) }

    let revisions = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
    append(revisions, revisionMenu(app))
    addButton("Restore as New Revision", to: revisions) { [weak self] in
      self?.edit(app) { store, current in try store.rollback(current, to: current.currentRevision) }
    }
    addButton("Delete Revision…", to: revisions, enabled: app.revisions.count > 1 && !isRunning(app.id)) { [weak self] in
      self?.confirm("Delete Revision", detail: "Delete revision \(app.currentRevision) of \(app.name)?", app: app) { store, current in
        try store.deleteRevision(current, revision: current.currentRevision)
      }
    }
    append(apps, revisions)

    let files = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
    let caption = label("Files")
    gtk_widget_add_css_class(caption, "heading")
    gtk_widget_set_hexpand(caption, 1)
    append(files, caption)
    addButton("New File…", to: files) { [weak self] in self?.editSource(app, path: nil) }
    append(apps, files)
    for path in store.listFiles(app) {
      let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
      let name = label(path)
      gtk_widget_set_hexpand(name, 1)
      append(row, name)
      addButton("Edit", to: row) { [weak self] in self?.editSource(app, path: path) }
      if path != "index.html" {
        addButton("Delete…", to: row) { [weak self] in
          self?.confirm("Delete File", detail: "Remove \(path) in a new revision?", app: app) { store, current in
            try store.deleteFile(current, path: path)
          }
        }
      }
      append(apps, row)
    }

    let actions = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
    addButton("Export .xdc…", to: actions) { [weak self] in self?.export(app) }
    addButton("Delete App…", to: actions, enabled: !isRunning(app.id)) { [weak self] in
      self?.confirm("Delete App", detail: "Permanently delete \(app.name), its revisions, and its saved data?", app: app) { store, current in
        try store.deleteApp(id: current.id)
      }
    }
    append(apps, actions)
  }

  private func revisionMenu(_ app: WebXDCAppInfo) -> Widget {
    let menu = gtk_menu_button_new()!
    gtk_menu_button_set_label(OpaquePointer(menu), "Revision \(app.currentRevision)")
    let popover = gtk_popover_new()!
    let rows = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4)!
    margins(rows, 5)
    for revision in app.revisions.sorted(by: { $0.number > $1.number }) {
      addButton("r\(revision.number) · \(revision.note) · \(revision.date.formatted())", to: rows,
        enabled: revision.number != app.currentRevision) { [weak self] in
        gtk_popover_popdown(cast(popover, GtkPopover.self))
        self?.edit(app) { store, current in try store.selectRevision(current, revision: revision.number) }
      }
    }
    let scroll = gtk_scrolled_window_new()!
    gtk_scrolled_window_set_max_content_height(OpaquePointer(scroll), 300)
    gtk_scrolled_window_set_propagate_natural_height(OpaquePointer(scroll), 1)
    gtk_scrolled_window_set_propagate_natural_width(OpaquePointer(scroll), 1)
    gtk_scrolled_window_set_child(OpaquePointer(scroll), rows)
    gtk_popover_set_child(cast(popover, GtkPopover.self), scroll)
    dismissPopoverOnEscape(popover)
    gtk_menu_button_set_popover(OpaquePointer(menu), popover)
    return menu
  }

  private func edit(_ app: WebXDCAppInfo, work: (WebXDCStore, WebXDCAppInfo) throws -> Void) {
    do { try update(app) { try work(store, $0) }; setLabel(status, "") }
    catch { setLabel(status, error.localizedDescription) }
    render()
  }

  private func update(_ app: WebXDCAppInfo, work: (WebXDCAppInfo) throws -> Void) throws {
    try store.withLibraryLock {
      guard let current = store.app(id: app.id), current == app else {
        throw WebXDCError.message("The app changed. Reopen Apps to see its current revisions.")
      }
      try work(current)
    }
  }

  private func createApp() {
    let form = SettingsForm(parent: window, title: "Create Webxdc App", height: 190)
    let name = form.entry("App name")
    form.present(button: "Create") { [weak self] in
      guard let self else { return }
      let app = try store.withLibraryLock { try store.createApp(name: entryText(name), description: "") }
      show(app.id)
    }
  }

  private func editSource(_ app: WebXDCAppInfo, path: String?) {
    do {
      var source = ""
      if let path {
        let data = try store.readFile(app, path: path)
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
          throw WebXDCError.message("This file is not UTF-8 text.")
        }
        source = text
      }
      let form = SettingsForm(parent: window, title: path ?? "New Webxdc File", height: 510)
      let name = path == nil ? form.entry("File path") : nil
      let editor = form.editor("Source", text: source, height: 340)
      gtk_text_view_set_monospace(cast(editor, GtkTextView.self), 1)
      form.note("Saving creates a new revision.")
      form.present { [weak self] in
        guard let self else { return }
        try update(app) { current in
          let relative = try store.validatedRelativePath(path ?? name.map(entryText) ?? "")
          guard relative != "webxdc.js" else { throw WebXDCError.message("PocketMai provides webxdc.js.") }
          if path == nil, store.listFiles(current).contains(relative) {
            throw WebXDCError.message("A file already exists at that path.")
          }
          let text = editorText(editor)
          if path == nil || text != source { try store.writeFile(current, path: relative, data: Data(text.utf8)) }
        }
        show(app.id)
      }
    } catch { setLabel(status, error.localizedDescription) }
  }

  private func export(_ app: WebXDCAppInfo) {
    chooseWebXDCFile(window: window, exporting: store.exportFilename(app)) { [weak self] url in
      self?.edit(app) { store, current in try store.exportXDC(current, to: url) }
    }
  }

  private func confirm(_ title: String, detail: String, app: WebXDCAppInfo,
    work: @escaping (WebXDCStore, WebXDCAppInfo) throws -> Void)
  {
    let form = SettingsForm(parent: window, title: title, height: 190)
    form.note(detail)
    form.present(button: "Delete", destructive: true) { [weak self] in
      guard let self else { return }
      try update(app) { try work(store, $0) }
      show(app.id)
    }
  }

  private func addButton(_ title: String, to box: Widget, enabled: Bool = true, run: @escaping () -> Void) {
    let button = gtk_button_new_with_label(title)!
    gtk_widget_set_sensitive(button, enabled ? 1 : 0)
    signal(button, "clicked", run)
    append(box, button)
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
