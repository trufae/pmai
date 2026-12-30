import SwiftUI

final class FileBatch: Identifiable {
  let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  private(set) var urls: [URL] = []

  init() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
  }

  @MainActor func add(_ data: Data, name: String) async throws {
    guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else {
      throw CocoaError(.fileWriteInvalidFileName)
    }
    let url = directory.appendingPathComponent(name)
    try await Task.detached { try data.write(to: url, options: [.withoutOverwriting, .completeFileProtection]) }.value
    urls.append(url)
  }

  deinit { try? FileManager.default.removeItem(at: directory) }
}

struct BatchPicker: UIViewControllerRepresentable {
  let batch: FileBatch
  let finished: (Bool) -> Void

  func makeCoordinator() -> Coordinator { Coordinator(finished) }

  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    let picker = UIDocumentPickerViewController(forExporting: batch.urls, asCopy: true)
    picker.delegate = context.coordinator
    return picker
  }

  func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

  final class Coordinator: NSObject, UIDocumentPickerDelegate {
    let finished: (Bool) -> Void
    init(_ finished: @escaping (Bool) -> Void) { self.finished = finished }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finished(false) }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
      finished(!urls.isEmpty)
    }
  }
}
