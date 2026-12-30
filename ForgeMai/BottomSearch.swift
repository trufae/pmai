import MaiStandardTools
import SwiftUI

enum FileFilter: Hashable {
  case all, changed, status(WorkspaceFileChange)

  var title: String {
    switch self {
    case .all: "All files"
    case .changed: "All uncommitted"
    case .status(let change): change.title
    }
  }

  func matches(_ changes: Set<WorkspaceFileChange>?) -> Bool {
    switch self {
    case .all: true
    case .changed: changes?.isEmpty == false
    case .status(let change): changes?.contains(change) == true
    }
  }
}

extension View {
  // A bottom toolbar competes with the tab bar. Reserve space above the tabs and keyboard instead.
  @ViewBuilder func bottomSearch(text: Binding<String>, prompt: String, hiddenFiles: Binding<Bool>? = nil,
    filter: Binding<FileFilter>? = nil) -> some View {
    let field = BottomSearch(text: text, prompt: prompt, hiddenFiles: hiddenFiles, filter: filter, collapse: nil)
    if #available(iOS 26, *) {
      safeAreaBar(edge: .bottom, spacing: 0) { field }
    } else {
      safeAreaInset(edge: .bottom, spacing: 0) { field.background(.bar) }
    }
  }
}

private struct BottomSearch: View {
  @Binding var text: String
  let prompt: String
  let hiddenFiles: Binding<Bool>?
  var filter: Binding<FileFilter>? = nil
  let collapse: (() -> Void)?
  @FocusState private var focused: Bool

  var body: some View {
    HStack(spacing: 10) {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
        TextField(prompt, text: $text)
          .focused($focused)
          .textFieldStyle(.plain)
          .autocorrectionDisabled().textInputAutocapitalization(.never)
          .submitLabel(.search).onSubmit { focused = false }
        if !text.isEmpty {
          Button("Clear search", systemImage: "xmark.circle.fill") { text = "" }
            .labelStyle(.iconOnly).foregroundStyle(.secondary).frame(minWidth: 36, minHeight: 44)
        }
      }
      .padding(.leading, 16).padding(.trailing, 8).frame(minHeight: 48)
      .contentShape(Capsule()).onTapGesture { focused = true }
      .floatingSurface()
      if focused || collapse != nil {
        Button("Cancel search", systemImage: "xmark") { text = ""; focused = false; collapse?() }
          .labelStyle(.iconOnly).frame(width: 48, height: 48).floatingSurface()
      } else if let hiddenFiles {
        Menu {
          if let filter {
            Picker("Git status", selection: filter) {
              Text("All files").tag(FileFilter.all)
              Text("All uncommitted").tag(FileFilter.changed)
              ForEach(WorkspaceFileChange.ordered, id: \.self) { change in
                Label(change.title, systemImage: change.icon).tag(FileFilter.status(change))
              }
            }.pickerStyle(.inline)
          }
          Toggle("Show hidden files", isOn: hiddenFiles)
        } label: {
          Label("File filters", systemImage: hiddenFiles.wrappedValue || (filter?.wrappedValue ?? .all) != .all ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            .labelStyle(.iconOnly).font(.title2).frame(width: 48, height: 48)
        }.floatingSurface()
      }
    }
    .onAppear { if collapse != nil { focused = true } }
    .buttonStyle(.plain)
    .frame(maxWidth: 640)
    .padding(.horizontal, 16).padding(.vertical, 6)
  }
}

struct FloatingSearch: ViewModifier {
  @Binding var text: String
  let prompt: String
  @State private var expanded = false

  func body(content: Content) -> some View {
    content
      .contentMargins(.bottom, expanded ? 12 : 68, for: .scrollContent)
      .overlay(alignment: .bottomTrailing) {
        if !expanded {
          Button {
            expanded = true
          } label: {
            Image(systemName: "magnifyingglass").font(.title3)
              .frame(width: 48, height: 48).floatingSurface()
          }
          .buttonStyle(.plain)
          .accessibilityLabel(prompt)
          .padding(.trailing, 16).padding(.bottom, 8)
        }
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if expanded {
          BottomSearch(text: $text, prompt: prompt, hiddenFiles: nil) { expanded = false }
        }
      }
  }
}

extension View {
  @ViewBuilder func floatingSurface(radius: CGFloat = 24) -> some View {
    if #available(iOS 26, *) {
      glassEffect(.regular, in: .rect(cornerRadius: radius))
    } else {
      background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: radius))
    }
  }
}
