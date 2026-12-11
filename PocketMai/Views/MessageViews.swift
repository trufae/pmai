import MaiCore
import MaiUI
import Photos
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct FullChatScreenshotRenderingKey: EnvironmentKey {
  static let defaultValue = false
}

private struct MarkdownRenderImagesKey: EnvironmentKey {
  static let defaultValue = true
}

extension EnvironmentValues {
  var isFullChatScreenshotRendering: Bool {
    get { self[FullChatScreenshotRenderingKey.self] }
    set { self[FullChatScreenshotRenderingKey.self] = newValue }
  }

  var markdownRenderImages: Bool {
    get { self[MarkdownRenderImagesKey.self] }
    set { self[MarkdownRenderImagesKey.self] = newValue }
  }
}

/// Identity for the reply sheet: presenting it carries the quoted text that
/// pre-fills the editor, so the draft is rebuilt from the message each time.
private struct MessageReplyDraft: Identifiable {
  let id = UUID()
  let text: String
}

private struct MessageTextDraft: Identifiable {
  let id = UUID()
  let text: String
  let confirmation: String?
  let onSave: ((String) async throws -> Void)?
}

private extension Error {
  var imageSaveMessage: String {
    (self as? LocalizedError)?.errorDescription ?? localizedDescription
  }
}

// The trailing prose bubble is the reading limit; a trailing tool/reasoning
// section leaves the response free to follow progress at the bottom.
struct ResponseScrollTarget: Hashable {
  let messageID: UUID
  let partID: Int
}

struct ResponseScrollTargetsKey: PreferenceKey {
  static let defaultValue: [UUID: ResponseScrollTarget] = [:]

  static func reduce(
    value: inout [UUID: ResponseScrollTarget],
    nextValue: () -> [UUID: ResponseScrollTarget]
  ) {
    value.merge(nextValue(), uniquingKeysWith: { _, new in new })
  }
}

struct MessageBubbleActions {
  var allowsConversationMutation = true
  var canReply = true
  var canRetry = true
  var canResubmit = true
  var onDelete: (() -> Void)? = nil
  var onToggleBookmark: (() -> Void)? = nil
  var onTogglePin: (() -> Void)? = nil
  var onBeginSelection: (() -> Void)? = nil
  var onEdit: ((String) -> Void)? = nil
  var onEditRemote: ((String) async throws -> Void)? = nil
  var editConfirmation: String? = nil
  var onEditAttachment: ((UUID, String) -> Void)? = nil
  var onTrimFromHere: (() -> Void)? = nil
  var onRestartFresh: (() -> Void)? = nil
  var onStartNewChat: (() -> Void)? = nil
  var onResubmit: (() -> Void)? = nil
  var onRetryUnsent: (() -> Void)? = nil
  var deletesThroughEnd = false
  var onSpeakFromHere: ((String?) -> Void)? = nil
  var onReply: ((String) -> Void)? = nil
}

struct MessageBubble: View {
  @EnvironmentObject private var streamingTextStore: StreamingTextStore

  let message: ChatMessage
  /// Nil starts at the latest batch; zero renders the complete message.
  var renderedPartStartIndex: Int? = 0
  let toolSettings: NativeToolSettings
  let openAIEndpoints: [OpenAIEndpoint]
  var skipTechnicalContentInTTS: Bool = true
  let appearance: AppearanceSettings
  var renderMarkdown: Bool = true
  var renderImages: Bool = true
  var searchHighlight: MessageSearchMatch? = nil
  var actions = MessageBubbleActions()
  var isBookmarked: Bool = false
  var conversationCreatedAt: Date? = nil
  var showUserTimestamp: Bool = false
  var showThinking: Bool = false
  var compactMetadata: Bool = false
  var isWaitingForResponse: Bool = false
  var showsResponsePlaceholder: Bool = true

  var body: some View {
    StreamingMessageBubble(
      message: message,
      renderedPartStartIndex: renderedPartStartIndex,
      streamingText: streamingTextStore.textObject(for: message.id),
      toolSettings: toolSettings,
      openAIEndpoints: openAIEndpoints,
      skipTechnicalContentInTTS: skipTechnicalContentInTTS,
      appearance: appearance,
      renderMarkdown: renderMarkdown,
      renderImages: renderImages,
      searchHighlight: searchHighlight,
      actions: actions,
      isBookmarked: isBookmarked,
      conversationCreatedAt: conversationCreatedAt,
      showUserTimestamp: showUserTimestamp,
      showThinking: showThinking,
      compactMetadata: compactMetadata,
      isWaitingForResponse: isWaitingForResponse,
      showsResponsePlaceholder: showsResponsePlaceholder
    )
  }
}

private struct StreamingMessageBubble: View {
  let message: ChatMessage
  var renderedPartStartIndex: Int? = 0
  @ObservedObject var streamingText: StreamingText
  let toolSettings: NativeToolSettings
  let openAIEndpoints: [OpenAIEndpoint]
  var skipTechnicalContentInTTS: Bool = true
  let appearance: AppearanceSettings
  var renderMarkdown: Bool = true
  var renderImages: Bool = true
  var searchHighlight: MessageSearchMatch? = nil
  var actions = MessageBubbleActions()
  var isBookmarked: Bool = false
  var conversationCreatedAt: Date? = nil
  var showUserTimestamp: Bool = false
  var showThinking: Bool = false
  var compactMetadata: Bool = false
  var isWaitingForResponse: Bool = false
  var showsResponsePlaceholder: Bool = true

  var body: some View {
    MessageBubbleContent(
      message: message,
      renderedPartStartIndex: renderedPartStartIndex,
      messageRenderKey: ChatMessageRenderKey(message),
      streamingOverride: streamingText.text,
      toolSettings: toolSettings,
      openAIEndpoints: openAIEndpoints,
      skipTechnicalContentInTTS: skipTechnicalContentInTTS,
      appearance: appearance,
      renderMarkdown: renderMarkdown,
      renderImages: renderImages,
      searchHighlight: searchHighlight,
      actions: actions,
      isBookmarked: isBookmarked,
      conversationCreatedAt: conversationCreatedAt,
      showUserTimestamp: showUserTimestamp,
      showThinking: showThinking,
      compactMetadata: compactMetadata,
      isWaitingForResponse: isWaitingForResponse,
      showsResponsePlaceholder: showsResponsePlaceholder
    )
    .equatable()
  }
}

private struct MessageBubbleContent: View, @MainActor Equatable {
  @AppStorage("thinkingDisplay") private var thinkingDisplay: ThinkingDisplay = .five
  @Environment(\.isFullChatScreenshotRendering) private var isFullChatScreenshotRendering
  let message: ChatMessage
  var renderedPartStartIndex: Int? = 0
  let messageRenderKey: ChatMessageRenderKey
  var streamingOverride: String? = nil
  let toolSettings: NativeToolSettings
  let openAIEndpoints: [OpenAIEndpoint]
  var skipTechnicalContentInTTS: Bool = true
  let appearance: AppearanceSettings
  var renderMarkdown: Bool = true
  var renderImages: Bool = true
  var searchHighlight: MessageSearchMatch? = nil
  var actions = MessageBubbleActions()
  var isBookmarked: Bool = false
  var conversationCreatedAt: Date? = nil
  var showUserTimestamp: Bool = false
  var showThinking: Bool = false
  var compactMetadata: Bool = false
  var isWaitingForResponse: Bool = false
  var showsResponsePlaceholder: Bool = true
  @State private var textDraft: MessageTextDraft?
  @State private var textSelection = InlineMessageSelection()
  @State private var selectedTextAttachment: ChatAttachment?
  @State private var selectedImageAttachment: ChatAttachment?
  @State private var imageSaveNotice: ToastNotice?
  @State private var replyDraft: MessageReplyDraft?
  @State private var userPreviewSteps: [Int: Int] = [:]

  private var isUser: Bool { message.role == .user }
  private var displayText: String { streamingOverride ?? message.presentationText }
  private var isStreaming: Bool { streamingOverride != nil }
  private var isLiveAssistantResponse: Bool {
    message.role == .assistant && (isWaitingForResponse || isStreaming)
  }

  /// Identity for SwiftUI's EquatableView: skip body re-evaluation when neither
  /// the canonical message nor the streaming override has changed. Closure
  /// equality is irrelevant because actions are invoked only from fresh menus.
  static func == (lhs: MessageBubbleContent, rhs: MessageBubbleContent) -> Bool {
    lhs.messageRenderKey == rhs.messageRenderKey
      && lhs.renderedPartStartIndex == rhs.renderedPartStartIndex
      && lhs.streamingOverride == rhs.streamingOverride
      && lhs.toolSettings == rhs.toolSettings
      && lhs.openAIEndpoints == rhs.openAIEndpoints
      && lhs.skipTechnicalContentInTTS == rhs.skipTechnicalContentInTTS
      && lhs.appearance == rhs.appearance
      && lhs.renderMarkdown == rhs.renderMarkdown
      && lhs.renderImages == rhs.renderImages
      && lhs.searchHighlight == rhs.searchHighlight
      && lhs.actions.allowsConversationMutation == rhs.actions.allowsConversationMutation
      && lhs.actions.canReply == rhs.actions.canReply
      && lhs.actions.canRetry == rhs.actions.canRetry
      && lhs.actions.canResubmit == rhs.actions.canResubmit
      && (lhs.actions.onEditRemote == nil) == (rhs.actions.onEditRemote == nil)
      && lhs.actions.editConfirmation == rhs.actions.editConfirmation
      && (lhs.actions.onToggleBookmark == nil) == (rhs.actions.onToggleBookmark == nil)
      && (lhs.actions.onTrimFromHere == nil) == (rhs.actions.onTrimFromHere == nil)
      && (lhs.actions.onRestartFresh == nil) == (rhs.actions.onRestartFresh == nil)
      && (lhs.actions.onStartNewChat == nil) == (rhs.actions.onStartNewChat == nil)
      && (lhs.actions.onResubmit == nil) == (rhs.actions.onResubmit == nil)
      && (lhs.actions.onRetryUnsent == nil) == (rhs.actions.onRetryUnsent == nil)
      && lhs.actions.deletesThroughEnd == rhs.actions.deletesThroughEnd
      && (lhs.actions.onTogglePin == nil) == (rhs.actions.onTogglePin == nil)
      && (lhs.actions.onSpeakFromHere == nil) == (rhs.actions.onSpeakFromHere == nil)
      && lhs.isBookmarked == rhs.isBookmarked
      && lhs.conversationCreatedAt == rhs.conversationCreatedAt
      && lhs.showUserTimestamp == rhs.showUserTimestamp
      && lhs.showThinking == rhs.showThinking
      && lhs.compactMetadata == rhs.compactMetadata
      && lhs.isWaitingForResponse == rhs.isWaitingForResponse
      && lhs.showsResponsePlaceholder == rhs.showsResponsePlaceholder
  }

  var body: some View {
    let prepared = MessageRenderCache.preparedContent(
      messageID: message.id,
      text: displayText
    )
    let canRenderMarkdown = renderMarkdown && (!isStreaming || appearance.liveMarkdown)
    let tailStart = max(0, prepared.parts.count - ConversationMessageRenderWindow.batchSize)
    let partStart =
      isFullChatScreenshotRendering || isLiveAssistantResponse
      ? 0
      : min(renderedPartStartIndex ?? tailStart, tailStart)

    VStack(alignment: isUser ? .trailing : .leading, spacing: 6) {
      if message.isPinned {
        Text("📌 Pinned")
          .font(.caption)
          .foregroundStyle(.secondary)
          .messageScrollBounce()
      }
      ForEach(prepared.groupedRanges(from: partStart), id: \.lowerBound) { range in
        let index = range.lowerBound
        let part = prepared.parts[index]
        switch part {
        case .visible(_, let visibleText):
          bubble(
            visibleText: visibleText,
            canRenderMarkdown: canRenderMarkdown,
            partID: part.id,
            visiblePartIndex: prepared.visiblePartIndex(at: index),
            includeMessageExtras: index == prepared.firstVisiblePartIndex,
            isStreamingTail: index == prepared.parts.count - 1
          )
          .messageSelectionOrder(index)
          .id(ResponseScrollTarget(messageID: message.id, partID: part.id))
        default:
          MessageActivityGroup(
            summary: MessageActivitySummary(
              parts: prepared.parts[range], stats: message.stats),
            isLive: isLiveAssistantResponse && range.upperBound == prepared.parts.count,
            showsActivityPreview: compactMetadata,
            forceExpanded: isFullChatScreenshotRendering
          ) {
            ForEach(Array(prepared.parts[range])) { part in
              activityPart(part, in: prepared, canRenderMarkdown: canRenderMarkdown)
            }
          }
          .environment(\.inlineMessageSelection, nil)
          .messageScrollBounce()
        }
      }
      if prepared.parts.isEmpty && !prepared.hideBubble {
        bubble(
          visibleText: prepared.visibleText,
          canRenderMarkdown: canRenderMarkdown,
          partID: 0,
          visiblePartIndex: 0,
          includeMessageExtras: true
        )
        .messageSelectionOrder(0)
      }
      if message.role == .assistant,
        let summary = message.voiceoverText,
        !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        VoiceoverMessageRow(
          message: message, summary: summary,
          voice: toolSettings.voices.assistant, openAIEndpoints: openAIEndpoints)
          .messageScrollBounce()
      }
    }
    .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    .environment(\.inlineMessageSelection, isFullChatScreenshotRendering ? nil : textSelection)
    .overlay {
      if !isFullChatScreenshotRendering {
        MessageSelectionOverlay(selection: textSelection)
      }
    }
    .messageActionsMenu(enabled: { !textSelection.hasSelection }) { context in
      messageContextMenu(visibleText: prepared.visibleText) {
        if textSelection.beginFromMenu(at: context.windowLocation) {
          context.afterDismissal { textSelection.showCopyMenu() }
        }
      }
    }
    .sheet(item: $textDraft) { draft in
      MessageTextSelectionSheet(
        title: draft.onSave == nil ? message.role.displayName : "",
        text: draft.text,
        appearance: appearance,
        initialFontSize: appearance.fontSize,
        initialLineSpacing: appearance.lineSpacing,
        fontFamily: appearance.fontFamily(for: message.role),
        isEditable: draft.onSave != nil,
        saveTitle: draft.confirmation == nil ? "Save" : "Retry",
        saveConfirmation: draft.confirmation,
        onSave: draft.onSave)
    }
    .sheet(item: $replyDraft) { draft in
      MessageTextSelectionSheet(
        title: "Reply",
        text: draft.text,
        appearance: appearance,
        initialFontSize: appearance.fontSize,
        initialLineSpacing: appearance.lineSpacing,
        fontFamily: appearance.fontFamily(for: message.role),
        isEditable: true,
        saveTitle: "Send",
        saveConfirmation: "Send this reply?",
        onSave: { text in actions.onReply?(text) })
    }
    .preference(
      key: ResponseScrollTargetsKey.self,
      value: responseScrollTarget(in: prepared).map { [message.id: $0] } ?? [:])
    .frame(maxWidth: 720, alignment: isUser ? .trailing : .leading)
    .padding(.leading, isUser ? 36 : 0)
    .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
  }

  @ViewBuilder
  private func activityPart(
    _ part: MessageRenderPart, in prepared: PreparedMessageContent, canRenderMarkdown: Bool
  ) -> some View {
    switch part {
    case .visible:
      EmptyView()
    case .tool(let partID, let entry, let section):
      ToolCallRow(
        entry: entry,
        activity: section.toolActivity,
        onEdit: toolEditAction(for: entry, partID: partID, in: prepared),
        onDelete: toolDeleteAction(for: entry, section: section, partID: partID, in: prepared))
    case .reasoning(_, let section):
      InlineReasoningText(
        content: section.content,
        initiallyExpanded: showThinking && thinkingDisplay == .full && !isStreaming,
        isStreaming: isStreaming && part.id == prepared.parts.last?.id,
        style: MetaSectionTextStyle(
          monospaced: false, dimmed: true, italic: true,
          markdownAppearance: canRenderMarkdown ? appearance : nil,
          renderImages: renderImages),
        onDelete: hiddenSectionDeleteAction(for: section, partID: part.id, in: prepared))
    case .transcript(_, let section):
      FoldableMetaSection(
        title: "Prompt Transcript",
        systemImage: "text.bubble",
        content: section.content,
        monospaced: true,
        initiallyExpanded: false
      )
    }
  }

  private func responseScrollTarget(in prepared: PreparedMessageContent) -> ResponseScrollTarget? {
    guard message.role == .assistant,
      case .visible(let partID, let text) = prepared.parts.last,
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    return ResponseScrollTarget(messageID: message.id, partID: partID)
  }

  @ViewBuilder
  private func bubble(
    visibleText: String,
    canRenderMarkdown: Bool,
    partID: Int,
    visiblePartIndex: Int,
    includeMessageExtras: Bool = true,
    isStreamingTail: Bool = true
  )
    -> some View
  {
    let messageFont = appearance.swiftUIFont(for: message.role)
    let messageFontFamily = appearance.fontFamily(for: message.role)
    let hasIncludedExtras = includeMessageExtras && hasDisplayedAttachmentContent
    let allowsProgressiveReveal =
      isUser && !isFullChatScreenshotRendering
      && searchHighlight?.visiblePartIndex != visiblePartIndex
    let previewSteps = userPreviewSteps[partID, default: 1]
    let userPreview =
      allowsProgressiveReveal
      ? Self.userMessagePreview(visibleText, steps: previewSteps) : nil
    // Parse and lay out only the revealed prefix of a partial message.
    let bubbleText = userPreview ?? visibleText
    let usesMarkdown = usesMarkdown(for: bubbleText, canRenderMarkdown: canRenderMarkdown)
    let markdownBlocks = markdownBlocks(
      for: bubbleText, usesMarkdown: usesMarkdown, partID: partID)
    let bubbleContent = VStack(alignment: .leading, spacing: 8) {
      if includeMessageExtras && showsSenderHeader {
        HStack(spacing: 6) {
          Image(systemName: iconName)
            .foregroundStyle(iconColor)
          Text(message.role.displayName)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
        }
        .messageScrollBounce()
      }
      if includeMessageExtras {
        ForEach(textAttachments) { attachment in
          MessageAttachmentRow(attachment: attachment) {
            if attachment.kind == .textFile {
              selectedTextAttachment = attachment
            }
          }
          .messageScrollBounce()
        }
      }
      if visibleText.isEmpty {
        if showsResponsePlaceholder && isLiveAssistantResponse {
          AssistantTypingIndicator(fontSize: appearance.fontSize)
            .messageScrollBounce()
        } else if showsResponsePlaceholder && !hasIncludedExtras {
          Text("...")
            .font(messageFont)
            .foregroundStyle(.secondary)
            .messageScrollBounce()
        }
      } else if let searchHighlight,
        searchHighlight.visiblePartIndex == visiblePartIndex
      {
        MessageBodyText(
          value: searchHighlight.attributedText(
            in: MessageContentFilter.markdownPlainText(from: visibleText)),
          font: messageFont, uiFont: appearance.uiFont(for: message.role),
          lineSpacing: appearance.lineSpacing, color: plainBodyForegroundStyle,
          uiColor: message.role == .assistant ? markdownBodyUIColor : .label)
          .fixedSize(horizontal: false, vertical: true)
          .id(searchHighlight)
          .messageScrollBounce()
      } else if usesMarkdown {
        MarkdownContentView(
          blocks: markdownBlocks,
          appearance: appearance,
          fontFamily: messageFontFamily,
          allowsTextSelection: false,
          renderImages: renderImages
        )
        .environment(\.isStreamingResponse, isStreamingTail && isStreaming && message.role == .assistant
          && !isFullChatScreenshotRendering)
        .fixedSize(horizontal: false, vertical: true)
      } else {
        MessageBodyText(
          value: AttributedString(bubbleText),
          font: messageFont, uiFont: appearance.uiFont(for: message.role),
          lineSpacing: appearance.lineSpacing, color: plainBodyForegroundStyle,
          uiColor: message.role == .assistant ? markdownBodyUIColor : .label)
          .environment(\.isStreamingResponse, isStreamingTail && isStreaming && message.role == .assistant
            && !isFullChatScreenshotRendering)
          .fixedSize(horizontal: false, vertical: true)
          .messageScrollBounce()
      }
      if allowsProgressiveReveal && (userPreview != nil || previewSteps > 1) {
        HStack(spacing: 16) {
          if userPreview != nil {
            Button(previewSteps == 1 ? "Show more" : "Show even more") {
              withAnimation(.snappy) {
                userPreviewSteps[partID] = previewSteps + 1
              }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          if previewSteps > 1 {
            Button("Collapse") {
              withAnimation(.snappy) {
                userPreviewSteps[partID] = nil
              }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
        }
        .font(.caption)
        .foregroundStyle(.tint)
        .buttonStyle(.plain)
      }
      if includeMessageExtras && hasVoiceRecording {
        VoiceRecordingPlaybackButton(message: message)
          .messageScrollBounce()
      }
      if includeMessageExtras {
        ForEach(imageAttachments) { attachment in
          MessageImageAttachmentView(
            attachment: attachment,
            onOpen: { selectedImageAttachment = attachment },
            onSave: { saveImageAttachment(attachment) }
          )
          .messageScrollBounce()
        }
      }
      if includeMessageExtras && showUserTimestamp {
        Text(ConversationDatePresentation.timestamp(message.createdAt))
          .font(.caption2)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .trailing)
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    let bubbleView = MessageBubbleLayout(fitsContent: isUser) {
      bubbleContent
    }
    .background(backgroundStyle)

    Group {
      if message.role == .assistant {
        // Paragraphs can move beyond the transparent response's layout bounds.
        bubbleView
      } else {
        bubbleView.clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
      }
    }
      .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
      .sheet(item: $selectedTextAttachment) { attachment in
        MessageTextSelectionSheet(
          title: attachment.displayName,
          text: attachment.text ?? "",
          appearance: appearance,
          initialFontSize: appearance.fontSize,
          initialLineSpacing: appearance.lineSpacing,
          fontFamily: appearance.fontFamily(for: message.role),
          isEditable: actions.onEditAttachment != nil,
          onSave: { text in actions.onEditAttachment?(attachment.id, text) })
      }
      .fullScreenCover(item: $selectedImageAttachment) { attachment in
        MessageImageFullscreenLoader(attachment: attachment)
      }
      .toast($imageSaveNotice)
  }

  /// Each step adds at most 1,000 characters or 12 source lines. Scan only as far
  /// as requested, even when a prompt contains megabytes of text.
  private static func userMessagePreview(_ text: String, steps: Int) -> String? {
    var end = text.startIndex
    for _ in 0..<steps {
      var lines = 1
      for _ in 0..<1_000 {
        guard end < text.endIndex else { return nil }
        if text[end].isNewline { lines += 1 }
        text.formIndex(after: &end)
        if lines > 12 { break }
      }
    }
    guard end < text.endIndex else { return nil }
    return text[..<end].trimmingCharacters(in: .whitespacesAndNewlines) + "…"
  }

  private func usesMarkdown(for visibleText: String, canRenderMarkdown: Bool) -> Bool {
    canRenderMarkdown
      && (message.role == .assistant || appearance.justifyText || MarkdownParser.mayContainMarkdown(visibleText))
  }

  @MainActor
  private func markdownBlocks(
    for visibleText: String,
    usesMarkdown: Bool,
    partID: Int
  ) -> [MarkdownBlock] {
    guard usesMarkdown, !visibleText.isEmpty else { return [] }
    return MessageRenderCache.markdownBlocks(
      messageID: message.id,
      partID: partID,
      text: visibleText,
      isStreaming: isStreaming)
  }

  /// Applies an edit made on the bubble text back onto the whole message, keeping
  /// the tool and reasoning blocks the bubble does not show.
  private func messageEditAction(rawText: String) -> ((String) async throws -> Void)? {
    if let onEditRemote = actions.onEditRemote {
      return { edited in
        let text = edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          ? edited : MessageContentFilter.replacingVisibleText(in: rawText, with: edited)
        try await onEditRemote(text)
      }
    }
    guard let onEdit = actions.onEdit else { return nil }
    return { edited in
      onEdit(MessageContentFilter.replacingVisibleText(in: rawText, with: edited))
    }
  }

  /// Writes an edited tool block back into the message, leaving the prose and the
  /// other tool blocks untouched. Nil while the response streams, when the message
  /// is not editable. Resolve the block only when saving, not while laying out
  /// every collapsed tool row in a long response.
  private func toolEditAction(
    for entry: ToolEntry,
    partID: Int,
    in prepared: PreparedMessageContent
  ) -> ((String) -> Void)? {
    guard let onEdit = actions.onEdit, !isLiveAssistantResponse, !entry.rawBlock.isEmpty else {
      return nil
    }
    let rawText = displayText
    return { edited in
      // Identical calls can repeat; locate the occurrence belonging to this row.
      var occurrence = 0
      for part in prepared.parts {
        guard case .tool(let id, let other, _) = part else { continue }
        if id == partID { break }
        if other.rawBlock == entry.rawBlock { occurrence += 1 }
      }
      guard let range = Self.range(
        ofOccurrence: occurrence, of: entry.rawBlock, in: rawText)
      else { return }
      onEdit(rawText.replacingCharacters(in: range, with: edited))
    }
  }

  /// Deletes the selected tool row. A one-row wrapper is removed as a whole;
  /// when a legacy wrapper contains several rows, only the exact row pressed
  /// is removed and its siblings stay intact.
  private func toolDeleteAction(
    for entry: ToolEntry,
    section: HiddenMessageSection,
    partID: Int,
    in prepared: PreparedMessageContent
  ) -> (() -> Void)? {
    guard let onEdit = actions.onEdit, !isLiveAssistantResponse, !entry.rawBlock.isEmpty else {
      return nil
    }
    let rawText = displayText
    return {
      let entries = ToolCallParser.parse(section.content)
      if entries.count == 1,
        let edited = removingHiddenSection(
          section, partID: partID, in: prepared, rawText: rawText)
      {
        onEdit(edited)
        return
      }

      var occurrence = 0
      for part in prepared.parts {
        guard case .tool(let id, let other, _) = part else { continue }
        if id == partID { break }
        if other.rawBlock == entry.rawBlock { occurrence += 1 }
      }
      guard let range = Self.range(ofOccurrence: occurrence, of: entry.rawBlock, in: rawText)
      else { return }
      onEdit(rawText.replacingCharacters(in: range, with: ""))
    }
  }

  private func hiddenSectionDeleteAction(
    for section: HiddenMessageSection,
    partID: Int,
    in prepared: PreparedMessageContent
  ) -> (() -> Void)? {
    guard let onEdit = actions.onEdit, !isLiveAssistantResponse else { return nil }
    let rawText = displayText
    return {
      guard let edited = removingHiddenSection(
        section, partID: partID, in: prepared, rawText: rawText)
      else { return }
      onEdit(edited)
    }
  }

  private func removingHiddenSection(
    _ section: HiddenMessageSection,
    partID: Int,
    in prepared: PreparedMessageContent,
    rawText: String
  ) -> String? {
    var occurrence = 0
    for part in prepared.parts {
      let id: Int
      let other: HiddenMessageSection
      switch part {
      case .tool(let candidateID, _, let candidate):
        id = candidateID
        other = candidate
      case .reasoning(let candidateID, let candidate),
        .transcript(let candidateID, let candidate):
        id = candidateID
        other = candidate
      case .visible:
        continue
      }
      if id == partID { break }
      if other.tag == section.tag && other.content == section.content { occurrence += 1 }
    }
    return MessageContentFilter.removingHiddenSection(
      tag: section.tag,
      content: section.content,
      occurrence: occurrence,
      from: rawText)
  }

  private static func range(
    ofOccurrence occurrence: Int,
    of block: String,
    in text: String
  ) -> Range<String.Index>? {
    var searchStart = text.startIndex
    var remaining = occurrence
    while let range = text.range(of: block, range: searchStart..<text.endIndex) {
      if remaining == 0 { return range }
      remaining -= 1
      searchStart = range.upperBound
    }
    return nil
  }

  private func messageContextMenu(visibleText: String, onSelectText: @escaping () -> Void) -> UIMenu {
    var shortcuts: [UIMenuElement] = []
    if let onToggleBookmark = actions.onToggleBookmark {
      shortcuts.append(MessageActionMenus.action(
        isBookmarked ? "Unbookmark" : "Bookmark",
        systemImage: isBookmarked ? "bookmark.slash" : "bookmark",
        enabled: actions.allowsConversationMutation, perform: onToggleBookmark))
    }
    if let onTogglePin = actions.onTogglePin {
      shortcuts.append(MessageActionMenus.action(
        message.isPinned ? "Unpin Message" : "Pin Message",
        systemImage: message.isPinned ? "pin.slash" : "pin", perform: onTogglePin))
    }
    shortcuts.append(MessageActionMenus.speech(
      onSpeakMessage: { language in
        TTSPlayer.shared.speak(
          text: visibleText,
          voice: toolSettings.voices.settings(for: message.role == .user ? .user : .assistant),
          language: language,
          role: message.role == .user ? .user : .assistant,
          title: message.role.displayName,
          messageID: message.id,
          openAIEndpoints: openAIEndpoints,
          skipTechnicalContent: skipTechnicalContentInTTS)
      },
      onSpeakFromHere: actions.onSpeakFromHere))
    shortcuts.append(MessageActionMenus.details(
      message: message, conversationCreatedAt: conversationCreatedAt))
    let shortcutRow = UIMenu(options: .displayInline, children: shortcuts)
    shortcutRow.preferredElementSize = .small
    var sections: [UIMenuElement] = [shortcutRow]

    var editing: [UIMenuElement] = []
    if textSelection.hasVisibleText {
      editing.append(MessageActionMenus.action(
        "Select Text", systemImage: "text.cursor", perform: onSelectText))
    }
    if let onBeginSelection = actions.onBeginSelection {
      editing.append(MessageActionMenus.action(
        "Select Messages…", systemImage: "checkmark.circle", perform: onBeginSelection))
    }
    for (index, attachment) in imageAttachments.enumerated() {
      editing.append(MessageActionMenus.action(
        imageSaveMenuTitle(at: index), systemImage: "square.and.arrow.down"
      ) { saveImageAttachment(attachment) })
    }
    let editable = actions.onEdit != nil || actions.onEditRemote != nil
    editing.append(MessageActionMenus.action(
      editable ? (actions.editConfirmation == nil ? "Edit" : "Edit and Retry…") : "View Text",
      systemImage: editable ? "square.and.pencil" : "text.cursor"
    ) {
      textDraft = MessageTextDraft(
        text: visibleText, confirmation: actions.editConfirmation,
        onSave: messageEditAction(rawText: displayText))
    })
    editing.append(MessageActionMenus.action("Copy", systemImage: "doc.on.doc") {
      UIPasteboard.general.string = visibleText
    })
    if message.role == .assistant, actions.onReply != nil {
      editing.append(MessageActionMenus.action(
        "Reply…", systemImage: "arrowshape.turn.up.left", enabled: actions.canReply
      ) { replyDraft = MessageReplyDraft(text: MarkdownQuote.quote(visibleText) + "\n\n") })
    }
    sections.append(UIMenu(options: .displayInline, children: editing))

    var history: [UIMenuElement] = []
    if let resend = actions.onTrimFromHere {
      history.append(MessageActionMenus.action(
        message.role == .assistant ? "Retry Response…" : "Rewind",
        systemImage: "arrow.uturn.backward", enabled: actions.canRetry, perform: resend))
    }
    if message.role != .assistant {
      if let onRestartFresh = actions.onRestartFresh {
        history.append(MessageActionMenus.action(
          "New Chat With", systemImage: "arrow.triangle.2.circlepath",
          enabled: actions.canRetry, perform: onRestartFresh))
      }
    }
    if let onStartNewChat = actions.onStartNewChat {
      history.append(MessageActionMenus.action(
        "New Chat With This Prompt", systemImage: "plus.bubble", perform: onStartNewChat))
    }
    if let onRetryUnsent = actions.onRetryUnsent {
      history.append(MessageActionMenus.action(
        "Retry Sending", systemImage: "arrow.clockwise", enabled: actions.canResubmit,
        perform: onRetryUnsent))
    }
    if message.role == .user, let resubmit = actions.onResubmit {
      history.append(MessageActionMenus.action(
        "Resubmit Message", systemImage: "paperplane", enabled: actions.canResubmit, perform: resubmit))
    }
    if !history.isEmpty {
      sections.append(UIMenu(options: .displayInline, children: history))
    }
    if let onDelete = actions.onDelete {
      sections.append(UIMenu(options: .displayInline, children: [
        MessageActionMenus.action(
          actions.deletesThroughEnd ? "Delete From Here…" : "Delete Message",
          systemImage: "trash", enabled: actions.allowsConversationMutation,
          destructive: true, perform: onDelete)
      ]))
    }
    return UIMenu(children: sections)
  }

  private var textAttachments: [ChatAttachment] {
    message.attachments.filter { $0.kind == .textFile }
  }

  private var imageAttachments: [ChatAttachment] {
    message.attachments.filter { $0.kind == .image }
  }

  private var hasDisplayedAttachmentContent: Bool {
    hasVoiceRecording || !message.attachments.isEmpty
  }

  private func imageSaveMenuTitle(at index: Int) -> String {
    imageAttachments.count == 1 ? "Save Image" : "Save Image \(index + 1)"
  }

  private func saveImageAttachment(_ attachment: ChatAttachment) {
    Task {
      do {
        try await MessageAttachmentImage.saveToPhotoLibrary(attachment)
        await MainActor.run {
          imageSaveNotice = ToastNotice("Saved to Photos", style: .success)
        }
      } catch {
        await MainActor.run {
          imageSaveNotice = ToastNotice(error.imageSaveMessage)
        }
      }
    }
  }

  private var iconName: String {
    switch message.role {
    case .user: "person.crop.circle"
    case .assistant: "sparkles"
    case .system: "gearshape"
    case .tool: "wrench.and.screwdriver"
    case .error: "exclamationmark.triangle"
    }
  }

  private var showsSenderHeader: Bool {
    switch message.role {
    case .user, .assistant:
      false
    case .system, .tool, .error:
      true
    }
  }

  private var iconColor: Color {
    message.role == .error ? .red : .accentColor
  }

  private var hasVoiceRecording: Bool {
    guard isUser, let filename = message.voiceRecordingFilename,
      let url = PocketMaiDirectories.voiceRecordingURL(filename: filename)
    else {
      return false
    }
    return FileManager.default.fileExists(atPath: url.path)
  }

  private var plainBodyForegroundStyle: Color? {
    message.role == .assistant ? markdownBodyColor : nil
  }

  private var backgroundStyle: AnyShapeStyle {
    switch message.role {
    case .user:
      AnyShapeStyle(Color.accentColor.opacity(0.22))
    case .assistant:
      AnyShapeStyle(Color.clear)
    case .error:
      AnyShapeStyle(.red.opacity(0.14))
    case .system, .tool:
      AnyShapeStyle(.regularMaterial)
    }
  }
}

private struct MessageAttachmentRow: View {
  let attachment: ChatAttachment
  let onTap: () -> Void

  var body: some View {
    Button(action: onTap) {
      HStack(spacing: 10) {
        preview
        VStack(alignment: .leading, spacing: 2) {
          Text(attachment.displayName)
            .font(.callout.weight(.semibold))
            .lineLimit(1)
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .background(Color(uiColor: .secondarySystemBackground).opacity(0.72))
      .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .buttonStyle(.plain)
    .disabled(attachment.kind != .textFile)
  }

  @ViewBuilder
  private var preview: some View {
    if attachment.kind == .image {
      AttachmentImageThumbnail(attachment: attachment, side: 34, cornerRadius: 6)
    } else {
      Image(systemName: attachment.kind == .image ? "photo" : "doc.text")
        .font(.title3)
        .foregroundStyle(Color.accentColor)
        .frame(width: 34, height: 34)
        .background(Color.accentColor.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
  }

  private var subtitle: String {
    switch attachment.kind {
    case .textFile:
      let count = attachment.text?.count ?? 0
      return "\(count) character\(count == 1 ? "" : "s")"
    case .image:
      if let width = attachment.width, let height = attachment.height {
        return "\(width)x\(height)"
      }
      return "Image"
    }
  }
}

private struct MessageImageAttachmentView: View {
  @Environment(\.displayScale) private var displayScale
  @State private var uiImage: UIImage?

  let attachment: ChatAttachment
  let onOpen: () -> Void
  let onSave: () -> Void

  var body: some View {
    Group {
      if let uiImage {
        let preview = previewMetrics(for: uiImage)
        Button(action: onOpen) {
          Image(uiImage: uiImage)
            .resizable()
            .interpolation(.high)
            .aspectRatio(uiImage.size, contentMode: .fit)
            .frame(
              maxWidth: preview.size.width,
              maxHeight: preview.size.height,
              alignment: .center
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
              Text(dimensionsLabel(for: uiImage))
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .background(.regularMaterial, in: Capsule())
                .padding(5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Attached image")
        .contextMenu {
          Button(action: onSave) {
            Label("Save Image", systemImage: "square.and.arrow.down")
          }
        }
      } else {
        Image(systemName: "photo")
          .font(.title2)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, minHeight: 140, alignment: .leading)
          .background(Color.secondary.opacity(0.08))
          .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
          .accessibilityLabel("Image loading")
      }
    }
    .task(id: AttachmentImageLoader.cacheIdentity(for: attachment, maxPixelDimension: 1_260)) {
      uiImage = await AttachmentImageLoader.shared.image(
        for: attachment,
        maxPixelDimension: 1_260)
    }
  }

  private func dimensionsLabel(for image: UIImage) -> String {
    let width = attachment.width ?? Int((image.size.width * image.scale).rounded())
    let height = attachment.height ?? Int((image.size.height * image.scale).rounded())
    return "\(width)x\(height)"
  }

  private func nativeDisplaySize(for image: UIImage) -> CGSize {
    let width = CGFloat(attachment.width ?? Int((image.size.width * image.scale).rounded()))
    let height = CGFloat(attachment.height ?? Int((image.size.height * image.scale).rounded()))
    let scale = max(displayScale, 1)
    return CGSize(width: max(1, width / scale), height: max(1, height / scale))
  }

  private func previewMetrics(for image: UIImage) -> (size: CGSize, isUpscaled: Bool) {
    let nativeSize = nativeDisplaySize(for: image)
    let longEdge = max(nativeSize.width, nativeSize.height)
    let shortEdge = min(nativeSize.width, nativeSize.height)
    guard longEdge > 0, shortEdge > 0 else {
      return (CGSize(width: 1, height: 1), false)
    }

    let minimumLongEdge: CGFloat = 180
    let minimumShortEdge: CGFloat = 72
    let maximumLongEdge: CGFloat = 420
    let maximumHeight: CGFloat = 380

    var scale: CGFloat = 1
    if longEdge < minimumLongEdge {
      scale = max(scale, minimumLongEdge / longEdge)
    }
    if shortEdge * scale < minimumShortEdge {
      scale = max(scale, minimumShortEdge / shortEdge)
    }
    scale = min(scale, maximumLongEdge / longEdge)

    var size = CGSize(width: nativeSize.width * scale, height: nativeSize.height * scale)
    if size.height > maximumHeight {
      let heightScale = maximumHeight / size.height
      size = CGSize(width: size.width * heightScale, height: maximumHeight)
    }
    return (
      CGSize(width: max(1, size.width.rounded()), height: max(1, size.height.rounded())),
      scale > 1.01
    )
  }
}

struct MessageImageFullscreenView: View {
  @Environment(\.dismiss) private var dismiss
  let image: UIImage
  let imageData: Data
  @State private var imageSaveNotice: ToastNotice?

  var body: some View {
    ZStack(alignment: .top) {
      Color(uiColor: .systemBackground)
        .ignoresSafeArea()
      ZoomableUIImageView(image: image) {
        dismiss()
      }
      .ignoresSafeArea()
      HStack {
        Button {
          dismiss()
        } label: {
          Image(systemName: "xmark")
            .font(.headline)
            .foregroundStyle(.primary)
            .frame(width: 42, height: 42)
            .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("Close")

        Spacer()

        Button {
          saveImage()
        } label: {
          Image(systemName: "square.and.arrow.down")
            .font(.headline)
            .foregroundStyle(.primary)
            .frame(width: 42, height: 42)
            .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("Save Image")
      }
      .padding(.horizontal, 18)
      .padding(.top, 12)
    }
    .statusBarHidden()
    .toast($imageSaveNotice)
  }

  private func saveImage() {
    Task {
      do {
        try await MessageAttachmentImage.saveImageDataToPhotoLibrary(imageData)
        await MainActor.run {
          imageSaveNotice = ToastNotice("Saved to Photos", style: .success)
        }
      } catch {
        await MainActor.run {
          imageSaveNotice = ToastNotice(error.imageSaveMessage)
        }
      }
    }
  }
}

struct MessageImageFullscreenLoader: View {
  private let maximumDisplayPixelDimension = 4_096
  let attachment: ChatAttachment
  @State private var image: UIImage?
  @State private var imageData: Data?

  var body: some View {
    Group {
      if let image, let imageData {
        MessageImageFullscreenView(image: image, imageData: imageData)
      } else {
        ZStack {
          Color(uiColor: .systemBackground).ignoresSafeArea()
          ProgressView()
        }
      }
    }
    .task(
      id: AttachmentImageLoader.cacheIdentity(
        for: attachment,
        maxPixelDimension: maximumDisplayPixelDimension)
    ) {
      async let loadedImage = AttachmentImageLoader.shared.image(
        for: attachment,
        maxPixelDimension: maximumDisplayPixelDimension)
      async let loadedData = AttachmentImageLoader.shared.data(for: attachment)
      image = await loadedImage
      imageData = await loadedData
    }
  }
}

struct ZoomableUIImageView: UIViewRepresentable {
  let image: UIImage
  let onSwipeDown: () -> Void

  func makeUIView(context: Context) -> UIScrollView {
    let scrollView = UIScrollView()
    scrollView.delegate = context.coordinator
    scrollView.backgroundColor = .systemBackground
    scrollView.minimumZoomScale = 1
    scrollView.maximumZoomScale = 8
    scrollView.bouncesZoom = true
    scrollView.alwaysBounceVertical = true
    scrollView.showsHorizontalScrollIndicator = false
    scrollView.showsVerticalScrollIndicator = false

    let imageView = UIImageView(image: image)
    imageView.contentMode = .scaleAspectFit
    imageView.translatesAutoresizingMaskIntoConstraints = false
    imageView.isUserInteractionEnabled = true
    scrollView.addSubview(imageView)
    context.coordinator.imageView = imageView

    NSLayoutConstraint.activate([
      imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
      imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
      imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
      imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
      imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
      imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
    ])

    let doubleTap = UITapGestureRecognizer(
      target: context.coordinator,
      action: #selector(Coordinator.handleDoubleTap(_:)))
    doubleTap.numberOfTapsRequired = 2
    scrollView.addGestureRecognizer(doubleTap)
    scrollView.panGestureRecognizer.addTarget(
      context.coordinator,
      action: #selector(Coordinator.handlePan(_:)))

    return scrollView
  }

  func updateUIView(_ scrollView: UIScrollView, context: Context) {
    context.coordinator.imageView?.image = image
    context.coordinator.onSwipeDown = onSwipeDown
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(onSwipeDown: onSwipeDown)
  }

  final class Coordinator: NSObject, UIScrollViewDelegate {
    weak var imageView: UIImageView?
    var onSwipeDown: () -> Void

    init(onSwipeDown: @escaping () -> Void) {
      self.onSwipeDown = onSwipeDown
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
      imageView
    }

    @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
      guard let scrollView = recognizer.view as? UIScrollView else { return }
      if scrollView.zoomScale > scrollView.minimumZoomScale {
        scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
      } else {
        let point = recognizer.location(in: imageView)
        let targetScale = min(3, scrollView.maximumZoomScale)
        let size = CGSize(
          width: scrollView.bounds.width / targetScale,
          height: scrollView.bounds.height / targetScale)
        let rect = CGRect(
          x: point.x - size.width / 2,
          y: point.y - size.height / 2,
          width: size.width,
          height: size.height)
        scrollView.zoom(to: rect, animated: true)
      }
    }

    @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
      guard recognizer.state == .ended,
        let scrollView = recognizer.view as? UIScrollView,
        scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01
      else {
        return
      }

      let translation = recognizer.translation(in: scrollView)
      let velocity = recognizer.velocity(in: scrollView)
      guard translation.y > 120,
        velocity.y > 450,
        abs(translation.x) < translation.y
      else {
        return
      }
      onSwipeDown()
    }
  }
}

enum MessageAttachmentImage {
  static func saveToPhotoLibrary(_ attachment: ChatAttachment) async throws {
    if attachment.mimeType == "image/svg+xml" {
      guard let image = await AttachmentImageLoader.shared.image(
        for: attachment, maxPixelDimension: nil),
        let png = image.pngData()
      else { throw MessageImageSaveError("This image could not be decoded.") }
      try await saveImageDataToPhotoLibrary(png)
      return
    }
    guard let data = await AttachmentImageLoader.shared.data(for: attachment) else {
      throw MessageImageSaveError("This image could not be decoded.")
    }
    try await saveImageDataToPhotoLibrary(data)
  }

  static func saveImageDataToPhotoLibrary(_ data: Data) async throws {
    guard await AttachmentImageLoader.isImageData(data) else {
      throw MessageImageSaveError("This image could not be decoded.")
    }
    let status = await photoLibraryAddAuthorizationStatus()
    guard isAuthorized(status) else {
      throw MessageImageSaveError("Allow photo library access to save this image.")
    }

    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      PHPhotoLibrary.shared().performChanges {
        let request = PHAssetCreationRequest.forAsset()
        request.addResource(with: .photo, data: data, options: nil)
      } completionHandler: { success, error in
        if let error {
          continuation.resume(throwing: error)
        } else if success {
          continuation.resume()
        } else {
          continuation.resume(throwing: MessageImageSaveError("The image was not saved."))
        }
      }
    }
  }

  private static func photoLibraryAddAuthorizationStatus() async -> PHAuthorizationStatus {
    let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
    guard status == .notDetermined else { return status }
    return await withCheckedContinuation { continuation in
      PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
        continuation.resume(returning: status)
      }
    }
  }

  private static func isAuthorized(_ status: PHAuthorizationStatus) -> Bool {
    switch status {
    case .authorized, .limited:
      return true
    case .denied, .notDetermined, .restricted:
      return false
    @unknown default:
      return false
    }
  }
}

struct AttachmentImageThumbnail: View {
  let attachment: ChatAttachment
  let side: CGFloat
  let cornerRadius: CGFloat
  @State private var image: UIImage?

  var body: some View {
    Group {
      if let image {
        Image(uiImage: image)
          .resizable()
          .interpolation(.high)
          .scaledToFill()
      } else {
        Image(systemName: "photo")
          .foregroundStyle(.secondary)
          .background(Color.secondary.opacity(0.12))
      }
    }
    .frame(width: side, height: side)
    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    .task(id: AttachmentImageLoader.cacheIdentity(for: attachment, maxPixelDimension: pixelSide)) {
      image = await AttachmentImageLoader.shared.image(
        for: attachment,
        maxPixelDimension: pixelSide)
    }
  }

  private var pixelSide: Int {
    max(64, Int((side * 3).rounded(.up)))
  }
}

actor AttachmentImageLoader {
  static let shared = AttachmentImageLoader()

  struct DecodedImage: @unchecked Sendable {
    let value: UIImage
    let type: UTType?
  }

  private struct AttachmentKey: Hashable, Sendable {
    let id: UUID
    let encodedLength: Int
  }

  private struct ImageKey: Hashable, Sendable {
    let attachment: AttachmentKey
    let maxPixelDimension: Int?
  }

  private struct CacheEntry<Value> {
    let value: Value
    let cost: Int
    var access: UInt64
  }

  private var dataCache: [AttachmentKey: CacheEntry<Data>] = [:]
  private var imageCache: [ImageKey: CacheEntry<DecodedImage>] = [:]
  private var dataTasks: [AttachmentKey: Task<Data?, Never>] = [:]
  private var imageTasks: [ImageKey: Task<DecodedImage?, Never>] = [:]
  private var dataCacheCost = 0
  private var imageCacheCost = 0
  private var accessCounter: UInt64 = 0

  private let maximumDataCacheCost = 16 * 1_024 * 1_024
  private let maximumImageCacheCost = 56 * 1_024 * 1_024
  private let maximumImageCount = 80

  nonisolated static func cacheIdentity(
    for attachment: ChatAttachment,
    maxPixelDimension: Int?
  ) -> String {
    "\(attachment.id.uuidString):\(attachment.imageDataLength):\(maxPixelDimension ?? 0)"
  }

  func data(for attachment: ChatAttachment) async -> Data? {
    guard attachment.kind == .image else { return nil }
    let key = AttachmentKey(id: attachment.id, encodedLength: attachment.imageDataLength)
    if var cached = dataCache[key] {
      cached.access = nextAccess()
      dataCache[key] = cached
      return cached.value
    }
    if let task = dataTasks[key] {
      return await task.value
    }

    let task = Task.detached(priority: .userInitiated) {
      guard let encoded = attachment.resolvedDataBase64, !encoded.isEmpty else { return nil as Data? }
      return Data(base64Encoded: encoded)
    }
    dataTasks[key] = task
    let result = await task.value
    dataTasks[key] = nil
    if let result {
      insertData(result, for: key)
    }
    return result
  }

  func image(for attachment: ChatAttachment, maxPixelDimension: Int?) async -> UIImage? {
    guard attachment.kind == .image else { return nil }
    let attachmentKey = AttachmentKey(
      id: attachment.id,
      encodedLength: attachment.imageDataLength)
    let key = ImageKey(attachment: attachmentKey, maxPixelDimension: maxPixelDimension)
    if var cached = imageCache[key] {
      cached.access = nextAccess()
      imageCache[key] = cached
      return cached.value.value
    }
    if let task = imageTasks[key] {
      return await task.value?.value
    }
    guard let data = await data(for: attachment) else { return nil }

    let task = Task.detached(priority: .userInitiated) { () -> DecodedImage? in
      if let image = AttachmentImageLoader.decode(data: data, maxPixelDimension: maxPixelDimension) {
        return image
      }
      guard attachment.mimeType == "image/svg+xml",
        let svg = try? await SVGImageRenderer.render(data, maxDimension: maxPixelDimension)
      else { return nil }
      return DecodedImage(value: svg, type: .svg)
    }
    imageTasks[key] = task
    let result = await task.value
    imageTasks[key] = nil
    if let result {
      insertImage(result, for: key)
    }
    return result?.value
  }

  nonisolated static func decodeImageData(
    _ data: Data,
    maxPixelDimension: Int? = nil
  ) async -> UIImage? {
    await decodeImage(data, maxPixelDimension: maxPixelDimension)?.value
  }

  nonisolated static func decodeImage(
    _ data: Data,
    maxPixelDimension: Int? = nil
  ) async -> DecodedImage? {
    await Task.detached(priority: .userInitiated) {
      AttachmentImageLoader.decode(data: data, maxPixelDimension: maxPixelDimension)
    }.value
  }

  nonisolated static func isImageData(_ data: Data) async -> Bool {
    await Task.detached(priority: .utility) {
      CGImageSourceCreateWithData(data as CFData, nil) != nil
    }.value
  }

  private nonisolated static func decode(
    data: Data,
    maxPixelDimension: Int?
  ) -> DecodedImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    let sourceWidth = sourceProperties?[kCGImagePropertyPixelWidth] as? Int ?? 1
    let sourceHeight = sourceProperties?[kCGImagePropertyPixelHeight] as? Int ?? 1
    let target = max(1, maxPixelDimension ?? max(sourceWidth, sourceHeight))
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: target,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceShouldCache: true,
    ]
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else {
      return nil
    }
    let type = CGImageSourceGetType(source).flatMap { UTType($0 as String) }
    return DecodedImage(
      value: UIImage(cgImage: cgImage, scale: 1, orientation: .up), type: type)
  }

  private func nextAccess() -> UInt64 {
    accessCounter &+= 1
    return accessCounter
  }

  private func insertData(_ data: Data, for key: AttachmentKey) {
    let cost = data.count
    guard cost <= maximumDataCacheCost else { return }
    if let old = dataCache.updateValue(
      CacheEntry(value: data, cost: cost, access: nextAccess()),
      forKey: key)
    {
      dataCacheCost -= old.cost
    }
    dataCacheCost += cost
    while dataCacheCost > maximumDataCacheCost,
      let oldest = dataCache.min(by: { $0.value.access < $1.value.access })?.key
    {
      dataCacheCost -= dataCache.removeValue(forKey: oldest)?.cost ?? 0
    }
  }

  private func insertImage(_ image: DecodedImage, for key: ImageKey) {
    let cgImage = image.value.cgImage
    let cost = max(1, (cgImage?.bytesPerRow ?? 0) * (cgImage?.height ?? 0))
    guard cost <= maximumImageCacheCost else { return }
    if let old = imageCache.updateValue(
      CacheEntry(value: image, cost: cost, access: nextAccess()),
      forKey: key)
    {
      imageCacheCost -= old.cost
    }
    imageCacheCost += cost
    while imageCacheCost > maximumImageCacheCost || imageCache.count > maximumImageCount,
      let oldest = imageCache.min(by: { $0.value.access < $1.value.access })?.key
    {
      imageCacheCost -= imageCache.removeValue(forKey: oldest)?.cost ?? 0
    }
  }
}

private struct MessageImageSaveError: LocalizedError {
  let message: String

  init(_ message: String) {
    self.message = message
  }

  var errorDescription: String? {
    message
  }
}

struct AssistantTypingIndicator: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  let fontSize: Double

  private var dotDiameter: CGFloat {
    min(8, max(5, CGFloat(fontSize) * 0.36))
  }

  private var waveAmplitude: CGFloat {
    dotDiameter * 0.55
  }

  var body: some View {
    Group {
      if reduceMotion {
        dots(progress: 0)
      } else {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
          dots(progress: timeline.date.timeIntervalSinceReferenceDate)
        }
      }
    }
    .frame(height: dotDiameter + waveAmplitude * 2)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Assistant is thinking")
  }

  private func dots(progress: TimeInterval) -> some View {
    HStack(spacing: dotDiameter * 0.75) {
      ForEach(0..<3, id: \.self) { index in
        let phase = progress * 2.0 * Double.pi / 1.15 - Double(index) * 0.48
        let lift = max(0, sin(phase))
        Circle()
          .fill(Color.secondary.opacity(reduceMotion ? 0.55 : 0.38 + lift * 0.24))
          .frame(width: dotDiameter, height: dotDiameter)
          .offset(y: reduceMotion ? 0 : -CGFloat(lift) * waveAmplitude)
      }
    }
    .padding(.vertical, waveAmplitude)
  }
}

extension View {
  @ViewBuilder
  fileprivate func textSelectionIfEnabled(_ enabled: Bool) -> some View {
    if enabled {
      textSelection(.enabled)
    } else {
      self
    }
  }

  @ViewBuilder
  fileprivate func foregroundStyleIfPresent(_ color: Color?) -> some View {
    if let color {
      foregroundStyle(color)
    } else {
      self
    }
  }
}

private struct PreparedMessageContent: Sendable {
  let visibleText: String
  let parts: [MessageRenderPart]
  let hideBubble: Bool

  /// Keep canonical part IDs and paging offsets; grouping is presentation only.
  func groupedRanges(from start: Int) -> [Range<Int>] {
    var ranges: [Range<Int>] = []
    var index = start
    while index > 0, index < parts.count, !parts[index].isVisible, !parts[index - 1].isVisible {
      index -= 1
    }
    while index < parts.count {
      let first = index
      index += 1
      if !parts[first].isVisible {
        while index < parts.count {
          guard !parts[index].isVisible else { break }
          index += 1
        }
      }
      ranges.append(first..<index)
    }
    return ranges
  }

  var firstVisiblePartIndex: Int? {
    parts.firstIndex(where: \.isVisible)
  }

  func visiblePartIndex(at partIndex: Int) -> Int {
    parts[..<partIndex].count(where: \.isVisible)
  }
}

private enum MessageRenderPart: Identifiable, Sendable {
  case visible(id: Int, text: String)
  case tool(id: Int, entry: ToolEntry, section: HiddenMessageSection)
  case reasoning(id: Int, section: HiddenMessageSection)
  case transcript(id: Int, section: HiddenMessageSection)

  var id: Int {
    switch self {
    case .visible(let id, _), .tool(let id, _, _), .reasoning(let id, _),
      .transcript(let id, _):
      return id
    }
  }

  var isTool: Bool {
    if case .tool = self { return true }
    return false
  }

  var hasToolError: Bool {
    if case .tool(_, let entry, _) = self { return entry.hasError }
    return false
  }

  var toolTiming: ToolRunTiming? {
    if case .tool(_, _, let section) = self { return section.toolTiming }
    return nil
  }

  var isVisible: Bool {
    if case .visible = self { return true }
    return false
  }
}

struct MessageActivitySummary {
  var updateCount = 0
  var timings: [ToolRunTiming?] = []
  var failedCount = 0
  var reasoning = ""
  var lastTool = ""
  var latestPreview = ""
  var stats: GenerationStats?

  init() {}

  fileprivate init(parts: ArraySlice<MessageRenderPart>, stats: GenerationStats? = nil) {
    self.stats = stats
    for part in parts {
      updateCount += 1
      switch part {
      case .tool(_, let entry, let section):
        timings.append(section.toolTiming)
        if entry.hasError { failedCount += 1 }
        lastTool = entry.preview
        latestPreview = entry.preview
      case .reasoning(_, let section):
        reasoning = section.content
        latestPreview = reasoningPreview
      default:
        break
      }
    }
  }

  func title(isLive: Bool, now: Date) -> String {
    let updates = "Activity · \(updateCount) updates"
    guard !timings.isEmpty else { return updates }
    let knownTimings = timings.map { isLive || $0?.finishedAt != nil ? $0 : nil }
    return updates + " · " + ToolRunTiming.summary(knownTimings, now: now)
  }

  var reasoningPreview: String {
    reasoning.suffix(240).split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  func toolDuration(isLive: Bool, now: Date) -> String? {
    let known = timings.compactMap { $0 }
    guard !known.isEmpty, known.count == timings.count,
      (isLive || known.allSatisfy({ $0.finishedAt != nil })),
      let start = known.map(\.startedAt).min(),
      let end = known.map({ $0.finishedAt ?? now }).max() else { return nil }
    return ModelUsageFormat.duration(max(0, end.timeIntervalSince(start)))
  }
}

enum MessageRenderCache {
  @MainActor
  static func isActivity(_ message: ChatMessage) -> Bool {
    guard message.role != .user, message.role != .error, message.attachments.isEmpty else { return false }
    return preparedContent(messageID: message.id, text: message.presentationText).hideBubble
  }

  @MainActor
  static func activitySummary(for messages: [ChatMessage]) -> MessageActivitySummary {
    var summary = MessageActivitySummary()
    for message in messages {
      let content = preparedContent(messageID: message.id, text: message.presentationText)
      let next = MessageActivitySummary(parts: content.parts[...], stats: message.stats)
      summary.updateCount += next.updateCount
      summary.timings += next.timings
      summary.failedCount += next.failedCount
      if !next.reasoning.isEmpty { summary.reasoning = next.reasoning }
      if !next.lastTool.isEmpty { summary.lastTool = next.lastTool }
      if !next.latestPreview.isEmpty { summary.latestPreview = next.latestPreview }
      if let stats = next.stats {
        if summary.stats == nil { summary.stats = stats } else { summary.stats?.merge(stats) }
      }
    }
    return summary
  }

  @MainActor
  static func failedToolCount(_ message: ChatMessage) -> Int {
    preparedContent(messageID: message.id, text: message.presentationText).parts.count(where: \.hasToolError)
  }

  private struct MarkdownCacheKey: Hashable {
    let messageID: UUID
    let partID: Int
  }

  fileprivate struct PreparedEntry: Sendable {
    let text: String
    let content: PreparedMessageContent
    let incrementalBaseText: String
    let incrementalBaseContent: PreparedMessageContent?
  }

  fileprivate struct MarkdownEntry: Sendable {
    let text: String
    let blocks: [MarkdownBlock]
  }

  private struct StreamingMarkdownEntry {
    let text: String
    let stableEndOffset: Int
    let stableBlocks: [MarkdownBlock]
  }

  private static let maxEntries = 160
  @MainActor private static var preparedEntries = RenderCache<UUID, PreparedEntry>(
    maximumCount: maxEntries, maximumCost: 8 * 1_024 * 1_024)
  @MainActor private static var markdownEntries = RenderCache<MarkdownCacheKey, MarkdownEntry>(
    maximumCount: maxEntries, maximumCost: 8 * 1_024 * 1_024)
  @MainActor private static var streamingMarkdownEntries:
    RenderCache<MarkdownCacheKey, StreamingMarkdownEntry> = .init(
      maximumCount: maxEntries, maximumCost: 8 * 1_024 * 1_024)

  struct RemoteWindow: Sendable {
    fileprivate struct Entry: Sendable {
      let prepared: PreparedEntry
      let markdown: [Int: MarkdownEntry]
      let cost: Int
    }

    fileprivate var entries: [UUID: Entry] = [:]
  }

  static func prepareRemoteWindow(_ messages: [ChatMessage], reusing previous: RemoteWindow?) -> RemoteWindow {
    var window = RemoteWindow()
    var remaining = 8 * 1_024 * 1_024
    for message in messages.suffix(3 * ConversationMessageRenderWindow.batchSize).reversed() {
      if Task.isCancelled { break }
      let text = message.presentationText
      guard text.utf8.count <= remaining / 4 else { break }
      if let entry = previous?.entries[message.id], entry.prepared.text == text {
        guard entry.cost <= remaining else { break }
        remaining -= entry.cost
        window.entries[message.id] = entry
        continue
      }
      let content = buildPreparedContent(text: text)
      let boundary = isPreparedIncrementalBoundary(text)
      let prepared = PreparedEntry(text: text, content: content,
        incrementalBaseText: boundary ? text : "", incrementalBaseContent: boundary ? content : nil)
      var markdown: [Int: MarkdownEntry] = [:]
      for part in content.parts.suffix(ConversationMessageRenderWindow.batchSize) {
        if Task.isCancelled { break }
        if case .visible(let id, let text) = part {
          markdown[id] = MarkdownEntry(text: text, blocks: MarkdownParser.blocks(from: text))
        }
      }
      let cost = text.utf8.count * 4 + content.parts.count * 128
        + markdown.values.reduce(0) { $0 + $1.text.utf8.count * 2 + $1.blocks.count * 128 }
      guard cost <= remaining else { break }
      remaining -= cost
      window.entries[message.id] = .init(prepared: prepared, markdown: markdown, cost: cost)
    }
    return window
  }

  @MainActor
  static func install(_ window: RemoteWindow) {
    for (id, entry) in window.entries {
      let prepared = entry.prepared
      if preparedEntries.value(for: id)?.text != prepared.text {
        preparedEntries.insert(prepared, for: id,
          cost: prepared.text.utf8.count * 4 + prepared.content.parts.count * 128)
      }
      for (partID, markdown) in entry.markdown {
        let key = MarkdownCacheKey(messageID: id, partID: partID)
        if markdownEntries.value(for: key)?.text != markdown.text {
          markdownEntries.insert(markdown, for: key,
            cost: markdown.text.utf8.count * 2 + markdown.blocks.count * 128)
        }
      }
    }
  }

  @MainActor
  static func partCount(for message: ChatMessage) -> Int {
    preparedContent(messageID: message.id, text: message.presentationText).parts.count
  }

  @MainActor
  fileprivate static func preparedContent(messageID: UUID, text: String) -> PreparedMessageContent {
    let entry = preparedEntries.value(for: messageID)
    if let entry, entry.text == text {
      return entry.content
    }

    // Reasoning closed by a bare `</think>` reaches back into the prefix that was
    // already shown as prose, so that case re-parses the whole message instead.
    if let entry,
      let baseContent = entry.incrementalBaseContent,
      !entry.incrementalBaseText.isEmpty,
      text.hasPrefix(entry.incrementalBaseText),
      case let suffix = substring(
        text,
        fromUTF16Offset: entry.incrementalBaseText.utf16.count,
        toUTF16Offset: text.utf16.count),
      !MessageContentFilter.beginsWithUnopenedReasoning(suffix)
    {
      let suffixContent = buildPreparedContent(
        text: suffix,
        partIDOffset: baseContent.parts.count)
      let content = mergedPreparedContent(baseContent, suffixContent)
      let isBoundary = isPreparedIncrementalBoundary(text)
      preparedEntries.insert(PreparedEntry(
        text: text,
        content: content,
        incrementalBaseText: isBoundary ? text : entry.incrementalBaseText,
        incrementalBaseContent: isBoundary ? content : baseContent), for: messageID,
        cost: text.utf8.count * 4 + content.parts.count * 128)
      return content
    }

    let content = buildPreparedContent(text: text)
    let isBoundary = isPreparedIncrementalBoundary(text)
    preparedEntries.insert(PreparedEntry(
      text: text,
      content: content,
      incrementalBaseText: isBoundary ? text : "",
      incrementalBaseContent: isBoundary ? content : nil), for: messageID,
      cost: text.utf8.count * 4 + content.parts.count * 128)
    return content
  }

  private static func buildPreparedContent(
    text: String,
    partIDOffset: Int = 0
  ) -> PreparedMessageContent {
    let rendered = MessageContentFilter.render(text)
    var parts: [MessageRenderPart] = []
    for part in rendered.parts {
      switch part.kind {
      case .visible(let visibleText):
        parts.append(.visible(id: partIDOffset + parts.count, text: visibleText))
      case .hidden(let section):
        switch section.tag {
        case "context", "tool_context", "tool_run":
          for entry in ToolCallParser.parse(section.content) {
            parts.append(
              .tool(id: partIDOffset + parts.count, entry: entry, section: section))
          }
        case "think":
          parts.append(.reasoning(id: partIDOffset + parts.count, section: section))
        case "conversation":
          parts.append(.transcript(id: partIDOffset + parts.count, section: section))
        default:
          break
        }
      }
    }
    let visibleEmpty = rendered.visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let hasMeta = parts.contains {
      switch $0 {
      case .visible:
        return false
      case .tool, .reasoning, .transcript:
        return true
      }
    }
    let content = PreparedMessageContent(
      visibleText: rendered.visibleText,
      parts: parts,
      hideBubble: visibleEmpty && hasMeta
    )
    return content
  }

  @MainActor
  static func markdownBlocks(
    messageID: UUID,
    partID: Int = 0,
    text: String,
    isStreaming: Bool = false
  ) -> [MarkdownBlock] {
    let key = MarkdownCacheKey(messageID: messageID, partID: partID)
    if isStreaming {
      markdownEntries.removeValue(for: key)
      return streamingMarkdownBlocks(for: key, text: text)
    }

    streamingMarkdownEntries.removeValue(for: key)
    if let entry = markdownEntries.value(for: key), entry.text == text {
      return entry.blocks
    }

    let blocks = MarkdownParser.blocks(from: text)
    markdownEntries.insert(MarkdownEntry(text: text, blocks: blocks), for: key,
      cost: text.utf8.count * 2 + blocks.count * 128)
    return blocks
  }

  @MainActor
  private static func streamingMarkdownBlocks(
    for key: MarkdownCacheKey,
    text: String
  ) -> [MarkdownBlock] {
    if let entry = streamingMarkdownEntries.value(for: key), text.utf8.starts(with: entry.text.utf8) {
      let newStableEndOffset = streamingStableEndOffset(in: text, fromUTF16Offset: entry.stableEndOffset)
      if newStableEndOffset >= entry.stableEndOffset {
        var stableBlocks = entry.stableBlocks
        if newStableEndOffset > entry.stableEndOffset {
          let delta = substring(
            text,
            fromUTF16Offset: entry.stableEndOffset,
            toUTF16Offset: newStableEndOffset)
          stableBlocks.append(
            contentsOf: visibleMarkdownBlocks(from: delta, idOffset: stableBlocks.count))
        }
        let tail = substring(
          text,
          fromUTF16Offset: newStableEndOffset,
          toUTF16Offset: text.utf16.count)
        let blocks =
          stableBlocks + visibleMarkdownBlocks(from: tail, idOffset: stableBlocks.count)
        streamingMarkdownEntries.insert(StreamingMarkdownEntry(
          text: text,
          stableEndOffset: newStableEndOffset,
          stableBlocks: stableBlocks), for: key,
          cost: text.utf8.count * 2 + stableBlocks.count * 128)
        return blocks
      }
    }

    let stableEndOffset = streamingStableEndOffset(in: text)
    let stableText = substring(
      text,
      fromUTF16Offset: 0,
      toUTF16Offset: stableEndOffset)
    let tailText = substring(
      text,
      fromUTF16Offset: stableEndOffset,
      toUTF16Offset: text.utf16.count)
    let stableBlocks = visibleMarkdownBlocks(from: stableText, idOffset: 0)
    let blocks =
      stableBlocks + visibleMarkdownBlocks(from: tailText, idOffset: stableBlocks.count)
    streamingMarkdownEntries.insert(StreamingMarkdownEntry(
      text: text,
      stableEndOffset: stableEndOffset,
      stableBlocks: stableBlocks), for: key,
      cost: text.utf8.count * 2 + stableBlocks.count * 128)
    return blocks
  }

  private static func mergedPreparedContent(
    _ base: PreparedMessageContent,
    _ suffix: PreparedMessageContent
  ) -> PreparedMessageContent {
    let parts = base.parts + suffix.parts
    let visibleText = joinedVisibleText(base.visibleText, suffix.visibleText)
    let visibleEmpty = visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let hasMeta = parts.contains {
      switch $0 {
      case .visible:
        return false
      case .tool, .reasoning, .transcript:
        return true
      }
    }
    return PreparedMessageContent(
      visibleText: visibleText,
      parts: parts,
      hideBubble: visibleEmpty && hasMeta)
  }

  private static func joinedVisibleText(_ first: String, _ second: String) -> String {
    let firstTrimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
    let secondTrimmed = second.trimmingCharacters(in: .whitespacesAndNewlines)
    if firstTrimmed.isEmpty { return secondTrimmed }
    if secondTrimmed.isEmpty { return firstTrimmed }
    return "\(firstTrimmed)\n\n\(secondTrimmed)"
  }

  private static func visibleMarkdownBlocks(from text: String, idOffset: Int) -> [MarkdownBlock] {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
    return MarkdownParser.blocks(from: text, idOffset: idOffset).filter { !$0.isVisiblyEmpty }
  }

  private static func streamingStableEndOffset(in text: String, fromUTF16Offset offset: Int = 0) -> Int {
    guard !text.isEmpty else { return 0 }

    // Stable blocks end at a blank line outside a fence. Their parser state
    // is already known, so streaming only needs to scan the unfinished tail.
    var lineStart = String.Index(utf16Offset: offset, in: text)
    var cursor = lineStart
    var inCode = false
    var stableEnd = lineStart

    while cursor < text.endIndex {
      var lineEnd = cursor
      while lineEnd < text.endIndex, text[lineEnd] != "\n", text[lineEnd] != "\r", text[lineEnd] != "\r\n" {
        text.formIndex(after: &lineEnd)
      }

      let line = text[lineStart..<lineEnd]
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("```") {
        inCode.toggle()
      }

      var nextLineStart = lineEnd
      if nextLineStart < text.endIndex {
        if text[nextLineStart] == "\r" {
          text.formIndex(after: &nextLineStart)
          if nextLineStart < text.endIndex, text[nextLineStart] == "\n" {
            text.formIndex(after: &nextLineStart)
          }
        } else if text[nextLineStart] == "\n" || text[nextLineStart] == "\r\n" {
          text.formIndex(after: &nextLineStart)
        }
      }

      if !inCode, trimmed.isEmpty, lineEnd < text.endIndex {
        stableEnd = nextLineStart
      }

      guard nextLineStart > lineStart else { break }
      lineStart = nextLineStart
      cursor = nextLineStart
    }

    return stableEnd.utf16Offset(in: text)
  }

  private static func isPreparedIncrementalBoundary(_ text: String) -> Bool {
    guard !text.isEmpty else { return false }
    let tail = String(text.suffix(96)).lowercased()
    guard tail.contains("\n\n") || tail.contains("</") else { return false }
    guard !hasUnclosedHiddenTag(in: text) else { return false }
    if text.hasSuffix("\n\n") || text.hasSuffix("\r\n\r\n") {
      return true
    }
    let trimmedTail = tail.trimmingCharacters(in: .whitespacesAndNewlines)
    return hiddenClosingTags.contains { trimmedTail.hasSuffix($0) }
  }

  private static func hasUnclosedHiddenTag(in text: String) -> Bool {
    let lowercased = text.lowercased()
    for tag in hiddenTagNames {
      guard let opening = lowercased.range(of: "<\(tag)", options: .backwards) else {
        continue
      }
      let closing = lowercased.range(of: "</\(tag)>", options: .backwards)
      if closing == nil || opening.lowerBound > closing!.lowerBound {
        return true
      }
    }
    return false
  }

  private static func substring(
    _ text: String,
    fromUTF16Offset lowerOffset: Int,
    toUTF16Offset upperOffset: Int
  ) -> String {
    let lowerBound = String.Index(utf16Offset: lowerOffset, in: text)
    let upperBound = String.Index(utf16Offset: upperOffset, in: text)
    return String(text[lowerBound..<upperBound])
  }

  private static let hiddenTagNames = [
    "context", "tool_context", "tool_run", "tool_call", "think", "conversation", "speech",
  ]
  private static let hiddenClosingTags = hiddenTagNames.map { "</\($0)>" }
}

private struct VoiceoverMessageRow: View {
  @EnvironmentObject private var ttsPlayer: TTSPlayer
  let message: ChatMessage
  let summary: String
  let voice: RoleVoiceSettings
  let openAIEndpoints: [OpenAIEndpoint]

  var body: some View {
    FoldableMetaSection(
      title: "Voiceover", systemImage: "speaker.wave.2", content: summary,
      monospaced: false,
      onTogglePlayback: {
        ttsPlayer.toggleVoiceoverPlayback(
          for: message, voice: voice, openAIEndpoints: openAIEndpoints)
      },
      isPlaying: ttsPlayer.isPlayingVoiceover(for: message.id) && !ttsPlayer.isPaused)
  }
}

private struct FoldableMetaSection: View {
  let title: String
  let systemImage: String
  let content: String
  var monospaced: Bool
  var showsGenerationSpeed = false
  var generationStats: GenerationStats? = nil
  var collapsedStatus: String? = nil
  var collapsedPreviewLines: Int = 0
  var dimmedContent: Bool = false
  var initiallyExpanded: Bool = false
  var italicContent: Bool = false
  var markdownAppearance: AppearanceSettings? = nil
  var renderImages: Bool = true
  var expandedMaxHeight: CGFloat? = nil
  var isStreaming: Bool = false
  var compact: Bool = false
  var onDelete: (() -> Void)? = nil
  var onTogglePlayback: (() -> Void)? = nil
  var isPlaying: Bool = false

  @State private var expanded: Bool = false
  @State private var previewWidth: CGFloat = 280

  init(
    title: String,
    systemImage: String,
    content: String,
    monospaced: Bool,
    showsGenerationSpeed: Bool = false,
    generationStats: GenerationStats? = nil,
    collapsedStatus: String? = nil,
    collapsedPreviewLines: Int = 0,
    dimmedContent: Bool = false,
    initiallyExpanded: Bool = false,
    italicContent: Bool = false,
    markdownAppearance: AppearanceSettings? = nil,
    renderImages: Bool = true,
    expandedMaxHeight: CGFloat? = nil,
    isStreaming: Bool = false,
    compact: Bool = false,
    onDelete: (() -> Void)? = nil,
    onTogglePlayback: (() -> Void)? = nil,
    isPlaying: Bool = false
  ) {
    self.title = title
    self.systemImage = systemImage
    self.content = content
    self.monospaced = monospaced
    self.showsGenerationSpeed = showsGenerationSpeed
    self.generationStats = generationStats
    self.collapsedStatus = compact ? nil : collapsedStatus
    self.collapsedPreviewLines = compact ? 0 : max(0, collapsedPreviewLines)
    self.dimmedContent = dimmedContent
    self.initiallyExpanded = !compact && initiallyExpanded
    self.italicContent = italicContent
    self.markdownAppearance = markdownAppearance
    self.renderImages = renderImages
    self.expandedMaxHeight = expandedMaxHeight
    self.isStreaming = isStreaming
    self.compact = compact
    self.onDelete = onDelete
    self.onTogglePlayback = onTogglePlayback
    self.isPlaying = isPlaying
    self._expanded = State(initialValue: !compact && initiallyExpanded)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 0) {
        Button {
          withAnimation(.snappy(duration: 0.18)) { expanded.toggle() }
        } label: {
          HStack(spacing: 8) {
            Image(systemName: systemImage)
              .imageScale(.small)
              .foregroundStyle(.secondary)
            Text(compact && isStreaming ? "Thinking…" : title)
              .font(compact ? .caption : .caption.weight(.semibold))
              .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            if showsGenerationSpeed {
              ReasoningSpeedLabel(content: content, isStreaming: isStreaming, stats: generationStats)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            }
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
              .imageScale(.small)
              .foregroundStyle(.tertiary)
          }
          .padding(.horizontal, compact ? 0 : 10)
          .padding(.vertical, 7)
          .frame(minHeight: compact ? 44 : nil)
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(expanded ? "Collapse" : "Expand") \(title)")
        if let onTogglePlayback {
          Button(action: onTogglePlayback) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
              .font(.caption)
              .frame(width: 44, height: 32)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .foregroundStyle(.tint)
          .accessibilityLabel("\(isPlaying ? "Pause" : "Play") \(title)")
        }
      }
      if !expanded, let collapsedStatus {
        Divider().opacity(0.4)
        Text(collapsedStatus)
          .font(.caption.italic())
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
      } else if !expanded, collapsedPreviewLines > 0 {
        Divider().opacity(0.4)
        let lines = ThinkingPreview.lines(
          content, count: collapsedPreviewLines,
          width: max(
            1,
            Int(
              previewWidth
                / (UIFont.preferredFont(forTextStyle: .caption1).pointSize * 0.65))))
        VStack(alignment: .leading, spacing: 2) {
          ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
            Text(line)
              .font(.system(.caption, design: .monospaced))
              .italic()
              .foregroundStyle(.secondary)
              .opacity(Double(index + 1) / Double(lines.count))
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onGeometryChange(for: CGFloat.self) {
          $0.size.width
        } action: {
          previewWidth = $0
        }
      } else if expanded {
        Divider().opacity(0.4)
        let textStyle = MetaSectionTextStyle(
          monospaced: monospaced, dimmed: dimmedContent, italic: italicContent,
          markdownAppearance: markdownAppearance, renderImages: renderImages)
        if let expandedMaxHeight {
          ScrollingMetaSectionContent(
            content: content, isStreaming: isStreaming,
            maxHeight: expandedMaxHeight, style: textStyle)
        } else {
          MetaSectionText(content: content, style: textStyle)
            .equatable()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
      }
    }
    .background(.thinMaterial.opacity(compact && !expanded ? 0 : 0.55))
    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .stroke(.secondary.opacity(compact ? 0 : 0.18), lineWidth: 0.5)
    )
    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    .contextMenu {
      Button {
        UIPasteboard.general.string = content
      } label: {
        Label("Copy \(title)", systemImage: "doc.on.doc")
      }
      if let onDelete {
        Divider()
        Button(role: .destructive, action: onDelete) {
          Label("Delete \(title)", systemImage: "trash")
        }
      }
    } preview: {
      Color.clear
        .frame(width: 1, height: 1)
        .accessibilityHidden(true)
    }
    .onChange(of: initiallyExpanded) { _, expandedByDefault in
      expanded = expandedByDefault
    }
  }
}

private struct InlineReasoningText: View {
  @Environment(\.messageActivityExpandedReasoning) private var revealReasoning
  @Environment(\.isFullChatScreenshotRendering) private var isFullChatScreenshotRendering
  let content: String
  let initiallyExpanded: Bool
  let isStreaming: Bool
  let style: MetaSectionTextStyle
  var onDelete: (() -> Void)?
  @State private var expanded = false

  private var preview: String {
    content.prefix(400).split(separator: "\n", omittingEmptySubsequences: false)
      .prefix(6).joined(separator: "\n")
  }

  private var isLong: Bool { !content.dropFirst(400).isEmpty || preview != content }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if expanded || isFullChatScreenshotRendering || !isLong {
        ScrollingMetaSectionContent(
          content: content, isStreaming: isStreaming, maxHeight: 240, style: style
        )
        .onTapGesture { if isLong { expanded = false } }
      } else {
        Button {
          expanded = true
        } label: {
          (Text(preview) + Text(" …").foregroundColor(.accentColor))
            .font(.callout.italic())
            .foregroundStyle(.secondary)
            .streamingTextReveal(preview)
            .environment(\.isStreamingResponse, isStreaming)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Read full reasoning")
      }
    }
    .contextMenu {
      Button("Copy Reasoning") { UIPasteboard.general.string = content }
      if let onDelete { Button("Delete Reasoning", role: .destructive, action: onDelete) }
    }
    .onChange(of: initiallyExpanded, initial: true) { _, reveal in
      if reveal { expanded = true }
    }
    .onChange(of: revealReasoning, initial: true) { _, reveal in
      if reveal { expanded = true }
    }
  }
}

private struct ReasoningSpeedLabel: View {
  let content: String
  let isStreaming: Bool
  let stats: GenerationStats?
  @State private var rate = ReasoningGenerationRate()

  private var label: String {
    if let stats, let speed = stats.tokensPerSecond {
      return ModelUsageFormat.speed(speed, estimated: stats.tokensEstimated)
    }
    return rate.tokensPerSecond.map { ModelUsageFormat.speed($0, estimated: true) } ?? "— tok/s"
  }

  var body: some View {
    Text(label)
      .onChange(of: content, initial: true) { _, text in
        if isStreaming { rate.observe(characterCount: text.count, at: Date()) }
      }
      .onChange(of: isStreaming) { _, streaming in
        if streaming {
          rate = ReasoningGenerationRate()
          rate.observe(characterCount: content.count, at: Date())
        }
      }
  }
}

private struct MetaSectionTextStyle: Equatable {
  var monospaced: Bool
  var dimmed: Bool
  var italic: Bool
  var markdownAppearance: AppearanceSettings?
  var renderImages: Bool
}

/// Equatable at the text boundary so tail updates do not even invoke the
/// Markdown parser or rebuild the platform text views for the settled history.
private struct MetaSectionText: View, Equatable {
  let content: String
  var style: MetaSectionTextStyle
  var rendersMarkdown: Bool = true

  var body: some View {
    if rendersMarkdown, let appearance = style.markdownAppearance,
      MarkdownParser.mayContainMarkdown(content)
    {
      MarkdownContentView(
        text: content, appearance: appearance,
        allowsTextSelection: true,
        foregroundStyle: style.dimmed ? Color.secondary : nil,
        renderImages: style.renderImages,
        italic: style.italic)
    } else {
      Text(content)
        .font(plainTextFont.italicizedIf(style.italic))
        .foregroundStyle(style.dimmed ? Color.secondary : Color.primary)
        .textSelection(.enabled)
        .streamingTextReveal(content)
    }
  }

  private var plainTextFont: Font {
    if !rendersMarkdown, let appearance = style.markdownAppearance {
      return appearance.assistantFontFamily.swiftUIFont(size: appearance.fontSize)
    }
    return style.monospaced ? .system(.footnote, design: .monospaced) : .callout
  }
}

/// Keeps expanded metadata within the chat while allowing long content to scroll.
private struct BoundedMetaSectionContent<Content: View>: View {
  let maxHeight: CGFloat
  let content: Content
  @State private var contentHeight: CGFloat

  init(maxHeight: CGFloat, @ViewBuilder content: () -> Content) {
    self.maxHeight = maxHeight
    self.content = content()
    _contentHeight = State(initialValue: maxHeight)
  }

  var body: some View {
    ScrollView(.vertical) {
      content
        .onGeometryChange(for: CGFloat.self) {
          $0.size.height
        } action: {
          contentHeight = $0
        }
    }
    .frame(height: min(maxHeight, contentHeight))
  }
}

private struct ScrollingMetaSectionContent: View {
  let content: String
  let isStreaming: Bool
  let maxHeight: CGFloat
  let style: MetaSectionTextStyle

  @State private var buffer: ReasoningRenderBuffer

  init(content: String, isStreaming: Bool, maxHeight: CGFloat, style: MetaSectionTextStyle) {
    self.content = content
    self.isStreaming = isStreaming
    self.maxHeight = maxHeight
    self.style = style
    _buffer = State(initialValue: ReasoningRenderBuffer(content, isStreaming: isStreaming))
  }

  var body: some View {
    BoundedMetaSectionContent(maxHeight: maxHeight) {
      VStack(alignment: .leading, spacing: 0) {
        if !buffer.settledText.isEmpty {
          MetaSectionText(content: buffer.settledText, style: style)
            .equatable()
            .environment(\.isStreamingResponse, false)
        }
        if !buffer.tail.isEmpty {
          // The tail can start inside a Markdown construct. Show it verbatim
          // until consolidation parses it together with the preceding text.
          MetaSectionText(content: buffer.tail, style: style, rendersMarkdown: false)
            .equatable()
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 12)
      .padding(.vertical, 10)
    }
    .environment(\.isStreamingResponse, isStreaming)
    .onChange(of: content) { _, text in
      buffer.update(text, isStreaming: isStreaming)
    }
    .onChange(of: isStreaming) { _, streaming in
      buffer.update(content, isStreaming: streaming)
    }
    .task(id: isStreaming) {
      guard isStreaming else { return }
      while !Task.isCancelled {
        do {
          try await Task.sleep(for: ReasoningRenderBuffer.consolidationInterval)
        } catch {
          return
        }
        if !buffer.tail.isEmpty { buffer.consolidateCompletedParagraphs() }
      }
    }
  }
}

private struct VoiceRecordingPlaybackButton: View {
  @EnvironmentObject private var ttsPlayer: TTSPlayer

  let message: ChatMessage

  private var isCurrent: Bool {
    ttsPlayer.currentMessageID == message.id && ttsPlayer.currentRole == .user
  }

  private var isPlaying: Bool {
    isCurrent && ttsPlayer.isSpeaking && !ttsPlayer.isPaused
  }

  private var systemImage: String {
    isPlaying ? "pause.circle.fill" : "play.circle.fill"
  }

  private var title: String {
    if isPlaying { return "Pause recording" }
    if isCurrent && ttsPlayer.isPaused { return "Resume recording" }
    return "Play recording"
  }

  var body: some View {
    Button {
      ttsPlayer.toggleRecordingPlayback(for: message, title: "User Recording")
    } label: {
      HStack(spacing: 8) {
        Image(systemName: systemImage)
          .font(.system(size: 30, weight: .semibold))
          .symbolRenderingMode(.hierarchical)
        Text(title)
          .font(.callout.weight(.semibold))
      }
      .padding(.vertical, 6)
      .padding(.horizontal, 8)
      .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .buttonStyle(.borderless)
    .foregroundStyle(Color.accentColor)
    .accessibilityLabel(title)
  }
}

extension EnvironmentValues {
  @Entry var messageActivityIsGrouped = false
  @Entry var messageActivityExpandedReasoning = false
}

struct MessageActivityGroup<Content: View>: View {
  @Environment(\.messageActivityIsGrouped) private var alreadyGrouped
  @Environment(\.isFullChatScreenshotRendering) private var isFullChatScreenshotRendering
  var enabled = true
  var summary = MessageActivitySummary()
  var isLive = false
  var showsActivityPreview = false
  var forceExpanded = false
  @ViewBuilder var content: () -> Content
  @State private var expanded = false
  @State private var revealReasoning = false

  private var isExpanded: Bool { expanded || forceExpanded || isFullChatScreenshotRendering }

  var body: some View {
    if !enabled || alreadyGrouped {
      content()
    } else {
      VStack(alignment: .leading, spacing: 0) {
        DisclosureGroup(
          isExpanded: Binding(
            get: { isExpanded },
            set: {
              expanded = $0
              revealReasoning = false
            }
          )
        ) {
          if expanded || forceExpanded || isFullChatScreenshotRendering {
            if isFullChatScreenshotRendering {
              VStack(alignment: .leading, spacing: 0, content: content)
                .environment(\.messageActivityIsGrouped, true)
            } else {
              ActivityScrollView(content: content)
                .environment(\.messageActivityIsGrouped, true)
                .activityScrollFrame()
            }
          }
        } label: {
          TimelineView(
            .animation(
              minimumInterval: 1,
              paused: !isLive || summary.timings.allSatisfy { $0?.finishedAt != nil }
            )
          ) { context in
            HStack(spacing: 4) {
              Text(activityTitle(now: context.date))
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
              if summary.failedCount > 0 {
                Text("· \(summary.failedCount) failed").foregroundStyle(Color.red)
              }
              if showsActivityPreview {
                if let duration = summary.toolDuration(isLive: isLive, now: context.date) {
                  Text(duration).foregroundStyle(.tertiary).fixedSize()
                }
              } else {
                ReasoningSpeedLabel(
                  content: summary.reasoning, isStreaming: isLive, stats: summary.stats
                )
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
                .fixedSize()
              }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(minHeight: 44, alignment: .leading)
          }
          .frame(maxWidth: .infinity)
          .layoutPriority(1)
        }
        .disclosureGroupStyle(ActivityDisclosureStyle())
        if !showsActivityPreview, isLive, !isExpanded, !summary.reasoningPreview.isEmpty || !summary.lastTool.isEmpty {
          Button {
            revealReasoning = true
            expanded = true
          } label: {
            VStack(alignment: .leading, spacing: 2) {
              if !summary.reasoningPreview.isEmpty {
                Text(summary.reasoningPreview)
                  .streamingTextReveal(summary.reasoning)
                  .environment(\.isStreamingResponse, isLive)
                  .lineLimit(summary.lastTool.isEmpty ? 3 : 2)
              }
              if !summary.lastTool.isEmpty {
                Text(summary.lastTool).lineLimit(1)
              }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Read latest activity and reasoning")
        }
      }
      .environment(\.messageActivityExpandedReasoning, revealReasoning)
    }
  }

  private func activityTitle(now: Date) -> String {
    guard showsActivityPreview else { return summary.title(isLive: isLive, now: now) }
    if !summary.latestPreview.isEmpty { return summary.latestPreview }
    if summary.timings.isEmpty { return "Activity" }
    return summary.timings.count == 1 ? "1 tool call" : "\(summary.timings.count) tool calls"
  }
}

private struct ToolCallRow: View {
  let entry: ToolEntry
  let activity: String?
  /// Applies an edited tool block back onto the message. Nil while the response
  /// is still streaming, or when the message itself is not editable.
  var onEdit: ((String) -> Void)? = nil
  var onDelete: (() -> Void)? = nil
  @State private var expanded = false
  @State private var previewDocument: ToolPreviewDocument?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Button {
        withAnimation(.snappy(duration: 0.18)) { expanded.toggle() }
      } label: {
        HStack(spacing: 8) {
          if entry.hasError {
            Image(systemName: "exclamationmark.circle")
              .foregroundStyle(Color.red)
          }
          VStack(alignment: .leading, spacing: 2) {
            Text(entry.preview)
              .font(.subheadline)
              .foregroundStyle(entry.hasError ? Color.red : Color.secondary)
              .lineLimit(1)
            if let activity {
              Text(activity)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
          .layoutPriority(1)
          Spacer(minLength: 0)
          Image(systemName: expanded ? "chevron.down" : "chevron.right")
            .imageScale(.small)
            .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityValue(expanded ? "Expanded" : "Collapsed")
      .accessibilityHint("Show or hide tool input and output")
      if expanded {
        Divider().opacity(0.4)
        BoundedMetaSectionContent(maxHeight: 240) {
          VStack(alignment: .leading, spacing: 8) {
            toolSection(label: "Input", value: entry.params, emptyText: "(no input)")
            toolSection(label: "Output", value: entry.body, emptyText: "(no output)")
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 12)
          .padding(.vertical, 10)
        }
        .background(.thinMaterial.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
      }
    }
    .sheet(item: $previewDocument) { document in
      MessageTextSelectionSheet(
        title: document.title,
        text: document.text,
        initialFontSize: 13,
        initialLineSpacing: 2,
        fontFamily: .monospaced,
        isEditable: document.isEditable,
        onSave: document.isEditable ? onEdit : nil)
    }
    .contentShape(Rectangle())
    .contextMenu {
      toolContextMenu()
    } preview: {
      Color.clear
        .frame(width: 1, height: 1)
        .accessibilityHidden(true)
    }
  }

  @ViewBuilder
  private func toolContextMenu() -> some View {
    Button {
      UIPasteboard.general.string = entry.copyText
    } label: {
      Label("Copy Tool Call", systemImage: "doc.on.doc")
    }
    if !entry.params.isEmpty {
      Button {
        UIPasteboard.general.string = entry.params
      } label: {
        Label("Copy Input", systemImage: "arrow.down.doc")
      }
    }
    if Self.hasVisibleContent(entry.body) {
      Button {
        UIPasteboard.general.string = entry.body
      } label: {
        Label("Copy Output", systemImage: "arrow.up.doc")
      }
    }

    Divider()

    Button {
      previewDocument = ToolPreviewDocument(
        title: entry.name,
        text: entry.rawBlock,
        isEditable: onEdit != nil)
    } label: {
      Label(
        onEdit == nil ? "View Tool Call" : "Edit Tool Call",
        systemImage: onEdit == nil ? "text.cursor" : "square.and.pencil")
    }
    if Self.hasVisibleContent(entry.body) {
      Button {
        previewDocument = ToolPreviewDocument(title: "Output", text: entry.body)
      } label: {
        Label("View Output", systemImage: "doc.text.magnifyingglass")
      }
    }
    if let onDelete {
      Divider()
      Button(role: .destructive, action: onDelete) {
        Label("Delete Tool Call", systemImage: "trash")
      }
    }
  }

  @ViewBuilder
  private func toolSection(label: String, value: String, emptyText: String) -> some View {
    let hasValue = Self.hasVisibleContent(value)
    let byteCount = value.utf8.count
    let isLarge = byteCount > Self.largeValueThreshold
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        Text(label)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        if hasValue, isLarge {
          Text(Self.sizeLabel(byteCount: byteCount))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.tertiary)
        }
        Spacer(minLength: 8)
        if hasValue, isLarge {
          Button {
            previewDocument = ToolPreviewDocument(title: label, text: value)
          } label: {
            Image(systemName: "doc.text.magnifyingglass")
          }
          .buttonStyle(.borderless)
          .help("View full \(label.lowercased())")

          Button {
            UIPasteboard.general.string = value
          } label: {
            Image(systemName: "doc.on.doc")
          }
          .buttonStyle(.borderless)
          .help("Copy \(label.lowercased())")
        }
      }

      if !hasValue {
        Text(emptyText)
          .font(.system(.footnote, design: .monospaced))
          .foregroundStyle(Color.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
      } else if isLarge {
        Text(Self.previewText(for: value))
          .font(.system(.footnote, design: .monospaced))
          .foregroundStyle(Color.secondary)
          .lineLimit(Self.previewLineLimit)
          .truncationMode(.tail)
          .frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
      } else {
        Text(value)
          .font(.system(.footnote, design: .monospaced))
          .foregroundStyle(Color.primary)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private static let largeValueThreshold = 12_000
  private static let previewCharacterLimit = 4_000
  private static let previewLineLimit = 80

  private static func hasVisibleContent(_ value: String) -> Bool {
    value.contains { !$0.isWhitespace }
  }

  private static func sizeLabel(byteCount: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
  }

  private static func previewText(for value: String) -> String {
    var output = ""
    var characterCount = 0
    var lineCount = 0
    var index = value.startIndex

    while index < value.endIndex,
      characterCount < previewCharacterLimit,
      lineCount < previewLineLimit
    {
      let character = value[index]
      output.append(character)
      characterCount += 1
      value.formIndex(after: &index)
      if character == "\n" {
        lineCount += 1
      }
    }

    if index < value.endIndex {
      if !output.hasSuffix("\n") {
        output.append("\n")
      }
      output.append("...")
    }
    return output
  }
}

private struct ToolPreviewDocument: Identifiable {
  let id = UUID()
  let title: String
  let text: String
  var isEditable: Bool = false
}

struct ToolEntry: Identifiable, Sendable {
  let id: String
  let name: String
  let params: String
  let preview: String
  let body: String
  let systemImage: String
  /// Verbatim slice of the message this entry was parsed from, so edits can be
  /// written back into the message without touching the surrounding text.
  let rawBlock: String

  var hasError: Bool { body.hasPrefix("Error:") }

  var copyText: String {
    let header = params.isEmpty ? "\(name) tool:" : "\(name) tool (\(params)):"
    return body.isEmpty ? header : "\(header)\n\(body)"
  }
}

enum ToolCallParser {
  static func parse(_ text: String) -> [ToolEntry] {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }

    var entries: [ToolEntry] = []
    var currentHeader: String? = nil
    var currentBody: [String] = []
    var currentRawLines: [String] = []

    func flush() {
      guard let header = currentHeader else { return }
      let body = currentBody.joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if let entry = makeEntry(
        index: entries.count,
        header: header,
        body: body,
        rawBlock: currentRawLines.joined(separator: "\n"))
      {
        entries.append(entry)
      }
      currentHeader = nil
      currentBody.removeAll()
      currentRawLines.removeAll()
    }

    for line in trimmed.components(separatedBy: "\n") {
      if isToolHeader(line) {
        flush()
        currentHeader = line.trimmingCharacters(in: .whitespaces)
        currentRawLines.append(line)
      } else if currentHeader != nil {
        currentBody.append(line)
        currentRawLines.append(line)
      }
    }
    flush()
    return entries
  }

  private static func isToolHeader(_ line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard trimmed.hasSuffix(":") else { return false }
    let stem = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
    guard let toolRange = stem.range(of: " tool", options: [.caseInsensitive]) else {
      return false
    }
    let name = String(stem[..<toolRange.lowerBound]).trimmingCharacters(in: .whitespaces)
    let suffix = String(stem[toolRange.upperBound...]).trimmingCharacters(in: .whitespaces)
    return !name.isEmpty && (suffix.isEmpty || (suffix.hasPrefix("(") && suffix.hasSuffix(")")))
  }

  private static func makeEntry(
    index: Int,
    header: String,
    body: String,
    rawBlock: String
  ) -> ToolEntry? {
    guard let toolRange = header.range(of: " tool", options: [.caseInsensitive]) else {
      return nil
    }
    let name = String(header[..<toolRange.lowerBound])
      .trimmingCharacters(in: .whitespaces)
    let after = String(header[toolRange.upperBound...])
      .trimmingCharacters(in: CharacterSet(charactersIn: " \t:"))
    var params = ""
    if after.hasPrefix("(") && after.hasSuffix(")") {
      params = String(after.dropFirst().dropLast())
    } else if !after.isEmpty {
      params = after
    }
    return ToolEntry(
      id: "\(index):\(header)",
      name: name.isEmpty ? "Tool" : name,
      params: params,
      preview: preview(name: name, params: params),
      body: body,
      systemImage: icon(for: name),
      rawBlock: rawBlock
    )
  }

  private static func preview(name: String, params: String) -> String {
    var name = name
    var input = params
    // Older web tools stored a single labeled value instead of a JSON object.
    if let label = input.range(of: #"^[A-Za-z_][A-Za-z0-9_]*:\s+"#, options: .regularExpression) {
      input.removeSubrange(label)
    }
    var value = try? JSONDecoder().decode(JSONValue.self, from: Data(input.utf8))
    if name == ToolProxy.callName || name == "call_tool",
      let arguments = value?.objectValue, let target = arguments["name"]?.stringValue
    {
      name = target
      value = arguments["arguments"] ?? arguments["parameters"] ?? .object([:])
    }
    let values = (value.map(previewValues) ?? input)
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return name + (values.isEmpty ? "" : " · " + String(values.prefix(120)))
  }

  private static func previewValues(_ value: JSONValue) -> String {
    switch value {
    case .object(let object):
      return object.keys.sorted().compactMap { object[$0].map(previewValues) }
        .filter { !$0.isEmpty }.joined(separator: " ")
    case .array(let array):
      return array.map(previewValues).filter { !$0.isEmpty }.joined(separator: " ")
    default:
      return value.coercedStringValue
    }
  }

  private static func icon(for name: String) -> String {
    if name.lowercased().hasPrefix("github") {
      return "arrow.triangle.branch"
    }
    if AgentProcessTools.isAgentTool(name.lowercased()) {
      return "person.2"
    }
    switch name.lowercased() {
    case "date & time": return "clock"
    case "location": return "location"
    case "weather": return "cloud.sun"
    case "web search": return "magnifyingglass"
    case "todo": return "checklist"
    case "files": return "folder"
    case "clipboard": return "doc.on.clipboard"
    case "alarms": return "alarm"
    case "reminders": return "bell"
    case "webxdc apps": return "square.grid.2x2"
    case "memory": return "brain"
    default: return "wrench.and.screwdriver"
    }
  }
}

struct MarkdownContentView: View {
  let blocks: [MarkdownBlock]
  let appearance: AppearanceSettings
  let fontFamily: AppearanceFontFamily
  let allowsTextSelection: Bool
  let foregroundStyle: Color?
  let uiForegroundColor: UIColor?
  let renderImages: Bool
  let italic: Bool

  init(
    text: String,
    appearance: AppearanceSettings = .defaults,
    fontFamily: AppearanceFontFamily? = nil,
    allowsTextSelection: Bool = true,
    foregroundStyle: Color? = nil,
    uiForegroundColor: UIColor? = nil,
    renderImages: Bool = true,
    italic: Bool = false
  ) {
    self.blocks = MarkdownParser.blocks(from: text)
    self.appearance = appearance
    self.fontFamily = fontFamily ?? appearance.assistantFontFamily
    self.allowsTextSelection = allowsTextSelection
    self.foregroundStyle = foregroundStyle
    self.uiForegroundColor = uiForegroundColor
    self.renderImages = renderImages
    self.italic = italic
  }

  init(
    blocks: [MarkdownBlock],
    appearance: AppearanceSettings = .defaults,
    fontFamily: AppearanceFontFamily? = nil,
    allowsTextSelection: Bool = true,
    foregroundStyle: Color? = nil,
    uiForegroundColor: UIColor? = nil,
    renderImages: Bool = true,
    italic: Bool = false
  ) {
    self.blocks = blocks
    self.appearance = appearance
    self.fontFamily = fontFamily ?? appearance.assistantFontFamily
    self.allowsTextSelection = allowsTextSelection
    self.foregroundStyle = foregroundStyle
    self.uiForegroundColor = uiForegroundColor
    self.renderImages = renderImages
    self.italic = italic
  }

  var body: some View {
    VStack(alignment: .leading, spacing: appearance.markdownMetric(10)) {
      ForEach(blocks) { block in
        let bouncesAsBlock = switch block.kind {
        case .bulletList, .orderedList, .taskList: false
        default: true
        }
        blockView(block)
          .messageSelectionOrder(block.id)
          .streamingResponseTail(block.id == blocks.last?.id)
          .messageScrollBounce(enabled: bouncesAsBlock)
      }
    }
    .environment(\.markdownRenderImages, renderImages)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder private func blockView(_ block: MarkdownBlock) -> some View {
    switch block.kind {
    case .heading(let level, let value):
      MarkdownInlineText(
        value: value,
        appearance: appearance,
        font: headingFont(level: level),
        uiFont: headingUIFont(level: level),
        allowsTextSelection: allowsTextSelection,
        foregroundStyle: foregroundStyle,
        uiForegroundColor: uiForegroundColor,
        italic: italic
      )
      .transformEnvironment(\.messageSelectionLocation) { $0.heading = level }
      .fixedSize(horizontal: false, vertical: true)
    case .text(let value):
      MarkdownInlineText(
        value: value,
        appearance: appearance,
        font: fontFamily.swiftUIFont(size: appearance.fontSize),
        uiFont: fontFamily.uiFont(size: appearance.fontSize),
        allowsTextSelection: allowsTextSelection,
        foregroundStyle: bodyForegroundStyle,
        uiForegroundColor: bodyUIForegroundColor,
        italic: italic
      )
      .fixedSize(horizontal: false, vertical: true)
    case .blockquote(let value):
      BlockquoteView(
        text: value,
        appearance: appearance,
        fontFamily: fontFamily,
        allowsTextSelection: allowsTextSelection,
        italic: italic)
    case .horizontalRule:
      MarkdownHorizontalRuleView(appearance: appearance)
    case .code(let language, let code):
      CodeBlockView(
        language: language,
        code: code,
        appearance: appearance,
        allowsTextSelection: allowsTextSelection)
    case .mermaid(let source):
      MermaidBlockView(
        source: source,
        appearance: appearance,
        allowsTextSelection: allowsTextSelection)
    case .table(let headers, let rows, let alignments):
      MarkdownTableView(
        headers: headers,
        rows: rows,
        alignments: alignments,
        appearance: appearance,
        fontFamily: fontFamily,
        allowsTextSelection: allowsTextSelection,
        foregroundStyle: bodyForegroundStyle,
        uiForegroundColor: bodyUIForegroundColor,
        italic: italic
      )
    case .taskList(let items):
      TaskListView(
        items: items,
        appearance: appearance,
        fontFamily: fontFamily,
        allowsTextSelection: allowsTextSelection,
        foregroundStyle: bodyForegroundStyle,
        uiForegroundColor: bodyUIForegroundColor,
        italic: italic)
    case .bulletList(let items):
      BulletListView(
        items: items,
        appearance: appearance,
        fontFamily: fontFamily,
        allowsTextSelection: allowsTextSelection,
        foregroundStyle: bodyForegroundStyle,
        uiForegroundColor: bodyUIForegroundColor,
        italic: italic)
    case .orderedList(let items):
      OrderedListView(
        items: items,
        appearance: appearance,
        fontFamily: fontFamily,
        allowsTextSelection: allowsTextSelection,
        foregroundStyle: bodyForegroundStyle,
        uiForegroundColor: bodyUIForegroundColor,
        italic: italic)
    case .footnotes(let items):
      FootnotesView(
        items: items,
        appearance: appearance,
        fontFamily: fontFamily,
        allowsTextSelection: allowsTextSelection,
        foregroundStyle: bodyForegroundStyle,
        uiForegroundColor: bodyUIForegroundColor,
        italic: italic)
    }
  }

  // Body copy is dimmed by default so headings and bold runs stand out; an
  // explicit caller-provided color (e.g. a blockquote's secondary tint) wins.
  private var bodyForegroundStyle: Color { foregroundStyle ?? markdownBodyColor }
  private var bodyUIForegroundColor: UIColor { uiForegroundColor ?? markdownBodyUIColor }

  private func headingMetrics(level: Int) -> (scale: Double, heavy: Bool) {
    let clampedLevel = min(max(level, 1), 6)
    let scale: Double =
      switch clampedLevel {
      case 1: 1.55
      case 2: 1.32
      case 3: 1.16
      case 4: 1.04
      case 5: 0.96
      default: 0.88
      }
    return (scale, clampedLevel == 1)
  }

  private func headingFont(level: Int) -> Font {
    let metrics = headingMetrics(level: level)
    return fontFamily.swiftUIFont(size: appearance.fontSize * metrics.scale)
      .weight(metrics.heavy ? .bold : .semibold)
  }

  private func headingUIFont(level: Int) -> UIFont {
    let metrics = headingMetrics(level: level)
    return fontFamily.uiFont(size: appearance.fontSize * metrics.scale)
      .withWeight(metrics.heavy ? .bold : .semibold)
  }
}

private struct MarkdownHorizontalRuleView: View {
  let appearance: AppearanceSettings

  var body: some View {
    Rectangle()
      .fill(Color.secondary.opacity(0.5))
      .frame(height: max(CGFloat(0.5), appearance.markdownMetric(0.75)))
      .frame(maxWidth: .infinity)
      .padding(.vertical, appearance.markdownMetric(7))
      .accessibilityHidden(true)
  }
}

private struct MarkdownInlineText: View {
  @Environment(\.markdownRenderImages) private var renderMarkdownImages

  let value: String
  let appearance: AppearanceSettings
  let font: Font
  let uiFont: UIFont
  let allowsTextSelection: Bool
  var textAlignment: TextAlignment = .leading
  var foregroundStyle: Color? = nil
  var uiForegroundColor: UIColor? = nil
  var strikethrough: Bool = false
  var allowsJustification: Bool = true
  var allowsPlatformTextView: Bool = true
  var italic: Bool = false

  var body: some View {
    let segments = renderMarkdownImages ? MarkdownInlineImageScanner.segments(in: value) : []
    if renderMarkdownImages && segments.containsImage {
      MarkdownInlineSegmentedText(
        segments: segments,
        appearance: appearance,
        font: font,
        uiFont: uiFont,
        allowsTextSelection: allowsTextSelection,
        textAlignment: textAlignment,
        foregroundStyle: foregroundStyle,
        uiForegroundColor: uiForegroundColor,
        strikethrough: strikethrough,
        allowsJustification: allowsJustification,
        allowsPlatformTextView: allowsPlatformTextView,
        italic: italic)
    } else {
      MarkdownPlainInlineText(
        value: value,
        appearance: appearance,
        font: font,
        uiFont: uiFont,
        allowsTextSelection: allowsTextSelection,
        textAlignment: textAlignment,
        foregroundStyle: foregroundStyle,
        uiForegroundColor: uiForegroundColor,
        strikethrough: strikethrough,
        allowsJustification: allowsJustification,
        allowsPlatformTextView: allowsPlatformTextView,
        italic: italic)
    }
  }
}

private struct MarkdownInlineSegmentedText: View {
  let segments: [MarkdownInlineSegment]
  let appearance: AppearanceSettings
  let font: Font
  let uiFont: UIFont
  let allowsTextSelection: Bool
  let textAlignment: TextAlignment
  let foregroundStyle: Color?
  let uiForegroundColor: UIColor?
  let strikethrough: Bool
  let allowsJustification: Bool
  let allowsPlatformTextView: Bool
  let italic: Bool

  var body: some View {
    VStack(alignment: frameAlignment, spacing: appearance.markdownMetric(6)) {
      ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
        switch segment {
        case .text(let text):
          if !text.trimmingCharacters(in: .newlines).isEmpty {
            MarkdownPlainInlineText(
              value: text,
              appearance: appearance,
              font: font,
              uiFont: uiFont,
              allowsTextSelection: allowsTextSelection,
              textAlignment: textAlignment,
              foregroundStyle: foregroundStyle,
              uiForegroundColor: uiForegroundColor,
              strikethrough: strikethrough,
              allowsJustification: allowsJustification,
              allowsPlatformTextView: allowsPlatformTextView,
              italic: italic
            )
            .frame(maxWidth: .infinity, alignment: swiftUIAlignment)
            .messageSelectionOrder(index)
            .transformEnvironment(\.messageSelectionLocation) { if index != 0 { $0.prefix = "" } }
            .streamingResponseTail(index == segments.count - 1)
          }
        case .image(let image):
          MarkdownImageView(image: image, appearance: appearance)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
  }

  private var frameAlignment: HorizontalAlignment {
    switch textAlignment {
    case .center: return .center
    case .trailing: return .trailing
    default: return .leading
    }
  }

  private var swiftUIAlignment: Alignment {
    switch textAlignment {
    case .center: return .center
    case .trailing: return .trailing
    default: return .leading
    }
  }
}

private struct MarkdownPlainInlineText: View {
  @Environment(\.isFullChatScreenshotRendering) private var isFullChatScreenshotRendering
  @Environment(\.inlineMessageSelection) private var inlineMessageSelection

  let value: String
  let appearance: AppearanceSettings
  let font: Font
  let uiFont: UIFont
  let allowsTextSelection: Bool
  var textAlignment: TextAlignment = .leading
  var foregroundStyle: Color? = nil
  var uiForegroundColor: UIColor? = nil
  var strikethrough: Bool = false
  var allowsJustification: Bool = true
  var allowsPlatformTextView: Bool = true
  var italic: Bool = false

  var body: some View {
    let justified = allowsJustification && appearance.justifyText && textAlignment.isLeading
    let containsLink = MarkdownInlineLinkScanner.containsLink(value)
    // Links are rendered through the UITextView-backed view so taps and
    // link long-presses are handled before the bubble background menu.
    if inlineMessageSelection != nil || (textAlignment.isLeading && allowsPlatformTextView
      && !isFullChatScreenshotRendering && (justified || containsLink))
    {
      let alignment: NSTextAlignment = switch textAlignment {
      case .leading where justified && allowsPlatformTextView: .justified
      case .center: .center
      case .trailing: .right
      default: .natural
      }
      JustifiedMarkdownTextView(
        content: .markdown(value),
        font: uiFont.italicizedIf(italic),
        lineSpacing: appearance.lineSpacing,
        alignment: alignment,
        allowsTextSelection: allowsTextSelection,
        allowsLinkInteraction: containsLink,
        foregroundColor: uiForegroundColor ?? .label,
        strikethrough: strikethrough
      )
      .alignmentGuide(.firstTextBaseline) { dimensions in
        dimensions[.top] + uiFont.ascender
      }
    } else {
      let effectiveFont = font.italicizedIf(italic)
      let attributed = attributedInlineMarkdown(value, strongFont: effectiveFont.bold())
      Text(attributed)
        .font(effectiveFont)
        .lineSpacing(CGFloat(appearance.lineSpacing))
        .multilineTextAlignment(textAlignment)
        .foregroundStyleIfPresent(foregroundStyle)
        .strikethrough(strikethrough, color: .secondary)
        .textSelectionIfEnabled(allowsTextSelection)
        .streamingTextReveal(String(attributed.characters))
    }
  }
}

private struct MarkdownImageView: View {
  let image: MarkdownInlineImage
  let appearance: AppearanceSettings

  var body: some View {
    if let url = image.url {
      MarkdownRemoteImageView(image: image, url: url, appearance: appearance)
    } else {
      MarkdownImageFailureView(image: image, appearance: appearance)
        .accessibilityLabel(accessibilityLabel)
    }
  }

  private var accessibilityLabel: String {
    image.altText.isEmpty ? "Markdown image" : image.altText
  }
}

private struct MarkdownRemoteImageView: View {
  let image: MarkdownInlineImage
  let url: URL
  let appearance: AppearanceSettings

  @StateObject private var loader = MarkdownRemoteImageLoader()
  @State private var imageSaveNotice: ToastNotice?
  @State private var showingFullscreenImage = false
  @State private var showingImageSizePicker = false

  var body: some View {
    Group {
      switch loader.phase {
      case .idle, .loading:
        MarkdownImagePlaceholderView()
      case .success(let uiImage, let data):
        Button {
          showingFullscreenImage = true
        } label: {
          Image(uiImage: uiImage)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: 320, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
          Button {
            showingImageSizePicker = true
          } label: {
            Label("Save as PNG…", systemImage: "square.and.arrow.down")
          }
        }
        .fullScreenCover(isPresented: $showingFullscreenImage) {
          MessageImageFullscreenView(image: uiImage, imageData: data)
        }
      case .failure:
        MarkdownImageFailureView(image: image, appearance: appearance)
      }
    }
    .task(id: url) {
      await loader.load(url)
    }
    .accessibilityLabel(accessibilityLabel)
    .toast($imageSaveNotice)
    .imageSizeConfirmationDialog(
      isPresented: $showingImageSizePicker,
      presenting: url,
      message: { _ in "Choose the resolution for the PNG image." },
      onSelect: { _, size in saveImage(size: size) },
      onCancel: {}
    )
  }

  private var accessibilityLabel: String {
    image.altText.isEmpty ? "Markdown image" : image.altText
  }

  private func saveImage(size: AttachmentImageSize) {
    Task {
      do {
        let data = try await loader.pngData(size: size)
        try await MessageAttachmentImage.saveImageDataToPhotoLibrary(data)
        await MainActor.run {
          imageSaveNotice = ToastNotice("Saved to Photos", style: .success)
        }
      } catch {
        await MainActor.run {
          imageSaveNotice = ToastNotice(error.imageSaveMessage)
        }
      }
    }
  }
}

private struct MarkdownImagePlaceholderView: View {
  var body: some View {
    ProgressView()
      .controlSize(.regular)
      .frame(maxWidth: .infinity, minHeight: 96)
      .background(Color.secondary.opacity(0.08))
      .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
      .overlay(border)
  }

  private var border: some View {
    RoundedRectangle(cornerRadius: 10, style: .continuous)
      .strokeBorder(.secondary.opacity(0.18), lineWidth: 1)
  }
}

private struct MarkdownImageFailureView: View {
  let image: MarkdownInlineImage
  let appearance: AppearanceSettings

  var body: some View {
    if let url = image.url {
      Link(destination: url) {
        HStack(spacing: appearance.markdownMetric(10)) {
          Image(systemName: "link")
            .font(.system(size: appearance.fontSize * 1.25, weight: .medium))
            .foregroundStyle(Color.accentColor)
            .frame(width: appearance.markdownMetric(34), height: appearance.markdownMetric(34))

          VStack(alignment: .leading, spacing: 2) {
            Text(image.altText.isEmpty ? "Open link" : image.altText)
              .font(.system(size: appearance.fontSize * 0.92, weight: .semibold))
              .foregroundStyle(.primary)
              .lineLimit(2)
            Text(image.source)
              .font(.system(size: max(10, appearance.fontSize * 0.76)))
              .foregroundStyle(Color.accentColor)
              .lineLimit(1)
              .truncationMode(.middle)
          }
        }
        .padding(.horizontal, appearance.markdownMetric(10))
        .padding(.vertical, appearance.markdownMetric(9))
        .frame(maxWidth: .infinity, minHeight: appearance.markdownMetric(58), alignment: .leading)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(border)
      }
      .buttonStyle(.plain)
    } else {
      HStack(spacing: appearance.markdownMetric(10)) {
        ZStack(alignment: .bottomTrailing) {
          Image(systemName: "photo")
            .font(.system(size: appearance.fontSize * 1.45, weight: .regular))
            .foregroundStyle(.secondary)
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: max(9, appearance.fontSize * 0.58), weight: .semibold))
            .foregroundStyle(.orange)
            .background(Circle().fill(Color(uiColor: .systemBackground)))
            .offset(x: 4, y: 3)
        }
        .frame(width: appearance.markdownMetric(34), height: appearance.markdownMetric(34))

        VStack(alignment: .leading, spacing: 2) {
          Text(image.altText.isEmpty ? "Image unavailable" : image.altText)
            .font(.system(size: appearance.fontSize * 0.92, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(2)
          Text(image.source)
            .font(.system(size: max(10, appearance.fontSize * 0.76)))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      .padding(.horizontal, appearance.markdownMetric(10))
      .padding(.vertical, appearance.markdownMetric(9))
      .frame(maxWidth: .infinity, minHeight: appearance.markdownMetric(58), alignment: .leading)
      .background(Color.secondary.opacity(0.08))
      .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
      .overlay(border)
    }
  }

  private var border: some View {
    RoundedRectangle(cornerRadius: 10, style: .continuous)
      .strokeBorder(.secondary.opacity(0.18), lineWidth: 1)
  }
}

@MainActor
final class MarkdownRemoteImageLoader: ObservableObject {
  enum Phase {
    case idle
    case loading
    case success(UIImage, Data)
    case failure
  }

  @Published private(set) var phase: Phase = .idle
  private var currentURL: URL?
  private var svgData: Data?

  func load(_ url: URL) async {
    if currentURL == url {
      switch phase {
      case .loading, .success:
        return
      case .idle, .failure:
        break
      }
    }

    currentURL = url
    svgData = nil
    phase = .loading

    do {
      let imageData = try await Self.imageDataAndDecodedImage(from: url)
      try Task.checkCancellation()
      guard currentURL == url else { return }
      svgData = imageData.svgData
      phase = .success(imageData.image, imageData.data)
    } catch is CancellationError {
      guard currentURL == url else { return }
      currentURL = nil
      phase = .idle
    } catch {
      guard currentURL == url else { return }
      phase = .failure
    }
  }

  func pngData(size: AttachmentImageSize) async throws -> Data {
    guard case .success(let preview, _) = phase else {
      throw MessageImageSaveError("This image could not be decoded.")
    }
    let image: UIImage
    if let svgData {
      image = try await SVGImageRenderer.render(svgData, maxDimension: size.maxDimension)
    } else {
      let pixels = CGSize(
        width: preview.size.width * preview.scale, height: preview.size.height * preview.scale)
      let scale = size.maxDimension.map { min(1, CGFloat($0) / max(pixels.width, pixels.height)) } ?? 1
      let target = CGSize(
        width: max(1, (pixels.width * scale).rounded()),
        height: max(1, (pixels.height * scale).rounded()))
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      image = UIGraphicsImageRenderer(size: target, format: format).image { _ in
        preview.draw(in: CGRect(origin: .zero, size: target))
      }
    }
    guard let data = image.pngData() else {
      throw MessageImageSaveError("This image could not be decoded.")
    }
    return data
  }

  private static func imageDataAndDecodedImage(from url: URL) async throws -> (
    data: Data, image: UIImage, svgData: Data?
  ) {
    let data: Data
    if let embedded = try MarkdownImageURL.embeddedData(from: url) {
      data = embedded
    } else {
      let (downloaded, response) = try await URLSession.shared.data(from: url)
      if let httpResponse = response as? HTTPURLResponse,
        !(200..<300).contains(httpResponse.statusCode)
      {
        throw MessageImageSaveError("The image could not be downloaded.")
      }
      data = downloaded
    }
    if let image = UIImage(data: data) {
      return (data, image, nil)
    }
    let image = try await SVGImageRenderer.render(data)
    guard let png = image.pngData() else {
      throw MessageImageSaveError("This image could not be decoded.")
    }
    return (png, image, data)
  }
}

private enum MarkdownInlineSegment: Equatable {
  case text(String)
  case image(MarkdownInlineImage)
}

extension [MarkdownInlineSegment] {
  fileprivate var containsImage: Bool {
    contains {
      if case .image = $0 { return true }
      return false
    }
  }
}

private struct MarkdownInlineImage: Equatable {
  let altText: String
  let source: String

  var url: URL? {
    MarkdownImageURL.url(from: source)
  }
}

private enum MarkdownInlineImageScanner {
  @MainActor private static var cachedSegments = RenderCache<String, [MarkdownInlineSegment]>(
    maximumCount: 128, maximumCost: 2 * 1_024 * 1_024)

  @MainActor
  static func segments(in value: String) -> [MarkdownInlineSegment] {
    guard value.contains("![") else { return [.text(value)] }
    if let cached = cachedSegments.value(for: value) { return cached }

    let chars = Array(value)
    var segments: [MarkdownInlineSegment] = []
    var textStart = 0
    var index = 0

    while index < chars.count {
      if let codeSpan = MarkdownInlineCodeSpan.span(in: chars, at: index) {
        index = codeSpan.end
        continue
      }

      guard let image = imageToken(in: chars, at: index) else {
        index += 1
        continue
      }

      appendText(chars, range: textStart..<index, to: &segments)
      segments.append(.image(image.value))
      index = image.end
      textStart = index
    }

    appendText(chars, range: textStart..<chars.count, to: &segments)
    let result = segments.isEmpty ? [.text(value)] : segments
    cachedSegments.insert(result, for: value, cost: value.utf8.count * 2 + result.count * 64)
    return result
  }

  private static func imageToken(in chars: [Character], at index: Int)
    -> (value: MarkdownInlineImage, end: Int)?
  {
    guard index + 1 < chars.count,
      chars[index] == "!",
      chars[index + 1] == "[",
      !isEscaped(chars, at: index),
      let altEnd = findImageAltEnd(in: chars, start: index + 2),
      altEnd + 1 < chars.count,
      chars[altEnd + 1] == "(",
      let destinationEnd = findImageDestinationEnd(in: chars, start: altEnd + 2)
    else {
      return nil
    }

    let alt = String(chars[(index + 2)..<altEnd])
    let destination = String(chars[(altEnd + 2)..<destinationEnd])
    guard let source = imageSource(from: destination) else { return nil }
    return (MarkdownInlineImage(altText: alt, source: source), destinationEnd + 1)
  }

  private static func appendText(
    _ chars: [Character],
    range: Range<Int>,
    to segments: inout [MarkdownInlineSegment]
  ) {
    guard !range.isEmpty else { return }
    segments.append(.text(String(chars[range])))
  }

  private static func imageSource(from destination: String) -> String? {
    let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    if trimmed.first == "<", let close = trimmed.firstIndex(of: ">") {
      let start = trimmed.index(after: trimmed.startIndex)
      guard start <= close else { return nil }
      return String(trimmed[start..<close])
    }

    let chars = Array(trimmed)
    var end = 0
    while end < chars.count, !chars[end].isWhitespace {
      end += 1
    }
    guard end > 0 else { return nil }
    return String(chars[0..<end])
      .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
  }

  private static func findImageAltEnd(in chars: [Character], start: Int) -> Int? {
    var index = start
    while index < chars.count {
      if chars[index] == "\\" {
        index += 2
        continue
      }
      if chars[index] == "]" {
        return index
      }
      if chars[index] == "\n" || chars[index] == "\r" {
        return nil
      }
      index += 1
    }
    return nil
  }

  private static func findImageDestinationEnd(in chars: [Character], start: Int) -> Int? {
    var depth = 0
    var index = start
    while index < chars.count {
      if chars[index] == "\\" {
        index += 2
        continue
      }
      if chars[index] == "\n" || chars[index] == "\r" {
        return nil
      }
      if chars[index] == "(" {
        depth += 1
      } else if chars[index] == ")" {
        if depth == 0 {
          return index
        }
        depth -= 1
      }
      index += 1
    }
    return nil
  }

  private static func isEscaped(_ chars: [Character], at index: Int) -> Bool {
    guard index > 0 else { return false }
    var slashCount = 0
    var cursor = index - 1
    while cursor >= 0, chars[cursor] == "\\" {
      slashCount += 1
      cursor -= 1
    }
    return slashCount % 2 == 1
  }
}

extension TextAlignment {
  fileprivate var isLeading: Bool {
    switch self {
    case .leading: true
    default: false
    }
  }
}

private struct MessageBodyText: View {
  @Environment(\.inlineMessageSelection) private var inlineMessageSelection
  var value: AttributedString
  let font: Font
  let uiFont: UIFont
  let lineSpacing: Double
  var color: Color? = nil
  var uiColor: UIColor = .label
  var allowsTextSelection = false

  var body: some View {
    if inlineMessageSelection != nil {
      JustifiedMarkdownTextView(
        content: .attributed(value), font: uiFont, lineSpacing: lineSpacing,
        alignment: .natural, allowsTextSelection: false,
        allowsLinkInteraction: false, foregroundColor: uiColor, strikethrough: false)
    } else {
      Text(value)
        .font(font)
        .lineSpacing(CGFloat(lineSpacing))
        .foregroundStyleIfPresent(color)
        .textSelectionIfEnabled(allowsTextSelection)
        .streamingTextReveal(String(value.characters))
    }
  }
}

private struct JustifiedMarkdownTextView: UIViewRepresentable {
  enum Content: Equatable {
    case markdown(String)
    case attributed(AttributedString)
  }

  @Environment(\.inlineMessageSelection) private var inlineMessageSelection
  @Environment(\.messageSelectionLocation) private var messageSelectionLocation
  @Environment(\.isStreamingResponse) private var streaming
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase
  let content: Content
  let font: UIFont
  let lineSpacing: Double
  var alignment: NSTextAlignment = .justified
  let allowsTextSelection: Bool
  let allowsLinkInteraction: Bool
  let foregroundColor: UIColor
  let strikethrough: Bool

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> LinkHitTestingTextView {
    let textView = LinkHitTestingTextView()
    textView.writingToolsBehavior = .none
    textView.backgroundColor = .clear
    textView.isEditable = false
    textView.isScrollEnabled = false
    textView.textContainerInset = .zero
    textView.textContainer.lineFragmentPadding = 0
    textView.textContainer.lineBreakMode = .byWordWrapping
    textView.adjustsFontForContentSizeCategory = true
    textView.delegate = context.coordinator
    // Links keep the app tint but are also underlined.
    textView.linkTextAttributes = [
      .foregroundColor: UIColor.tintColor,
      .underlineStyle: NSUnderlineStyle.single.rawValue,
    ]
    textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    textView.setContentHuggingPriority(.defaultHigh, for: .vertical)
    return textView
  }

  func updateUIView(_ textView: LinkHitTestingTextView, context: Context) {
    configure(textView, coordinator: context.coordinator)
  }

  func sizeThatFits(
    _ proposal: ProposedViewSize,
    uiView textView: LinkHitTestingTextView,
    context: Context
  )
    -> CGSize?
  {
    configure(textView, coordinator: context.coordinator)
    let width = proposal.width ?? ceil(textView.attributedText.size().width)
    guard width.isFinite, width > 0 else {
      return nil
    }
    let height = textView.sizeThatFits(
      CGSize(width: width, height: .greatestFiniteMagnitude)
    ).height
    return CGSize(width: width, height: ceil(height))
  }

  private func configure(_ textView: LinkHitTestingTextView, coordinator: Coordinator) {
    if coordinator.needsAttributedTextUpdate(
      content: content,
      font: font,
      lineSpacing: lineSpacing,
      alignment: alignment,
      foregroundColor: foregroundColor,
      strikethrough: strikethrough)
    {
      switch content {
      case .markdown(let value):
        textView.attributedText = nsAttributedInlineMarkdown(
          value, font: font, lineSpacing: lineSpacing, alignment: alignment,
          foregroundColor: foregroundColor, strikethrough: strikethrough)
      case .attributed(let value):
        textView.attributedText = nsMessageText(
          value, font: font, lineSpacing: lineSpacing, alignment: alignment,
          foregroundColor: foregroundColor, strikethrough: strikethrough)
      }
    }
    if textView.inlineSelection !== inlineMessageSelection {
      textView.inlineSelection?.unregister(textView)
      textView.inlineSelection = inlineMessageSelection
    }
    inlineMessageSelection?.register(textView, location: messageSelectionLocation)
    textView.allowsTextInteraction = allowsTextSelection && inlineMessageSelection == nil
    textView.allowsLinkInteraction = allowsLinkInteraction
    textView.textDragInteraction?.isEnabled = textView.allowsTextInteraction
    textView.isSelectable = textView.allowsTextInteraction || allowsLinkInteraction
    textView.isUserInteractionEnabled = textView.isSelectable || inlineMessageSelection != nil
    textView.streamingMask.update(textView.text ?? "",
      enabled: streaming && !reduceMotion && scenePhase == .active)
  }

  static func dismantleUIView(_ textView: LinkHitTestingTextView, coordinator: Coordinator) {
    textView.inlineSelection?.unregister(textView)
  }

  final class Coordinator: NSObject, UITextViewDelegate {
    private var content: Content?
    private var font: UIFont?
    private var lineSpacing: Double?
    private var alignment: NSTextAlignment?
    private var foregroundColor: UIColor?
    private var strikethrough: Bool?

    func needsAttributedTextUpdate(
      content: Content,
      font: UIFont,
      lineSpacing: Double,
      alignment: NSTextAlignment,
      foregroundColor: UIColor,
      strikethrough: Bool
    ) -> Bool {
      guard self.content == content,
        self.font?.isEqual(font) == true,
        self.lineSpacing == lineSpacing,
        self.alignment == alignment,
        self.foregroundColor?.isEqual(foregroundColor) == true,
        self.strikethrough == strikethrough
      else {
        self.content = content
        self.font = font
        self.lineSpacing = lineSpacing
        self.alignment = alignment
        self.foregroundColor = foregroundColor
        self.strikethrough = strikethrough
        return true
      }
      return false
    }

    func textView(
      _ textView: UITextView,
      primaryActionFor textItem: UITextItem,
      defaultAction: UIAction
    ) -> UIAction? {
      return defaultAction
    }

    // Long-pressing a link offers a "Copy Link" action only. Returning a
    // configuration without a preview avoids the default link preview, which
    // would otherwise fetch the URL over the network.
    func textView(
      _ textView: UITextView,
      menuConfigurationFor textItem: UITextItem,
      defaultMenu: UIMenu
    ) -> UITextItem.MenuConfiguration? {
      guard case .link(let url) = textItem.content else { return nil }
      let copy = UIAction(
        title: "Copy Link",
        image: UIImage(systemName: "doc.on.doc")
      ) { _ in
        UIPasteboard.general.url = url
      }
      return UITextItem.MenuConfiguration(menu: UIMenu(children: [copy]))
    }
  }
}

final class LinkHitTestingTextView: UITextView {
  weak var inlineSelection: InlineMessageSelection? {
    didSet {
      if inlineSelection != nil {
        if wordSelectionTap.view == nil { addGestureRecognizer(wordSelectionTap) }
      } else if oldValue != nil {
        removeGestureRecognizer(wordSelectionTap)
      }
    }
  }
  private lazy var wordSelectionTap: WordSelectionTap = {
    let tap = WordSelectionTap(target: self, action: #selector(selectWord(_:)))
    tap.numberOfTapsRequired = 2
    return tap
  }()
  let streamingMask = StreamingTextMask()
  var allowsTextInteraction = false
  var allowsLinkInteraction = false

  override func layoutSubviews() {
    super.layoutSubviews()
    streamingMask.layout(in: self)
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil { streamingMask.clear() }
  }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    guard super.point(inside: point, with: event) else { return false }
    if allowsTextInteraction || inlineSelection != nil { return true }
    return allowsLinkInteraction && linkURL(at: point) != nil
  }

  @objc private func selectWord(_ tap: UITapGestureRecognizer) {
    inlineSelection?.begin(in: self, at: tap.location(in: self))
  }

  final class WordSelectionTap: UITapGestureRecognizer {
    override func shouldBeRequiredToFail(by otherGestureRecognizer: UIGestureRecognizer) -> Bool {
      // Link taps and UIKit's own text taps can otherwise consume the first
      // touch in the sequence. Leave ancestor pans and long presses alone.
      if let other = otherGestureRecognizer as? UITapGestureRecognizer,
        other.numberOfTapsRequired <= numberOfTapsRequired,
        let view, let otherView = other.view,
        otherView === view || otherView.isDescendant(of: view)
      {
        return true
      }
      return super.shouldBeRequiredToFail(by: otherGestureRecognizer)
    }
  }

  var visibleBoundsInWindow: CGRect {
    var visible = convert(bounds, to: nil)
    var ancestor = superview
    while let view = ancestor {
      if view.clipsToBounds { visible = visible.intersection(view.convert(view.bounds, to: nil)) }
      ancestor = view.superview
    }
    return visible
  }

  func wordRange(at point: CGPoint) -> NSRange? {
    let nearest = nearestRange(to: point, among: wordRanges(near: point)) {
      $0.insetBy(dx: -8, dy: -4).contains(point)
    }
    if let nearest { return nearest }
    guard let character = hitCharacter(at: point) else { return nil }
    let index = offset(from: beginningOfDocument, to: character.start)
    let string = textStorage.string as NSString
    guard index >= 0, index < string.length else { return nil }
    let cluster = string.rangeOfComposedCharacterSequence(at: index)
    guard !string.substring(with: cluster).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return nil
    }
    return cluster
  }

  func nearestVisibleWord(to point: CGPoint, visible: CGRect) -> NSRange? {
    let candidate = CGPoint(x: min(max(point.x, visible.minX), visible.maxX),
      y: min(max(point.y, visible.minY), visible.maxY))
    if let range = nearestRange(to: point, among: wordRanges(near: candidate), filter: visible.intersects) {
      return range
    }

    // A clipped view can start between words or show only an emoji or code
    // punctuation. Find something that can actually be highlighted in it.
    let text = textStorage.string as NSString
    let fullRange = NSRange(location: 0, length: text.length)
    let enumerationOptions: [NSString.EnumerationOptions] = [.byWords, .byComposedCharacterSequences]
    for options in enumerationOptions {
      var firstVisible: NSRange?
      text.enumerateSubstrings(in: fullRange, options: options) { value, range, _, stop in
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          self.nearestRange(to: candidate, among: [range], filter: visible.intersects) != nil
        else { return }
        firstVisible = range
        stop.pointee = true
      }
      if let firstVisible { return firstVisible }
    }
    return nil
  }

  private func wordRanges(near point: CGPoint) -> [NSRange] {
    guard let caret = closestPosition(to: point) else { return [] }
    let directions = [UITextDirection.storage(.forward), .storage(.backward)]
    var positions = [caret]
    if let character = characterRange(at: point) { positions.append(character.start) }
    for direction in directions {
      if let boundary = tokenizer.position(from: caret, toBoundary: .word, inDirection: direction) {
        positions.append(boundary)
      }
    }
    var ranges: [NSRange] = []
    for position in positions {
      for direction in directions {
        guard let word = tokenizer.rangeEnclosingPosition(position, with: .word, inDirection: direction),
          !word.isEmpty else { continue }
        let range = NSRange(location: offset(from: beginningOfDocument, to: word.start),
          length: offset(from: word.start, to: word.end))
        if !ranges.contains(range) { ranges.append(range) }
      }
    }
    return ranges
  }

  private func nearestRange(to point: CGPoint, among ranges: [NSRange], filter: (CGRect) -> Bool) -> NSRange? {
    var nearest: (range: NSRange, distance: CGFloat)?
    for range in ranges {
      guard let start = position(from: beginningOfDocument, offset: range.location),
        let end = position(from: start, offset: range.length),
        let textRange = textRange(from: start, to: end) else { continue }
      for selectionRect in selectionRects(for: textRange) where !selectionRect.rect.isEmpty {
        let rect = selectionRect.rect
        guard filter(rect) else { continue }
        let distance = rect.distance(to: point)
        if distance < (nearest?.distance ?? .infinity) { nearest = (range, distance) }
      }
    }
    return nearest?.range
  }

  private func hitCharacter(at point: CGPoint, padding: CGSize = .zero) -> UITextRange? {
    guard let range = characterRange(at: point), !range.isEmpty else { return nil }
    let isHit = selectionRects(for: range).contains {
      !$0.rect.isEmpty && $0.rect.insetBy(dx: -padding.width, dy: -padding.height).contains(point)
    }
    return isHit ? range : nil
  }

  private func linkURL(at point: CGPoint) -> URL? {
    guard let character = hitCharacter(at: point, padding: CGSize(width: 3, height: 6)) else { return nil }
    let index = offset(from: beginningOfDocument, to: character.start)
    guard index >= 0, index < textStorage.length else { return nil }
    let value = textStorage.attribute(.link, at: index, effectiveRange: nil)
    if let url = value as? URL {
      return url
    }
    if let url = value as? NSURL {
      return url as URL
    }
    if let string = value as? String {
      return URL(string: string)
    }
    return nil
  }
}

extension AppearanceSettings {
  fileprivate var markdownMetricScale: CGFloat {
    CGFloat(fontSize / AppearanceSettings.defaults.fontSize)
  }

  fileprivate func markdownMetric(_ value: CGFloat) -> CGFloat {
    value * markdownMetricScale
  }

  fileprivate func markdownListMarkerWidth(markerLength: Int, minimum: CGFloat = 18) -> CGFloat {
    max(markdownMetric(minimum), CGFloat(markerLength) * CGFloat(fontSize) * 0.64)
  }
}

private enum MarkdownInlineLinkScanner {
  @MainActor private static var cachedResults = RenderCache<String, Bool>(
    maximumCount: 384, maximumCost: 1_024 * 1_024)

  /// Reports whether the inline markdown resolves to one or more links.
  /// A cheap textual pre-check avoids parsing strings that cannot contain a
  /// markdown link or autolink.
  @MainActor
  static func containsLink(_ value: String) -> Bool {
    if let cached = cachedResults.value(for: value) { return cached }
    let result = containsUncachedLink(value)
    cachedResults.insert(result, for: value, cost: value.utf8.count + 64)
    return result
  }

  @MainActor
  private static func containsUncachedLink(_ value: String) -> Bool {
    if value.contains("](") || value.contains("<http") {
      if attributedInlineMarkdown(value).runs.contains(where: { $0.link != nil }) {
        return true
      }
    }
    return MarkdownBareURLDetector.containsLink(in: value)
  }
}

@MainActor
private enum MarkdownInlineAttributedCache {
  private static var entries = RenderCache<String, AttributedString>(
    maximumCount: 384, maximumCost: 4 * 1_024 * 1_024)

  static func baseAttributedString(for value: String) -> AttributedString {
    if let cached = entries.value(for: value) {
      return cached
    }

    let normalized = MarkdownInlineSymbols.displayString(value)
    var attributed =
      (try? AttributedString(
        markdown: normalized,
        options: AttributedString.MarkdownParsingOptions(
          interpretedSyntax: .inlineOnlyPreservingWhitespace)))
      ?? AttributedString(normalized)
    for run in attributed.runs.reversed() {
      let text = String(attributed.characters[run.range])
      if run.inlinePresentationIntent?.contains(.inlineHTML) == true,
        text.range(of: "^<br\\s*/?>$", options: [.regularExpression, .caseInsensitive]) != nil
      {
        attributed.replaceSubrange(run.range, with: AttributedString("\n"))
      }
    }

    let result = MarkdownInlineStyleApplier.styled(
      MarkdownInlineTokenColorizer.colorized(attributed))
    entries.insert(result, for: value, cost: value.utf8.count * 2 + result.runs.count * 128)
    return result
  }
}

@MainActor
private func attributedInlineMarkdown(_ value: String, strongFont: Font? = nil) -> AttributedString
{
  var attributed = MarkdownInlineAttributedCache.baseAttributedString(for: value)
  guard let strongFont else { return attributed }
  let strongRanges = attributed.runs.compactMap { run in
    run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true ? run.range : nil
  }
  for range in strongRanges {
    attributed[range].font = strongFont
  }
  return attributed
}

@MainActor
private func nsAttributedInlineMarkdown(
  _ value: String,
  font: UIFont,
  lineSpacing: Double,
  alignment: NSTextAlignment,
  foregroundColor: UIColor,
  strikethrough: Bool
) -> NSAttributedString {
  let attributed = attributedInlineMarkdown(value)
  let result = nsMessageText(attributed, font: font, lineSpacing: lineSpacing, alignment: alignment,
    foregroundColor: foregroundColor, strikethrough: strikethrough)
  MarkdownBareURLDetector.addLinks(to: result, string: result.string)
  return result
}

@MainActor
private func nsMessageText(
  _ attributed: AttributedString,
  font: UIFont,
  lineSpacing: Double,
  alignment: NSTextAlignment,
  foregroundColor: UIColor,
  strikethrough: Bool
) -> NSMutableAttributedString {
  let string = String(attributed.characters)
  let result = NSMutableAttributedString(attributedString: NSAttributedString(attributed))
  let fullRange = NSRange(location: 0, length: result.length)

  let paragraphStyle = NSMutableParagraphStyle()
  paragraphStyle.alignment = alignment
  paragraphStyle.lineBreakMode = .byWordWrapping
  paragraphStyle.lineSpacing = CGFloat(lineSpacing)

  result.addAttributes(
    [
      .font: font,
      .foregroundColor: foregroundColor,
      .paragraphStyle: paragraphStyle,
    ],
    range: fullRange)

  for run in attributed.runs {
    guard let nsRange = nsAttributedRange(for: run.range, in: attributed, string: string),
      nsRange.length > 0
    else {
      continue
    }

    if let intent = run.inlinePresentationIntent {
      var runFont = font
      if intent.contains(.code) {
        runFont = UIFont.monospacedSystemFont(
          ofSize: max(font.pointSize * 0.94, 1),
          weight: .regular)
        result.addAttribute(
          .foregroundColor,
          value: MarkdownInlineStyleApplier.inlineCodeUIColor,
          range: nsRange)
      } else {
        if intent.contains(.stronglyEmphasized) {
          runFont = runFont.withWeight(.bold)
        }
        if intent.contains(.emphasized) {
          runFont = runFont.italicized()
        }
      }
      result.addAttribute(.font, value: runFont, range: nsRange)

      if intent.contains(.strikethrough) {
        result.addAttribute(
          .strikethroughStyle,
          value: NSUnderlineStyle.single.rawValue,
          range: nsRange)
      }
    }

    if let color = run.foregroundColor {
      result.addAttribute(.foregroundColor, value: color == .primary ? UIColor.label : UIColor(color),
        range: nsRange)
    }
    if let color = run.backgroundColor {
      result.addAttribute(.backgroundColor, value: UIColor(color), range: nsRange)
    }
  }

  if strikethrough {
    result.addAttribute(
      .strikethroughStyle,
      value: NSUnderlineStyle.single.rawValue,
      range: fullRange)
  }

  return result
}

private enum MarkdownBareURLDetector {
  static func containsLink(in string: String) -> Bool {
    guard !string.isEmpty, let detector = linkDetector else { return false }
    let range = NSRange(string.startIndex..<string.endIndex, in: string)
    return detector.firstMatch(in: string, options: [], range: range) != nil
  }

  static func addLinks(to attributed: NSMutableAttributedString, string: String) {
    guard !string.isEmpty, let detector = linkDetector else { return }
    let fullRange = NSRange(location: 0, length: attributed.length)
    detector.enumerateMatches(in: string, options: [], range: fullRange) { match, _, _ in
      guard let match, let url = match.url, match.range.length > 0,
        NSMaxRange(match.range) <= attributed.length,
        attributed.attribute(.link, at: match.range.location, effectiveRange: nil) == nil
      else {
        return
      }
      attributed.addAttributes(
        [
          .link: url,
          .underlineStyle: NSUnderlineStyle.single.rawValue,
        ],
        range: match.range)
    }
  }

  private static let linkDetector =
    try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
}

private func nsAttributedRange(
  for range: Range<AttributedString.Index>,
  in attributed: AttributedString,
  string: String
) -> NSRange? {
  let lowerOffset = attributed.characters.distance(
    from: attributed.characters.startIndex,
    to: range.lowerBound)
  let upperOffset = attributed.characters.distance(
    from: attributed.characters.startIndex,
    to: range.upperBound)
  guard
    let lowerBound = string.index(
      string.startIndex,
      offsetBy: lowerOffset,
      limitedBy: string.endIndex),
    let upperBound = string.index(
      string.startIndex,
      offsetBy: upperOffset,
      limitedBy: string.endIndex)
  else {
    return nil
  }
  return NSRange(lowerBound..<upperBound, in: string)
}

extension UIFont {
  fileprivate func withWeight(_ weight: UIFont.Weight) -> UIFont {
    var traits =
      fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any] ?? [:]
    traits[.weight] = weight.rawValue
    let descriptor = fontDescriptor.addingAttributes([.traits: traits])
    return UIFont(descriptor: descriptor, size: pointSize)
  }

  fileprivate func italicized() -> UIFont {
    guard
      let descriptor = fontDescriptor.withSymbolicTraits(
        fontDescriptor.symbolicTraits.union(.traitItalic))
    else {
      return self
    }
    return UIFont(descriptor: descriptor, size: pointSize)
  }

  fileprivate func italicizedIf(_ italic: Bool) -> UIFont {
    italic ? italicized() : self
  }
}

extension Font {
  fileprivate func italicizedIf(_ italic: Bool) -> Font {
    italic ? self.italic() : self
  }
}

private enum MarkdownInlineStyleApplier {
  static func styled(_ attributed: AttributedString, strongFont: Font? = nil) -> AttributedString {
    var result = attributed
    let runs = result.runs.map { ($0.range, $0.inlinePresentationIntent, $0.link) }

    for (range, intent, link) in runs {
      // Links are underlined (in addition to their tint) so they remain
      // distinguishable from surrounding text by more than color alone.
      if link != nil {
        result[range].underlineStyle = .single
      }
      guard let intent else { continue }
      if intent.contains(.code) {
        result[range].foregroundColor = inlineCodeColor
      } else if intent.contains(.stronglyEmphasized) {
        // Bold runs are pulled back to full contrast so they stand out from the
        // dimmed body copy (see markdownBodyColor).
        result[range].foregroundColor = .primary
        if let strongFont {
          result[range].font = strongFont
        }
      }
      if intent.contains(.strikethrough) {
        result[range].strikethroughStyle = .single
      }
    }

    return result
  }

  static let inlineCodeUIColor = UIColor { traits in
    traits.userInterfaceStyle == .dark
      ? UIColor(red: 1.0, green: 0.48, blue: 0.62, alpha: 1)
      : UIColor(red: 0.70, green: 0.08, blue: 0.24, alpha: 1)
  }

  private static let inlineCodeColor = Color(
    uiColor: inlineCodeUIColor)
}

/// Body copy in markdown is rendered a touch dimmer than headings and bold runs
/// so the latter read as emphasis: light grey on dark, dark grey on light.
/// Headings and bold text keep full `.label`/`.primary` contrast.
private let markdownBodyUIColor = UIColor { traits in
  traits.userInterfaceStyle == .dark
    ? UIColor(white: 0.88, alpha: 1)
    : UIColor(white: 0.30, alpha: 1)
}
private let markdownBodyColor = Color(uiColor: markdownBodyUIColor)

private enum MarkdownInlineTokenColorizer {
  static func colorized(_ attributed: AttributedString) -> AttributedString {
    var result = attributed
    var cursor = result.characters.startIndex

    while cursor != result.characters.endIndex {
      let character = result.characters[cursor]
      guard isMarker(character), isTokenStart(in: result, at: cursor) else {
        cursor = result.characters.index(after: cursor)
        continue
      }

      let next = result.characters.index(after: cursor)
      guard next != result.characters.endIndex, isTokenBody(result.characters[next]) else {
        cursor = next
        continue
      }

      var end = result.characters.index(after: next)
      while end != result.characters.endIndex, isTokenBody(result.characters[end]) {
        end = result.characters.index(after: end)
      }

      result[cursor..<end].foregroundColor = Color.accentColor
      cursor = end
    }

    return result
  }

  private static func isMarker(_ character: Character) -> Bool {
    character == "@" || character == "#"
  }

  private static func isTokenStart(
    in attributed: AttributedString, at index: AttributedString.Index
  )
    -> Bool
  {
    guard index != attributed.characters.startIndex else { return true }
    let previous = attributed.characters.index(before: index)
    return !isTokenBody(attributed.characters[previous])
  }

  private static func isTokenBody(_ character: Character) -> Bool {
    character.isLetter || character.isNumber || character == "_" || character == "-"
  }
}

enum MarkdownInlineSymbols {
  static func displayString(_ raw: String) -> String {
    rewriteDelimitedMath(in: rewriteCitationRefs(in: raw))
  }

  static func toSuperscript(_ key: String) -> String {
    let map: [Character: Character] = [
      "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴",
      "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
    ]
    return String(key.map { map[$0] ?? $0 })
  }

  private static func rewriteCitationRefs(in raw: String) -> String {
    guard raw.contains("[^") else { return raw }
    var output = ""
    var idx = raw.startIndex
    while idx < raw.endIndex {
      guard raw[idx] == "[" else {
        output.append(raw[idx])
        idx = raw.index(after: idx)
        continue
      }
      let afterBracket = raw.index(after: idx)
      guard afterBracket < raw.endIndex, raw[afterBracket] == "^" else {
        output.append(raw[idx])
        idx = raw.index(after: idx)
        continue
      }
      var searchIdx = raw.index(after: afterBracket)
      var key = ""
      var found = false
      while searchIdx < raw.endIndex {
        let c = raw[searchIdx]
        if c == "]" {
          found = true
          break
        }
        if c == "\n" || c == "[" { break }
        key.append(c)
        searchIdx = raw.index(after: searchIdx)
      }
      if found, !key.isEmpty {
        // Skip definition lines [^key]: ...
        let afterClose = raw.index(after: searchIdx)
        if afterClose < raw.endIndex, raw[afterClose] == ":" {
          output.append(raw[idx])
          idx = raw.index(after: idx)
          continue
        }
        output += toSuperscript(key)
        idx = raw.index(after: searchIdx)
      } else {
        output.append(raw[idx])
        idx = raw.index(after: idx)
      }
    }
    return output
  }

  static func containsMathSyntax(_ raw: String) -> Bool {
    let chars = Array(raw)
    var index = 0

    while index < chars.count {
      if let codeSpan = MarkdownInlineCodeSpan.span(in: chars, at: index) {
        index = codeSpan.end
        continue
      }
      if mathReplacement(in: chars, at: index) != nil {
        return true
      }
      index += 1
    }

    return false
  }

  private static func rewriteDelimitedMath(in raw: String) -> String {
    let chars = Array(raw)
    var result = ""
    var index = 0

    while index < chars.count {
      if let codeSpan = MarkdownInlineCodeSpan.span(in: chars, at: index) {
        result += String(chars[index..<codeSpan.end])
        index = codeSpan.end
        continue
      }

      if let replacement = mathReplacement(in: chars, at: index) {
        result += markdownEscaped(replacement.text)
        index = replacement.end
        continue
      }

      result.append(chars[index])
      index += 1
    }

    return result
  }

  private static func mathReplacement(in chars: [Character], at index: Int)
    -> (text: String, end: Int)?
  {
    if chars[index] == "$", !isEscaped(chars, at: index) {
      if index + 1 < chars.count, chars[index + 1] == "$",
        let end = findUnescapedDoubleDollar(in: chars, start: index + 2),
        let rewritten = rewrittenMathContent(String(chars[(index + 2)..<end]))
      {
        return (rewritten, end + 2)
      }
      if let end = findUnescapedDollar(in: chars, start: index + 1),
        end + 1 == chars.count || !chars[end + 1].isNumber,
        let rewritten = rewrittenMathContent(String(chars[(index + 1)..<end]))
      {
        return (rewritten, end + 1)
      }
    }

    guard chars[index] == "\\", index + 1 < chars.count else { return nil }
    let opener = chars[index + 1]
    guard opener == "(" || opener == "[",
      let end = findEscapedMathClose(in: chars, start: index + 2, opener: opener),
      let rewritten = rewrittenMathContent(String(chars[(index + 2)..<end]))
    else { return nil }
    return (rewritten, end + 2)
  }

  private static func rewrittenMathContent(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    // Require tight delimiters for numbers so prices like "$5 $10" stay literal.
    let isNumber = raw.range(of: #"\A[+-]?[0-9]+(?:[.,][0-9]+)?\z"#, options: .regularExpression) != nil
    guard isNumber || looksLikeLatexMath(trimmed) else { return nil }
    let rewritten = normalizedLatexMath(trimmed)
    return rewritten.isEmpty ? nil : rewritten
  }

  private static func looksLikeLatexMath(_ raw: String) -> Bool {
    guard !raw.isEmpty else { return false }
    if raw.contains("\\") || raw.contains("^") || raw.contains("_")
      || raw.contains("{") || raw.contains("}")
    {
      return true
    }
    if raw.count == 1, raw.first?.isLetter == true {
      return true
    }

    let chars = Array(raw)
    if isCompactMathAtom(chars) {
      return true
    }

    let operators: Set<Character> = ["=", "+", "*", "/", "<", ">", "|", "±", "×", "÷"]
    for (index, char) in chars.enumerated() {
      if operators.contains(char) {
        return true
      }
      if char == "-", hasNonNumericNeighbor(in: chars, at: index) {
        return true
      }
    }

    return false
  }

  private static func isCompactMathAtom(_ chars: [Character]) -> Bool {
    var hasLetter = false
    var hasNumber = false
    var hasGrouping = false

    for char in chars {
      if char.isLetter {
        hasLetter = true
      } else if char.isNumber {
        hasNumber = true
      } else if char == "(" || char == ")" || char == "," {
        hasGrouping = true
      } else {
        return false
      }
    }

    guard hasLetter else {
      return false
    }

    // Treat "$2n$" and "$T(n)$" as math, but leave pure values like "$20" alone.
    return hasNumber || hasGrouping
  }

  private static func hasNonNumericNeighbor(in chars: [Character], at index: Int) -> Bool {
    let previous = nearestNonWhitespace(in: chars, before: index)
    let next = nearestNonWhitespace(in: chars, after: index)
    guard let previous, let next else { return false }
    return !previous.isNumber || !next.isNumber
  }

  private static func nearestNonWhitespace(in chars: [Character], before index: Int) -> Character? {
    guard index > 0 else { return nil }
    var cursor = index - 1
    while cursor >= 0 {
      if !chars[cursor].isWhitespace {
        return chars[cursor]
      }
      cursor -= 1
    }
    return nil
  }

  private static func nearestNonWhitespace(in chars: [Character], after index: Int) -> Character? {
    var cursor = index + 1
    while cursor < chars.count {
      if !chars[cursor].isWhitespace {
        return chars[cursor]
      }
      cursor += 1
    }
    return nil
  }

  private static func normalizedLatexMath(_ raw: String) -> String {
    var output = raw
    output = replacingLatexEnvironments(in: output)
    output = replacingLatexLineBreaks(in: output)
    output = replacingLatexAlignmentMarkers(in: output)
    output = replacingLatexFontCommands(in: output)
    output = replacingLatexTextCommands(in: output)
    output = replacingLatexFractions(in: output)
    output = replacingLatexSquareRoots(in: output)
    output = replacingLatexSpacing(in: output)
    output = replacingLatexCommands(in: output)
    output = replacingLatexNamedOperators(in: output)
    output = removingStandaloneLatexCommands(
      in: output,
      commands: textCommandNames.union(mathAlphabetCommandNames).union(["left", "right", "middle"])
    )
    output = replacingLatexScripts(in: output)
    output = unescapingLatexPunctuation(in: output)
    output = output.replacingOccurrences(of: "{", with: "")
      .replacingOccurrences(of: "}", with: "")
    return output.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  private static func replacingLatexCommands(in raw: String) -> String {
    var output = raw
    for symbol in symbolsByLength {
      output = output.replacingOccurrences(of: symbol.marker, with: symbol.value)
    }
    return output
  }

  private static func replacingLatexTextCommands(in raw: String) -> String {
    replacingSingleArgumentCommands(in: raw, commands: textCommandNames) { content in
      normalizedLatexText(content)
    }
  }

  private static func normalizedLatexText(_ raw: String) -> String {
    var output = raw
    output = replacingLatexFontCommands(in: output)
    output = replacingLatexTextCommands(in: output)
    output = replacingLatexSpacing(in: output)
    output = replacingLatexCommands(in: output)
    output = replacingLatexNamedOperators(in: output)
    output = unescapingLatexPunctuation(in: output)
    return output.replacingOccurrences(of: "{", with: "")
      .replacingOccurrences(of: "}", with: "")
  }

  private static func replacingLatexEnvironments(in raw: String) -> String {
    let chars = Array(raw)
    var output = ""
    var index = 0

    while index < chars.count {
      guard chars[index] == "\\",
        let begin = bracedCommandArgument(in: chars, command: "begin", at: index),
        let end = latexEnvironmentEnd(in: chars, name: begin.value, start: begin.end)
      else {
        output.append(chars[index])
        index += 1
        continue
      }

      let content = String(chars[begin.end..<end.contentEnd])
      output += normalizedLatexEnvironment(begin.value, content: content)
      index = end.end
    }

    return output
  }

  private static func normalizedLatexEnvironment(_ name: String, content: String) -> String {
    let rows = splitLatexRows(content).compactMap { row -> String? in
      let cells = splitLatexCells(row).map { cell in
        normalizedLatexMath(cell).trimmingCharacters(in: .whitespacesAndNewlines)
      }.filter { !$0.isEmpty }
      guard !cells.isEmpty else { return nil }
      if name == "cases", cells.count > 1 {
        return "\(cells[0]) if \(cells.dropFirst().joined(separator: " "))"
      }
      return cells.joined(separator: " ")
    }
    guard !rows.isEmpty else { return "" }

    let body = rows.joined(separator: "; ")
    switch name {
    case "cases":
      return "{ \(body) }"
    case "pmatrix":
      return "(\(body))"
    case "bmatrix":
      return "[\(body)]"
    case "vmatrix":
      return "|\(body)|"
    case "Vmatrix":
      return "‖\(body)‖"
    default:
      return body
    }
  }

  private static func bracedCommandArgument(
    in chars: [Character],
    command: String,
    at index: Int
  ) -> (value: String, end: Int)? {
    guard commandName(in: chars, at: index) == command else { return nil }
    var cursor = index + command.count + 1
    while cursor < chars.count, chars[cursor].isWhitespace {
      cursor += 1
    }
    guard cursor < chars.count, chars[cursor] == "{",
      let close = findBalancedClose(in: chars, start: cursor, open: "{", close: "}")
    else {
      return nil
    }
    return (String(chars[(cursor + 1)..<close]), close + 1)
  }

  private static func latexEnvironmentEnd(
    in chars: [Character],
    name: String,
    start: Int
  ) -> (contentEnd: Int, end: Int)? {
    var cursor = start
    var depth = 1

    while cursor < chars.count {
      if chars[cursor] == "\\" {
        if let begin = bracedCommandArgument(in: chars, command: "begin", at: cursor),
          begin.value == name
        {
          depth += 1
          cursor = begin.end
          continue
        }
        if let end = bracedCommandArgument(in: chars, command: "end", at: cursor),
          end.value == name
        {
          depth -= 1
          if depth == 0 {
            return (cursor, end.end)
          }
          cursor = end.end
          continue
        }
      }
      cursor += 1
    }

    return nil
  }

  private static func replacingLatexLineBreaks(in raw: String) -> String {
    splitLatexRows(raw).joined(separator: "; ")
  }

  private static func replacingLatexAlignmentMarkers(in raw: String) -> String {
    splitLatexCells(raw).joined(separator: " ")
  }

  private static func splitLatexRows(_ raw: String) -> [String] {
    splitLatexTopLevel(raw) { chars, index in
      index + 1 < chars.count && chars[index] == "\\" && chars[index + 1] == "\\"
        && !isEscaped(chars, at: index) ? 2 : nil
    }
  }

  private static func splitLatexCells(_ raw: String) -> [String] {
    splitLatexTopLevel(raw) { chars, index in
      chars[index] == "&" && !isEscaped(chars, at: index) ? 1 : nil
    }
  }

  private static func splitLatexTopLevel(
    _ raw: String,
    separatorLength: ([Character], Int) -> Int?
  ) -> [String] {
    let chars = Array(raw)
    var fields: [String] = []
    var start = 0
    var index = 0
    var depth = 0

    while index < chars.count {
      if depth == 0, let length = separatorLength(chars, index) {
        fields.append(String(chars[start..<index]))
        index += length
        start = index
        continue
      }
      if (chars[index] == "{" || chars[index] == "[") && !isEscaped(chars, at: index) {
        depth += 1
      } else if (chars[index] == "}" || chars[index] == "]") && !isEscaped(chars, at: index) {
        depth = max(0, depth - 1)
      }
      index += 1
    }

    fields.append(String(chars[start..<chars.count]))
    return fields
  }

  private static func replacingLatexFontCommands(in raw: String) -> String {
    var output = replacingSingleArgumentCommands(in: raw, commands: ["mathbb"]) { content in
      doubleStruck(normalizedLatexText(content))
    }
    output = replacingSingleArgumentCommands(
      in: output,
      commands: mathAlphabetCommandNames.subtracting(["mathbb"])
    ) { content in
      normalizedLatexText(content)
    }
    return output
  }

  private static func doubleStruck(_ raw: String) -> String {
    var output = ""
    for char in raw {
      output.append(doubleStruckCharacters[char] ?? char)
    }
    return output
  }

  private static func replacingLatexNamedOperators(in raw: String) -> String {
    let chars = Array(raw)
    var output = ""
    var index = 0

    while index < chars.count {
      guard chars[index] == "\\", let command = commandName(in: chars, at: index),
        let value = namedOperatorCommands[command]
      else {
        output.append(chars[index])
        index += 1
        continue
      }

      output += spacedNamedOperatorCommands.contains(command) ? " \(value) " : value
      index += command.count + 1
    }

    return output
  }

  private static func replacingSingleArgumentCommands(
    in raw: String,
    commands: Set<String>,
    transform: (String) -> String
  ) -> String {
    let chars = Array(raw)
    var output = ""
    var index = 0

    while index < chars.count {
      guard chars[index] == "\\", let command = commandName(in: chars, at: index) else {
        output.append(chars[index])
        index += 1
        continue
      }

      var cursor = index + command.count + 1
      while cursor < chars.count, chars[cursor].isWhitespace {
        cursor += 1
      }

      if commands.contains(command), cursor < chars.count, chars[cursor] == "{",
        let close = findBalancedClose(in: chars, start: cursor, open: "{", close: "}")
      {
        output += transform(String(chars[(cursor + 1)..<close]))
        index = close + 1
        continue
      }

      output.append(chars[index])
      index += 1
    }

    return output
  }

  private static func replacingLatexFractions(in raw: String) -> String {
    let chars = Array(raw)
    var output = ""
    var index = 0
    let fractionCommands: Set<String> = ["frac", "dfrac", "tfrac"]

    while index < chars.count {
      guard chars[index] == "\\", let command = commandName(in: chars, at: index),
        fractionCommands.contains(command)
      else {
        output.append(chars[index])
        index += 1
        continue
      }

      var cursor = index + command.count + 1
      while cursor < chars.count, chars[cursor].isWhitespace {
        cursor += 1
      }
      guard cursor < chars.count, chars[cursor] == "{",
        let numeratorEnd = findBalancedClose(in: chars, start: cursor, open: "{", close: "}")
      else {
        output.append(chars[index])
        index += 1
        continue
      }

      var denominatorStart = numeratorEnd + 1
      while denominatorStart < chars.count, chars[denominatorStart].isWhitespace {
        denominatorStart += 1
      }
      guard denominatorStart < chars.count, chars[denominatorStart] == "{",
        let denominatorEnd = findBalancedClose(
          in: chars,
          start: denominatorStart,
          open: "{",
          close: "}"
        )
      else {
        output.append(chars[index])
        index += 1
        continue
      }

      let numerator = normalizedLatexMath(String(chars[(cursor + 1)..<numeratorEnd]))
      let denominator = normalizedLatexMath(
        String(chars[(denominatorStart + 1)..<denominatorEnd])
      )
      output += "\(parenthesizedIfNeeded(numerator))/\(parenthesizedIfNeeded(denominator))"
      index = denominatorEnd + 1
    }

    return output
  }

  private static func replacingLatexSquareRoots(in raw: String) -> String {
    let chars = Array(raw)
    var output = ""
    var index = 0

    while index < chars.count {
      guard chars[index] == "\\", commandName(in: chars, at: index) == "sqrt" else {
        output.append(chars[index])
        index += 1
        continue
      }

      var cursor = index + 5
      var degree = ""
      if cursor < chars.count, chars[cursor] == "[",
        let close = findBalancedClose(in: chars, start: cursor, open: "[", close: "]")
      {
        degree = normalizedLatexMath(String(chars[(cursor + 1)..<close]))
        cursor = close + 1
      }
      while cursor < chars.count, chars[cursor].isWhitespace {
        cursor += 1
      }
      guard cursor < chars.count, chars[cursor] == "{",
        let close = findBalancedClose(in: chars, start: cursor, open: "{", close: "}")
      else {
        output.append(chars[index])
        index += 1
        continue
      }

      let radicand = normalizedLatexMath(String(chars[(cursor + 1)..<close]))
      output += "\(scripted(degree, superscript: true) ?? degree)√\(radicand)"
      index = close + 1
    }

    return output
  }

  private static func replacingLatexSpacing(in raw: String) -> String {
    let replacements = [
      ("\\qquad", "  "),
      ("\\quad", " "),
      ("\\,", " "),
      ("\\;", " "),
      ("\\:", " "),
      ("\\ ", " "),
      ("\\!", ""),
      ("~", " "),
    ]
    var output = raw
    for (marker, value) in replacements {
      output = output.replacingOccurrences(of: marker, with: value)
    }
    return output
  }

  private static func removingStandaloneLatexCommands(
    in raw: String,
    commands: Set<String>
  ) -> String {
    let chars = Array(raw)
    var output = ""
    var index = 0

    while index < chars.count {
      if chars[index] == "\\", let command = commandName(in: chars, at: index),
        commands.contains(command)
      {
        index += command.count + 1
        continue
      }

      output.append(chars[index])
      index += 1
    }

    return output
  }

  private static func replacingLatexScripts(in raw: String) -> String {
    let chars = Array(raw)
    var output = ""
    var index = 0

    while index < chars.count {
      let char = chars[index]
      if char == "^" || char == "_",
        let body = scriptBody(in: chars, start: index + 1)
      {
        let superscript = char == "^"
        if let scripted = scripted(body.value, superscript: superscript) {
          output += scripted
        } else {
          output.append(char)
          output += body.value
        }
        index = body.end
        continue
      }

      output.append(char)
      index += 1
    }

    return output
  }

  private static func scriptBody(in chars: [Character], start: Int) -> (value: String, end: Int)? {
    guard start < chars.count else { return nil }
    if chars[start] == "{",
      let close = findBalancedClose(in: chars, start: start, open: "{", close: "}")
    {
      return (String(chars[(start + 1)..<close]), close + 1)
    }
    return (String(chars[start]), start + 1)
  }

  private static func scripted(_ raw: String, superscript: Bool) -> String? {
    guard !raw.isEmpty else { return "" }
    let table = superscript ? superscriptCharacters : subscriptCharacters
    var output = ""
    for char in raw {
      guard let mapped = table[char] else { return nil }
      output.append(mapped)
    }
    return output
  }

  private static func unescapingLatexPunctuation(in raw: String) -> String {
    let replacements = [
      ("\\{", "{"),
      ("\\}", "}"),
      ("\\$", "$"),
      ("\\%", "%"),
      ("\\_", "_"),
      ("\\#", "#"),
      ("\\&", "&"),
    ]
    var output = raw
    for (marker, value) in replacements {
      output = output.replacingOccurrences(of: marker, with: value)
    }
    return output
  }

  private static func markdownEscaped(_ raw: String) -> String {
    var output = ""
    for char in raw {
      if "\\`*_{}[]()#+-.!".contains(char) {
        output.append("\\")
      }
      output.append(char)
    }
    return output
  }

  private static func parenthesizedIfNeeded(_ raw: String) -> String {
    let needsParens = raw.contains { char in
      char.isWhitespace || char == "+" || char == "-" || char == "="
    }
    return needsParens ? "(\(raw))" : raw
  }

  private static func commandName(in chars: [Character], at index: Int) -> String? {
    guard index < chars.count, chars[index] == "\\", index + 1 < chars.count,
      chars[index + 1].isLetter
    else {
      return nil
    }

    var cursor = index + 1
    while cursor < chars.count, chars[cursor].isLetter {
      cursor += 1
    }
    return String(chars[(index + 1)..<cursor])
  }

  private static func findBalancedClose(
    in chars: [Character],
    start: Int,
    open: Character,
    close: Character
  ) -> Int? {
    guard start < chars.count, chars[start] == open else { return nil }
    var depth = 0
    var cursor = start
    while cursor < chars.count {
      if chars[cursor] == open, !isEscaped(chars, at: cursor) {
        depth += 1
      } else if chars[cursor] == close, !isEscaped(chars, at: cursor) {
        depth -= 1
        if depth == 0 {
          return cursor
        }
      }
      cursor += 1
    }
    return nil
  }

  private static func findUnescapedDollar(in chars: [Character], start: Int) -> Int? {
    var cursor = start
    while cursor < chars.count {
      if chars[cursor] == "$", !isEscaped(chars, at: cursor) {
        return cursor
      }
      cursor += 1
    }
    return nil
  }

  private static func findUnescapedDoubleDollar(in chars: [Character], start: Int) -> Int? {
    var cursor = start
    while cursor + 1 < chars.count {
      if chars[cursor] == "$", chars[cursor + 1] == "$", !isEscaped(chars, at: cursor) {
        return cursor
      }
      cursor += 1
    }
    return nil
  }

  private static func findUnescapedBacktick(in chars: [Character], start: Int) -> Int? {
    var cursor = start
    while cursor < chars.count {
      if chars[cursor] == "`", !isEscaped(chars, at: cursor) {
        return cursor
      }
      cursor += 1
    }
    return nil
  }

  private static func findEscapedMathClose(
    in chars: [Character], start: Int, opener: Character
  ) -> Int? {
    let closer: Character = opener == "(" ? ")" : "]"
    var cursor = start
    while cursor + 1 < chars.count {
      if chars[cursor] == "\\", chars[cursor + 1] == closer {
        return cursor
      }
      cursor += 1
    }
    return nil
  }

  private static func isEscaped(_ chars: [Character], at index: Int) -> Bool {
    guard index > 0 else { return false }
    var slashCount = 0
    var cursor = index - 1
    while cursor >= 0, chars[cursor] == "\\" {
      slashCount += 1
      cursor -= 1
    }
    return !slashCount.isMultiple(of: 2)
  }

  private static let textCommandNames: Set<String> = [
    "text", "textrm", "textnormal", "textit", "textbf", "texttt", "mathrm", "mathit",
    "mathbf", "mathsf", "mathtt", "operatorname",
  ]

  private static let mathAlphabetCommandNames: Set<String> = [
    "mathbb", "mathbfit", "mathcal", "mathds", "mathfrak", "mathnormal", "mathscr",
  ]

  private static let namedOperatorCommands: [String: String] = [
    "Pr": "Pr", "arg": "arg", "arccos": "arccos", "arcsin": "arcsin", "arctan": "arctan",
    "bmod": "mod", "cos": "cos", "cosh": "cosh", "cot": "cot", "coth": "coth", "csc": "csc",
    "deg": "deg", "det": "det", "dim": "dim", "exp": "exp", "gcd": "gcd", "hom": "hom",
    "inf": "inf", "ker": "ker", "lg": "lg", "lim": "lim", "liminf": "liminf",
    "limsup": "limsup", "ln": "ln", "log": "log", "max": "max", "min": "min",
    "mod": "mod", "pmod": "mod", "sec": "sec", "sin": "sin", "sinh": "sinh", "sup": "sup",
    "tan": "tan", "tanh": "tanh",
  ]

  private static let spacedNamedOperatorCommands: Set<String> = ["bmod", "mod", "pmod"]

  private static let doubleStruckCharacters: [Character: Character] = [
    "C": "ℂ", "H": "ℍ", "N": "ℕ", "P": "ℙ", "Q": "ℚ", "R": "ℝ", "Z": "ℤ",
    "c": "ℂ", "h": "ℍ", "n": "ℕ", "p": "ℙ", "q": "ℚ", "r": "ℝ", "z": "ℤ",
  ]

  private static let superscriptCharacters: [Character: Character] = [
    "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷",
    "8": "⁸", "9": "⁹", "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
    "a": "ᵃ", "b": "ᵇ", "c": "ᶜ", "d": "ᵈ", "e": "ᵉ", "f": "ᶠ", "g": "ᵍ",
    "h": "ʰ", "i": "ⁱ", "j": "ʲ", "k": "ᵏ", "l": "ˡ", "m": "ᵐ", "n": "ⁿ",
    "o": "ᵒ", "p": "ᵖ", "r": "ʳ", "s": "ˢ", "t": "ᵗ", "u": "ᵘ", "v": "ᵛ",
    "w": "ʷ", "x": "ˣ", "y": "ʸ", "z": "ᶻ",
  ]

  private static let subscriptCharacters: [Character: Character] = [
    "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆", "7": "₇",
    "8": "₈", "9": "₉", "+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
    "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ", "k": "ₖ", "l": "ₗ",
    "m": "ₘ", "n": "ₙ", "o": "ₒ", "p": "ₚ", "r": "ᵣ", "s": "ₛ", "t": "ₜ",
    "u": "ᵤ", "v": "ᵥ", "x": "ₓ",
  ]

  private static let symbolsByLength = symbols.sorted { $0.marker.count > $1.marker.count }

  private static let symbols: [(marker: String, value: String)] = [
    ("\\Longleftrightarrow", "⟺"),
    ("\\Longrightarrow", "⟹"),
    ("\\Longleftarrow", "⟸"),
    ("\\longleftrightarrow", "⟷"),
    ("\\longrightarrow", "⟶"),
    ("\\longleftarrow", "⟵"),
    ("\\Leftrightarrow", "⇔"),
    ("\\leftrightarrow", "↔"),
    ("\\nleftrightarrow", "↮"),
    ("\\hookrightarrow", "↪"),
    ("\\hookleftarrow", "↩"),
    ("\\rightharpoonup", "⇀"),
    ("\\leftharpoonup", "↼"),
    ("\\rightharpoondown", "⇁"),
    ("\\leftharpoondown", "↽"),
    ("\\rightleftharpoons", "⇌"),
    ("\\leftrightharpoons", "⇋"),
    ("\\rightarrow", "→"),
    ("\\leftarrow", "←"),
    ("\\Rightarrow", "⇒"),
    ("\\Leftarrow", "⇐"),
    ("\\nrightarrow", "↛"),
    ("\\nleftarrow", "↚"),
    ("\\uparrow", "↑"),
    ("\\downarrow", "↓"),
    ("\\updownarrow", "↕"),
    ("\\Uparrow", "⇑"),
    ("\\Downarrow", "⇓"),
    ("\\Updownarrow", "⇕"),
    ("\\mapsto", "↦"),
    ("\\nearrow", "↗"),
    ("\\searrow", "↘"),
    ("\\swarrow", "↙"),
    ("\\nwarrow", "↖"),
    ("\\gets", "←"),
    ("\\to", "→"),

    ("\\varepsilon", "ϵ"),
    ("\\vartheta", "ϑ"),
    ("\\varkappa", "ϰ"),
    ("\\varlambda", "λ"),
    ("\\varrho", "ϱ"),
    ("\\varsigma", "ς"),
    ("\\varphi", "ϕ"),
    ("\\varpi", "ϖ"),
    ("\\Gamma", "Γ"),
    ("\\Delta", "Δ"),
    ("\\Theta", "Θ"),
    ("\\Lambda", "Λ"),
    ("\\Xi", "Ξ"),
    ("\\Pi", "Π"),
    ("\\Sigma", "Σ"),
    ("\\Upsilon", "Υ"),
    ("\\Phi", "Φ"),
    ("\\Psi", "Ψ"),
    ("\\Omega", "Ω"),
    ("\\alpha", "α"),
    ("\\beta", "β"),
    ("\\gamma", "γ"),
    ("\\delta", "δ"),
    ("\\epsilon", "ε"),
    ("\\zeta", "ζ"),
    ("\\eta", "η"),
    ("\\theta", "θ"),
    ("\\iota", "ι"),
    ("\\kappa", "κ"),
    ("\\lambda", "λ"),
    ("\\mu", "μ"),
    ("\\nu", "ν"),
    ("\\xi", "ξ"),
    ("\\omicron", "ο"),
    ("\\pi", "π"),
    ("\\rho", "ρ"),
    ("\\sigma", "σ"),
    ("\\tau", "τ"),
    ("\\upsilon", "υ"),
    ("\\phi", "φ"),
    ("\\chi", "χ"),
    ("\\psi", "ψ"),
    ("\\omega", "ω"),

    ("\\nsubseteq", "⊈"),
    ("\\nsupseteq", "⊉"),
    ("\\subseteq", "⊆"),
    ("\\supseteq", "⊇"),
    ("\\subsetneq", "⊊"),
    ("\\supsetneq", "⊋"),
    ("\\subset", "⊂"),
    ("\\supset", "⊃"),
    ("\\notin", "∉"),
    ("\\in", "∈"),
    ("\\ni", "∋"),
    ("\\owns", "∋"),
    ("\\emptyset", "∅"),
    ("\\varnothing", "∅"),
    ("\\cup", "∪"),
    ("\\cap", "∩"),
    ("\\setminus", "∖"),
    ("\\smallsetminus", "∖"),
    ("\\forall", "∀"),
    ("\\exists", "∃"),
    ("\\nexists", "∄"),
    ("\\therefore", "∴"),
    ("\\because", "∵"),
    ("\\land", "∧"),
    ("\\wedge", "∧"),
    ("\\lor", "∨"),
    ("\\vee", "∨"),
    ("\\neg", "¬"),
    ("\\lnot", "¬"),
    ("\\top", "⊤"),
    ("\\bot", "⊥"),
    ("\\models", "⊨"),
    ("\\vdash", "⊢"),
    ("\\dashv", "⊣"),

    ("\\leq", "≤"),
    ("\\le", "≤"),
    ("\\geq", "≥"),
    ("\\ge", "≥"),
    ("\\neq", "≠"),
    ("\\ne", "≠"),
    ("\\equiv", "≡"),
    ("\\not\\equiv", "≢"),
    ("\\approx", "≈"),
    ("\\approxeq", "≊"),
    ("\\simeq", "≃"),
    ("\\sim", "∼"),
    ("\\cong", "≅"),
    ("\\propto", "∝"),
    ("\\ll", "≪"),
    ("\\gg", "≫"),
    ("\\prec", "≺"),
    ("\\succ", "≻"),
    ("\\preceq", "≼"),
    ("\\succeq", "≽"),
    ("\\parallel", "∥"),
    ("\\nparallel", "∦"),
    ("\\perp", "⟂"),
    ("\\asymp", "≍"),

    ("\\times", "×"),
    ("\\div", "÷"),
    ("\\pm", "±"),
    ("\\mp", "∓"),
    ("\\cdot", "·"),
    ("\\circ", "∘"),
    ("\\bullet", "•"),
    ("\\ast", "∗"),
    ("\\star", "★"),
    ("\\oplus", "⊕"),
    ("\\ominus", "⊖"),
    ("\\otimes", "⊗"),
    ("\\oslash", "⊘"),
    ("\\odot", "⊙"),
    ("\\sqrt", "√"),
    ("\\partial", "∂"),
    ("\\nabla", "∇"),
    ("\\int", "∫"),
    ("\\iint", "∬"),
    ("\\iiint", "∭"),
    ("\\oint", "∮"),
    ("\\sum", "∑"),
    ("\\prod", "∏"),
    ("\\coprod", "∐"),
    ("\\infty", "∞"),
    ("\\prime", "′"),
    ("\\doubleprime", "″"),
    ("\\ldots", "…"),
    ("\\dots", "…"),
    ("\\cdots", "⋯"),
    ("\\vdots", "⋮"),
    ("\\ddots", "⋱"),
    ("\\degree", "°"),

    ("\\angle", "∠"),
    ("\\measuredangle", "∡"),
    ("\\triangle", "△"),
    ("\\triangleleft", "◁"),
    ("\\triangleright", "▷"),
    ("\\diamond", "⋄"),
    ("\\Diamond", "◇"),
    ("\\square", "□"),
    ("\\Box", "□"),
    ("\\blacksquare", "■"),
    ("\\langle", "⟨"),
    ("\\rangle", "⟩"),
    ("\\lfloor", "⌊"),
    ("\\rfloor", "⌋"),
    ("\\lceil", "⌈"),
    ("\\rceil", "⌉"),
    ("\\Re", "ℜ"),
    ("\\Im", "ℑ"),
    ("\\aleph", "ℵ"),
    ("\\hbar", "ℏ"),
    ("\\ell", "ℓ"),
    ("\\wp", "℘"),
    ("\\dagger", "†"),
    ("\\ddagger", "‡"),
  ]
}

struct MarkdownTableView: View {
  @Environment(\.isFullChatScreenshotRendering) private var isFullChatScreenshotRendering
  @State private var viewportWidth: CGFloat = 0

  let headers: [String]
  let rows: [[String]]
  let alignments: [TextAlignment]
  let appearance: AppearanceSettings
  var fontFamily: AppearanceFontFamily
  let allowsTextSelection: Bool
  let foregroundStyle: Color?
  let uiForegroundColor: UIColor?
  let italic: Bool

  init(
    headers: [String],
    rows: [[String]],
    alignments: [TextAlignment],
    appearance: AppearanceSettings,
    fontFamily: AppearanceFontFamily? = nil,
    allowsTextSelection: Bool = true,
    foregroundStyle: Color? = nil,
    uiForegroundColor: UIColor? = nil,
    italic: Bool = false
  ) {
    self.headers = headers
    self.rows = rows
    self.alignments = alignments
    self.appearance = appearance
    self.fontFamily = fontFamily ?? appearance.assistantFontFamily
    self.allowsTextSelection = allowsTextSelection
    self.foregroundStyle = foregroundStyle
    self.uiForegroundColor = uiForegroundColor
    self.italic = italic
  }

  var body: some View {
    if isFullChatScreenshotRendering || appearance.tableLayout == .compact {
      wrappedTable()
    } else {
      ScrollView(.horizontal, showsIndicators: true) {
        if appearance.tableLayout == .expanded {
          unwrappedTable
        } else {
          // Leave part of the next column visible to make scrolling discoverable.
          let visibleColumns = min(CGFloat(max(headers.count, 1)), 2.5)
          wrappedTable(maximumColumnWidth: viewportWidth > 0 ? viewportWidth / visibleColumns : 150)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .onGeometryChange(for: CGFloat.self) {
        $0.size.width
      } action: {
        viewportWidth = $0
      }
    }
  }

  private func wrappedTable(maximumColumnWidth: CGFloat? = nil) -> some View {
    let tableRows = [headers] + rows
    let rowCount = tableRows.count
    return styledTable(
      MarkdownTableLayout(columnCount: headers.count, maximumColumnWidth: maximumColumnWidth) {
        ForEach(Array(tableRows.enumerated()), id: \.offset) { rowIndex, row in
          ForEach(headers.indices, id: \.self) { columnIndex in
            cellView(
              columnIndex < row.count ? row[columnIndex] : "",
              columnIndex: columnIndex,
              rowIndex: rowIndex,
              unwrapped: false
            )
            .streamingResponseTail(rowIndex == rowCount - 1 && columnIndex == headers.count - 1)
            .background(
              rowIndex == 0
                ? Color.secondary.opacity(0.10)
                : rowIndex.isMultiple(of: 2)
                  ? Color.secondary.opacity(0.05)
                  : Color.clear
            )
            .overlay(alignment: .bottom) {
              if rowIndex < rowCount - 1 {
                Divider().opacity(rowIndex == 0 ? 0.5 : 0.25)
              }
            }
          }
        }
      })
  }

  private var unwrappedTable: some View {
    styledTable(
      Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
        GridRow {
          ForEach(Array(headers.enumerated()), id: \.offset) { columnIndex, header in
            cellView(
              header,
              columnIndex: columnIndex,
              rowIndex: 0,
              unwrapped: true)
              .streamingResponseTail(rows.isEmpty && columnIndex == headers.count - 1)
          }
        }
        .background(Color.secondary.opacity(0.10))
        Divider().opacity(0.5)
        ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
          GridRow {
            ForEach(headers.indices, id: \.self) { columnIndex in
              cellView(
                columnIndex < row.count ? row[columnIndex] : "",
                columnIndex: columnIndex,
                rowIndex: rowIndex + 1,
                unwrapped: true)
                .streamingResponseTail(rowIndex == rows.count - 1 && columnIndex == headers.count - 1)
            }
          }
          .background(rowIndex.isMultiple(of: 2) ? Color.clear : Color.secondary.opacity(0.05))
          if rowIndex < rows.count - 1 {
            Divider().opacity(0.25)
          }
        }
      })
  }

  private func cellView(
    _ value: String,
    columnIndex: Int,
    rowIndex: Int,
    unwrapped: Bool
  ) -> some View {
    let alignment = textAlignment(for: columnIndex)
    let isHeader = rowIndex == 0
    return MarkdownInlineText(
      value: value,
      appearance: appearance,
      font: isHeader
        ? fontFamily.swiftUIFont(size: appearance.fontSize).weight(.semibold)
        : fontFamily.swiftUIFont(size: appearance.fontSize),
      uiFont: isHeader
        ? fontFamily.uiFont(size: appearance.fontSize).withWeight(.semibold)
        : fontFamily.uiFont(size: appearance.fontSize),
      allowsTextSelection: allowsTextSelection,
      textAlignment: alignment,
      foregroundStyle: foregroundStyle,
      uiForegroundColor: uiForegroundColor,
      allowsJustification: !unwrapped,
      allowsPlatformTextView: false,
      italic: italic
    )
    .transformEnvironment(\.messageSelectionLocation) {
      $0.tableCell = .init(table: $0.path, row: rowIndex, column: columnIndex)
      $0.path.append(contentsOf: [rowIndex, columnIndex])
    }
    .fixedSize(horizontal: unwrapped, vertical: !unwrapped)
    .padding(.horizontal, appearance.markdownMetric(10))
    .padding(.vertical, appearance.markdownMetric(8))
    .frame(
      minWidth: unwrapped ? nil : 0,
      maxWidth: unwrapped ? nil : .infinity,
      maxHeight: unwrapped ? nil : .infinity,
      alignment: frameAlignment(alignment))
  }

  private func styledTable<Content: View>(_ content: Content) -> some View {
    content
      .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .stroke(.secondary.opacity(0.25), lineWidth: 0.5))
  }

  private func textAlignment(for columnIndex: Int) -> TextAlignment {
    alignments.indices.contains(columnIndex) ? alignments[columnIndex] : .leading
  }

  private func frameAlignment(_ alignment: TextAlignment) -> Alignment {
    switch alignment {
    case .leading: return .topLeading
    case .center: return .top
    case .trailing: return .topTrailing
    }
  }
}

struct CodeBlockView: View {
  @Environment(\.isFullChatScreenshotRendering) private var isFullChatScreenshotRendering

  let language: String
  let code: String
  let appearance: AppearanceSettings
  let allowsTextSelection: Bool

  @State private var showingCodePreview = false
  @State private var showingSVGPreview = false

  private var svgImage: MarkdownInlineImage? {
    MarkdownImageURL.svgSource(code: code, language: language).map {
      MarkdownInlineImage(altText: "SVG image", source: $0)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: appearance.markdownMetric(8)) {
        Text(language.isEmpty ? "code" : language)
          .font(.caption.monospaced().weight(.semibold))
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.tail)
          .frame(maxWidth: .infinity, alignment: .leading)
        if !isFullChatScreenshotRendering {
          HStack(spacing: appearance.markdownMetric(8)) {
            Button {
              if svgImage != nil {
                showingSVGPreview.toggle()
              } else {
                showingCodePreview = true
              }
            } label: {
              Image(systemName: showingSVGPreview ? "chevron.left.forwardslash.chevron.right" : "eye")
            }
            .adaptiveGlassButtonStyle()
            .help(svgImage == nil ? "View code" : showingSVGPreview ? "Show source" : "Preview SVG")
            .accessibilityLabel(
              svgImage == nil ? "View code" : showingSVGPreview ? "Show source" : "Preview SVG")
            Button {
              UIPasteboard.general.string = code
            } label: {
              Image(systemName: "doc.on.doc")
            }
            .adaptiveGlassButtonStyle()
            .help("Copy code")
          }
          .fixedSize(horizontal: true, vertical: false)
          .layoutPriority(1)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, appearance.markdownMetric(10))
      .padding(.vertical, appearance.markdownMetric(7))
      Divider()
      if showingSVGPreview, let svgImage {
        MarkdownImageView(image: svgImage, appearance: appearance)
          .padding(appearance.markdownMetric(12))
      } else if isFullChatScreenshotRendering {
        Text(SyntaxHighlighter.highlight(code, language: language))
          .font(appearance.codeFont)
          .lineSpacing(CGFloat(appearance.lineSpacing))
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(appearance.markdownMetric(12))
      } else {
        ScrollView(.horizontal, showsIndicators: true) {
          MessageBodyText(
            value: SyntaxHighlighter.highlight(code, language: language),
            font: appearance.codeFont, uiFont: appearance.codeUIFont,
            lineSpacing: appearance.lineSpacing, allowsTextSelection: allowsTextSelection)
            .transformEnvironment(\.messageSelectionLocation) { $0.isCode = true }
            .padding(appearance.markdownMetric(12))
            .fixedSize(horizontal: true, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .sheet(isPresented: $showingCodePreview) {
      MessageTextSelectionSheet(
        title: codePreviewTitle,
        text: code,
        initialFontSize: AppearanceSettings.clampedFontSize(appearance.fontSize - 1),
        initialLineSpacing: appearance.lineSpacing,
        fontFamily: .monospaced)
    }
    .background(.thinMaterial)
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .stroke(.secondary.opacity(0.18), lineWidth: 1)
    }
  }

  private var codePreviewTitle: String {
    let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "Code" : trimmed
  }
}

private struct MermaidBlockView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @Environment(\.isFullChatScreenshotRendering) private var isFullChatScreenshotRendering

  let source: String
  let appearance: AppearanceSettings
  let allowsTextSelection: Bool

  @State private var rendered: MarkdownMermaidRenderedPNG?
  @State private var renderError: String?
  @State private var isRendering = false
  @State private var showingFullscreenImage = false

  private var renderStyle: MarkdownMermaidRenderStyle {
    colorScheme == .dark ? .dark : .light
  }

  private var renderScale: Double {
    Double(displayScale)
  }

  private var renderID: RenderID {
    RenderID(source: source, style: renderStyle, scaleKey: Int((renderScale * 100).rounded()))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text("mermaid")
          .font(.caption.monospaced().weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        if !isFullChatScreenshotRendering {
          Button {
            showingFullscreenImage = true
          } label: {
            Image(systemName: "eye")
          }
          .adaptiveGlassButtonStyle()
          .help("View diagram")
          .disabled(renderedImage == nil)
          Button {
            UIPasteboard.general.string = source
          } label: {
            Image(systemName: "doc.on.doc")
          }
          .adaptiveGlassButtonStyle()
          .help("Copy Mermaid source")
        }
      }
      .padding(.horizontal, appearance.markdownMetric(10))
      .padding(.vertical, appearance.markdownMetric(7))
      Divider()
      content
    }
    .task(id: renderID) {
      await renderDiagram(style: renderStyle, scale: renderScale)
    }
    .fullScreenCover(isPresented: $showingFullscreenImage) {
      if let renderedImage, let rendered {
        MessageImageFullscreenView(image: renderedImage, imageData: rendered.data)
      }
    }
    .background(.thinMaterial)
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .stroke(.secondary.opacity(0.18), lineWidth: 1)
    }
  }

  @ViewBuilder
  private var content: some View {
    if let rendered, let image = renderedImage {
      Button {
        showingFullscreenImage = true
      } label: {
        Image(uiImage: image)
          .resizable()
          .interpolation(.high)
          .aspectRatio(rendered.aspectRatio, contentMode: .fit)
          .frame(maxWidth: rendered.displayWidth, alignment: .leading)
          .padding(appearance.markdownMetric(12))
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Mermaid diagram")
      .accessibilityHint("Opens full screen")
    } else if isRendering {
      HStack(spacing: appearance.markdownMetric(8)) {
        ProgressView()
        Text("Rendering diagram")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, minHeight: appearance.markdownMetric(74), alignment: .center)
      .padding(appearance.markdownMetric(12))
    } else if let renderError {
      VStack(alignment: .leading, spacing: appearance.markdownMetric(8)) {
        Text("Could not render Mermaid diagram.")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Text(renderError)
          .font(.caption2)
          .foregroundStyle(.secondary)
        ScrollView(.horizontal, showsIndicators: true) {
          MessageBodyText(
            value: SyntaxHighlighter.highlight(source, language: "mermaid"),
            font: appearance.codeFont, uiFont: appearance.codeUIFont,
            lineSpacing: appearance.lineSpacing, allowsTextSelection: allowsTextSelection)
            .transformEnvironment(\.messageSelectionLocation) { $0.isCode = true }
            .fixedSize(horizontal: true, vertical: true)
        }
      }
      .padding(appearance.markdownMetric(12))
    }
  }

  private var renderedImage: UIImage? {
    guard let rendered else { return nil }
    return UIImage(data: rendered.data)
  }

  @MainActor
  private func renderDiagram(style: MarkdownMermaidRenderStyle, scale: Double) async {
    rendered = nil
    renderError = nil
    isRendering = true
    do {
      let output = try await MarkdownMermaidRenderCache.shared.renderedPNG(
        source: source,
        style: style,
        scale: scale)
      guard !Task.isCancelled else { return }
      rendered = output
      renderError = output == nil ? "The diagram source produced no image." : nil
    } catch {
      guard !Task.isCancelled else { return }
      renderError = error.localizedDescription
    }
    isRendering = false
  }

  private struct RenderID: Hashable {
    let source: String
    let style: MarkdownMermaidRenderStyle
    let scaleKey: Int
  }
}

struct TaskListItem: Identifiable {
  let id = UUID()
  let text: String
  let checked: Bool
}

struct OrderedListItem: Identifiable {
  let id = UUID()
  let number: Int
  let delimiter: String
  let text: String
}

extension OrderedListItem {
  var marker: String { "\(number)\(delimiter)" }
}

struct TaskListView: View {
  let items: [TaskListItem]
  let appearance: AppearanceSettings
  var fontFamily: AppearanceFontFamily
  let allowsTextSelection: Bool
  let foregroundStyle: Color?
  let uiForegroundColor: UIColor?
  let italic: Bool

  init(
    items: [TaskListItem],
    appearance: AppearanceSettings,
    fontFamily: AppearanceFontFamily? = nil,
    allowsTextSelection: Bool = true,
    foregroundStyle: Color? = nil,
    uiForegroundColor: UIColor? = nil,
    italic: Bool = false
  ) {
    self.items = items
    self.appearance = appearance
    self.fontFamily = fontFamily ?? appearance.assistantFontFamily
    self.allowsTextSelection = allowsTextSelection
    self.foregroundStyle = foregroundStyle
    self.uiForegroundColor = uiForegroundColor
    self.italic = italic
  }

  var body: some View {
    let textFont = fontFamily.swiftUIFont(size: appearance.fontSize)
    let markerWidth = appearance.markdownListMarkerWidth(markerLength: 1, minimum: 20)
    VStack(alignment: .leading, spacing: appearance.markdownMetric(6)) {
      ForEach(Array(items.enumerated()), id: \.offset) { index, item in
        HStack(alignment: .firstTextBaseline, spacing: appearance.markdownMetric(8)) {
          Image(systemName: item.checked ? "checkmark.square.fill" : "square")
            .font(.system(size: appearance.fontSize * 0.95))
            .foregroundStyle(item.checked ? Color.accentColor : Color.secondary)
            .imageScale(.medium)
            .frame(width: markerWidth, alignment: .trailing)
            .accessibilityLabel(item.checked ? "Checked" : "Unchecked")
          MarkdownInlineText(
            value: item.text,
            appearance: appearance,
            font: textFont,
            uiFont: fontFamily.uiFont(size: appearance.fontSize),
            allowsTextSelection: allowsTextSelection,
            foregroundStyle: item.checked ? .secondary : foregroundStyle,
            uiForegroundColor: item.checked ? .secondaryLabel : uiForegroundColor,
            strikethrough: item.checked,
            italic: italic
          )
          .frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transformEnvironment(\.messageSelectionLocation) { $0.prefix = (item.checked ? "☑" : "☐") + " " }
        .messageSelectionOrder(index)
        .streamingResponseTail(index == items.count - 1)
        .messageScrollBounce()
      }
    }
  }
}

struct BulletListView: View {
  let items: [String]
  let appearance: AppearanceSettings
  var fontFamily: AppearanceFontFamily
  let allowsTextSelection: Bool
  let foregroundStyle: Color?
  let uiForegroundColor: UIColor?
  let italic: Bool

  init(
    items: [String],
    appearance: AppearanceSettings,
    fontFamily: AppearanceFontFamily? = nil,
    allowsTextSelection: Bool = true,
    foregroundStyle: Color? = nil,
    uiForegroundColor: UIColor? = nil,
    italic: Bool = false
  ) {
    self.items = items
    self.appearance = appearance
    self.fontFamily = fontFamily ?? appearance.assistantFontFamily
    self.allowsTextSelection = allowsTextSelection
    self.foregroundStyle = foregroundStyle
    self.uiForegroundColor = uiForegroundColor
    self.italic = italic
  }

  var body: some View {
    let textFont = fontFamily.swiftUIFont(size: appearance.fontSize)
    let markerWidth = appearance.markdownListMarkerWidth(markerLength: 1)
    VStack(alignment: .leading, spacing: appearance.markdownMetric(6)) {
      ForEach(Array(items.enumerated()), id: \.offset) { index, item in
        HStack(alignment: .firstTextBaseline, spacing: appearance.markdownMetric(8)) {
          Text("•")
            .font(textFont.italicizedIf(italic))
            .foregroundStyle(.secondary)
            .frame(width: markerWidth, alignment: .trailing)
          MarkdownInlineText(
            value: item,
            appearance: appearance,
            font: textFont,
            uiFont: fontFamily.uiFont(size: appearance.fontSize),
            allowsTextSelection: allowsTextSelection,
            foregroundStyle: foregroundStyle,
            uiForegroundColor: uiForegroundColor,
            italic: italic
          )
          .frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transformEnvironment(\.messageSelectionLocation) { $0.prefix = "• " }
        .messageSelectionOrder(index)
        .streamingResponseTail(index == items.count - 1)
        .messageScrollBounce()
      }
    }
  }
}

struct OrderedListView: View {
  let items: [OrderedListItem]
  let appearance: AppearanceSettings
  var fontFamily: AppearanceFontFamily
  let allowsTextSelection: Bool
  let foregroundStyle: Color?
  let uiForegroundColor: UIColor?
  let italic: Bool

  init(
    items: [OrderedListItem],
    appearance: AppearanceSettings,
    fontFamily: AppearanceFontFamily? = nil,
    allowsTextSelection: Bool = true,
    foregroundStyle: Color? = nil,
    uiForegroundColor: UIColor? = nil,
    italic: Bool = false
  ) {
    self.items = items
    self.appearance = appearance
    self.fontFamily = fontFamily ?? appearance.assistantFontFamily
    self.allowsTextSelection = allowsTextSelection
    self.foregroundStyle = foregroundStyle
    self.uiForegroundColor = uiForegroundColor
    self.italic = italic
  }

  var body: some View {
    let textFont = fontFamily.swiftUIFont(size: appearance.fontSize)
    let markerLength = items.map { $0.marker.count }.max() ?? 2
    let markerWidth = appearance.markdownListMarkerWidth(markerLength: markerLength)
    VStack(alignment: .leading, spacing: appearance.markdownMetric(6)) {
      ForEach(Array(items.enumerated()), id: \.offset) { index, item in
        HStack(alignment: .firstTextBaseline, spacing: appearance.markdownMetric(8)) {
          Text(item.marker)
            .font(textFont.italicizedIf(italic))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(width: markerWidth, alignment: .trailing)
          MarkdownInlineText(
            value: item.text,
            appearance: appearance,
            font: textFont,
            uiFont: fontFamily.uiFont(size: appearance.fontSize),
            allowsTextSelection: allowsTextSelection,
            foregroundStyle: foregroundStyle,
            uiForegroundColor: uiForegroundColor,
            italic: italic
          )
          .frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transformEnvironment(\.messageSelectionLocation) { $0.prefix = item.marker + " " }
        .messageSelectionOrder(index)
        .streamingResponseTail(index == items.count - 1)
        .messageScrollBounce()
      }
    }
  }
}

struct BlockquoteView: View {
  @Environment(\.markdownRenderImages) private var renderImages

  let text: String
  let appearance: AppearanceSettings
  var fontFamily: AppearanceFontFamily
  let allowsTextSelection: Bool
  let italic: Bool

  init(
    text: String,
    appearance: AppearanceSettings,
    fontFamily: AppearanceFontFamily? = nil,
    allowsTextSelection: Bool = true,
    italic: Bool = false
  ) {
    self.text = text
    self.appearance = appearance
    self.fontFamily = fontFamily ?? appearance.assistantFontFamily
    self.allowsTextSelection = allowsTextSelection
    self.italic = italic
  }

  var body: some View {
    HStack(alignment: .top, spacing: appearance.markdownMetric(10)) {
      RoundedRectangle(cornerRadius: 1.5, style: .continuous)
        .fill(Color.secondary.opacity(0.45))
        .frame(width: appearance.markdownMetric(3))
      MarkdownContentView(
        text: text,
        appearance: appearance,
        fontFamily: fontFamily,
        allowsTextSelection: allowsTextSelection,
        foregroundStyle: .secondary,
        uiForegroundColor: .secondaryLabel,
        renderImages: renderImages,
        italic: italic
      )
      .frame(maxWidth: .infinity, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, appearance.markdownMetric(2))
  }
}

private struct FootnotesView: View {
  let items: [(key: String, text: String)]
  let appearance: AppearanceSettings
  let fontFamily: AppearanceFontFamily
  let allowsTextSelection: Bool
  let foregroundStyle: Color?
  let uiForegroundColor: UIColor?
  let italic: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: appearance.markdownMetric(3)) {
      Divider()
        .overlay(Color.secondary.opacity(0.25))
      ForEach(Array(items.enumerated()), id: \.offset) { index, item in
        MarkdownInlineText(
          value: "\(MarkdownInlineSymbols.toSuperscript(item.key)) \(item.text)",
          appearance: appearance,
          font: fontFamily.swiftUIFont(size: appearance.fontSize * 0.82),
          uiFont: fontFamily.uiFont(size: appearance.fontSize * 0.82),
          allowsTextSelection: allowsTextSelection,
          foregroundStyle: foregroundStyle ?? Color.secondary,
          uiForegroundColor: uiForegroundColor ?? .secondaryLabel,
          italic: italic)
          .streamingResponseTail(index == items.count - 1)
      }
    }
  }
}

struct MarkdownBlock: Identifiable {
  enum Kind {
    case heading(level: Int, text: String)
    case text(String)
    case blockquote(String)
    case horizontalRule
    case code(language: String, code: String)
    case mermaid(String)
    case table(headers: [String], rows: [[String]], alignments: [TextAlignment])
    case taskList(items: [TaskListItem])
    case bulletList(items: [String])
    case orderedList(items: [OrderedListItem])
    case footnotes(items: [(key: String, text: String)])
  }

  let id: Int
  var kind: Kind

  init(id: Int = 0, kind: Kind) {
    self.id = id
    self.kind = kind
  }
}

extension MarkdownBlock {
  fileprivate var isVisiblyEmpty: Bool {
    switch kind {
    case .text(let value), .blockquote(let value):
      return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .heading(_, let text):
      return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .code(_, let code):
      return code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .mermaid(let source):
      return source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .table(let headers, let rows, _):
      return headers.isEmpty && rows.isEmpty
    case .taskList(let items):
      return items.isEmpty
    case .bulletList(let items):
      return items.isEmpty
    case .orderedList(let items):
      return items.isEmpty
    case .footnotes(let items):
      return items.isEmpty
    case .horizontalRule:
      return false
    }
  }
}

enum MarkdownParser {
  @MainActor
  static func mayContainMarkdown(_ text: String) -> Bool {
    guard !text.isEmpty else { return false }
    if MarkdownInlineLinkScanner.containsLink(text) {
      return true
    }
    if containsBlockquoteLine(text) || containsHorizontalRuleLine(text)
      || containsOrderedListLine(text)
      || MarkdownInlineSymbols.containsMathSyntax(text)
      || text.range(of: "<br", options: .caseInsensitive) != nil
    {
      return true
    }
    let markers = ["```", "`", "**", "__", "- ", "* ", "+ ", "- [", "* [", "|", "[", "#"]
    return markers.contains { text.contains($0) }
  }

  static func blocks(from text: String, idOffset: Int = 0) -> [MarkdownBlock] {
    let lines = text.components(separatedBy: .newlines)
    var blocks: [MarkdownBlock] = []
    var textBuffer: [String] = []
    var codeBuffer: [String] = []
    var language = ""
    var inCode = false
    var index = 0

    func appendBlock(_ kind: MarkdownBlock.Kind) {
      blocks.append(MarkdownBlock(id: idOffset + blocks.count, kind: kind))
    }

    func flushText() {
      let value = textBuffer.joined(separator: "\n").trimmingCharacters(in: .newlines)
      if !value.isEmpty {
        appendBlock(.text(value))
      }
      textBuffer.removeAll()
    }

    func flushCode(fenceClosed: Bool) {
      let code = codeBuffer.joined(separator: "\n")
      if !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        if fenceClosed, MarkdownMermaidRenderer.isMermaidLanguage(language) {
          appendBlock(.mermaid(code))
        } else {
          appendBlock(.code(language: language, code: code))
        }
      }
      codeBuffer.removeAll()
      language = ""
    }

    func collectItems<T>(
      first: T,
      after index: Int,
      parse: (String) -> T?
    ) -> (items: [T], nextIndex: Int) {
      var items: [T] = [first]
      var cursor = index + 1
      while cursor < lines.count {
        guard let item = parse(lines[cursor]) else { break }
        items.append(item)
        cursor += 1
      }
      return (items, cursor)
    }

    func parseTrimmed<T>(_ line: String, with parser: (String) -> T?) -> T? {
      parser(line.trimmingCharacters(in: .whitespaces))
    }

    while index < lines.count {
      let line = lines[index]
      let trimmed = line.trimmingCharacters(in: .whitespaces)

      if trimmed.hasPrefix("```") {
        if inCode {
          flushCode(fenceClosed: true)
          inCode = false
        } else {
          flushText()
          language = String(trimmed.dropFirst(3))
          inCode = true
        }
        index += 1
        continue
      }

      if inCode {
        codeBuffer.append(line)
        index += 1
        continue
      }

      if let firstLine = blockquoteLine(line) {
        flushText()
        let block = collectItems(first: firstLine, after: index, parse: blockquoteLine)
        appendBlock(.blockquote(block.items.joined(separator: "\n")))
        index = block.nextIndex
        continue
      }

      if let heading = heading(trimmed) {
        flushText()
        appendBlock(.heading(level: heading.level, text: heading.text))
        index += 1
        continue
      }

      if isHorizontalRule(trimmed) {
        flushText()
        appendBlock(.horizontalRule)
        index += 1
        continue
      }

      if let firstItem = taskListItem(trimmed) {
        flushText()
        let block = collectItems(first: firstItem, after: index) {
          parseTrimmed($0, with: taskListItem)
        }
        appendBlock(.taskList(items: block.items))
        index = block.nextIndex
        continue
      }

      if let firstItem = orderedListItem(trimmed) {
        flushText()
        let block = collectItems(first: firstItem, after: index) {
          parseTrimmed($0, with: orderedListItem)
        }
        appendBlock(.orderedList(items: block.items))
        index = block.nextIndex
        continue
      }

      if let firstItem = bulletListItem(trimmed) {
        flushText()
        let block = collectItems(first: firstItem, after: index) {
          parseTrimmed($0, with: bulletListItem)
        }
        appendBlock(.bulletList(items: block.items))
        index = block.nextIndex
        continue
      }

      if let firstItem = footnoteDefinition(trimmed) {
        flushText()
        let block = collectItems(first: firstItem, after: index) {
          parseTrimmed($0, with: footnoteDefinition)
        }
        appendBlock(.footnotes(items: block.items))
        index = block.nextIndex
        continue
      }

      if Self.containsTablePipe(trimmed),
        index + 1 < lines.count,
        let alignments = tableAlignments(
          lines[index + 1].trimmingCharacters(in: .whitespaces)
        )
      {
        let headers = splitTableRow(trimmed)
        if headers.count == alignments.count, !headers.isEmpty {
          flushText()
          var rows: [[String]] = []
          var cursor = index + 2
          while cursor < lines.count {
            let rowTrimmed = lines[cursor].trimmingCharacters(in: .whitespaces)
            guard Self.containsTablePipe(rowTrimmed), tableAlignments(rowTrimmed) == nil else {
              break
            }
            var cells = splitTableRow(rowTrimmed)
            while cells.count < headers.count { cells.append("") }
            if cells.count > headers.count { cells = Array(cells.prefix(headers.count)) }
            rows.append(cells)
            cursor += 1
          }
          appendBlock(.table(headers: headers, rows: rows, alignments: alignments))
          index = cursor
          continue
        }
      }

      textBuffer.append(line)
      index += 1
    }
    if inCode {
      flushCode(fenceClosed: false)
    }
    flushText()
    return blocks.isEmpty ? [MarkdownBlock(id: idOffset, kind: .text(text))] : blocks
  }

  private static func footnoteDefinition(_ trimmed: String) -> (key: String, text: String)? {
    guard trimmed.hasPrefix("[^") else { return nil }
    guard let closeBracket = trimmed.firstIndex(of: "]") else { return nil }
    let afterClose = trimmed.index(after: closeBracket)
    guard afterClose < trimmed.endIndex, trimmed[afterClose] == ":" else { return nil }
    let key = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<closeBracket])
    guard !key.isEmpty else { return nil }
    var textStart = trimmed.index(after: afterClose)
    if textStart < trimmed.endIndex, trimmed[textStart] == " " {
      textStart = trimmed.index(after: textStart)
    }
    return (key: key, text: String(trimmed[textStart...]))
  }

  private static func containsBlockquoteLine(_ text: String) -> Bool {
    text.split(separator: "\n", omittingEmptySubsequences: false).contains { line in
      line.drop(while: { $0 == " " || $0 == "\t" }).first == ">"
    }
  }

  private static func containsHorizontalRuleLine(_ text: String) -> Bool {
    text.split(separator: "\n", omittingEmptySubsequences: false).contains { line in
      isHorizontalRule(String(line).trimmingCharacters(in: .whitespaces))
    }
  }

  private static func containsOrderedListLine(_ text: String) -> Bool {
    text.split(separator: "\n", omittingEmptySubsequences: false).contains { line in
      orderedListItem(String(line).trimmingCharacters(in: .whitespaces)) != nil
    }
  }

  private static func blockquoteLine(_ line: String) -> String? {
    var text = line.drop(while: { $0 == " " || $0 == "\t" })
    guard text.first == ">" else { return nil }
    text = text.dropFirst()
    if text.first == " " {
      text = text.dropFirst()
    }
    return String(text)
  }

  private static func heading(_ trimmed: String) -> (level: Int, text: String)? {
    guard trimmed.hasPrefix("#") else { return nil }
    let level = trimmed.prefix(while: { $0 == "#" }).count
    guard (1...6).contains(level), trimmed.count > level else { return nil }
    let separatorIndex = trimmed.index(trimmed.startIndex, offsetBy: level)
    guard trimmed[separatorIndex] == " " else { return nil }
    let text = trimmed[trimmed.index(after: separatorIndex)...]
      .trimmingCharacters(in: .whitespaces)
    return text.isEmpty ? nil : (level, text)
  }

  private static func isHorizontalRule(_ trimmed: String) -> Bool {
    guard trimmed.count >= 3, let first = trimmed.first,
      first == "-" || first == "_" || first == "*"
    else { return false }
    return trimmed.allSatisfy { $0 == first }
  }

  private static func taskListItem(_ trimmed: String) -> TaskListItem? {
    let bulletMarkers: [Character] = ["-", "*", "+"]
    guard let first = trimmed.first, bulletMarkers.contains(first) else { return nil }
    var rest = trimmed.dropFirst()
    guard rest.first == " " else { return nil }
    rest = rest.drop(while: { $0 == " " })
    guard rest.first == "[", rest.count >= 3 else { return nil }
    let mark = rest[rest.index(after: rest.startIndex)]
    let closeIndex = rest.index(rest.startIndex, offsetBy: 2)
    guard rest[closeIndex] == "]" else { return nil }
    let checked: Bool
    switch mark {
    case " ": checked = false
    case "x", "X": checked = true
    default: return nil
    }
    var text = rest.dropFirst(3)
    if let space = text.first, space != " " && !text.isEmpty { return nil }
    text = text.drop(while: { $0 == " " })
    return TaskListItem(text: String(text), checked: checked)
  }

  private static func bulletListItem(_ trimmed: String) -> String? {
    let bulletMarkers: [Character] = ["-", "*", "+"]
    guard let first = trimmed.first, bulletMarkers.contains(first) else { return nil }
    var rest = trimmed.dropFirst()
    guard rest.first == " " else { return nil }
    rest = rest.drop(while: { $0 == " " })
    guard !rest.isEmpty else { return nil }
    return String(rest)
  }

  private static func orderedListItem(_ trimmed: String) -> OrderedListItem? {
    var cursor = trimmed.startIndex
    var digits = ""
    while cursor < trimmed.endIndex, trimmed[cursor].isNumber, digits.count < 9 {
      digits.append(trimmed[cursor])
      cursor = trimmed.index(after: cursor)
    }
    guard !digits.isEmpty, cursor < trimmed.endIndex else { return nil }
    let delimiter = trimmed[cursor]
    guard delimiter == "." || delimiter == ")" else { return nil }
    cursor = trimmed.index(after: cursor)
    guard cursor < trimmed.endIndex, trimmed[cursor].isWhitespace else { return nil }
    let text = trimmed[cursor...].drop(while: \.isWhitespace)
    guard !text.isEmpty, let number = Int(digits) else { return nil }
    return OrderedListItem(number: number, delimiter: String(delimiter), text: String(text))
  }

  private static func normalizeTablePipes(_ line: String) -> String {
    var result = line
    for ch in ["\u{2502}", "\u{2503}", "\u{FF5C}"] {
      if result.contains(ch) {
        result = result.replacingOccurrences(of: ch, with: "|")
      }
    }
    return result
  }

  static func containsTablePipe(_ line: String) -> Bool {
    line.contains("|") || line.contains("\u{2502}") || line.contains("\u{2503}")
      || line.contains("\u{FF5C}")
  }

  private static func splitTableRow(_ line: String) -> [String] {
    var s = normalizeTablePipes(line)
    if s.hasPrefix("|") { s.removeFirst() }
    if s.hasSuffix("|") { s.removeLast() }
    let placeholder = "\u{1}"
    s = s.replacingOccurrences(of: "\\|", with: placeholder)
    return s.components(separatedBy: "|").map {
      $0.replacingOccurrences(of: placeholder, with: "|")
        .trimmingCharacters(in: .whitespaces)
    }
  }

  private static func tableAlignments(_ line: String) -> [TextAlignment]? {
    let normalized = normalizeTablePipes(line)
    guard normalized.contains("|"), normalized.contains("-") else { return nil }
    let cells = splitTableRow(normalized)
    guard !cells.isEmpty else { return nil }
    var alignments: [TextAlignment] = []
    for cell in cells {
      let trimmed = cell.trimmingCharacters(in: .whitespaces)
      let leading = trimmed.hasPrefix(":")
      let trailing = trimmed.hasSuffix(":")
      let core = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
      guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else { return nil }
      if leading && trailing {
        alignments.append(.center)
      } else if trailing {
        alignments.append(.trailing)
      } else {
        alignments.append(.leading)
      }
    }
    return alignments
  }
}
