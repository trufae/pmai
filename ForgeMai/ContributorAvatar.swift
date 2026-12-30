import ImageIO
import SwiftUI

struct ContributorAvatar: View {
  let project: Project
  let name: String
  let avatar: String?
  var size: CGFloat = 26

  private var url: URL? {
    guard let avatar, var parts = URLComponents(string: avatar),
      parts.scheme == "https", parts.user == nil, parts.password == nil, let host = parts.host else { return nil }
    if host == "avatars.githubusercontent.com" && project.kind == .github {
      parts.queryItems = (parts.queryItems ?? []).filter { $0.name != "s" } + [URLQueryItem(name: "s", value: "80")]
    } else if host != URL(string: project.server)?.host { return nil }
    return parts.url
  }

  private var initials: String {
    name.split(whereSeparator: \.isWhitespace).prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
  }

  var body: some View {
    let source = url
    Portrait(source: source, initials: initials, size: size)
      .id(source)
      .frame(width: size, height: size)
      .clipShape(Circle())
      .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
      .accessibilityLabel(name)
      .accessibilityHidden(name.isEmpty)
  }
}

private struct Portrait: View {
  let source: URL?
  let initials: String
  let size: CGFloat
  @State private var image: UIImage?

  init(source: URL?, initials: String, size: CGFloat) {
    self.source = source
    self.initials = initials
    self.size = size
    _image = State(initialValue: source.flatMap { PortraitCache.shared.cached($0) })
  }

  var body: some View {
    ZStack {
      if let image {
        Image(uiImage: image).resizable().scaledToFill()
      } else {
        Circle().fill(.tint.opacity(0.12))
        if initials.isEmpty { Image(systemName: "person.fill").foregroundStyle(.secondary) }
        else { Text(verbatim: initials).font(.system(size: size * 0.43, weight: .semibold)).foregroundStyle(.tint) }
      }
    }
    .task {
      if let source, image == nil { image = await PortraitCache.shared.image(source) }
    }
  }
}

@MainActor private final class PortraitCache {
  static let shared = PortraitCache()
  private let images = NSCache<NSURL, UIImage>()
  private var pending: [URL: Task<UIImage?, Never>] = [:]
  private let session: URLSession
  private let github: URLSession

  private init() {
    images.countLimit = 200
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.timeoutIntervalForRequest = 8
    session = URLSession(configuration: config)

    // Persist only public GitHub thumbnails. Keep self-hosted avatars ephemeral.
    let publicConfig = URLSessionConfiguration.default
    publicConfig.httpShouldSetCookies = false
    publicConfig.httpCookieStorage = nil
    publicConfig.urlCredentialStorage = nil
    publicConfig.timeoutIntervalForRequest = 8
    publicConfig.urlCache = URLCache(memoryCapacity: 2 * 1024 * 1024, diskCapacity: 32 * 1024 * 1024,
      directory: URL.cachesDirectory.appending(path: "ForgeMaiAvatars", directoryHint: .isDirectory))
    github = URLSession(configuration: publicConfig)
  }

  func cached(_ url: URL) -> UIImage? { images.object(forKey: url as NSURL) }

  func image(_ url: URL) async -> UIImage? {
    if let hit = cached(url) { return hit }
    if let task = pending[url] { return await task.value }
    let client = url.host == "avatars.githubusercontent.com" ? github : session
    let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
      guard let (bytes, response) = try? await client.data(from: url),
        (response as? HTTPURLResponse)?.statusCode == 200,
        let data = CGImageSourceCreateWithData(bytes as CFData, nil),
        let thumbnail = CGImageSourceCreateThumbnailAtIndex(data, 0, [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceShouldCacheImmediately: true,
          kCGImageSourceThumbnailMaxPixelSize: 80
        ] as CFDictionary) else { return nil }
      return UIImage(cgImage: thumbnail)
    }
    pending[url] = task
    let result = await task.value
    pending[url] = nil
    if let result { images.setObject(result, forKey: url as NSURL) }
    return result
  }
}
