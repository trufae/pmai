import MaiForge
import MaiUI
import SwiftUI

struct JobLogView: View {
  let project: Project
  let job: ActionEntry
  @Environment(Desk.self) private var desk
  @State private var log: JobLog?
  @State private var failure = ""
  @State private var query = ""
  @State private var searched = ""
  @State private var hits: [Int] = []
  @State private var index = 0
  @State private var attempt = 0
  private var zoom = TextZoom(12)

  var body: some View {
    Group {
      if let log {
        LogTable(log: log, size: zoom.size, search: searched,
          target: hits.indices.contains(index) ? hits[index] : nil)
          .simultaneousGesture(zoom.gesture)
          .task(id: query) { await search(log, for: query) }
      } else if failure.isEmpty { Color.clear.syncing(true) }
      else {
        ContentUnavailableView {
          Label("Log unavailable", systemImage: "doc.text")
        } description: { Text(failure) } actions: {
          Button("Retry download") { attempt += 1 }
        }
      }
    }
    .navigationTitle(job.name ?? "Job log").navigationBarTitleDisplayMode(.inline)
    .toolbar(.hidden, for: .tabBar)
    .safeAreaInset(edge: .bottom) {
      if log != nil {
        HStack {
          Image(systemName: "magnifyingglass")
          TextField("Find in log", text: $query).autocorrectionDisabled().textInputAutocapitalization(.never)
          if !query.isEmpty {
            Text(searched != query ? "…" : hits.isEmpty ? "0" : "\(index + 1)/\(hits.count)")
              .font(.caption.monospacedDigit())
            Button("Previous", systemImage: "chevron.up") { index = (index + hits.count - 1) % hits.count }
              .disabled(hits.isEmpty)
            Button("Next", systemImage: "chevron.down") { index = (index + 1) % hits.count }
              .disabled(hits.isEmpty)
            Button("Clear", systemImage: "xmark.circle.fill") { query = "" }
          }
        }.labelStyle(.iconOnly).padding(.horizontal, 16).frame(minHeight: 48)
          .floatingSurface().padding(.horizontal).padding(.vertical, 6)
      }
    }
    .task(id: attempt) {
      guard log == nil else { return }
      failure = ""
      do {
        let file = try await desk.forge(project).jobLog(job.id)
        let work = Task.detached {
          defer { try? FileManager.default.removeItem(at: file) }
          return try JobLog(file: file)
        }
        log = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
      } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
  }

  private func search(_ log: JobLog, for value: String) async {
    if value.isEmpty { hits = []; searched = ""; index = 0; return }
    do {
      try await Task.sleep(for: .milliseconds(200))
      let work = Task.detached { try log.matches(value) }
      let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
      try Task.checkCancellation()
      hits = result
      index = 0
      searched = value
    } catch { if !Task.isCancelled { failure = error.localizedDescription } }
  }
}

private struct LogTable: UIViewRepresentable {
  let log: JobLog
  let size: CGFloat
  let search: String
  let target: Int?

  func makeCoordinator() -> Rows { Rows(self) }

  func makeUIView(context: Context) -> UITableView {
    let table = UITableView()
    table.dataSource = context.coordinator
    table.keyboardDismissMode = .interactive
    table.separatorStyle = .none
    table.rowHeight = UITableView.automaticDimension
    table.estimatedRowHeight = 32
    table.allowsSelection = false
    return table
  }

  func updateUIView(_ table: UITableView, context: Context) {
    let old = context.coordinator.view
    context.coordinator.view = self
    if old.size != size { table.reloadData() }
    else if old.search != search {
      for path in table.indexPathsForVisibleRows ?? [] {
        if let cell = table.cellForRow(at: path) { context.coordinator.configure(cell, row: path.row) }
      }
    }
    if let target, old.target != target || old.search != search {
      table.scrollToRow(at: IndexPath(row: target, section: 0), at: .middle, animated: false)
    }
  }

  final class Rows: NSObject, UITableViewDataSource {
    var view: LogTable
    init(_ view: LogTable) { self.view = view }
    private static let words = try! NSRegularExpression(
      pattern: #"\b(error\w*|fail(?:ed|ure|ures)?|fatal|panic|exception|XX+|warn(?:ing)?s?)\b"#,
      options: .caseInsensitive)

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { view.log.count }

    func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
      let cell = tableView.dequeueReusableCell(withIdentifier: "line") ?? UITableViewCell(style: .default, reuseIdentifier: "line")
      configure(cell, row: path.row)
      return cell
    }

    func configure(_ cell: UITableViewCell, row: Int) {
      let value = view.log.line(row)
      let text = NSMutableAttributedString(string: value.isEmpty ? " " : value)
      let full = NSRange(value.startIndex..., in: value)
      for match in Self.words.matches(in: value, range: full) {
        let warning = (value as NSString).substring(with: match.range).lowercased().hasPrefix("warn")
        text.addAttribute(.foregroundColor, value: warning ? UIColor.systemOrange : UIColor.systemRed, range: match.range)
      }
      if !view.search.isEmpty {
        var rest = value.startIndex..<value.endIndex
        while let hit = value.range(of: view.search, options: [.literal, .caseInsensitive], range: rest), !hit.isEmpty {
          text.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.5), range: NSRange(hit, in: value))
          rest = hit.upperBound..<value.endIndex
        }
      }
      var content = cell.defaultContentConfiguration()
      content.directionalLayoutMargins = .init(top: 1, leading: 8, bottom: 1, trailing: 8)
      content.textProperties.font = .monospacedSystemFont(ofSize: view.size, weight: .regular)
      content.textProperties.numberOfLines = 0
      content.textProperties.lineBreakMode = .byCharWrapping
      content.attributedText = text
      cell.contentConfiguration = content
    }
  }
}
