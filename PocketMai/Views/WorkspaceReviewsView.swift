import SwiftUI
import UIKit

struct WorkspaceReviewsView: View {
  let conversation: Conversation
  let isResponding: Bool
  let remoteLocation: FileBrowserLocation?
  let isOffline: Bool
  let earlierMessages: (() async throws -> [ChatMessage])?
  let appearance: AppearanceSettings
  let onReview: (String) -> Void
  @State private var selectedDraft: WorkspaceReviewDraft?
  @State private var showingNewReview = false
  @State private var targetURL = ""
  @State private var history: [ChatMessage] = []
  @State private var hostDrafts: [WorkspaceReviewDraft] = []
  @State private var loadError: String?
  @State private var refreshID = 0

  private struct Refresh: Equatable {
    let count: Int
    let location: String?
    let offline: Bool
  }

  private var drafts: [WorkspaceReviewDraft] {
    let start = conversation.historyWindow?.range.lowerBound ?? 0
    let messages = Array(history.prefix(start)) + conversation.messages
    let chatDrafts = WorkspaceReviewDraft.collect(from: messages, isResponding: isResponding)
    return (chatDrafts + hostDrafts).sorted { $0.date > $1.date }
  }

  private var target: WorkspaceReviewTarget? { WorkspaceReviewTarget(targetURL) }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        if remoteLocation != nil {
          Button("Refresh Unstaged", systemImage: "arrow.clockwise") { refreshID += 1 }
            .labelStyle(.iconOnly)
            .disabled(isOffline)
        }
        Spacer()
        Button("Draft Review…", systemImage: "square.and.pencil") {
          targetURL = ""
          showingNewReview = true
        }
      }
      .padding(.horizontal, 16).padding(.vertical, 8)
      if let loadError {
        Text(loadError).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
      }
      if drafts.isEmpty {
        ContentUnavailableView("No Review Drafts", systemImage: "text.badge.checkmark",
          description: Text("Draft a review for a pull request or issue to see it here."))
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List(drafts) { draft in
          Button {
            selectedDraft = draft
          } label: {
            VStack(alignment: .leading, spacing: 5) {
              Text(draft.target.title).font(.subheadline.weight(.semibold))
              Text(draft.text).font(.callout).lineLimit(2).foregroundStyle(.secondary)
              if draft.isPosted { Text("Posted").font(.caption).foregroundStyle(.secondary) }
            }
            .foregroundStyle(.primary)
          }
          .contextMenu {
            Link(destination: draft.target.url) { Label("Open \(draft.target.kind.rawValue)", systemImage: "arrow.up.right") }
            Button("Copy Review", systemImage: "doc.on.doc") { UIPasteboard.general.string = draft.text }
          }
        }
        .listStyle(.plain)
      }
    }
    .task(id: conversation.historyWindow?.range.lowerBound) {
      guard conversation.historyWindow != nil, let earlierMessages else { return }
      do {
        let messages = try await earlierMessages()
        try Task.checkCancellation()
        history = messages
      } catch is CancellationError {
      } catch {
        loadError = error.localizedDescription
      }
    }
    .task(id: Refresh(count: refreshID, location: remoteLocation?.id, offline: isOffline)) {
      guard let remoteLocation, !isOffline else { return }
      await loadHostDrafts(remoteLocation)
    }
    .alert("Draft Review", isPresented: $showingNewReview) {
      TextField("Pull request or issue URL", text: $targetURL)
        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
      Button("Cancel", role: .cancel) {}
      Button("Continue in Chat") {
        guard let target else { return }
        onReview("Draft a review of \(target.url.absoluteString). Return the review text in this chat as a draft for me to read.")
      }
      .disabled(target == nil)
    } message: {
      Text("Enter a GitHub pull request or issue, or a GitLab merge request or issue.")
    }
    .sheet(item: $selectedDraft) { draft in
      MessageTextSelectionSheet(
        title: draft.target.title, text: draft.text, appearance: appearance,
        initialFontSize: appearance.fontSize, initialLineSpacing: appearance.lineSpacing,
        initiallyShowingPreview: true
      )
      .safeAreaInset(edge: .bottom) {
        Link(destination: draft.target.url) {
          Label("Open \(draft.target.kind.rawValue) #\(draft.target.number)", systemImage: "arrow.up.right")
        }
        .frame(maxWidth: .infinity).padding().background(.bar)
      }
    }
  }

  private func loadHostDrafts(_ location: FileBrowserLocation) async {
    loadError = nil
    do {
      let connection = try await location.connection()
      do {
        let drafts = try await WorkspaceReviewDraft.onHost(connection)
        try Task.checkCancellation()
        hostDrafts = drafts
      } catch {
        if !Task.isCancelled { loadError = error.localizedDescription }
      }
      await connection.close()
    } catch {
      if !Task.isCancelled { loadError = error.localizedDescription }
    }
  }
}
