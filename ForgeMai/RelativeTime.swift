import SwiftUI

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
