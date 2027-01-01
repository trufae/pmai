import MaiForge
import SwiftUI

func quoted(_ message: String, reply: String) -> String {
  message.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n") + "\n\n" + reply
}

struct ReplyPreview: View {
  let author: String
  let text: String
  let cancel: () -> Void

  var body: some View {
    HStack {
      Image(systemName: "arrowshape.turn.up.left").foregroundStyle(.tint)
      VStack(alignment: .leading) {
        Text(author).fontWeight(.semibold)
        Text(verbatim: text.visibleMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)).foregroundStyle(.secondary).lineLimit(1)
      }
      Spacer()
      Button("Cancel reply", systemImage: "xmark.circle.fill", action: cancel)
        .labelStyle(.iconOnly).frame(width: 44, height: 44)
    }.font(.caption).padding(.leading, 20).padding(.trailing, 10)
  }
}

struct ReactionMenu: View {
  let choose: (CommentReaction) -> Void

  var body: some View {
    Menu("React", systemImage: "face.smiling") {
      ForEach(CommentReaction.allCases, id: \.self) { reaction in
        Button(reaction.emoji) { choose(reaction) }
      }
    }
  }
}
