import CoreTransferable
import ImageIO
import MaiDocuments
import UIKit
import UniformTypeIdentifiers

enum ComposerAttachmentImporter {
  enum File: Sendable {
    case image(ImageSource)
    case document(Document)
  }

  struct Document: Sendable {
    let data: Data
    let filename: String
    let mimeType: String?
    let kind: DocumentAttachmentKind
  }

  static func readFile(at url: URL, filename: String) throws -> File {
    let data = try DocumentAttachmentImporter.data(at: url)
    let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
    let mimeType = type?.preferredMIMEType
    let kind = DocumentAttachmentImporter.kind(for: data, filename: filename, mimeType: mimeType)
    let image = ImageSource(data: data, filename: filename, contentType: type)
    if kind == .image || (kind == .text && image.isImage) {
      return .image(image)
    }
    return .document(.init(data: data, filename: filename, mimeType: mimeType, kind: kind))
  }

  struct Photo: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
      DataRepresentation(importedContentType: .image) { Self(data: $0) }
    }
  }

  struct ImageSource: Sendable {
    let data: Data
    let filename: String
    var contentType: UTType?

    private var filenameType: UTType? {
      let suffix = (filename as NSString).pathExtension
      return suffix.isEmpty ? nil : UTType(filenameExtension: suffix)
    }

    private var isSVG: Bool { contentType == .svg || filenameType == .svg }

    fileprivate var isImage: Bool {
      if contentType?.conforms(to: .image) == true || filenameType?.conforms(to: .image) == true {
        return true
      }
      guard let source = CGImageSourceCreateWithData(data as CFData, nil),
        let identifier = CGImageSourceGetType(source)
      else { return false }
      return UTType(identifier as String)?.conforms(to: .image) == true
    }

    func decode() async throws -> Image {
      if let decoded = await AttachmentImageLoader.decodeImage(data) {
        return Image(
          filename: filename, image: decoded.value,
          original: Original(data: data, type: decoded.type ?? contentType ?? filenameType))
      }
      try Task.checkCancellation()
      if isSVG, let image = try? await SVGImageRenderer.render(data, maxDimension: nil) {
        return Image(filename: filename, image: image, original: Original(data: data, type: .svg))
      }
      try Task.checkCancellation()
      throw ImageError.unreadable(filename)
    }
  }

  // The UIImage is immutable. The same decoded pixels can be encoded off the main actor.
  struct Image: @unchecked Sendable {
    let filename: String
    let image: UIImage
    var original: Original?

    func attachment(size: AttachmentImageSize) throws -> ChatAttachment {
      if size == .full, let original {
        return .image(
          filename: original.filename(matching: filename), data: original.data,
          mimeType: original.type?.preferredMIMEType ?? "application/octet-stream",
          width: Int((image.size.width * image.scale).rounded()),
          height: Int((image.size.height * image.scale).rounded()))
      }
      let output = try encode(maxDimension: size.maxDimension, lossless: size == .full)
      return .image(
        filename: output.filename, data: output.data, mimeType: output.mimeType,
        width: output.width, height: output.height)
    }

    func encode(maxDimension: Int?, lossless: Bool = false) throws -> EncodedImage {
      let alpha = image.cgImage?.alphaInfo
      let type = original?.type
      let usesPNG = lossless || type == .png || type == .svg || alpha == .first || alpha == .last
        || alpha == .premultipliedFirst || alpha == .premultipliedLast || alpha == .alphaOnly
      let pixelSize = CGSize(
        width: image.size.width * image.scale, height: image.size.height * image.scale)
      let longestSide = max(pixelSize.width, pixelSize.height)
      guard longestSide.isFinite, pixelSize.width > 0, pixelSize.height > 0 else {
        throw ImageError.encodingFailed(filename)
      }
      let scale = maxDimension.map { min(1, CGFloat($0) / longestSide) } ?? 1
      let size = CGSize(
        width: max(1, floor(pixelSize.width * scale)),
        height: max(1, floor(pixelSize.height * scale)))
      let resized: UIImage
      if scale < 1 || (lossless && image.imageOrientation != .up) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = !usesPNG
        resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
          image.draw(in: CGRect(origin: .zero, size: size))
        }
      } else {
        resized = image
      }
      guard let data = usesPNG ? resized.pngData() : resized.jpegData(compressionQuality: 0.82)
      else { throw ImageError.encodingFailed(filename) }
      let stem = (filename as NSString).deletingPathExtension
      return EncodedImage(
        filename: stem + (usesPNG ? ".png" : ".jpg"), data: data,
        mimeType: usesPNG ? "image/png" : "image/jpeg",
        width: Int(size.width), height: Int(size.height))
    }
  }

  struct Original: Sendable {
    let data: Data
    let type: UTType?

    func filename(matching name: String) -> String {
      guard let type, let suffix = type.preferredFilenameExtension else { return name }
      let currentSuffix = (name as NSString).pathExtension
      if !currentSuffix.isEmpty, UTType(filenameExtension: currentSuffix) == type { return name }
      return (name as NSString).deletingPathExtension + "." + suffix
    }
  }

  struct EncodedImage: Sendable {
    let filename: String
    let data: Data
    let mimeType: String
    let width: Int
    let height: Int
  }

  enum ImageError: LocalizedError {
    case unreadable(String)
    case encodingFailed(String)

    var errorDescription: String? {
      switch self {
      case .unreadable(let filename):
        "“\(filename)” arrived, but could not be decoded as an image."
      case .encodingFailed(let filename):
        "Could not encode “\(filename)” as an image attachment."
      }
    }
  }
}
