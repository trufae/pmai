import MaiACP
import MaiMarkdown
import SwiftUI

struct BookLocation: Hashable {
  let path: String
  var anchor: String? = nil
  var line: Int? = nil
  var title: String? = nil
}

struct BookBrowser: View {
  enum Tab: String { case pages = "Pages", outline = "Sections", links = "Links" }

  let connection: WorkspaceConnection
  let root: String
  let book: BookIndex
  var current: String? = nil
  var page: MarkdownPage? = nil
  var inserting = false
  @State var tab: Tab = .pages
  let choose: (BookLocation) -> Void
  @State private var query = ""
  @State private var reload = 0

  private var chapters: [MarkdownPage.Link] {
    if let current, current == book.summary, let page { return page.links }
    return book.chapters
  }

  var body: some View {
    VStack(spacing: 0) {
      if current != nil && !inserting {
        Picker("Navigate", selection: $tab) {
          ForEach([Tab.pages, .outline, .links], id: \.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 6)
      }
      List {
        if tab != .outline {
          if !book.failure.isEmpty { Text(book.failure).foregroundStyle(.red) }
          else if !book.listed { ProgressView("Finding pages…") }
          else if tab == .links && book.scanned < book.paths.count {
            ProgressView("Checking \(book.scanned) of \(book.paths.count) pages",
              value: Double(book.scanned), total: Double(book.paths.count))
          }
          if book.skipped > 0 { Text("Skipped \(book.skipped) files or folders").foregroundStyle(.secondary) }
        }
        switch tab {
        case .pages: pages
        case .outline: outline
        case .links: references
        }
      }
      .listStyle(.plain)
      .searchable(text: $query, prompt: tab == .outline ? "Find a heading" : "Find a page or path")
      .onChange(of: tab) { query = "" }
      .task(id: "\(tab.rawValue)-\(reload)") {
        if tab != .outline { await book.load(connection, root: root, backlinks: tab == .links) }
      }
    }
    .navigationTitle(inserting ? "Link to page" : "Documents").navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if tab != .outline {
        Button("Refresh index", systemImage: "arrow.clockwise") { book.refresh(); reload += 1 }
      }
    }
  }

  @ViewBuilder private var pages: some View {
    let list = chapters
    let indexed = Set(list.map(\.target.path))
    let files = book.paths.filter { !indexed.contains($0) && matches($0) }
    let top = files.filter { ["readme.md", "readme.markdown", "readme", "agents.md"].contains($0.lowercased()) || $0 == book.summary }
    if !top.isEmpty {
      Section("Project") { ForEach(top, id: \.self) { file($0) } }
    }
    if !list.isEmpty {
      Section("Chapters") {
        ForEach(list.indices, id: \.self) { i in
          let entry = list[i]
          if matches(entry.title, entry.target.path) {
            row(entry.title, path: entry.target.path, anchor: entry.target.anchor, depth: entry.depth)
          }
        }
      }
    }
    Section(list.isEmpty ? "Markdown files" : "Other pages") {
      ForEach(files.filter { !top.contains($0) }, id: \.self) { file($0) }
      if book.listed && list.isEmpty && files.isEmpty { Text("No matching pages").foregroundStyle(.secondary) }
    }
  }

  private func file(_ path: String) -> some View {
    row(book.pages[path]?.headings.first?.title ?? (path as NSString).lastPathComponent, path: path)
  }

  @ViewBuilder private var outline: some View {
    if let page, let current {
      let headings = page.headings.filter { matches($0.title) }
      if headings.isEmpty { Text("No matching headings").foregroundStyle(.secondary) }
      ForEach(headings, id: \.line) { heading in
        Button {
          choose(BookLocation(path: current, anchor: heading.anchor, line: heading.line))
        } label: {
          HStack {
            Text(heading.title).fontWeight(heading.level == 1 ? .semibold : .regular)
            Spacer()
            Text("\(heading.line)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
          }
          .padding(.leading, CGFloat(heading.level - 1) * 12)
          .frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
      }
    }
  }

  @ViewBuilder private var references: some View {
    if let page, let current {
      let outgoing = page.links.filter { matches($0.title, $0.target.path) }
      Section("Links from this page") {
        if outgoing.isEmpty { Text("No matching links").foregroundStyle(.secondary) }
        ForEach(outgoing.indices, id: \.self) { i in
          let link = outgoing[i]
          row(link.title, path: link.target.path, anchor: link.target.anchor)
        }
      }
      let incoming = book.paths.compactMap { path -> BookLocation? in
        guard path != current, let other = book.pages[path],
          let link = other.links.first(where: { $0.target.path == current }) else { return nil }
        let title = other.headings.first?.title ?? link.title
        return matches(title, path) ? BookLocation(path: path, line: link.line, title: title) : nil
      }
      Section("Linked here · \(incoming.count)") {
        if incoming.isEmpty && book.listed && book.scanned >= book.paths.count {
          Text("No matching backlinks").foregroundStyle(.secondary)
        }
        ForEach(incoming, id: \.path) { item in
          row(item.title ?? item.path, path: item.path, line: item.line)
        }
      }
    }
  }

  private func matches(_ values: String...) -> Bool {
    query.isEmpty || values.contains { $0.localizedCaseInsensitiveContains(query) }
  }

  private func row(_ title: String, path: String, anchor: String? = nil, line: Int? = nil, depth: Int = 0) -> some View {
    Button {
      choose(BookLocation(path: path, anchor: anchor, line: line, title: title))
    } label: {
      HStack {
        VStack(alignment: .leading, spacing: 3) {
          Text(verbatim: title).fontWeight(depth == 0 ? .medium : .regular)
          if title != path || anchor != nil || line != nil {
            Text(verbatim: path + (anchor.map { "#" + $0 } ?? "") + (line.map { " · L\($0)" } ?? ""))
              .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
          }
        }
        Spacer(minLength: 4)
        if path == current { Image(systemName: "checkmark").foregroundStyle(.tint) }
        else { Image(systemName: inserting ? "link" : "chevron.right").foregroundStyle(.tertiary) }
      }
      .padding(.leading, CGFloat(min(depth, 5)) * 14)
      .frame(minHeight: 44).contentShape(Rectangle())
    }.buttonStyle(.plain)
  }
}

struct ProjectDocuments: View {
  let project: Project
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var book = BookIndex()
  @State private var connection: WorkspaceConnection?
  @State private var selected: BookLocation?
  @State private var creating = false
  @State private var failure = ""

  var body: some View {
    NavigationStack {
      Group {
        if let connection {
          BookBrowser(connection: connection, root: project.cwd, book: book) { selected = $0 }
            .navigationDestination(item: $selected) { target in
              if let path = RemoteWorkspacePath.resolve(target.path, relativeTo: project.cwd) {
                Editor(connection: connection, project: project, path: path, writable: book.writable,
                  book: book, initialAnchor: target.anchor)
              }
            }
        } else if project.hostName.isEmpty {
          ContentUnavailableView {
            Label("Link a checkout", systemImage: "book.closed")
          } description: {
            Text("Choose the folder where you want to read and edit the project’s Markdown files.")
          } actions: { LinkMachine(project: project) }
        } else if !failure.isEmpty {
          ContentUnavailableView("Host unavailable", systemImage: "wifi.exclamationmark", description: Text(failure))
        } else { ProgressView() }
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
        ToolbarItemGroup(placement: .topBarTrailing) {
          if book.writable {
            Button("New Markdown page", systemImage: "plus") { creating = true }
          }
          TerminalLink(project: project, checkout: project.cwd)
        }
      }
    }
    .sheet(isPresented: $creating) {
      if let connection {
        NewBookPage(project: project, book: book, connection: connection) { selected = BookLocation(path: $0) }
      }
    }
    .task {
      guard !project.hostName.isEmpty, connection == nil else { return }
      do { connection = try await desk.host(project).workspace() }
      catch { failure = error.localizedDescription }
    }
    .onDisappear { if let connection { Task { await connection.close() } } }
  }
}

private struct NewBookPage: View {
  let project: Project
  let book: BookIndex
  let connection: WorkspaceConnection
  let open: (String) -> Void
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var path = ""
  @State private var title = ""
  @State private var append = false
  @State private var saving = false
  @State private var created = false
  @State private var failure = ""

  var body: some View {
    NavigationStack {
      Form {
        Section("Page") {
          TextField("Title", text: $title)
          TextField("Path from project root", text: $path)
            .autocorrectionDisabled().textInputAutocapitalization(.never)
          if let summary = book.summary {
            Toggle("Append chapter to \(summary)", isOn: $append)
          }
        }.disabled(created)
        if !failure.isEmpty {
          Text(failure).foregroundStyle(.red)
          if created { Button("Open without adding to book") { finish() } }
        }
      }
      .navigationTitle("New Markdown page").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button(created ? "Retry" : "Create") { Task { await save() } }
            .disabled(path.isEmpty || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      .disabled(saving).interactiveDismissDisabled(saving)
      .onAppear {
        if let summary = book.summary, let slash = summary.lastIndex(of: "/") {
          path = String(summary[...slash])
        }
      }
    }
  }

  private func finish() {
    dismiss()
    open(path)
  }

  private func save() async {
    guard !saving else { return }
    saving = true
    defer { saving = false }
    do {
      if !created {
        try await book.create(path, title: title, connection: connection, root: project.cwd)
        created = true
        desk.recent.invalidate(project)
      }
      if append {
        try await book.appendChapter(path, title: title, connection: connection, root: project.cwd)
        desk.recent.invalidate(project)
      }
      finish()
    } catch {
      failure = (created ? "Page created. Couldn’t update the book. " : "") + error.localizedDescription
    }
  }
}
