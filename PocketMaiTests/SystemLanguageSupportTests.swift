import Foundation
import Observation
import XCTest

@testable import PocketMai

@MainActor
final class SystemLanguageSupportTests: XCTestCase {
  func testOfflineSpeechSeparatesReadyLanguagesFromDownloads() {
    let languages = SpeechLanguages(
      installed: ["ca_ES", "en_US"], supported: ["es_ES", "ca-ES", "en-US"],
      legacy: ["ca-ES", "ja-JP"])
    XCTAssertEqual(Set(languages.live), ["ca-ES", "en-US"])
    XCTAssertEqual(Set(languages.recorded), ["ca-ES", "en-US", "ja-JP"])
    XCTAssertEqual(languages.downloads, ["es-ES"])
  }

  func testSpanishDownloadAppearsBeforeLegacyCheckFinishes() async {
    let (release, gate) = AsyncStream<Void>.makeStream()
    defer { gate.finish() }
    var updates: [SpeechLanguages] = []
    let complete = await SpeechLanguages.collect([
      { SpeechLanguages(installed: [], supported: ["es_ES"], legacy: []) },
      {
        for await _ in release { break }
        return SpeechLanguages(installed: [], supported: [], legacy: ["en_US"])
      },
    ]) { languages in
      updates.append(languages)
      gate.finish()
    }
    XCTAssertTrue(complete)
    XCTAssertEqual(updates.first?.downloads, ["es-ES"])
    XCTAssertEqual(updates.last?.downloads, ["es-ES"])
    XCTAssertEqual(updates.last?.recorded, ["en-US"])
  }

  func testSlowCatalogLoadDoesNotBlockReadersAndPublishesOnce() async throws {
    let loader = SystemLanguageSupport.CatalogLoader()
    let started = expectation(description: "Background load started")
    let published = expectation(description: "Catalog observation updated")
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }

    withObservationTracking {
      _ = loader.catalog
    } onChange: {
      published.fulfill()
    }
    loader.preload {
      XCTAssertFalse(Thread.isMainThread)
      started.fulfill()
      _ = release.wait(timeout: .now() + 5)
      return SystemLanguageSupport.Catalog(
        voices: [], recognitionLocales: ["es_ES", "en-US", "es-ES"])
    }
    await fulfillment(of: [started], timeout: 2)

    // Reads and another preload must return while the system service is still waiting.
    XCTAssertNil(loader.catalog)
    loader.preload {
      XCTFail("Preloading twice must not start another system query")
      return SystemLanguageSupport.Catalog(voices: [], recognitionLocales: [])
    }
    XCTAssertNil(loader.catalog)

    release.signal()
    await fulfillment(of: [published], timeout: 2)
    let catalog = try XCTUnwrap(loader.catalog)
    XCTAssertEqual(Set(catalog.speechRecognitionLocaleIdentifiers), ["en-US", "es-ES"])
    XCTAssertEqual(catalog.speechRecognitionLocaleIdentifiers.count, 2)
  }

  func testSelectedLanguageAndDisplayNamesDoNotNeedTheSystemCatalog() {
    XCTAssertTrue(
      SystemLanguageSupport.chatLanguageIdentifiers(including: "zz_ZZ").contains("zz-ZZ"))
    XCTAssertTrue(SystemLanguageSupport.languageDisplayName("es_ES").contains("es-ES"))
    XCTAssertEqual(SystemLanguageSupport.sortedLanguageIdentifiers(["es_ES", "es-ES"]), ["es-ES"])
  }
}
