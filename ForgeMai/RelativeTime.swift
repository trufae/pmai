import SwiftUI
import MaiForge

struct TicketTime: View {
  let ticket: Ticket
  var detail = false

  var body: some View {
    if let date = ticket.postedAt {
      TimelineView(.everyMinute) { context in
        let calendar = Calendar.autoupdatingCurrent
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
          to: calendar.startOfDay(for: context.date)).day ?? 0
        let time = date.formatted(date: .omitted, time: .shortened)
        let exact = date.formatted(date: .abbreviated, time: .shortened)
        let action = ticket.publishedAt != nil ? "Published" : ticket.board == .advisories ? "Created" : "Opened"
        Group {
          switch days {
          case 0: Text("Today at \(time)")
          case 1: Text("Yesterday at \(time)")
          case 2...6: Text("\(days) days ago")
          default: Text(date.formatted(date: .abbreviated, time: .omitted))
          }
        }
        .accessibilityLabel("\(action) \(exact)")
        .help("\(action) \(exact)")
        if detail && days > 1 {
          Text(days < 7 ? exact : time)
        }
      }
      .font(.caption).foregroundStyle(.secondary)
    }
  }
}

struct RelativeTime: View {
  let date: Date

  var body: some View {
    TimelineView(.periodic(from: date, by: 60)) { context in
      if abs(context.date.timeIntervalSince(date)) < 60 {
        Text("Just now")
      } else {
        Text(date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
      }
    }
  }
}
