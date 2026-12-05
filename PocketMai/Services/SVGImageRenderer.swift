import UIKit
import WebKit

@MainActor
final class SVGImageRenderer: NSObject, WKNavigationDelegate {
  private let webView: WKWebView
  private var continuation: CheckedContinuation<UIImage, Error>?
  private var timeout: Task<Void, Never>?
  private var maxDimension: Int?
  private var source: String?

  private override init() {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.defaultWebpagePreferences.allowsContentJavaScript = false
    webView = WKWebView(
      frame: CGRect(x: 0, y: 0, width: 300, height: 150), configuration: configuration)
    super.init()
    webView.navigationDelegate = self
    webView.isOpaque = false
    webView.backgroundColor = .clear
    webView.scrollView.backgroundColor = .clear
    webView.scrollView.isScrollEnabled = false
    webView.scrollView.contentInsetAdjustmentBehavior = .never
  }

  static func render(_ data: Data, maxDimension: Int? = 1024) async throws -> UIImage {
    let renderer = SVGImageRenderer()
    renderer.maxDimension = maxDimension
    return try await renderer.image(from: data)
  }

  private func image(from data: Data) async throws -> UIImage {
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        self.continuation = continuation
        source = data.base64EncodedString()
        webView.loadHTMLString(
          """
          <!doctype html><meta http-equiv="Content-Security-Policy"
            content="default-src 'none'; img-src data:">
          """, baseURL: nil)
        timeout = Task { [weak self] in
          do {
            try await Task.sleep(for: .seconds(15))
            self?.finish(.failure(URLError(.timedOut)))
          } catch {}
        }
      }
    } onCancel: {
      Task { @MainActor in
        self.finish(.failure(CancellationError()))
      }
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard let source else { return }
    self.source = nil
    Task {
      do {
        // Decode in image mode, which disables SVG scripts and external resources.
        // Keep the image detached so rendering only depends on decoding, not page layout.
        let result = try await webView.callAsyncJavaScript(
          """
          const svg = new TextDecoder().decode(Uint8Array.from(atob(source), c => c.charCodeAt(0)));
          const root = new DOMParser().parseFromString(svg, 'image/svg+xml').documentElement;
          if (root.localName !== 'svg') throw new Error('Invalid SVG');
          const image = new Image();
          image.src = 'data:image/svg+xml;base64,' + source;
          await image.decode();
          const viewBox = root.viewBox.baseVal;
          const length = value => value.baseVal.unitType !== 2 && value.baseVal.value > 0
            ? value.baseVal.value : 0;
          let width = length(root.width);
          let height = length(root.height);
          if (viewBox.width > 0 && viewBox.height > 0) {
            if (!width) width = height ? height * viewBox.width / viewBox.height : viewBox.width;
            if (!height) height = width * viewBox.height / viewBox.width;
          }
          width ||= image.naturalWidth;
          height ||= image.naturalHeight;
          const longestSide = maxDimension ?? Math.max(width, height);
          if (![width, height, longestSide].every(value => Number.isFinite(value) && value > 0)
              || longestSide > 8192) throw new Error('Invalid SVG dimensions');
          const scale = longestSide / Math.max(width, height);
          const canvas = document.createElement('canvas');
          canvas.width = Math.max(1, Math.round(width * scale));
          canvas.height = Math.max(1, Math.round(height * scale));
          if (canvas.width * canvas.height > 16777216) throw new Error('SVG is too large');
          // This canvas is only read back as PNG; avoid a GPU-backed surface.
          const context = canvas.getContext('2d', { willReadFrequently: true });
          context.drawImage(image, 0, 0, canvas.width, canvas.height);
          return canvas.toDataURL('image/png').split(',')[1];
          """,
          arguments: ["source": source, "maxDimension": maxDimension.map { $0 as Any } ?? NSNull()],
          in: nil, contentWorld: .defaultClient)
        guard continuation != nil else { return }
        guard let encoded = result as? String,
          let png = Data(base64Encoded: encoded), let image = UIImage(data: png)
        else {
          throw URLError(.cannotDecodeContentData)
        }
        finish(.success(image))
      } catch {
        finish(.failure(error))
      }
    }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    finish(.failure(error))
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
  ) {
    finish(.failure(error))
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    finish(.failure(URLError(.cannotDecodeContentData)))
  }

  private func finish(_ result: Result<UIImage, Error>) {
    guard let continuation else { return }
    self.continuation = nil
    source = nil
    timeout?.cancel()
    timeout = nil
    webView.navigationDelegate = nil
    webView.stopLoading()
    continuation.resume(with: result)
  }
}
