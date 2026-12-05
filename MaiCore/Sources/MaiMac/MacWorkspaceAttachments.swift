import MaiACP
import MaiCore
import MaiDocuments
import SwiftUI

struct MacWorkspaceAttachments: View {
  let conversation: MacConversation
  @State private var sent: [Attachment]?
  @State private var selection: Attachment?
  @State private var error: String?

  private struct Revision: Equatable {
    let sessionID: String?
    let busy: Bool
  }

  private struct Attachment: Identifiable, Sendable {
    enum Content: Sendable {
      case text(String), image(BinarySource), unavailable
    }

    let id: String
    let name: String
    let content: Content
    var icon: String { if case .image = content { "photo" } else { "doc" } }

    init(id: String, name: String, content: Content) {
      self.id = id
      self.name = name
      self.content = content
    }

    init?(id: String, part: ContentPart, name: String? = nil) {
      switch part {
      case .image(let image):
        self.init(id: id, name: name ?? image.name ?? "Image", content: .image(image.source))
      case .file(let file):
        self.init(id: id, name: file.name, content: file.text.map(Content.text) ?? .unavailable)
      case .resource(let resource):
        guard let name = resource.name else { return nil }
        self.init(id: id, name: name, content: resource.text.map(Content.text) ?? .unavailable)
      case .text(let text):
        let fields = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard let label = fields.first, let prefix = ["Attached file: ", "Attached folder on this Mac: ",
          "Attached file on this Mac: "].first(where: { label.hasPrefix($0) }) else { return nil }
        let value = String(label.dropFirst(prefix.count))
        guard !value.isEmpty else { return nil }
        self.init(id: id, name: name ?? value, content: .text(fields.count == 2 ? String(fields[1]) : value))
      default:
        return nil
      }
    }

    func preview() throws -> MacWorkspacePreview {
      switch content {
      case .text(let text): .text(text)
      case .image(.data(let data)): .image(data)
      case .image(.url(let url)) where url.isFileURL: .image(try DocumentAttachmentImporter.data(at: url))
      default: .unavailable
      }
    }
  }

  var body: some View {
    let draft = conversation.attachments.compactMap { attachment in
      Attachment(id: attachment.id.uuidString, part: attachment.content, name: attachment.name)
    }
    let revision = Revision(sessionID: conversation.sessionID, busy: conversation.busy)
    VStack(spacing: 0) {
      if let error { MacWorkspaceError(message: error) }
      if let sent, sent.isEmpty, draft.isEmpty, error == nil {
        ContentUnavailableView("No Attachments", systemImage: "paperclip",
          description: Text("Files and images shared in this chat appear here."))
      } else if sent == nil, draft.isEmpty, error == nil {
        ProgressView("Loading attachments…").frame(maxHeight: .infinity)
      } else {
        List {
          if !draft.isEmpty { Section("Draft") { rows(draft) } }
          if let sent, !sent.isEmpty { Section("Sent") { rows(sent) } }
        }
        .listStyle(.plain)
      }
    }
    .task(id: revision) {
      guard let sessionID = revision.sessionID else { sent = []; return }
      let home = conversation.home
      let cwd = conversation.cwd
      do {
        let saved = try await Self.load(home: home, cwd: cwd, sessionID: sessionID)
        try Task.checkCancellation()
        sent = saved
        error = nil
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
    .sheet(item: $selection) { item in
      MacWorkspacePreviewSheet(title: item.name) { try item.preview() }
    }
  }

  private func rows(_ entries: [Attachment]) -> some View {
    ForEach(entries) { item in
      Button { selection = item } label: {
        Label(item.name, systemImage: item.icon).lineLimit(1).truncationMode(.middle)
      }
      .buttonStyle(.plain)
      .contextMenu {
        Button("Copy Filename") { macCopyWorkspaceText(item.name) }
        if case .text(let text) = item.content {
          Button("Copy Contents") { macCopyWorkspaceText(text) }
        }
      }
    }
  }

  private nonisolated static func load(home: AgentHome, cwd: String, sessionID: String) async throws -> [Attachment] {
    guard let chat = try await AgentHomeACPWorkspace(home: home).load(sessionID: sessionID, cwd: cwd) else { return [] }
    return chat.transcript.reversed().filter { $0.role == .user }.flatMap { message in
      var imageName: String?
      return message.content.enumerated().compactMap { index, part -> Attachment? in
        let pendingName = imageName
        imageName = nil
        if case .text(let text) = part, text.hasPrefix("Attached image: "), !text.contains(where: \.isNewline) {
          imageName = String(text.dropFirst("Attached image: ".count))
          return nil
        }
        return Attachment(id: "\(message.id):\(index)", part: part, name: pendingName)
      }
    }
  }
}
