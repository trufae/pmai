import MaiForge
import SwiftUI

struct PullActions: View {
  let project: Project
  let item: Ticket
  @Binding var draft: String?
  let active: Bool
  let patch: String?
  let reload: () -> Void
  @Environment(Desk.self) private var desk
  @State private var generating = false
  @State private var beforeGeneration: String?
  @State private var changing = false
  @State private var confirming = false
  @State private var proposedMessage = ""
  @State private var ready = false
  @State private var method = PullMergeMethod.squash
  @State private var commits: [PullCommit] = []
  @State private var loaded = false
  @State private var failure = ""
  @State private var commitFailure = ""

  private var fallback: (@Sendable () async throws -> GitHubCLI)? {
    guard project.supportsRemoteGH, project.useRemoteGH != true else { return nil }
    return { [desk, project] in try await desk.remoteCLI(project) }
  }

  private var combined: String {
    let title = "\(item.title) (#\(item.id))"
    let messages = commits.compactMap { commit -> String? in
      let text = commit.message.trimmingCharacters(in: .whitespacesAndNewlines)
      if text.isEmpty || text == title || text == item.title { return nil }
      if commit.subject == item.title || commit.subject == title {
        return String(text.dropFirst(commit.subject.count)).trimmingCharacters(in: .whitespacesAndNewlines)
      }
      return commits.count > 1 ? "• " + text : text
    }
    return ([title] + messages).filter { !$0.isEmpty }.joined(separator: "\n\n")
  }

  private var message: Binding<String> {
    Binding(get: { draft ?? combined }, set: { draft = $0 })
  }

  var body: some View {
    Group {
      if item.draft == true {
        Section {
          Button("Mark ready for review", systemImage: "checkmark.circle") { ready = true }
            .confirmationDialog("Mark #\(item.id) ready for review?", isPresented: $ready, titleVisibility: .visible) {
              Button("Mark ready for review") { markReady() }
            }
        }
      } else if let base = item.baseBranch, item.revision != nil {
        Section {
          HStack(spacing: 10) {
            Picker("Merge method", selection: $method) {
              Text("Squash").tag(PullMergeMethod.squash)
              Text("Rebase").tag(PullMergeMethod.rebase)
            }.labelsHidden().pickerStyle(.menu).buttonStyle(.bordered).fixedSize().disabled(generating)
            Button {
              proposedMessage = message.wrappedValue
              confirming = true
            } label: {
              Text(base == "main" || base == "master" ? "Merge" : "Merge into \(base)").font(.headline).lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.borderedProminent).tint(.blue)
            .disabled(generating || (method == .squash && message.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            .confirmationDialog("\(method == .squash ? "Squash" : "Rebase") #\(item.id) into \(project.repo) · \(base)?",
              isPresented: $confirming, titleVisibility: .visible) {
              Button("Merge into \(base)") { merge() }
            } message: {
              if fallback != nil {
                Text("If GitHub denies access, ForgeMai will retry with the gh account on \(project.hostName).")
              } else if project.useRemoteGH == true {
                Text("Using the gh account on \(project.hostName).")
              }
            }
          }
          .listRowInsets(EdgeInsets())
          .listRowBackground(Color.clear)
        }
        Section {
          VStack(alignment: .leading, spacing: 12) {
            if method == .squash {
              TextField("Commit message", text: message, axis: .vertical)
                .lineLimit(2...7).textFieldStyle(.plain)
                .accessibilityLabel("Commit message")
              HStack {
                CommitMessageAI(project: project, item: item, patch: patch,
                  text: Binding(get: { message.wrappedValue }, set: {
                    beforeGeneration = message.wrappedValue
                    draft = $0
                  }), generating: $generating)
                Spacer()
                if let beforeGeneration {
                  Button("Undo", systemImage: "arrow.uturn.backward") {
                    draft = beforeGeneration
                    self.beforeGeneration = nil
                  }.disabled(generating)
                } else if draft != nil && !commits.isEmpty && draft != combined {
                  Button("Combine commits") { draft = combined }.disabled(generating)
                }
              }.font(.subheadline).buttonStyle(.borderless)
            } else {
              DisclosureGroup("Keep original messages (\(commits.count))") {
                ForEach(commits) { commit in
                  Text(verbatim: commit.message).font(.subheadline).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                }
              }.font(.subheadline)
            }
            if !commitFailure.isEmpty { Text(commitFailure).font(.footnote).foregroundStyle(.secondary) }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.vertical, 4)
        }
      }
      if !failure.isEmpty {
        Section {
          Text(failure).foregroundStyle(.red).textSelection(.enabled)
          if failure.contains("403"), project.useRemoteGH != true && project.server == ForgeKind.github.defaultServer {
            Text("Merging requires write access to Contents on the target repository. Check the token’s repository selection and any branch rules.")
              .font(.footnote)
            Link("Manage GitHub tokens", destination: URL(string: "https://github.com/settings/personal-access-tokens")!)
          }
          if let url = item.url { Link("View pull request on GitHub", destination: url) }
        }
      }
    }
    .disabled(changing)
    .task(id: active) {
      guard active, !loaded, item.draft == false else { return }
      await loadCommits()
    }
  }

  private func loadCommits() async {
    var result: [PullCommit] = []
    var page = 1
    do {
      while true {
        try Task.checkCancellation()
        let number = page
        let batch = try await desk.recent.read(.pullCommits(item.id, item.revision, number), in: project) {
          try await desk.forge(project).pullCommits(item, page: number)
        }
        result += batch.items
        if !batch.hasMore || result.count >= 250 { break }
        page += 1
      }
      try Task.checkCancellation()
      guard result.last?.id == item.revision else { throw ForgeError.changed }
      commits = result
      loaded = true
      commitFailure = ""
    } catch {
      if !Task.isCancelled { commitFailure = "Couldn’t combine commit messages. \(error.localizedDescription)" }
    }
  }

  private func markReady() {
    changing = true
    Task {
      defer { changing = false }
      do {
        try await desk.forge(project).setPullDraft(item, draft: false)
        reload()
      } catch { failure = error.localizedDescription }
    }
  }

  private func merge() {
    guard !changing else { return }
    let text = proposedMessage.trimmingCharacters(in: .whitespacesAndNewlines)
    let subject = String(text.prefix { !$0.isNewline })
    let body = String(text.dropFirst(subject.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    changing = true
    failure = ""
    Task {
      defer { changing = false }
      do {
        try await desk.forge(project).mergePull(item, method: method, title: subject, message: body, fallback: fallback)
        reload()
      } catch { failure = error.localizedDescription }
    }
  }
}
