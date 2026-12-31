#if DEBUG && targetEnvironment(simulator)
import Foundation
import MaiACP
import MaiStandardTools
import MaiCoding
import MaiForge
import SwiftUI

/// Run the real screens offline, without opening a user's saved projects or keychain.
enum SimulatorPreview {
  static let screen = ProcessInfo.processInfo.environment["FORGEMAI_PREVIEW"]
  private static let folder = URL.temporaryDirectory.resolvingSymlinksInPath().appending(path: "editor")
  static let project = Project(repo: "example/editor", cwd: screen == "files" || screen == "changes" ? folder.path : "/src/editor",
    hostName: screen == "conversation" ? "Studio" : "")

  static let repository: WorkspaceGitRepository? = {
    let source = """
      {"root":"/src/editor","branches":[],"worktrees":[
        {"path":"/src/editor","branch":{"ref":"refs/heads/main"},"commit":"8a4c82d7","isBare":false,"isLocked":false,"isPrunable":false},
        {"path":"/src/editor-tests","branch":{"ref":"refs/heads/tests/restore"},"commit":"0c3e1bc1","isBare":false,"isLocked":true,"isPrunable":false},
        {"path":"/src/review","commit":"3f11db8a","isBare":false,"isLocked":false,"isPrunable":false},
        {"path":"/src/previous","branch":{"ref":"refs/heads/old"},"isBare":false,"isLocked":false,"isPrunable":true}
      ]}
      """
    return try? JSONDecoder().decode(WorkspaceGitRepository.self, from: Data(source.utf8))
  }()

  static func files() -> WorkspaceConnection {
    for name in ["Sources", "Tests", "Documentation"] {
      try? FileManager.default.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: true)
    }
    for name in ["README.md", "Package.swift", "LICENSE"] {
      try? Data().write(to: folder.appending(path: name))
    }
    return .local(MaiWorkspaceFiles(configuration: .init(rootURL: folder)))
  }
  static let pulls = """
    [
      {"number":42,"created_at":"\(Date.now.addingTimeInterval(-0).ISO8601Format())","node_id":"preview42","draft":false,"base":{"ref":"main"},"comments":3,"review_comments":1,"html_url":"https://github.com/example/editor/pull/42","additions":8,"deletions":2,"title":"Keep the cursor visible when switching files","state":"open","updated_at":"2026-01-01T10:00:00Z","user":{"login":"alex"},"head":{"sha":"abc1234567890123456789012345678901234567"}},
      {"number":38,"created_at":"\(Date.now.addingTimeInterval(-86400).ISO8601Format())","comments":0,"additions":24,"deletions":7,"title":"Preserve indentation when pasting code","state":"open","updated_at":"2026-01-01T10:00:00Z","user":{"login":"sam"},"head":{"sha":"dd7c121"}},
      {"number":35,"created_at":"\(Date.now.addingTimeInterval(-172800).ISO8601Format())","comments":1,"additions":103,"deletions":158,"title":"Reduce allocations when rendering large diffs","state":"open","updated_at":"2026-01-01T10:00:00Z","user":{"login":"marta"},"head":{"sha":"61fe7fc"}},
      {"number":31,"created_at":"\(Date.now.addingTimeInterval(-3542400).ISO8601Format())","comments":0,"additions":12,"deletions":0,"title":"Add a keyboard shortcut to reopen the last tab","state":"open","updated_at":"2026-01-01T10:00:00Z","user":{"login":"kai"},"head":{"sha":"c51df1b"}}
    ]
    """
  static let diff = """
    diff --git a/Sources/Editor.swift b/Sources/Editor.swift
    --- a/Sources/Editor.swift
    +++ b/Sources/Editor.swift
    @@ -41,5 +41,9 @@
     func open(_ file: File) {
    -  cursor = 0
    +  let saved = positions[file.id] ?? workspace.lastKnownCursorPosition(for: file)
       document = file
    -  refresh()
    +  cursor = saved ?? 0
    +  if cursor > file.length {
    +    cursor = file.length
    +  }
    +  reveal(cursor)
     }
    diff --git a/Tests/EditorTests.swift b/Tests/EditorTests.swift
    --- a/Tests/EditorTests.swift
    +++ b/Tests/EditorTests.swift
    @@ -8,2 +8,4 @@
       editor.open(file)
    +  editor.open(second)
    +  editor.open(file)
       expectVisible(editor.cursor)
    """

  static func forge() throws -> Forge {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [PreviewProtocol.self]
    return try Forge(.github, server: "https://github.com", project: project.repo, token: "preview",
      session: URLSession(configuration: config))
  }

  private final class PreviewProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
      guard let url = request.url, request.httpMethod == "GET" else {
        client?.urlProtocol(self, didFailWithError: ForgeError.unsupported)
        return
      }
      let data: String
      switch url.lastPathComponent {
      case "user": data = #"{"login":"sam"}"#
      case "issues" where url.path.contains("/search/"): data = #"{"total_count":123}"#
      case "editor":
        data = #"{"description":"A lightweight editor for Swift projects.","html_url":"https://github.com/example/editor","stargazers_count":1284,"forks_count":54,"default_branch":"main","visibility":"public","language":"Swift","license":{"name":"MIT"}}"#
      case "readme": data = "# Editor\n\nRestore **cursor positions** across files.\n\n## Build\n\n```sh\nswift build\n```"
      case "milestones":
        data = #"[{"number":1,"title":"Editor 1.1","state":"open","due_on":"2027-01-21T23:59:59Z"},{"number":2,"title":"Initial release","state":"closed"}]"#
      case "v1.2":
        data = #"{"id":12,"tag_name":"v1.2","html_url":"https://github.com/example/editor/releases/tag/v1.2","name":"Editor 1.2","published_at":"2026-02-01T10:00:00Z","draft":false,"prerelease":false,"assets":[{"id":3,"name":"Editor.zip","size":2109813}],"body":"**What’s new**\n\n- Restore cursor positions when reopening a file.\n- Preserve indentation when pasting code."}"#
      case "releases":
        data = #"[{"id":12,"tag_name":"v1.2","name":"Editor 1.2","published_at":"2026-02-01T10:00:00Z","draft":false,"prerelease":false,"assets":[{"id":3,"name":"Editor.zip","size":2109813}],"body":"**Changes**"}]"#
      case "runs":
        data = #"{"total_count":2,"workflow_runs":[{"id":4,"display_title":"Restore the cursor","name":"Tests","head_branch":"main","status":"completed","conclusion":"failure"},{"id":3,"display_title":"Update README","name":"Build","head_branch":"docs","status":"completed","conclusion":"success"}]}"#
      case "pulls": data = SimulatorPreview.pulls
      case "abc1234567890123456789012345678901234567":
        data = request.value(forHTTPHeaderField: "Accept") == "application/vnd.github.diff"
          ? String(SimulatorPreview.diff.components(separatedBy: "diff --git a/Tests/")[0])
          : #"{"stats":{"additions":3,"deletions":1}}"#
      case "commits":
        data = #"[{"sha":"abc1234567890123456789012345678901234567","author":{"login":"alex"},"commit":{"message":"Remember cursor offsets by file","author":{"name":"Alex"},"committer":{"date":"2026-01-01T10:00:00Z"}}}]"#
      case "reviews":
        data = #"[{"id":21,"state":"APPROVED","user":{"login":"kim"},"body":"Looks good."}]"#
      case "comments" where url.path.contains("/pulls/"):
        data = #"[{"id":33,"path":"Sources/Editor.swift","line":44,"user":{"login":"sam"},"body":"Clamp the cursor here."}]"#
      case "comments":
        data = #"[{"id":11,"user":{"login":"sam"},"body":"Could we test **empty files** too?"}]"#
      case "42":
        data = request.value(forHTTPHeaderField: "Accept") == "application/vnd.github.diff"
          ? SimulatorPreview.diff : ###"{"number":42,"commits":1,"created_at":"\###(Date.now.addingTimeInterval(-0).ISO8601Format())","node_id":"preview42","draft":false,"base":{"ref":"main"},"comments":3,"review_comments":1,"html_url":"https://github.com/example/editor/pull/42","additions":8,"deletions":2,"title":"Keep the cursor visible when switching files","state":"open","user":{"login":"alex"},"body":"## Changes\n\nRestore the **cursor** when reopening a file.\n\n- Save each position\n- Clamp to `file.length`","head":{"sha":"abc1234567890123456789012345678901234567"}}"###
      default: data = "[]"
      }
      client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200,
        httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(data.utf8))
      client?.urlProtocolDidFinishLoading(self)
    }
  }
}

struct PreviewReview: View {
  @State private var ticket: Ticket?
  var body: some View {
    NavigationStack {
      if let ticket {
        if SimulatorPreview.screen == "prompt" {
          TaskComposer(project: Project(repo: "example/editor", cwd: "/src/editor", hostName: "Studio"),
            title: ticket.title, context: ticket.url?.absoluteString, source: SimulatorPreview.diff, pull: ticket, initial: .review)
        } else if SimulatorPreview.screen == "discussion" {
          TicketDetail(project: SimulatorPreview.project, ticket: ticket) {}
        } else if SimulatorPreview.screen == "edit" {
          TicketForm(project: SimulatorPreview.project, board: .pulls, item: ticket) { _ in }
        } else {
          TicketDetail(project: SimulatorPreview.project, ticket: ticket, opening: SimulatorPreview.screen == "reviewForm" ? .review : .diff) {}
        }
      } else {
        ProgressView().task {
          let forge = try? SimulatorPreview.forge()
          if let item = try? await forge?.list(.pulls).items.first {
            ticket = try? await forge?.detail(item)
          }
        }
      }
    }
  }
}

struct PreviewCode: View {
  private let markdown = SimulatorPreview.screen == "markdown"
  @State private var file: URL?
  @State private var failure = ""

  var body: some View {
    NavigationStack {
      if let file {
        let files = MaiWorkspaceFiles(configuration: .init(rootURL: file.deletingLastPathComponent()))
        Editor(connection: .local(files),
          project: SimulatorPreview.project, path: file.path, writable: true, line: markdown ? nil : 12)
      } else {
        Text(failure.isEmpty ? "Loading…" : failure).task {
          do {
            let path = URL.temporaryDirectory.resolvingSymlinksInPath().appending(path: markdown ? "README.md" : "Editor.swift")
            let code = """
              import Foundation

              final class Editor {
                var document: File?
                var cursor = 0
                var positions: [UUID: Int] = [:]

                func open(_ file: File) {
                  let saved = positions[file.id]
                  document = file
                  cursor = saved ?? 0
                  if cursor > file.length {
                    cursor = file.length
                  }
                  reveal(cursor)
                }

                func close() {
                  if let file = document {
                    positions[file.id] = cursor
                  }
                  document = nil
                  cursor = 0
                }
              }
              """
            let readme = """
              # Editor
              A small **Swift** editor that remembers your place in each file.

              ## Getting started
              Open a document with `open(_:)` to restore its cursor position.

              ```swift
              let editor = Editor()
              editor.open(file)
              ```

              ## Release checklist
              - [x] Restore cursor positions
              - [ ] Add keyboard shortcuts
              """
            try (markdown ? readme : code).write(to: path, atomically: true, encoding: .utf8)
            file = path
          } catch { failure = error.localizedDescription }
        }
      }
    }
  }
}
#endif
