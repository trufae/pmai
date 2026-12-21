import AppKit
import SwiftUI

struct MacChatFont: RawRepresentable, Hashable, Identifiable {
  let rawValue: String
  var id: String { rawValue }

  static let system = Self(rawValue: "system")
  static let serif = Self(rawValue: "serif")
  static let rounded = Self(rawValue: "rounded")
  static let monospaced = Self(rawValue: "monospaced")
  static let presets: [Self] = [.system, .serif, .rounded, .monospaced]

  static func installed(_ name: String) -> Self { Self(rawValue: "installed:" + name) }

  var installedFont: NSFont? {
    guard rawValue.hasPrefix("installed:") else { return nil }
    return NSFont(name: String(rawValue.dropFirst("installed:".count)), size: MacChatTypography.defaultSize)
  }

  var displayName: String {
    if Self.presets.contains(self) { return rawValue.capitalized }
    return installedFont?.displayName ?? String(rawValue.dropFirst("installed:".count))
  }

  func font(size: CGFloat) -> Font {
    switch self {
    case .system: .system(size: size)
    case .serif: .system(size: size, design: .serif)
    case .rounded: .system(size: size, design: .rounded)
    case .monospaced: .system(size: size, design: .monospaced)
    default: Font(nsFont(size: size))
    }
  }

  func nsFont(size: CGFloat) -> NSFont {
    let system = NSFont.systemFont(ofSize: size)
    let design: NSFontDescriptor.SystemDesign
    switch self {
    case .system: return system
    case .serif: design = .serif
    case .rounded: design = .rounded
    case .monospaced: design = .monospaced
    default:
      guard let installedFont else { return system }
      return NSFont(descriptor: installedFont.fontDescriptor, size: size) ?? system
    }
    guard let descriptor = system.fontDescriptor.withDesign(design) else { return system }
    return NSFont(descriptor: descriptor, size: size) ?? system
  }
}

struct MacChatFontPicker: View {
  let title: String
  @Binding var selection: MacChatFont
  let families: [String]

  private var family: String? { selection.installedFont?.familyName }

  private var faces: [MacChatFont] {
    guard let family else { return [] }
    return (NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []).compactMap {
      ($0.first as? String).map(MacChatFont.installed)
    }
  }

  private var familySelection: Binding<String> {
    Binding(get: { family.map { "family:" + $0 } ?? selection.rawValue }, set: { value in
      if value.hasPrefix("family:") {
        let name = String(value.dropFirst("family:".count))
        if let font = NSFontManager.shared.font(withFamily: name, traits: [], weight: 5,
          size: MacChatTypography.defaultSize) {
          selection = .installed(font.fontName)
        }
      } else {
        selection = MacChatFont(rawValue: value)
      }
    })
  }

  var body: some View {
    Picker(title, selection: familySelection) {
      ForEach(MacChatFont.presets) { font in Text(font.displayName).tag(font.rawValue) }
      Divider()
      if families.isEmpty, let family { Text(family).tag("family:" + family) }
      ForEach(families, id: \.self) { name in Text(name).tag("family:" + name) }
      if family == nil, !MacChatFont.presets.contains(selection) {
        Text(selection.displayName + " (Unavailable)").tag(selection.rawValue)
      }
    }
    if !faces.isEmpty {
      Picker("\(title) style", selection: $selection) {
        ForEach(faces) { font in
          Text(font.installedFont?.fontDescriptor.object(forKey: .face) as? String ?? font.displayName)
            .tag(font)
        }
      }
    }
  }
}

struct MacChatFontSettings: View {
  private var typography = MacChatTypography()
  @State private var families: [String] = []

  var body: some View {
    MacChatFontPicker(title: "Your messages", selection: typography.$userFont, families: families)
    MacChatFontPicker(title: "Assistant replies", selection: typography.$assistantFont, families: families)
    HStack {
      Text("Text size")
      Slider(value: typography.$size, in: MacChatTypography.sizeRange, step: 0.5)
        .accessibilityLabel("Chat text size")
      Text("\(typography.size.formatted(.number.precision(.fractionLength(0...1)))) pt")
        .monospacedDigit().frame(minWidth: 60, alignment: .trailing)
      Stepper("Chat text size", value: typography.$size, in: MacChatTypography.sizeRange, step: 0.5)
        .labelsHidden()
    }
    VStack(alignment: .leading, spacing: 10) {
      Text("How do I resize the text?")
        .font(typography.messageFont(for: "user"))
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .frame(maxWidth: .infinity, alignment: .trailing)
      Text("Pinch in a chat or press ⌘+ and ⌘−. Press ⌘0 to reset the size.")
        .font(typography.messageFont(for: "assistant"))
    }
    .padding(.vertical, 6)
    .onAppear {
      families = NSFontManager.shared.availableFontFamilies.sorted {
        $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
      }
    }
    HStack {
      Button("Reset Size") { typography.size = MacChatTypography.defaultSize }
        .disabled(typography.size == MacChatTypography.defaultSize)
      Button("Reset Chat Fonts") {
        typography.userFont = .rounded
        typography.assistantFont = .serif
        typography.size = MacChatTypography.defaultSize
      }
    }
  }
}
