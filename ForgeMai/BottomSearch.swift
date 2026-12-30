import SwiftUI

extension View {
  // A bottom toolbar competes with the tab bar. Reserve space above the tabs and keyboard instead.
  @ViewBuilder func bottomSearch(text: Binding<String>, prompt: String, hiddenFiles: Binding<Bool>? = nil) -> some View {
    let field = BottomSearch(text: text, prompt: prompt, hiddenFiles: hiddenFiles)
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
      .searchSurface()
      if focused {
        Button("Cancel search", systemImage: "xmark") { text = ""; focused = false }
          .labelStyle(.iconOnly).frame(width: 48, height: 48).searchSurface()
      } else if let hiddenFiles {
        Menu {
          Toggle("Show hidden files", isOn: hiddenFiles)
        } label: {
          Label("File filters", systemImage: hiddenFiles.wrappedValue ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            .labelStyle(.iconOnly).font(.title2).frame(width: 48, height: 48)
        }.searchSurface()
      }
    }
    .buttonStyle(.plain)
    .frame(maxWidth: 640)
    .padding(.horizontal, 16).padding(.vertical, 6)
  }
}

private extension View {
  @ViewBuilder func searchSurface() -> some View {
    if #available(iOS 26, *) {
      glassEffect(.regular, in: .capsule)
    } else {
      background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
    }
  }
}
