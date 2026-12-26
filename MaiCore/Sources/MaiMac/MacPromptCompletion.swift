import AppKit
import MaiCore
import Observation
import SwiftUI

@MainActor @Observable
final class MacPromptCompletion {
  var matches: [PromptCatalog.Entry] = []
  var selected = -1
  var prefix = "$"
  var aliasNames: Set<String> = []
  @ObservationIgnored var replacementRange = NSRange(location: 0, length: 0)
  @ObservationIgnored var choose: ((Int) -> Void)?

  func dismiss() {
    guard !matches.isEmpty else { return }
    matches = []
    selected = -1
  }

  func update(text: String, selection: NSRange, catalog: PromptCatalog, aliases: @autoclosure () -> [String: String] = [:]) {
    dismiss()
    guard selection.length == 0, let caret = Range(selection, in: text)?.lowerBound,
      let start = text.firstIndex(where: { !$0.isWhitespace }),
      PromptSlashCommand.prefixes.contains(text[start]) else { return }
    let nameStart = text.index(after: start)
    let end = text[nameStart...].firstIndex(where: \.isWhitespace) ?? text.endIndex
    guard caret >= nameStart, caret <= end else { return }
    let fragment = PromptSlashCommand.normalized(String(text[nameStart..<caret]))
    prefix = String(text[start])
    replacementRange = NSRange(start..<end, in: text)
    // Keep the catalog's lookup precedence when a configured prompt shadows
    // a builtin or skill. System prompts cannot be invoked by this composer.
    var seen = Set<String>()
    let aliases = prefix == "/" ? aliases() : [:]
    aliasNames = Set(aliases.keys)
    let aliasEntries: [PromptCatalog.Entry] = aliasNames.sorted().map {
      .init(kind: .user, name: $0, commandName: $0, text: aliases[$0] ?? "")
    }
    let management: [PromptCatalog.Entry] = prefix == "/" ? [
      .init(kind: .builtin, name: "alias", commandName: "alias", text: "List, show, or save a global alias"),
      .init(kind: .builtin, name: "unalias", commandName: "unalias", text: "Unregister a global alias"),
      .init(kind: .builtin, name: "fork", commandName: "fork", text: "Copy this chat into a new tab and optionally send a message"),
    ] : []
    matches = (management + aliasEntries + catalog.entries).filter { entry in
      let name = PromptSlashCommand.normalized(entry.commandName)
      return seen.insert(name).inserted && entry.kind != .system && name.hasPrefix(fragment)
    }.sorted { $0.commandName < $1.commandName }
    if !matches.isEmpty { selected = 0 }
  }
}

struct MacPromptCompletionList: View {
  let completion: MacPromptCompletion

  var body: some View {
    VStack(spacing: 0) {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 2) {
            ForEach(Array(completion.matches.enumerated()), id: \.element.id) { index, entry in
              MacPromptCompletionRow(entry: entry, prefix: completion.prefix,
                isAlias: completion.aliasNames.contains(entry.commandName),
                selected: index == completion.selected) { completion.choose?(index) }
              .id(index)
            }
          }.padding(6)
        }
        .frame(height: min(CGFloat(completion.matches.count) * 50 + 12, 262))
        .onChange(of: completion.selected) { _, index in
          if index >= 0 { proxy.scrollTo(index, anchor: .center) }
        }
      }
      Divider()
      Text("↑ ↓ to choose · Tab to complete · Esc to dismiss")
        .font(.caption).foregroundStyle(.secondary).padding(8)
    }
    .frame(maxWidth: 440)
    .background {
      let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
      if #available(macOS 26.0, *) {
        shape.fill(.clear).glassEffect(.regular, in: shape)
      } else {
        shape.fill(.regularMaterial)
          .overlay { shape.strokeBorder(.quaternary, lineWidth: 1) }
          .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
      }
    }
  }
}

private struct MacPromptCompletionRow: View {
  let entry: PromptCatalog.Entry
  let prefix: String
  let isAlias: Bool
  let selected: Bool
  let choose: () -> Void

  var body: some View {
    let command: String = prefix + entry.commandName
    let kind: String = isAlias ? "alias" : entry.kind.label
    let isCommand = !isAlias && ["alias", "unalias", "fork"].contains(entry.commandName)
    let label: String = isCommand ? "command" : kind
    let accessibility: String = "\(command), \(kind)"
    Button(action: choose) {
      HStack(spacing: 10) {
        Image(systemName: entry.kind == .skill ? "sparkles" : "text.bubble")
          .foregroundStyle(.secondary).frame(width: 18)
        VStack(alignment: .leading, spacing: 3) {
          HStack {
            Text(command).font(.callout.weight(.medium))
            Spacer(minLength: 8)
            Text(label)
              .font(.caption).foregroundStyle(.secondary)
          }
          Text(entry.summary).font(.caption).foregroundStyle(.secondary)
        }
        .lineLimit(1)
      }
      .padding(.horizontal, 10).frame(height: 48)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(selected ? Color.accentColor.opacity(0.16) : Color.clear,
        in: RoundedRectangle(cornerRadius: 8))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain).focusable(false)
    .accessibilityLabel(accessibility)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}
