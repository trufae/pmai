import MaiACP
import SwiftUI

struct MacWorkspaceReviews: View {
  let location: MacWorkspaceLocation
  let conversation: MacConversation?
  @State private var onHost: [WorkspaceReviewDraft] = []
  @State private var inChat: [WorkspaceReviewDraft] = []
  @State private var selection: WorkspaceReviewDraft?
  @State private var refresh = 0
  @State private var loading = true
  @State private var error: String?
  @State private var draftURL = ""
  @State private var drafting = false
  @State private var filter = ReviewFilter.all

  private enum ReviewFilter: String, CaseIterable {
    case all = "All", issues = "Issues", requests = "PRs & MRs"

    func includes(_ draft: WorkspaceReviewDraft) -> Bool {
      switch self {
      case .all: true
      case .issues: draft.target.kind == .issue
      case .requests: draft.target.kind != .issue
      }
    }
  }

  private struct ChatRevision: Equatable {
    let id: UUID?
    let busy: Bool
    let count: Int?
  }

  var body: some View {
    let busy = conversation?.busy == true
    let revision = ChatRevision(id: conversation?.id, busy: busy, count: busy ? nil : conversation?.messages.count)
    let drafts = (inChat + onHost).filter(filter.includes).sorted { $0.date > $1.date }
    VStack(spacing: 0) {
      HStack {
        if conversation != nil {
          Button("Draft Review…", systemImage: "square.and.pencil") {
            draftURL = ""
            drafting = true
          }
        }
        Spacer()
        MacWorkspaceRefresh(title: "Refresh Review Drafts") { refresh += 1 }
      }
      .padding(12)
      Picker("Review Type", selection: $filter) {
        ForEach(ReviewFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }
      .labelsHidden().pickerStyle(.segmented).padding(.horizontal, 12).padding(.bottom, 8)
      if let error { MacWorkspaceError(message: error) }
      if drafts.isEmpty {
        if loading {
          ProgressView("Loading review drafts…").frame(maxHeight: .infinity)
        } else {
          ContentUnavailableView("No Review Drafts", systemImage: "text.badge.checkmark",
            description: Text("Draft a review for a pull request or issue to see it here."))
        }
      } else {
        List(drafts) { draft in
          Button { selection = draft } label: {
            VStack(alignment: .leading, spacing: 4) {
              Text(draft.target.title).lineLimit(1).truncationMode(.middle)
              Text(draft.text).font(.caption).foregroundStyle(.secondary).lineLimit(2)
              if draft.isPosted { Text("Posted").font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .contextMenu {
            Link("Open \(draft.target.kind.rawValue)", destination: draft.target.url)
            Button("Copy URL") { macCopyWorkspaceText(draft.target.url.absoluteString) }
            Button("Copy Review") { macCopyWorkspaceText(draft.text) }
          }
        }
        .listStyle(.plain)
      }
    }
    .task(id: refresh) {
      loading = true
      defer { if !Task.isCancelled { loading = false } }
      do {
        let drafts = try await location.use(worker: true) { try await WorkspaceReviewDraft.onHost($0) }
        try Task.checkCancellation()
        onHost = drafts
        error = nil
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
    .task(id: revision) {
      let messages = conversation?.messages ?? []
      let drafts = await Self.drafts(in: messages, responding: revision.busy)
      if !Task.isCancelled { inChat = drafts }
    }
    .alert("Draft Review", isPresented: $drafting) {
      TextField("Pull request or issue URL", text: $draftURL)
      Button("Cancel", role: .cancel) {}
      Button("Continue in Chat") {
        guard let target = WorkspaceReviewTarget(draftURL) else { return }
        conversation?.appendToDraft(
          "Draft a review of \(target.url.absoluteString). Return the review text in this chat as a draft for me to read.")
      }
      .disabled(WorkspaceReviewTarget(draftURL) == nil)
    } message: {
      Text("Enter a GitHub pull request or issue, or a GitLab merge request or issue.")
    }
    .sheet(item: $selection) { draft in
      MacWorkspaceSheet(title: draft.target.title) {
        ScrollView {
          MacMarkdown(text: draft.text, role: "assistant").padding(14)
        }
        .safeAreaInset(edge: .bottom) {
          Link("Open \(draft.target.kind.rawValue) #\(draft.target.number)", destination: draft.target.url)
            .padding(12)
        }
      }
    }
  }

  @concurrent private static func drafts(in messages: [ACPConversationMessage], responding: Bool) async -> [WorkspaceReviewDraft] {
    var inputs: [WorkspaceReviewDraft.Message] = []
    for message in messages {
      if Task.isCancelled { return [] }
      guard ["user", "assistant", "tool"].contains(message.role) else { continue }
      let tools: [WorkspaceReviewDraft.Message.Tool]
      if let name = message.toolName, let arguments = message.toolInput?.objectValue,
        message.status == "completed" {
        tools = [.init(name: name, arguments: arguments,
          result: message.text.trimmingCharacters(in: .whitespacesAndNewlines))]
      } else {
        tools = []
      }
      inputs.append(.init(id: message.id, role: message.role, text: message.text,
        presentationText: message.text, createdAt: message.createdAt ?? .distantPast, tools: tools))
    }
    return WorkspaceReviewDraft.collect(from: inputs, isResponding: responding)
  }
}
