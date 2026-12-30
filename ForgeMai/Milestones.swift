import MaiForge
import SwiftUI

struct Milestones: View {
  let project: Project
  var ticket: Ticket? = nil
  let changed: () -> Void
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var milestones: [Milestone] = []
  @State private var next: Int?
  @State private var busy = false
  @State private var failure = ""
  @State private var editing: Milestone?
  @State private var creating = false

  var body: some View {
    NavigationStack {
      List {
        if !failure.isEmpty {
          Text(failure).foregroundStyle(.red)
          Button("Retry") { Task { await load(1) } }
        }
        if let ticket {
          Section("Current milestone") {
            if let current = ticket.milestone {
              row(milestones.first { $0.id == current.id } ?? current)
              Button("Remove milestone", role: .destructive) { assign(nil, to: ticket) }
            } else { Text("None").foregroundStyle(.secondary) }
          }
        }
        ForEach([false, true], id: \.self) { closed in
          Section(closed ? "Closed" : "Open") {
            ForEach(milestones.filter { $0.closed == closed }) { milestone in
              if let ticket {
                Button { assign(milestone, to: ticket) } label: {
                  HStack {
                    row(milestone)
                    Spacer()
                    if ticket.milestone?.id == milestone.id { Image(systemName: "checkmark") }
                  }
                }
                .contextMenu { Button("Edit milestone", systemImage: "pencil") { editing = milestone } }
              } else {
                Button { editing = milestone } label: { row(milestone) }
              }
            }
          }
        }
        if let next { Button("Load more") { Task { await load(next) } } }
        if milestones.isEmpty && !busy && failure.isEmpty { Text("No milestones").foregroundStyle(.secondary) }
      }
      .disabled(busy)
      .navigationTitle("Milestones").navigationBarTitleDisplayMode(.inline).syncing(busy)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
        ToolbarItem(placement: .primaryAction) {
          Button("Create milestone", systemImage: "plus") { creating = true }.disabled(busy)
        }
      }
      .sheet(isPresented: $creating) { MilestoneEditor(project: project, item: nil, saved: saved) }
      .sheet(item: $editing) { MilestoneEditor(project: project, item: $0, saved: saved) }
      .task { await load(1) }
    }
  }

  private func row(_ value: Milestone) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(value.title).font(.headline).foregroundStyle(.primary)
      if let day = value.dueDay {
        Label(day, systemImage: "calendar").font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  private func assign(_ value: Milestone?, to ticket: Ticket) {
    guard !busy else { return }
    busy = true
    Task {
      defer { busy = false }
      do {
        try await desk.forge(project).setMilestone(value, on: ticket)
        changed()
        dismiss()
      } catch { failure = error.localizedDescription }
    }
  }

  private func saved(_ value: Milestone) {
    milestones.removeAll { $0.id == value.id }
    milestones.insert(value, at: 0)
    changed()
  }

  private func load(_ page: Int) async {
    busy = true
    defer { busy = false }
    do {
      let result = try await desk.forge(project).milestones(page: page)
      if page == 1 { milestones = [] }
      let existing = Set(milestones.map(\.id))
      milestones += result.items.filter { !existing.contains($0.id) }
      next = result.hasMore ? page + 1 : nil
      failure = ""
    } catch { if !Task.isCancelled { failure = error.localizedDescription } }
  }
}

private struct MilestoneEditor: View {
  let project: Project
  let item: Milestone?
  let saved: (Milestone) -> Void
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var title: String
  @State private var description: String
  @State private var due: Date
  @State private var dated: Bool
  @State private var closed: Bool
  @State private var saving = false
  @State private var failure = ""
  private static let day = Date.ISO8601FormatStyle().year().month().day()

  init(project: Project, item: Milestone?, saved: @escaping (Milestone) -> Void) {
    self.project = project
    self.item = item
    self.saved = saved
    _title = State(initialValue: item?.title ?? "")
    _description = State(initialValue: item?.description ?? "")
    _due = State(initialValue: item?.dueDay.flatMap { try? Self.day.parse($0) } ?? Date())
    _dated = State(initialValue: item?.dueDay != nil)
    _closed = State(initialValue: item?.closed ?? false)
  }

  var body: some View {
    NavigationStack {
      Form {
        TextField("Title", text: $title)
        MarkdownEditor(project: project, title: "Description", text: $description, minimum: 100)
        Toggle("Due date", isOn: $dated)
        if dated {
          DatePicker("Due", selection: $due, displayedComponents: .date)
            .environment(\.timeZone, TimeZone.gmt)
        }
        if item != nil { Toggle("Closed", isOn: $closed) }
        if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
      }
      .navigationTitle(item == nil ? "New milestone" : "Edit milestone")
      .navigationBarTitleDisplayMode(.inline).syncing(saving)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { Task { await save() } }
            .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      .disabled(saving).interactiveDismissDisabled(saving)
    }
  }

  private func save() async {
    guard !saving else { return }
    saving = true
    defer { saving = false }
    do {
      let result = try await desk.forge(project).saveMilestone(item, title: title, description: description,
        dueDay: dated ? due.formatted(Self.day) : nil, closed: closed)
      saved(result)
      dismiss()
    } catch { failure = error.localizedDescription }
  }
}
