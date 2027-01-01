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
  func bottomSearch<Controls: View>(text: Binding<String>, prompt: String, presented: Binding<Bool>? = nil,
    hiddenFiles: Binding<Bool>? = nil,
    filter: Binding<FileFilter>? = nil, @ViewBuilder controls: @escaping () -> Controls = { EmptyView() }) -> some View {
    modifier(FloatingSearch(text: text, prompt: prompt, presented: presented, hiddenFiles: hiddenFiles, filter: filter, controls: controls))
  }
}

private struct FloatingSearch<Controls: View>: ViewModifier {
  @Binding var text: String
  let prompt: String
  let presented: Binding<Bool>?
  let hiddenFiles: Binding<Bool>?
  let filter: Binding<FileFilter>?
  let controls: () -> Controls
  @FocusState private var focused: Bool
  private var activeFilter: Bool {
    hiddenFiles?.wrappedValue == true || (filter?.wrappedValue ?? .all) != .all
  }

  @State private var showing = false
  private var expanded: Bool { presented?.wrappedValue ?? showing }

  func body(content: Content) -> some View {
    content
      .contentMargins(.bottom, presented != nil ? 0 : (expanded ? 12 : 68), for: .scrollContent)
      .overlay(alignment: .bottomTrailing) {
        if presented == nil && !expanded {
          Button {
            showing = true
          } label: {
            Image(systemName: "magnifyingglass").font(.title3)
              .foregroundStyle(activeFilter ? Color.accentColor : .primary)
              .frame(width: 48, height: 48).floatingSurface()
          }
          .buttonStyle(.plain)
          .accessibilityLabel(prompt)
          .accessibilityValue(activeFilter ? "Filters active" : "")
          .padding(.trailing, 16).padding(.bottom, 8)
        }
      }
      .safeAreaInset(edge: presented == nil ? .bottom : .top, spacing: 0) {
        if expanded {
          field
        }
      }
      // Returning from a result should restore the filter, not the keyboard.
      .onChange(of: expanded) { focused = expanded }
      .onDisappear { focused = false }
  }

  private var field: some View {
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
      controls()
      if let hiddenFiles {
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
          Label("File filters", systemImage: activeFilter ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            .labelStyle(.iconOnly).font(.title2).frame(width: 48, height: 48)
        }.floatingSurface()
      }
      Button("Cancel search", systemImage: "xmark") {
        text = ""
        focused = false
        if let presented { presented.wrappedValue = false } else { showing = false }
      }
      .labelStyle(.iconOnly).frame(width: 48, height: 48).floatingSurface()
    }
    .buttonStyle(.plain)
    .frame(maxWidth: 640)
    .padding(.horizontal, 16).padding(.vertical, 6)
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

extension View {
  func loadAtBottom(_ action: @escaping @MainActor () async -> Void) -> some View {
    modifier(BottomPaging(load: action))
  }
}

private struct BottomPaging: ViewModifier {
  let load: @MainActor () async -> Void
  @State private var armed = false
  @State private var request: UUID?

  func body(content: Content) -> some View {
    content
      .onScrollPhaseChange { _, phase, context in
        if phase == .interacting { armed = true }
        if phase == .idle {
          let geometry = context.geometry
          if geometry.contentOffset.y > -geometry.contentInsets.top && Self.nearEnd(geometry) { trigger() }
          armed = false
        }
      }
      .onScrollGeometryChange(for: Bool.self) { geometry in
        geometry.contentOffset.y > -geometry.contentInsets.top + 2 && Self.nearEnd(geometry)
      } action: { _, near in
        if near { trigger() }
      }
      .task(id: request) {
        guard request != nil else { return }
        defer { request = nil }
        await load()
      }
  }

  private nonisolated static func nearEnd(_ geometry: ScrollGeometry) -> Bool {
    geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height + geometry.contentInsets.bottom - 44
  }

  private func trigger() {
    guard armed, request == nil else { return }
    armed = false
    request = UUID()
  }
}
