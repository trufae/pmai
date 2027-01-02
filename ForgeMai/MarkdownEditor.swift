import MaiUI
import SwiftUI

struct MarkdownEditor: View {
  let project: Project?
  let title: String
  @Binding var text: String
  let discussion: Bool
  let autofocus: Bool
  @State private var preview = false
  @State private var swiping = false
  @FocusState private var focused: Bool
  @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 17
  private var zoom = TextZoom(17)
  private var size: CGFloat { bodySize * zoom.size / 17 }

  init(project: Project?, title: String, text: Binding<String>, discussion: Bool = false, autofocus: Bool = true) {
    self.project = project
    self.title = title
    _text = text
    self.discussion = discussion
    self.autofocus = autofocus
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Picker("Markdown", selection: $preview) {
          Text("Write").tag(false)
          Text("Preview").tag(true)
        }.pickerStyle(.segmented)
        if focused {
          Button { focused = false } label: {
            Label("Hide keyboard", systemImage: "keyboard.chevron.compact.down")
              .labelStyle(.iconOnly).frame(width: 44, height: 44).contentShape(Rectangle())
          }
        }
        if let project {
          EditorAI(project: project, field: title, text: $text).labelStyle(.iconOnly)
        }
      }
      .padding(.leading, 16).padding(.trailing, project == nil ? 16 : 8)
      .padding(.vertical, 4)
      Divider()
      SlidingPages(pages: [false, true], selection: $preview) { showingPreview in
        if showingPreview {
          ScrollView {
            Group {
              // The pager keeps both pages mounted. Parse Markdown only while it can be seen.
              if !preview && !swiping { Color.clear }
              else if text.isEmpty { Text("Nothing to preview").foregroundStyle(.secondary) }
              else if discussion { DiscussionBody(text: text, size: size) }
              else { MarkdownBody(text: text.visibleMarkdown, size: size) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
          }
        } else {
          TextEditor(text: $text)
            .focused($focused)
            .font(.system(size: size))
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .autocorrectionDisabled().textInputAutocapitalization(.never)
            .accessibilityLabel(title)
            .padding(.horizontal, 11)
            .overlay(alignment: .topLeading) {
              if text.isEmpty {
                Text(title).font(.system(size: size)).foregroundStyle(.tertiary)
                  .padding(.horizontal, 16).padding(.top, 8)
                  .allowsHitTesting(false).accessibilityHidden(true)
              }
            }
            .onAppear { if autofocus && !preview { focused = true } }
        }
      }
      .onScrollPhaseChange { _, phase in swiping = phase != .idle }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .textZoom(zoom)
    }
  }
}

/// Expand a compact field without submitting or replacing its draft.
struct ExpandDraft: View {
  let project: Project?
  let title: String
  @Binding var text: String
  var discussion = false
  var visible = true
  @State private var expanded = false

  var body: some View {
    if visible || expanded {
      Button {
        expanded = true
      } label: {
        Label("Expand " + title, systemImage: "arrow.up.left.and.arrow.down.right")
          .labelStyle(.iconOnly).frame(width: 44, height: 44).contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .sheet(isPresented: $expanded) {
        NavigationStack {
          MarkdownEditor(project: project, title: title, text: $text, discussion: discussion)
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
              ToolbarItem(placement: .confirmationAction) { Button("Done") { expanded = false } }
            }
        }
      }
    }
  }
}

/// Keep the action on the bottom row and use the space above it for long drafts.
struct ComposerField<Tools: View>: View {
  let project: Project
  let title: String
  let placeholder: String
  @Binding var text: String
  @FocusState.Binding var focused: Bool
  @ViewBuilder let tools: () -> Tools
  @State private var tall = false

  var body: some View {
    HStack(alignment: .bottom, spacing: 8) {
      VStack(spacing: 0) {
        ExpandDraft(project: project, title: title, text: $text, visible: tall)
        tools()
      }
      TextField(placeholder, text: $text, axis: .vertical)
        .focused($focused).textFieldStyle(.plain).lineLimit(1...8).padding(.vertical, 11)
        .onGeometryChange(for: Bool.self) { $0.size.height >= 88 } action: { tall = $0 }
    }
  }
}

struct CancelEdit: View {
  let changed: Bool
  let close: () -> Void
  @State private var confirming = false

  var body: some View {
    Button("Cancel") {
      if changed { confirming = true } else { close() }
    }
    .confirmationDialog("Discard changes?", isPresented: $confirming) {
      Button("Discard changes", role: .destructive, action: close)
      Button("Keep editing", role: .cancel) {}
    }
  }
}

extension View {
  func editorError(_ message: Binding<String>) -> some View {
    alert("Couldn’t complete the edit", isPresented: Binding(
      get: { !message.wrappedValue.isEmpty }, set: { if !$0 { message.wrappedValue = "" } }
    )) {
      Button("OK", role: .cancel) {}
    } message: { Text(message.wrappedValue) }
  }
}
