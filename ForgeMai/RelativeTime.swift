import SwiftUI
import MaiForge

struct TicketTime: View {
  let ticket: Ticket

  var body: some View {
    if let date = ticket.postedAt {
      let exact = date.formatted(date: .abbreviated, time: .shortened)
      let action = ticket.publishedAt != nil ? "Published" : ticket.board == .advisories ? "Created" : "Opened"
      Text(exact).font(.caption).foregroundStyle(.secondary)
        .accessibilityLabel("\(action) \(exact)")
    }
  }
}

// Keep the original order (including pins and active chats) and stable row IDs.
// The same local day can occur in more than one run.
private enum DayRow<Item: Identifiable>: Identifiable {
  enum ID: Hashable { case day(Date, Int), item(Item.ID) }
  case day(Date, Int)
  case item(Int, Item.ID)

  var id: ID {
    switch self {
    case .day(let day, let occurrence): .day(day, occurrence)
    case .item(_, let id): .item(id)
    }
  }

  static func split(_ items: [Item], calendar: Calendar, after: Date? = nil, date: (Item) -> Date?) -> [Self] {
    var rows = [Self]()
    rows.reserveCapacity(items.count)
    var occurrences = [Date: Int]()
    var interval = after.flatMap { calendar.dateInterval(of: .day, for: $0) }
    for (index, item) in items.enumerated() {
      if let stamp = date(item) {
        if interval.map({ stamp < $0.start || stamp >= $0.end }) ?? true {
          interval = calendar.dateInterval(of: .day, for: stamp)
          let day = interval?.start ?? stamp
          rows.append(.day(day, occurrences[day, default: 0]))
          occurrences[day, default: 0] += 1
        }
      } else {
        interval = nil
      }
      rows.append(.item(index, item.id))
    }
    return rows
  }
}

struct DayRows<Item: Identifiable, Content: View>: View {
  let items: [Item]
  var after: Date? = nil
  let date: (Item) -> Date?
  @ViewBuilder let content: (Item) -> Content
  @Environment(\.calendar) private var calendar

  var body: some View {
    ForEach(DayRow.split(items, calendar: calendar, after: after, date: date)) { row in
      switch row {
      case .item(let index, _): content(items[index])
      case .day(let day, _): DayDivider(day: day)
      }
    }
  }
}

struct DayDivider: View {
  let day: Date
  @Environment(\.calendar) private var calendar

  var body: some View {
    HStack(spacing: 12) {
      line
      if calendar.isDateInToday(day) { Text("Today") }
      else if calendar.isDateInYesterday(day) { Text("Yesterday") }
      else { Text(day.formatted(date: .abbreviated, time: .omitted)) }
      line
    }
    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
    .padding(.vertical, 4)
    .accessibilityAddTraits(.isHeader)
    .listRowSeparator(.hidden)
  }

  private var line: some View {
    Rectangle().fill(.quaternary).frame(height: 1).accessibilityHidden(true)
  }
}
