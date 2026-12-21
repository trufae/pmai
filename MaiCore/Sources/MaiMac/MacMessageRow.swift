import AppKit
import MaiACP
import MaiCore
import MaiUI
import SwiftUI

struct MacMessageRun: Identifiable, Equatable, Sendable {
  var id: UUID { messages[0].id }
  var messages: [ACPConversationMessage]
  let isActivity: Bool

  static func grouped(_ messages: [ACPConversationMessage]) -> [Self] {
    var runs: [Self] = []
    for message in messages {
      if Task.isCancelled { break }
      let activity = message.role == "tool" || message.role == "thought"
      if activity, runs.last?.isActivity == true {
        runs[runs.count - 1].messages.append(message)
      } else {
        runs.append(Self(messages: [message], isActivity: activity))
      }
    }
    return runs
  }
}

struct MacActivityRow: View, @MainActor Equatable {
  let run: MacMessageRun
  let conversation: MacConversation
  var searchQuery = ""
  var selectedSearchID: UUID?
  @State private var expanded = false
  private var typography = MacChatTypography()
  private var appearance = MacAppearance()

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.run == rhs.run && lhs.conversation === rhs.conversation
      && lhs.searchQuery == rhs.searchQuery && lhs.selectedSearchID == rhs.selectedSearchID
  }

  private var revealsSearch: Bool { run.messages.contains { $0.id == selectedSearchID } }

  var body: some View {
    DisclosureGroup(isExpanded: $expanded) {
      // Do not instantiate or parse hidden tool output.
      if expanded {
        ScrollViewReader { proxy in
          ActivityScrollView {
            ForEach(run.messages) { message in
              MacMessageRow(message: message, conversation: conversation,
                searchQuery: searchQuery, isSearchSelected: message.id == selectedSearchID).equatable()
            }
          }
          .onChange(of: selectedSearchID, initial: true) { _, id in
            if let id { proxy.scrollTo(id, anchor: .top) }
          }
        }
        .activityScrollFrame(accentColor: appearance.accentColor)
        .padding(.top, 8)
      }
    } label: {
      HStack(spacing: 6) {
        Image(systemName: "wrench.and.screwdriver")
        Text("Activity · \(run.messages.count) updates")
        let failed = run.messages.filter { $0.status == "failed" }.count
        if failed > 0 { Text("· \(failed) failed").foregroundStyle(.red) }
        if conversation.busy, run.messages.contains(where: { $0.status == "in_progress" || $0.status == "pending" }) {
          Text("· Running")
        }
      }
      .font(typography.font(.callout)).foregroundStyle(.secondary).lineLimit(1)
    }
    .disclosureGroupStyle(ActivityDisclosureStyle())
    .onChange(of: selectedSearchID, initial: true) { _, _ in
      if revealsSearch { expanded = true }
    }
  }
}

struct MacMessageRow: View, @MainActor Equatable {
  let message: ACPConversationMessage
  let conversation: MacConversation
  var searchQuery = ""
  var isSearchSelected = false
  var isStreaming = false
  @State private var expanded = false
  private var typography = MacChatTypography()
  private var appearance = MacAppearance()

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.message == rhs.message && lhs.conversation === rhs.conversation
      && lhs.searchQuery == rhs.searchQuery && lhs.isSearchSelected == rhs.isSearchSelected
      && lhs.isStreaming == rhs.isStreaming
  }

  var body: some View {
    MessageBubbleLayout(fitsContent: message.role == "user") {
      VStack(alignment: .leading, spacing: 9) {
        if message.role == "tool" || message.role == "thought" {
          DisclosureGroup(isExpanded: $expanded) {
            if expanded { MacMessageDetails(message: message, searchQuery: searchQuery) }
          } label: {
            HStack {
              Text(MacSearchHighlight.text(
                message.toolName ?? (message.role == "thought" ? "Reasoning" : "Tool details"), query: searchQuery))
                .lineLimit(1)
              Spacer()
              if let status = message.status {
                Text(status.capitalized).font(typography.font(.caption1))
                  .foregroundStyle(status == "failed" ? Color.red : .secondary)
              }
            }
          }
          .disclosureGroupStyle(ActivityDisclosureStyle())
          .onChange(of: isSearchSelected, initial: true) { _, selected in
            if selected { expanded = true }
          }
        } else {
          Label(message.role == "user" ? "You" : message.role == "assistant" ? "pmai" : message.role.capitalized,
            systemImage: message.role == "user" ? "person.crop.circle" : "sparkle")
            .font(typography.font(.callout).weight(.semibold)).foregroundStyle(.secondary)
            .messageScrollBounce()
          MacMarkdown(text: message.text, searchQuery: searchQuery, role: message.role,
            messageID: message.id, cache: conversation.incognito ? nil : conversation.renderedMessages).equatable()
            .environment(\.isStreamingResponse,
              message.role == "assistant" && isStreaming && searchQuery.isEmpty)
        }
      }
    }
    .font(typography.font())
    .padding(message.role == "user" ? 16 : 0)
    .background {
      if message.role == "user" {
        RoundedRectangle(cornerRadius: 14).fill(appearance.accentColor.opacity(0.12))
      }
    }
    .padding(.leading, message.role == "user" ? 36 : 0)
    .frame(maxWidth: .infinity, alignment: message.role == "user" ? .trailing : .leading)
    .modifier(MacMessageActions(message: message, conversation: conversation))
    .id("message-\(message.id)")
  }
}

private struct MacMessageActions: ViewModifier {
  let message: ACPConversationMessage
  let conversation: MacConversation
  @State private var confirmingDelete = false
  @State private var editing = false
  @State private var draft = ""

  func body(content: Content) -> some View {
    if message.role == "assistant" {
      VStack(alignment: .leading, spacing: 4) {
        content
        HStack(spacing: 8) {
          Spacer(minLength: 0)
          if let metrics = message.replyMetrics {
            Text(summary(metrics)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
          }
          Menu { replyActions } label: {
            Image(systemName: "ellipsis.circle").frame(width: 24, height: 24)
          }
          .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          .accessibilityLabel("Reply actions")
          .help("Reply actions")
        }
      }
      .contentShape(Rectangle())
      .contextMenu { replyActions }
      .confirmationDialog("Delete this reply?", isPresented: $confirmingDelete, titleVisibility: .visible) {
        Button("Delete", role: .destructive) { conversation.apply(.delete, to: message) }
      }
      .sheet(isPresented: $editing) {
        VStack(alignment: .leading, spacing: 12) {
          Text("Edit reply").font(.headline)
          TextEditor(text: $draft).font(.body)
            .frame(minWidth: 420, minHeight: 200)
          HStack {
            Spacer()
            Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
            Button("Save") {
              conversation.apply(.edit(draft), to: message)
              editing = false
            }
            .keyboardShortcut(.defaultAction)
            .disabled(draft == message.text || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              || conversation.busy || !conversation.connected)
          }
        }
        .padding(20)
      }
    } else {
      content.contextMenu {
        copyButton
        if message.role == "user", conversation.canRewind, message.remoteID != nil {
          Button("Edit from Here…") { conversation.rewind(message) }.disabled(conversation.busy)
        }
      }
    }
  }

  private func summary(_ metrics: ReplyMetrics) -> String {
    let elapsed = metrics.elapsedSeconds
    let duration = elapsed >= 60 && elapsed < Double(Int.max)
      ? ModelUsageFormat.duration(elapsed) : ModelUsageFormat.seconds(elapsed)
    guard let speed = metrics.tokensPerSecond else { return duration }
    return ModelUsageFormat.speed(speed, estimated: metrics.tokensEstimated) + " · " + duration
  }

  private var copyButton: some View {
    Button("Copy", systemImage: "doc.on.doc") { macCopyWorkspaceText(message.text) }
  }

  @ViewBuilder private var replyActions: some View {
    copyButton
    if message.remoteID != nil, !message.hasToolCalls {
      Divider()
      hostActions
    }
  }

  private var hostActions: some View {
    Group {
      Group {
        Button("Thumbs up", systemImage: message.rating == .good ? "hand.thumbsup.fill" : "hand.thumbsup") {
          conversation.apply(.rate(message.rating == .good ? nil : .good), to: message)
        }
        Button("Thumbs down", systemImage: message.rating == .bad ? "hand.thumbsdown.fill" : "hand.thumbsdown") {
          conversation.apply(.rate(message.rating == .bad ? nil : .bad), to: message)
        }
      }
      .disabled(!conversation.canRateMessages)
      if conversation.connected, !conversation.canRateMessages {
        Text("This host doesn’t support ratings")
      }
      if conversation.canPinMessages {
        Button(message.isPinned ? "Unpin reply" : "Pin reply", systemImage: message.isPinned ? "pin.slash" : "pin") {
          conversation.apply(.pin(!message.isPinned), to: message)
        }
      }
      if conversation.canEditMessages {
        Button("Edit reply…", systemImage: "pencil") {
          draft = message.text
          editing = true
        }
        Divider()
        Button("Delete reply…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
      }
    }
    .disabled(conversation.busy || !conversation.connected)
  }
}

private struct MacMessageDetails: View {
  let message: ACPConversationMessage
  let searchQuery: String
  @State private var inputText: String?
  private var typography = MacChatTypography()

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let inputText {
        Text(MacSearchHighlight.text(inputText, query: searchQuery))
          .font(typography.font(.caption1, design: .monospaced)).textSelection(.enabled)
      }
      MacMarkdown(text: message.text, searchQuery: searchQuery, role: message.role).equatable()
    }
    .task(id: message.toolInput) {
      let input = message.toolInput
      let text = await Task.detached(priority: .userInitiated) {
        input.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
      }.value
      if !Task.isCancelled { inputText = text }
    }
  }
}
