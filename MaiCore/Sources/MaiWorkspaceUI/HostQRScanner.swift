#if os(iOS)
import AVFoundation
import SwiftUI
import VisionKit

public struct HostQRScanner: View {
  @Environment(\.dismiss) private var dismiss
  @State private var ready = false
  private let onCode: (String) -> Void
  private let onFailure: (String) -> Void

  public init(onCode: @escaping (String) -> Void, onFailure: @escaping (String) -> Void) {
    self.onCode = onCode
    self.onFailure = onFailure
  }

  public var body: some View {
    NavigationStack {
      Group {
        if ready {
          GatewayQRScanner(onCode: onCode, onFailure: onFailure)
        } else {
          ProgressView("Opening camera…")
        }
      }
      .navigationTitle("Scan Host QR")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
      }
    }
    .task {
      let allowed = await AVCaptureDevice.requestAccess(for: .video)
      guard !Task.isCancelled else { return }
      guard allowed else {
        onFailure("Allow camera access in iOS Settings or paste the connection link.")
        return
      }
      guard DataScannerViewController.isAvailable else {
        onFailure("Camera scanning is unavailable. Paste the connection link instead.")
        return
      }
      ready = true
    }
  }
}

private struct GatewayQRScanner: UIViewControllerRepresentable {
  let onCode: (String) -> Void
  let onFailure: (String) -> Void

  func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode, onFailure: onFailure) }
  func makeUIViewController(context: Context) -> DataScannerViewController {
    let controller = DataScannerViewController(
      recognizedDataTypes: [.barcode(symbologies: [.qr])],
      qualityLevel: .balanced, recognizesMultipleItems: false, isGuidanceEnabled: true,
      isHighlightingEnabled: true)
    controller.delegate = context.coordinator
    let coordinator = context.coordinator
    Task { @MainActor in
      do { try controller.startScanning() } catch {
        coordinator.onFailure(error.localizedDescription)
      }
    }
    return controller
  }
  func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
  static func dismantleUIViewController(
    _ controller: DataScannerViewController, coordinator: Coordinator
  ) {
    controller.stopScanning()
  }
  final class Coordinator: NSObject, DataScannerViewControllerDelegate {
    let onCode: (String) -> Void
    let onFailure: (String) -> Void
    var delivered = false
    init(onCode: @escaping (String) -> Void, onFailure: @escaping (String) -> Void) {
      self.onCode = onCode
      self.onFailure = onFailure
    }
    func dataScanner(
      _ scanner: DataScannerViewController,
      becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
    ) {
      scanner.stopScanning()
      onFailure(error.localizedDescription)
    }
    func dataScanner(
      _ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
      allItems: [RecognizedItem]
    ) {
      guard !delivered else { return }
      for case .barcode(let barcode) in addedItems {
        if let text = barcode.payloadStringValue {
          delivered = true
          scanner.stopScanning()
          onCode(text)
          return
        }
      }
    }
  }
}
#endif
