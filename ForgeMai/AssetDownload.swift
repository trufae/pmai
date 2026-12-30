import MaiForge
import SwiftUI

struct AssetDownload: View {
  let project: Project
  let name: String
  let size: Int64
  let download: (Forge) async throws -> URL
  @Environment(Desk.self) private var desk
  @State private var downloading = false
  @State private var failure = ""

  var body: some View {
    VStack(alignment: .leading) {
      Button {
        downloading.toggle()
      } label: {
        HStack {
          Label(name, systemImage: downloading ? "stop.circle" : "arrow.down.circle")
          Spacer()
          Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)).font(.caption)
        }
      }
      if !failure.isEmpty { Text(failure).font(.caption).foregroundStyle(.red) }
    }
    .task(id: downloading) {
      guard downloading else { return }
      failure = ""
      do {
        let file = try await download(desk.forge(project))
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        let picker = try ExportedAsset(file: file, name: name)
        destination = picker
      } catch {
        if !Task.isCancelled { failure = error.localizedDescription }
      }
      if !Task.isCancelled { downloading = false }
    }
    .sheet(item: $destination) { item in
      AssetPicker(asset: item)
    }
  }

  @State private var destination: ExportedAsset?
}

private final class ExportedAsset: Identifiable {
  let url: URL

  init(file: URL, name: String) throws {
    guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else {
      throw ForgeError.invalidResponse
    }
    let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    url = folder.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    do { try FileManager.default.moveItem(at: file, to: url) }
    catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
  }

  deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

private struct AssetPicker: UIViewControllerRepresentable {
  let asset: ExportedAsset
  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    UIDocumentPickerViewController(forExporting: [asset.url], asCopy: true)
  }
  func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
