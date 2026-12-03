import MaiCore
import SwiftUI

/// A focused, native permission surface for tool calls from a remote pmai host.
struct RemoteToolPermissionView: View {
  let permission: RemoteAgentPermission
  let onAnswer: (String?, JSONValue?) -> Void

  @State private var editedRawInput: JSONValue?
  @State private var showingEditor = false
  @State private var showingYoloConfirmation = false
  @State private var customLimit = ""

  private var rawInput: JSONValue? { editedRawInput ?? permission.rawInput }
  private var allowOnce: RemoteAgentPermission.Option? {
    permission.options.first { $0.kind == "allow_once" }
      ?? permission.options.first { $0.kind.hasPrefix("allow") }
  }
  private var rejectOnce: RemoteAgentPermission.Option? {
    permission.options.first { $0.kind == "reject_once" }
      ?? permission.options.first { $0.kind.hasPrefix("reject") }
  }
  private var yolo: RemoteAgentPermission.Option? {
    guard permission.supportsYolo else { return nil }
    return permission.options.first { $0.kind == "allow_always" }
  }
  private var otherOptions: [RemoteAgentPermission.Option] {
    permission.options.filter { option in
      option.id != allowOnce?.id && option.id != rejectOnce?.id && option.id != yolo?.id
    }
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 20) {
          header
          if permission.isRunLimit {
            runLimitActions
          } else {
            argumentsCard
            actions
          }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 28)
      }
      .background(Color(uiColor: .systemGroupedBackground))
      .navigationTitle(permission.isRunLimit ? "Run Limit" : "Tool Permission")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { onAnswer(nil, nil) }
        }
      }
    }
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
    .presentationCornerRadius(28)
    .confirmationDialog(
      "Enable YOLO mode?", isPresented: $showingYoloConfirmation, titleVisibility: .visible
    ) {
      Button("Enable YOLO & Allow", role: .destructive) { answer(yolo) }
      Button("Keep asking", role: .cancel) {}
    } message: {
      Text("The rest of this remote chat session can run tool actions without asking again. It turns off when this session ends.")
    }
    .sheet(isPresented: $showingEditor) {
      RemotePermissionJSONEditor(value: rawInput) { editedRawInput = $0 }
    }
  }

  private var header: some View {
    VStack(spacing: 12) {
      Image(systemName: permission.isRunLimit ? "pause.circle" : permission.kind == "read" ? "eye" : "wrench.and.screwdriver")
        .font(.system(size: 30, weight: .semibold))
        .foregroundStyle(permission.kind == "read" ? .blue : .orange)
        .frame(width: 64, height: 64)
        .background(.regularMaterial, in: Circle())
      Text(permission.title)
        .font(.title2.weight(.bold))
        .multilineTextAlignment(.center)
      if !permission.isRunLimit {
        Label(
          permission.kind == "read" ? "Read-only action" : "This action can make changes",
          systemImage: permission.kind == "read" ? "checkmark.shield" : "exclamationmark.triangle")
          .font(.subheadline.weight(.medium))
          .foregroundStyle(permission.kind == "read" ? Color.secondary : Color.orange)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 8)
  }

  @ViewBuilder private var runLimitActions: some View {
    ForEach(permission.options) { option in
      Button {
        onAnswer(option.id, nil)
      } label: {
        Text(option.name).frame(maxWidth: .infinity)
      }
      .buttonStyle(.bordered)
      .controlSize(.large)
    }
    if permission.localPromptID != nil {
      HStack {
        TextField("Custom limit", text: $customLimit)
          .keyboardType(.numberPad)
          .textFieldStyle(.roundedBorder)
        Button("Set & Continue") { onAnswer("extend \(customLimit)", nil) }
          .buttonStyle(.bordered)
          .disabled((Int(customLimit) ?? 0) <= 0)
      }
      Text("Changing this limit also saves it on the host.")
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
  }

  private var argumentsCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Label("Arguments", systemImage: "curlybraces")
          .font(.headline)
        Spacer()
        if editedRawInput != nil {
          Label("Edited", systemImage: "checkmark.circle.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.green)
        }
      }

      if let rawInput {
        Text(RemotePermissionJSONEditor.formatted(rawInput))
          .font(.system(.caption, design: .monospaced))
          .foregroundStyle(.primary)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(12)
          .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
      } else if !permission.details.isEmpty {
        Text(permission.details)
          .font(.system(.caption, design: .monospaced))
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
      }

      if permission.supportsEditing, permission.rawInput != nil {
        Button {
          showingEditor = true
        } label: {
          Label(editedRawInput == nil ? "Edit JSON" : "Edit JSON again", systemImage: "slider.horizontal.3")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
      }
    }
    .padding(16)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
  }

  private var actions: some View {
    VStack(spacing: 10) {
      if let allowOnce {
        Button { answer(allowOnce) } label: {
          Label("Allow once", systemImage: "checkmark")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
      }

      if yolo != nil {
        Button { showingYoloConfirmation = true } label: {
          Label("Enable YOLO mode", systemImage: "bolt.fill")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .tint(.orange)
        .controlSize(.large)
        Text("Automatically allows future tool actions in this chat session.")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }

      if let rejectOnce {
        Button(role: .destructive) { answer(rejectOnce) } label: {
          Label("Reject", systemImage: "xmark")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
      }

      ForEach(otherOptions) { option in
        Button(option.name) { answer(option) }
          .buttonStyle(.bordered)
          .frame(maxWidth: .infinity)
      }
    }
  }

  private func answer(_ option: RemoteAgentPermission.Option?) {
    onAnswer(option?.id, option?.kind.hasPrefix("allow") == true ? rawInput : nil)
  }
}

private struct RemotePermissionJSONEditor: View {
  let value: JSONValue?
  let onSave: (JSONValue) -> Void

  var body: some View {
    NavigationStack {
      TextDocumentEditor(
        title: "Edit JSON",
        instructions: "These arguments are checked against the tool schema before they run.",
        saveTitle: "Use Changes",
        load: { value.map(Self.formatted) ?? "" },
        save: { text in
          let value = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
          onSave(value)
        })
    }
    .presentationDetents([.medium, .large])
  }

  static func formatted(_ value: JSONValue) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return (try? String(decoding: encoder.encode(value), as: UTF8.self)) ?? "{}"
  }
}
