import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import PocketMai

final class ImageAttachmentImportTests: XCTestCase {
  @MainActor
  func testPNGFromFilesOffersOriginalBytesAndTransparentResize() async throws {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = false
    let png = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 100), format: format)
      .pngData { renderer in
        renderer.cgContext.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        renderer.cgContext.fill(CGRect(x: 100, y: 0, width: 100, height: 100))
      }

    for filename in ["Screenshot.png", "Screenshot.bin"] {
      try await withTemporaryFile(name: filename, data: png) { url in
        let image = try await imagePickedFromFiles(at: url)
        let original = try image.attachment(size: .full)
        XCTAssertEqual(original.dataBase64, png.base64EncodedString())
        XCTAssertEqual(original.filename, "Screenshot.png")
        XCTAssertEqual(original.mimeType, "image/png")
        let attachment = try image.attachment(size: .tiny)
        XCTAssertEqual(attachment.kind, .image)
        XCTAssertEqual(attachment.filename, "Screenshot.png")
        XCTAssertEqual(attachment.mimeType, "image/png")
        XCTAssertEqual(attachment.width, 100)
        XCTAssertEqual(attachment.height, 50)

        let bytes = try XCTUnwrap(attachment.dataBase64.flatMap { Data(base64Encoded: $0) })
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        let resized = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(resized.width, 100)
        XCTAssertEqual(resized.height, 50)
        var pixels = [UInt8](repeating: 0, count: 8)
        try pixels.withUnsafeMutableBytes { bytes in
          let context = try XCTUnwrap(CGContext(
            data: bytes.baseAddress, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
          context.interpolationQuality = .none
          context.draw(resized, in: CGRect(x: 0, y: 0, width: 2, height: 1))
        }
        XCTAssertEqual(pixels[3], 0)
        XCTAssertEqual(pixels[7], 255)
      }
    }
  }

  @MainActor
  func testSVGFromFilesKeepsOriginalAndCanRenderPNG() async throws {
    let svg = """
      <svg xmlns="http://www.w3.org/2000/svg" width="50" height="25">
        <rect width="25" height="25" fill="red"/>
      </svg>
      """
    let data = Data(svg.utf8)
    try await withTemporaryFile(name: "diagram.svg", data: data) { url in
      let image = try await imagePickedFromFiles(at: url)
      let original = try image.attachment(size: .full)
      XCTAssertEqual(original.filename, "diagram.svg")
      XCTAssertEqual(original.mimeType, "image/svg+xml")
      XCTAssertEqual(original.dataBase64, data.base64EncodedString())
      let preview = await AttachmentImageLoader.shared.image(for: original, maxPixelDimension: nil)
      XCTAssertEqual(preview?.size, CGSize(width: 50, height: 25))

      let attachment = try image.attachment(size: .tiny)
      XCTAssertEqual(attachment.filename, "diagram.png")
      XCTAssertEqual(attachment.mimeType, "image/png")
      XCTAssertEqual(attachment.width, 50)
      XCTAssertEqual(attachment.height, 25)
    }
  }

  @MainActor
  func testCorruptPNGFromFilesReportsAnImageDecodeFailure() async throws {
    let truncatedPNG = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
    try await withTemporaryFile(name: "broken.png", data: truncatedPNG) { url in
      do {
        _ = try await imagePickedFromFiles(at: url)
        XCTFail("Corrupt PNG should not be attached")
      } catch ComposerAttachmentImporter.ImageError.unreadable(let filename) {
        XCTAssertEqual(filename, "broken.png")
      }
    }
  }

  @MainActor
  private func imagePickedFromFiles(at url: URL) async throws -> ComposerAttachmentImporter.Image {
    guard case .image(let source) = try ComposerAttachmentImporter.readFile(
      at: url, filename: url.lastPathComponent)
    else {
      XCTFail("Expected Files to route this item to the image importer")
      throw CocoaError(.fileReadCorruptFile)
    }
    return try await source.decode()
  }

  @MainActor
  private func withTemporaryFile(
    name: String, data: Data, run: (URL) async throws -> Void
  ) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent(name)
    try data.write(to: url)
    try await run(url)
  }
}
