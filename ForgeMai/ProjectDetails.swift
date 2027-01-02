import MaiACP
import MaiForge
import MaiStandardTools
import MaiUI
import SwiftUI

struct ProjectDetails: View {
  let project: Project
  @Environment(Desk.self) private var desk
  @State private var info: RepositoryDetails?
  @State private var readme: String?
  @State private var failure = ""
  @State private var syncing = false
  @State private var offline = false
  @State private var editing = false
  @State private var documents = false
  private var local: Bool { project.repo.isEmpty }
  private var description: String { local ? desk.description(for: project) : info?.description ?? "" }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        Text(project.title).font(.title2.bold()).textSelection(.enabled)
        if let info {
          HStack(spacing: 16) {
            if let stars = info.stars { Label(stars.formatted(), systemImage: "star.fill").accessibilityLabel("\(stars) stars") }
            if let forks = info.forks { Label(forks.formatted(), systemImage: "arrow.triangle.branch").accessibilityLabel("\(forks) forks") }
            if let visibility = info.visibility { Text(visibility.capitalized) }
            if info.archived { Text("Archived") }
          }.font(.subheadline).foregroundStyle(.secondary)
        }
        if !local && project.kind == .github {
          HStack(spacing: 24) {
            NavigationLink { ActionsView(project: project) } label: { Label("CI runs", systemImage: "play.rectangle") }
            NavigationLink { Releases(project: project) } label: { Label("Releases", systemImage: "tag") }
          }
        }
        if !local { MarkTransfer(project: project) }
        if local || info != nil {
          HStack {
            Text(local ? "Description on this device" : "Description").font(.headline)
            Spacer()
            Button("Edit", systemImage: "pencil") { editing = true }
              .disabled(info?.archived == true)
          }
          Text(description.isEmpty ? "No description" : description).textSelection(.enabled)
        }
        if let info {
          if let url = info.url {
            HStack {
              Link(url.absoluteString, destination: url)
              Spacer()
              ShareLink(item: url).labelStyle(.iconOnly)
            }
            .contextMenu { Button("Copy URL", systemImage: "doc.on.doc") { UIPasteboard.general.url = url } }
          }
          if let homepage = info.homepage { Link(homepage.absoluteString, destination: homepage) }
          if info.branch != nil || info.language != nil || info.license != nil || !info.topics.isEmpty {
            DisclosureGroup("Repository details") {
              VStack(alignment: .leading, spacing: 10) {
                if let branch = info.branch { LabeledContent("Default branch", value: branch) }
                if let language = info.language { LabeledContent("Language", value: language) }
                if let license = info.license { LabeledContent("License", value: license) }
                if !info.topics.isEmpty { Text(info.topics.joined(separator: " · ")).foregroundStyle(.secondary) }
              }.font(.subheadline).padding(.top, 8)
            }
          }
        }
        if !project.hostName.isEmpty {
          ChatDefaultsButton(project: project, scope: .project)
          DisclosureGroup {
            Text(project.cwd).font(.callout.monospaced()).textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
          } label: { Label(project.hostName, systemImage: "desktopcomputer") }
        }
        if !failure.isEmpty {
          Text(failure).foregroundStyle(.red)
        }
        Divider()
        Button("Markdown documents", systemImage: "books.vertical") { documents = true }
          .buttonStyle(.bordered)
        Label("README", systemImage: "book").font(.headline)
        if let readme, !readme.isEmpty {
          MarkdownBody(text: readme.visibleMarkdown)
        } else if !offline && !syncing && failure.isEmpty { Text("No README found").foregroundStyle(.secondary) }
      }.padding().frame(maxWidth: 780, alignment: .leading)
    }
    .markdownZoom()
    .toolbar { TerminalLink(project: project) }
    .navigationTitle("Project details").navigationBarTitleDisplayMode(.inline).syncing(syncing && !offline && info == nil)
    .offlineIndicator(offline) { if !editing { await load() } }
    .task { if info == nil && readme == nil { await load() } }
    .refreshable { await load() }
    .fullScreenCover(isPresented: $documents, onDismiss: {
      if local { Task { await load() } }
    }) {
      ProjectDocuments(project: desk.projects.first { $0.id == project.id } ?? project)
    }
    .sheet(isPresented: $editing) {
      DescriptionEditor(project: project, original: description) { info = $0 }
    }
  }

  private func load() async {
    guard !syncing else { return }
    syncing = true
    failure = ""
    defer { syncing = false }
    do {
      if local {
        let connection = try await desk.host(project).workspace()
        defer { Task { await connection.close() } }
        var offset: Int? = 0
        while let start = offset {
          guard let listing = try await connection.request(.init(.list, path: project.cwd, offset: start,
            limit: 200, showHidden: false)).listing else { throw WorkspaceFileError("No directory listing.") }
          if let file = listing.entries.first(where: { !$0.isDirectory && ["readme.md", "readme.markdown", "readme"].contains($0.name.lowercased()) }) {
            readme = String(decoding: try await connection.read(file.path, maximumSize: 2 * 1024 * 1024), as: UTF8.self)
            offline = false
            return
          }
          offset = listing.nextOffset
        }
        readme = nil
      } else {
        let forge = try await desk.forge(project)
        let repository = try await forge.repository()
        if !editing { info = repository }
        readme = try await forge.readme(for: repository)
      }
      offline = false
    } catch {
      guard !Task.isCancelled else { return }
      offline = connectionLost(error)
      failure = offline ? "" : error.localizedDescription
    }
  }
}

private struct DescriptionEditor: View {
  let project: Project
  let original: String
  let saved: (RepositoryDetails) -> Void
  @Environment(Desk.self) private var desk
  @Environment(\.dismiss) private var dismiss
  @State private var text: String
  @State private var saving = false
  @State private var failure = ""

  init(project: Project, original: String, saved: @escaping (RepositoryDetails) -> Void) {
    self.project = project
    self.original = original
    self.saved = saved
    _text = State(initialValue: original)
  }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        MarkdownEditor(project: project, title: "Project description", text: $text)
        Text(project.repo.isEmpty ? "Saved on this device." : "Updates the repository description on \(project.kind.rawValue).")
          .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
      }
      .editorError($failure)
      .navigationTitle("Edit description").navigationBarTitleDisplayMode(.inline).syncing(saving)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          CancelEdit(changed: text != original) { dismiss() }.disabled(saving)
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { Task { await save() } }.disabled(saving || text == original)
        }
      }
      .disabled(saving).interactiveDismissDisabled(saving || text != original)
    }
  }

  private func save() async {
    guard !saving else { return }
    saving = true
    defer { saving = false }
    do {
      if project.repo.isEmpty { desk.setDescription(text, for: project) }
      else { saved(try await desk.forge(project).updateDescription(text, replacing: original)) }
      dismiss()
    } catch { failure = error.localizedDescription }
  }
}
