import Foundation
import MaiCore
import MaiDocuments
import MaiStandardTools
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

#if canImport(Android)
  import Android
#elseif canImport(Musl)
  import Musl
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

extension MaiCLI {
  /// `/reply` answers the last assistant message the way the reply action in
  /// the iOS app does: its text is quoted at the terminal width, `$EDITOR` opens on
  /// the quote with room underneath, and what the editor leaves is sent as if
  /// it had been typed at the prompt. An optional argument overrides the width.
  static func composeReply(
    _ argument: String,
    session: REPLSession,
    terminal: TerminalWriter
  ) async -> String? {
    let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
    // Leave the terminal's final column unused to avoid an automatic wrap.
    // MarkdownQuote reserves two more columns for the `> ` marker, leaving
    // the quoted text itself the requested screen-width-minus-three columns.
    var width = max(3, TerminalLineEditor.terminalColumns() - 1)
    if !trimmed.isEmpty {
      guard let columns = Int(trimmed), columns > 2 else {
        await terminal.line(
          "Usage: /reply [WIDTH]   (the quote wraps to the screen width by default)"
        )
        return nil
      }
      width = columns
    }
    let reply: String
    do {
      reply = try TranscriptCopy.text(
        for: .lastAssistantReply, in: session.history.messages
      ).text
    } catch {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      return nil
    }
    let quoted = MarkdownQuote.quote(reply, lineWidth: width)
    return await composeMessage(
      from: quoted + "\n\n",
      suffix: "reply.md",
      unchanged: "Reply cancelled: nothing was written under the quote.",
      terminal: terminal)
  }

  /// Compose without sending until the user has reviewed the editor's output.
  /// Cancellation restores the original; failed edits keep the last draft.
  static func composeInput(
    from original: String = "", command: String? = nil,
    editor: TerminalLineEditor, terminal: TerminalWriter
  ) async -> String? {
    var draft = original
    while true {
      guard let edited = await editTemporaryText(draft, suffix: "input.md", command: command, terminal: terminal) else {
        if !draft.isEmpty { editor.recoverInput(draft) }
        return nil
      }
      guard !edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        if !original.isEmpty { editor.recoverInput(original) }
        await terminal.line("Nothing to send: the editor left the file empty.")
        return nil
      }
      draft = edited
      await terminal.line("Edited prompt:\n" + draft)
      while true {
        let answer = editor.readLine(
          prompt: "input [send/edit/back/cancel]> ",
          completions: ["send", "edit", "back", "cancel"], rememberInput: false
        )?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if editor.wasInterrupted || answer == nil || answer == "" || answer == "cancel" || answer == "c" {
          if !original.isEmpty { editor.recoverInput(original) }
          await terminal.line("Input cancelled; original draft restored.")
          return nil
        }
        switch answer {
        case "send", "s":
          return draft
        case "back", "b":
          editor.recoverInput(draft)
          await terminal.line("Edited input restored to the prompt; Enter sends it.")
          return nil
        case "edit", "e": break
        default:
          await terminal.line("Choose send, edit, back, or cancel (Enter cancels).")
          continue
        }
        break
      }
    }
  }

  /// Opens the editor on a draft message and returns what it left, for the
  /// caller to send as if it had been typed at the prompt. A file that comes
  /// back empty, or exactly as it went in, sends nothing.
  private static func composeMessage(
    from draft: String,
    suffix: String,
    unchanged note: String,
    terminal: TerminalWriter
  ) async -> String? {
    guard let edited = await editTemporaryText(draft, suffix: suffix, terminal: terminal)
    else { return nil }
    let message = edited.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !message.isEmpty, message != draft.trimmingCharacters(in: .whitespacesAndNewlines)
    else {
      await terminal.line(note)
      return nil
    }
    return message
  }

  /// `/copy [N] [PATH]`: the last reply or the last N messages, on the system
  /// clipboard or, when PATH is given, in that file.
  static func copyToClipboard(
    _ argument: String,
    session: REPLSession,
    terminal: TerminalWriter
  ) async {
    if argument.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "help" {
      await terminal.line(copyHelp)
      return
    }
    do {
      let command = try TranscriptCopy.command(parsing: argument)
      let result = try TranscriptCopy.text(for: command.selection, in: session.history.messages)
      let count = result.messages.count
      let subject =
        command.selection == .lastAssistantReply
        ? "the last reply" : "\(count) message\(count == 1 ? "" : "s")"
      let destination: String
      if let path = command.path {
        destination = try writeCopiedText(result.text, to: path).path
      } else {
        try await SystemClipboard.write(result.text)
        destination = "the clipboard"
      }
      await terminal.confirmation(
        "Copied \(subject) (\(result.text.count) characters) to \(destination).")
    } catch is CancellationError {
      // The foreground command reports cancellation after releasing the input.
    } catch let error as TranscriptCopyError {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
      if case .invalidCount = error { await terminal.line("Usage: /copy [N] [PATH] (/help copy)") }
    } catch {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
    }
  }

  /// Writes `/copy` output to a file: `~` expands, a relative path resolves
  /// against the working directory, an existing file is replaced, and a folder
  /// is refused rather than inventing a name inside it. Text files end with a
  /// newline even though clipboard text does not.
  private static func writeCopiedText(_ text: String, to path: String) throws -> URL {
    let current = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let expanded = NSString(string: path).expandingTildeInPath
    let target = URL(fileURLWithPath: expanded, relativeTo: current).standardizedFileURL
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory)
    if path.hasSuffix("/") || (exists && isDirectory.boolValue) {
      throw CLIError.isDirectory(target.path)
    }
    let parent = target.deletingLastPathComponent()
    guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else { throw CLIError.missingFolder(parent.path) }
    let contents = text.hasSuffix("\n") ? text : text + "\n"
    try contents.write(to: target, atomically: true, encoding: .utf8)
    return target
  }

  private static func documentPath(_ argument: String) -> String {
    var path = argument
    if path.count >= 2, let first = path.first, first == "\"" || first == "'", path.last == first {
      path = String(path.dropFirst().dropLast())
    }
    // Foundation's path normalization can collapse the double slash in a URL.
    return path.hasPrefix("~") ? NSString(string: path).expandingTildeInPath : path
  }

  static func openDocument(_ argument: String, terminal: TerminalWriter) async {
    let path = documentPath(argument)
    guard !path.isEmpty else {
      await terminal.line("Usage: /open PATH|URL")
      return
    }
    let target: String
    if let url = URL(string: path), let scheme = url.scheme?.lowercased(),
      ["http", "https"].contains(scheme), url.host != nil {
      target = url.absoluteString
    } else {
      // Use an absolute path so a filename starting with "-" isn't an option.
      let file = URL(fileURLWithPath: path)
      target = file.withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? file.path
      guard FileManager.default.fileExists(atPath: target) else {
        await terminal.line("error: No such file or directory: \(path)", to: .standardError)
        return
      }
    }
    do {
      #if os(Windows)
        // Keep the target out of cmd's command text, including literal % and !.
        let env = LocalProcess.mergedEnvironment(
          ProcessInfo.processInfo.environment, overrides: ["PMAI_OPEN_TARGET": target])
        let shell = try LocalExecutable.resolve(env["COMSPEC"] ?? "cmd.exe", environment: env)
        let process = WindowsRunProcess(executable: URL(fileURLWithPath: shell),
          arguments: ["/d", "/v:off", "/s", "/c", #"start "" "%PMAI_OPEN_TARGET%""#],
          directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
          environment: env, input: .nullDevice, output: .nullDevice, errors: .nullDevice,
          parentHandles: [], manageProcessTree: false)
        try process.run()
        let status = process.waitForExit()
        if status != 0 { await terminal.line("error: start exited with status \(status)", to: .standardError) }
      #elseif os(macOS) || os(Linux)
        #if os(macOS)
          let opener = "open"
        #else
          let opener = "xdg-open"
        #endif
        let process = Process()
        try LocalProcess.configure(process, command: opener, arguments: [target])
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // xdg-open can stay alive for the lifetime of the viewer.
        process.terminationHandler = { child in
          let status = child.terminationStatus
          if status != 0 {
            Task { await terminal.line("error: \(opener) exited with status \(status)", to: .standardError) }
          }
        }
        try process.run()
      #else
        await terminal.line("error: /open is unavailable on this platform.", to: .standardError)
      #endif
    } catch {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
    }
  }

  static func catDocument(_ argument: String, session: REPLSession, terminal: TerminalWriter) async {
    let path = documentPath(argument)
    guard !path.isEmpty else {
      await terminal.line("Usage: /cat PATH|URL")
      return
    }
    do {
      let data: Data
      let filename: String
      var mimeType: String?
      if path.contains("://"), let url = URL(string: path), url.scheme != nil {
        let (body, http) = try await MaiWebFetchService.shared.download(url)
        guard (200..<300).contains(http.statusCode) else {
          await terminal.line("error: fetch returned HTTP \(http.statusCode).", to: .standardError)
          return
        }
        data = body
        filename = (http.url ?? url).lastPathComponent
        mimeType = http.mimeType?.lowercased()
        if DocumentAttachmentImporter.kind(for: data, filename: filename, mimeType: mimeType) == .html {
          let raw = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
          guard let raw else { throw DocumentImportError.notUTF8(filename) }
          let page = WebFetchContentCleaner.clean(raw, contentType: "text/html", html2md: true)
          guard !page.text.isEmpty else { throw HTMLImporter.ImportError.emptyDocument }
          await displayDocument(page.text, mimeType: page.mimeType, terminal: terminal)
          return
        }
        // Raw Markdown downloads often arrive as text/plain.
        if mimeType == "text/plain" { mimeType = nil }
      } else {
        let url = URL(fileURLWithPath: path)
        data = try DocumentAttachmentImporter.data(at: url)
        session.fileAccessLog.record(url)
        filename = url.lastPathComponent
      }
      let document = try DocumentAttachmentImporter.attachment(
        data: data, filename: filename, mimeType: mimeType, htmlMode: .markdown)
      guard case .file(let file) = document.content, let text = file.text else {
        throw DocumentImportError.emptyText(filename)
      }
      await displayDocument(text, mimeType: file.mimeType, terminal: terminal)
    } catch {
      guard !Task.isCancelled else { return }
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
    }
  }

  private static func displayDocument(_ text: String, mimeType: String, terminal: TerminalWriter) async {
    // Keep file contents from issuing terminal commands.
    var output = String(text.unicodeScalars.filter {
      $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
    })
    if output.hasSuffix("\n") { output.removeLast() }
    if mimeType == "text/markdown" {
      await terminal.markdown(output)
    } else {
      await terminal.line(output)
    }
  }

  /// `/attach PATH` converts a document to text the model can read and queues it
  /// for the next message; `/attach clear` drops everything queued so far.
  static func attachDocument(
    _ argument: String,
    session: inout REPLSession,
    ocrProvider: any OCRProvider,
    editor: TerminalLineEditor?,
    terminal: TerminalWriter
  ) async {
    var trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      await terminal.line("Usage: /attach [source|markdown|copy] PATH | /attach clear")
      await terminal.line(
        "Word, EPUB and PDF files become Markdown, JSON becomes an outline, arbitrary text/source files attach as they are, and images attach at medium size. HTML asks whether to attach its source, convert it to Markdown, or copy it into the working directory."
      )
      return
    }
    if trimmed.lowercased() == "clear" {
      let count = session.pendingContent.count
      session.pendingContent.removeAll()
      await terminal.line(
        count == 0
          ? "No pending attachments."
          : "Dropped \(count) pending attachment\(count == 1 ? "" : "s").")
      return
    }
    var htmlChoice: String?
    if trimmed.first != "\"" && trimmed.first != "'" {
      let fields = trimmed.split(maxSplits: 1, whereSeparator: \Character.isWhitespace).map(
        String.init)
      if fields.count == 2,
        ["source", "markdown", "copy"].contains(fields[0].lowercased())
      {
        htmlChoice = fields[0].lowercased()
        trimmed = fields[1]
      }
    }
    let path = documentPath(trimmed)
    let url = URL(fileURLWithPath: path)
    do {
      let data = try DocumentAttachmentImporter.data(at: url)
      session.fileAccessLog.record(url)
      let kind = DocumentAttachmentImporter.kind(for: data, filename: url.lastPathComponent)
      if kind == .image {
        session.pendingContent.append(
          try await imageContent(path: path, mode: .medium, ocrProvider: ocrProvider))
        await terminal.line(
          "Image queued at medium size: \(url.lastPathComponent). Use /image for other sizes or OCR."
        )
        return
      }
      if htmlChoice != nil, kind != .html {
        await terminal.line(
          "error: source, markdown, and copy choices apply only to HTML files.",
          to: .standardError)
        return
      }
      if kind == .html, htmlChoice == nil {
        guard isatty(STDIN_FILENO) != 0, let editor else {
          await terminal.line(
            "HTML needs a choice: /attach source \(trimmed), /attach markdown \(trimmed), or /attach copy \(trimmed).",
            to: .standardError)
          return
        }
        await terminal.line(
          "Import \(url.lastPathComponent) as HTML source, Markdown, or a working-directory file?")
        let answer = editor.readLine(
          prompt: "html [source/markdown/copy/cancel]> ",
          completions: ["source", "markdown", "copy", "cancel"],
          rememberInput: false)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !editor.wasInterrupted, let answer, !["cancel", "c", ""].contains(answer) else {
          await terminal.line("HTML import cancelled.")
          return
        }
        switch answer {
        case "source", "s", "1": htmlChoice = "source"
        case "markdown", "md", "m", "2": htmlChoice = "markdown"
        case "copy", "file", "3": htmlChoice = "copy"
        default:
          await terminal.line("HTML import cancelled: unknown choice '\(answer)'.")
          return
        }
      }
      if htmlChoice == "copy" {
        let destination = try DocumentAttachmentImporter.copy(
          data: data,
          filename: url.lastPathComponent,
          into: URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true),
          sourceURL: url)
        await terminal.line("Copied HTML to \(destination.path).")
        return
      }
      let attachment = try DocumentAttachmentImporter.attachment(
        data: data,
        filename: url.lastPathComponent,
        htmlMode: htmlChoice == "markdown" ? .markdown : .source)
      session.pendingContent.append(attachment.content)
      var message = "Attached \(attachment.name) (\(attachment.characterCount) characters"
      if let note = attachment.note { message += ", \(note)" }
      message += "); it is sent with the next message."
      await terminal.line(message)
    } catch {
      await terminal.line("error: \(error.localizedDescription)", to: .standardError)
    }
  }

  /// A closed descriptor and character devices such as /dev/null aren't
  /// attachments, even though neither is a terminal.
  private static var stdinIsFileOrPipe: Bool {
    #if os(Windows)
      return WindowsConsole.stdinIsFileOrPipe
    #else
      var info = stat()
      guard fstat(STDIN_FILENO, &info) == 0 else { return false }
      let kind = info.st_mode & mode_t(S_IFMT)
      return kind == mode_t(S_IFREG) || kind == mode_t(S_IFIFO)
    #endif
  }

  /// Only one-shot prompts implicitly consume redirected input. Otherwise
  /// stdin belongs to the REPL or a protocol server unless --stdin was given.
  static func initialAttachments(_ options: CLIOptions) throws -> [ContentPart] {
    var attachments = try options.imagePaths.map(imageContent)
    let oneShot = options.initialPrompt != nil && options.serve == nil
    guard options.readStdin || (oneShot && stdinIsFileOrPipe) else { return attachments }

    let input = FileHandle.standardInput
    var data = Data()
    while let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty {
      data.append(chunk)
      guard data.count <= DocumentAttachmentImporter.maximumFileBytes else {
        throw DocumentImportError.fileTooLarge(limit: DocumentAttachmentImporter.maximumFileBytes)
      }
    }
    do {
      let attachment = try DocumentAttachmentImporter.attachment(data: data, filename: "stdin.txt")
      attachments.append(attachment.content)
    } catch DocumentImportError.emptyText where !options.readStdin {
      return attachments
    }
    if !oneShot {
      #if os(Windows)
        guard WindowsConsole.reopenStandardInputOnConsole() else {
          throw CLIError.stdinWithoutTerminal
        }
      #else
        let tty = open("/dev/tty", O_RDONLY)
        guard tty >= 0 else { throw CLIError.stdinWithoutTerminal }
        defer { close(tty) }
        guard dup2(tty, STDIN_FILENO) >= 0 else { throw CLIError.stdinWithoutTerminal }
      #endif
    }
    return attachments
  }

  static func imageContent(path: String) throws -> ContentPart {
    let loaded = try loadImage(path: path)
    return .image(
      ImageContent(
        source: .data(loaded.data),
        mimeType: loaded.mimeType,
        name: loaded.url.lastPathComponent))
  }

  static func imageContent(
    path: String,
    mode: ImageAttachmentMode,
    ocrProvider: any OCRProvider
  ) async throws -> ContentPart {
    let loaded = try loadImage(path: path)
    return try await ImageAttachmentImporter.content(
      data: loaded.data,
      mimeType: loaded.mimeType,
      filename: loaded.url.lastPathComponent,
      mode: mode,
      ocrProvider: mode == .ocr ? ocrProvider : nil)
  }

  private static func loadImage(path: String) throws -> (data: Data, url: URL, mimeType: String) {
    let expanded = NSString(string: path).expandingTildeInPath
    let url = URL(fileURLWithPath: expanded)
    guard let data = try? Data(contentsOf: url), !data.isEmpty else {
      throw CLIError.invalidImage(path)
    }
    let mimeType: String
    switch url.pathExtension.lowercased() {
    case "png": mimeType = "image/png"
    case "gif": mimeType = "image/gif"
    case "webp": mimeType = "image/webp"
    case "heic", "heif": mimeType = "image/heic"
    default: mimeType = "image/jpeg"
    }
    return (data, url, mimeType)
  }
}
