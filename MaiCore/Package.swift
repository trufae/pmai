// swift-tools-version: 6.0
import PackageDescription
import Foundation

// --filter runs after SwiftPM builds every test target. Select roots before resolution.
let testProfile = Context.environment["PMAI_TEST_PROFILE"] ?? ""
let testRoots = [
  "core": ["MaiCoreTests"], "chat": ["MaiChatTests"],
  "documents": ["MaiDocumentsTests", "MaiMarkdownTests"],
  "voice": ["MaiVoiceTests"], "mobile": ["MaiMobileTests"],
  "acp": ["MaiACPTests"], "http": ["MaiCLIHTTPTests"],
][testProfile]
let focusedTests = testRoots != nil
#if os(macOS)
  let includeMLX = !focusedTests && Context.environment["PMAI_NO_MLX"] == nil
#else
  let includeMLX = false
#endif
let cliDependencies: [Target.Dependency] = [
  "MaiMeters", "MaiCore", "MaiMCP", "MaiOpenAI", "MaiPluginHost", "MaiStandardTools", "MaiVisionOCR",
  "CMaiTerminal", "MaiVoice",
  "MaiDocuments", "MaiMarkdown", "MaiACP", "MaiACPGateway", "MaiLocalProviders",
  .product(name: "Crypto", package: "swift-crypto"),
  .product(name: "QRCodeGenerator", package: "swift-qrcode-generator"),
]
var localProviderDependencies: [Target.Dependency] = ["MaiCore"]
var localProviderSwiftSettings: [SwiftSetting] = []
// canImport alone can see stale MLX modules in an incremental build directory.
// A lean build must remain lean even after building the full CLI in that graph.
if Context.environment["PMAI_NO_MLX"] != nil || focusedTests {
  localProviderSwiftSettings.append(.define("PMAI_NO_MLX"))
}
var localProviderLinkerSettings: [LinkerSetting] = []
// The MLX Hub client still requires Crypto 4.x.
let cryptoMinimumVersion: Version = includeMLX ? "4.5.2" : "5.2.0"
let packages: [String: Package.Dependency] = [
  "swift-crypto": .package(url: "https://github.com/apple/swift-crypto", cryptoMinimumVersion ..< "6.0.0"),
  "swift-nio": .package(url: "https://github.com/apple/swift-nio", from: "2.81.0"),
  "xylem": .package(url: "https://github.com/compnerd/xylem", revision: "9881c95ce3a139f4ccfa584676201516c2a5751d"),
  "swift-qrcode-generator": .package(url: "https://github.com/fwcd/swift-qrcode-generator", from: "2.0.2"),
  "Forwiroh": .package(
    name: "Forwiroh", path: Context.environment["PMAI_FORWIROH_PATH"] ?? "../Vendor/Forwiroh"),
]
var packageDependencies = packages.sorted { $0.key < $1.key }.map(\.value)
#if os(macOS)
  // Optional Foundation Models APIs follow the SDK, including when using a newer Swift toolchain.
  let sdkVersionProcess = Process()
  let sdkVersionOutput = Pipe()
  sdkVersionProcess.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
  sdkVersionProcess.arguments = ["--sdk", Context.environment["SDKROOT"] ?? "macosx", "--show-sdk-version"]
  sdkVersionProcess.standardOutput = sdkVersionOutput
  sdkVersionProcess.standardError = FileHandle.nullDevice
  if (!focusedTests || testProfile == "http"), (try? sdkVersionProcess.run()) != nil {
    let version = String(decoding: sdkVersionOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".").compactMap { Int($0) }
    sdkVersionProcess.waitUntilExit()
    if let major = version.first {
      if major > 26 || major == 26 && (version.dropFirst().first ?? 0) >= 4 {
        localProviderSwiftSettings.append(.define("PMAI_FOUNDATION_MODELS_26_4"))
      }
      if major >= 27 { localProviderSwiftSettings.append(.define("PMAI_FOUNDATION_MODELS_27")) }
    }
  }
  if includeMLX {
    var mlxPlatforms: [Platform] = [.iOS]
    #if arch(arm64)
      mlxPlatforms.append(.macOS)
    #endif
    packageDependencies += [
      .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.33.0"),
      .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.33.0"),
      .package(url: "https://github.com/DePasqualeOrg/swift-hf-api-mlx", exact: "0.2.0"),
      .package(url: "https://github.com/DePasqualeOrg/swift-tokenizers-mlx", exact: "0.3.0"),
      // These adapters use the Swift APIs shipped by PocketMai, before the Rust API migration.
      .package(url: "https://github.com/DePasqualeOrg/swift-hf-api", exact: "0.3.2"),
      .package(url: "https://github.com/DePasqualeOrg/swift-tokenizers", exact: "0.5.0"),
    ]
    localProviderDependencies += [
      .product(name: "MLX", package: "mlx-swift", condition: .when(platforms: mlxPlatforms)),
      .product(name: "MLXLLM", package: "mlx-swift-lm", condition: .when(platforms: mlxPlatforms)),
      .product(name: "MLXLMCommon", package: "mlx-swift-lm", condition: .when(platforms: mlxPlatforms)),
      .product(name: "MLXLMHFAPI", package: "swift-hf-api-mlx", condition: .when(platforms: mlxPlatforms)),
      .product(name: "MLXLMTokenizers", package: "swift-tokenizers-mlx", condition: .when(platforms: mlxPlatforms)),
      .product(name: "HFAPI", package: "swift-hf-api", condition: .when(platforms: mlxPlatforms)),
      .product(name: "Tokenizers", package: "swift-tokenizers", condition: .when(platforms: mlxPlatforms)),
    ]
    // The Tokenizers and Forwiroh Rust archives both define rust_eh_personality.
    // Dead stripping lets ld64 keep one copy; SwiftPM only strips release builds.
    localProviderLinkerSettings.append(.unsafeFlags(["-Xlinker", "-dead_strip"], .when(platforms: [.macOS])))
  }
#endif
let package = Package(
  name: "MaiCore",
  platforms: [
    .macOS(.v15),
    .iOS(.v18),
  ],
  products: [
    .library(name: "MaiCore", targets: ["MaiCore"]),
    .library(name: "MaiVoice", targets: ["MaiVoice"]),
    .library(name: "MaiOpenAI", targets: ["MaiOpenAI"]),
    .library(name: "MaiLocalProviders", targets: ["MaiLocalProviders"]),
    .library(name: "MaiChat", targets: ["MaiChat"]),
    .library(name: "MaiMobile", targets: ["MaiMobile"]),
    .library(name: "MaiMCP", targets: ["MaiMCP"]),
    .library(name: "MaiStandardTools", targets: ["MaiStandardTools"]),
    .library(name: "MaiVisionOCR", targets: ["MaiVisionOCR"]),
    .library(name: "MaiPluginSDK", targets: ["MaiPluginSDK"]),
    .library(name: "MaiPluginHost", targets: ["MaiPluginHost"]),
    .library(name: "MaiDocuments", targets: ["MaiDocuments"]),
    .library(name: "MaiMarkdown", targets: ["MaiMarkdown"]),
    .library(name: "MaiCoding", targets: ["MaiCoding"]),
    .library(name: "MaiACP", targets: ["MaiACP"]),
    .library(name: "MaiFixturePlugin", type: .dynamic, targets: ["MaiFixturePlugin"]),
    .executable(name: "pmai", targets: ["MaiCommand"]),
  ],
  dependencies: packageDependencies,
  targets: [
    .target(name: "CMaiTerminal"),
    .target(name: "CMaiWinHTTP", linkerSettings: [
      .linkedLibrary("winhttp", .when(platforms: [.windows])),
      .linkedLibrary("iphlpapi", .when(platforms: [.windows])),
    ]),
    .target(name: "MaiMeters"),
    .target(name: "MaiCore", dependencies: ["CMaiWinHTTP", "MaiMeters"]),
    .target(name: "MaiVoice", dependencies: ["MaiCore", "MaiOpenAI"]),
    .target(name: "MaiMarkdown", dependencies: ["MaiMeters"]),
    .target(name: "MaiCoding", dependencies: ["MaiCore", "MaiACP", "MaiOpenAI", "MaiStandardTools"]),
    .target(name: "MaiOpenAI", dependencies: [
      "MaiCore", .product(name: "Crypto", package: "swift-crypto"),
      .product(name: "CryptoExtras", package: "swift-crypto"),
    ]),
    .target(
      name: "MaiLocalProviders", dependencies: localProviderDependencies,
      swiftSettings: localProviderSwiftSettings, linkerSettings: localProviderLinkerSettings),
    .target(name: "MaiChat", dependencies: ["MaiCore", "MaiOpenAI"]),
    .target(name: "MaiMobile", dependencies: ["MaiCore", "MaiChat", "MaiOpenAI", "MaiMCP", "MaiACP", "MaiStandardTools", "MaiDocuments"]),
    .testTarget(name: "MaiMobileTests", dependencies: ["MaiMobile", "MaiCore", "MaiACP", "MaiStandardTools"]),
    .target(name: "MaiACP", dependencies: ["MaiCore", "MaiVoice", "MaiStandardTools", "CMaiTerminal",
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOWebSocket", package: "swift-nio"),
        .product(
          name: "Forwiroh", package: "Forwiroh",
          condition: .when(platforms: [.macOS, .iOS, .linux, .android, .windows])),
      ]),
    .target(name: "MaiACPGateway", dependencies: [
      "MaiACP", "MaiCore",
      .product(name: "NIOCore", package: "swift-nio"),
      .product(name: "NIOPosix", package: "swift-nio"),
      .product(name: "NIOHTTP1", package: "swift-nio"),
      .product(name: "NIOWebSocket", package: "swift-nio"),
    ]),
    .target(name: "MaiMCP", dependencies: ["MaiCore"]),
    .target(name: "MaiStandardTools", dependencies: ["MaiCore", "MaiDocuments", "MaiVisionOCR", "CMaiTerminal"]),
    .target(name: "MaiVisionOCR", dependencies: ["MaiCore"]),
    .target(name: "MaiDocuments", dependencies: [
      "MaiCore", "MaiMarkdown",
      .product(name: "SAXParser", package: "xylem", condition: .when(platforms: [.linux, .android, .windows])),
      .product(name: "XMLCore", package: "xylem", condition: .when(platforms: [.linux, .android, .windows])),
    ]),
    .target(
      name: "CMaiPluginABI",
      publicHeadersPath: "include"),
    .target(
      name: "MaiPluginSDK",
      dependencies: ["CMaiPluginABI"]),
    .target(
      name: "MaiPluginHost",
      dependencies: ["MaiCore", "MaiPluginSDK", "CMaiPluginABI"]),
    .target(
      name: "MaiFixturePlugin",
      dependencies: ["MaiPluginSDK", "CMaiPluginABI"]),
    .target(
      name: "MaiCLI",
      dependencies: cliDependencies,
      path: "Sources/MaiCLI",
      exclude: ["VoiceInfo.plist"]),
    .executableTarget(
      name: "MaiCommand", dependencies: ["MaiCLI"],
      linkerSettings: [
        // musl uses PT_GNU_STACK for new pthreads. Its default 128 KiB stack
        // overflows when /remote serve opens Forwiroh on a Dispatch worker.
        .unsafeFlags(["-Xlinker", "-z", "-Xlinker", "stack-size=2097152"], .when(platforms: [.linux])),
        .linkedLibrary("user32", .when(platforms: [.windows])),
        .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
          "-Xlinker", URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Sources/MaiCLI/VoiceInfo.plist").path], .when(platforms: [.macOS])),
        .linkedLibrary("ssl", .when(platforms: [.android])),
        .linkedLibrary("crypto", .when(platforms: [.android])),
        .linkedLibrary("z", .when(platforms: [.android])),
      ]),
    .testTarget(name: "MaiVoiceTests", dependencies: ["MaiVoice", "MaiCore"]),
    .testTarget(
      name: "MaiChatTests",
      dependencies: ["MaiChat", "MaiCore"]),
    .testTarget(
      name: "MaiCoreTests",
      dependencies: ["MaiCore", "MaiTestSupport"]),
    .target(name: "MaiTestSupport", dependencies: ["MaiCore"], path: "Tests/Support"),
    .testTarget(name: "MaiOpenAITests", dependencies: ["MaiCore", "MaiOpenAI", "MaiTestSupport"]),
    .testTarget(name: "MaiMCPTests", dependencies: ["MaiCore", "MaiMCP", "MaiTestSupport"]),
    .testTarget(name: "MaiStandardToolsTests", dependencies: ["MaiCore", "MaiStandardTools"]),
    .testTarget(name: "MaiDocumentsTests", dependencies: ["MaiCore", "MaiDocuments", "MaiMarkdown"]),
    .testTarget(name: "MaiMarkdownTests", dependencies: ["MaiMarkdown"]),
    .testTarget(name: "MaiACPTests", dependencies: ["MaiCore", "MaiACP", "MaiStandardTools", "MaiTestSupport"]),
    .testTarget(name: "MaiCLIHTTPTests", dependencies: ["MaiCLI", "MaiCore", "MaiACP", "MaiACPGateway", "MaiCoding"]),
    .testTarget(name: "MaiLocalProvidersTests", dependencies: ["MaiCore", "MaiLocalProviders"]),
    .testTarget(name: "MaiPluginTests", dependencies: [
      "MaiCore", "MaiMCP", "MaiPluginHost", "MaiStandardTools", "MaiVisionOCR",
    ]),
  ])

#if os(macOS)
if !focusedTests {
  package.products.append(.library(name: "MaiUI", targets: ["MaiUI"]))
  package.products.append(.library(name: "MaiWorkspaceUI", targets: ["MaiWorkspaceUI"]))
  package.targets.append(.target(name: "MaiUI", dependencies: ["MaiCore", "MaiMarkdown"]))
  package.targets.append(.target(name: "MaiWorkspaceUI", dependencies: ["MaiCore", "MaiACP", "MaiUI"]))
  package.dependencies.append(.package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.5"))
  package.products.append(.library(name: "MaiTerminalUI", targets: ["MaiTerminalUI"]))
  package.targets.append(.target(name: "MaiTerminalUI",
    dependencies: ["MaiCore", "MaiACP", .product(name: "SwiftTerm", package: "SwiftTerm", condition: .when(platforms: [.iOS]))]))
  package.products.append(.executable(name: "pmai-mac", targets: ["MaiMac"]))
  package.targets.append(.executableTarget(name: "MaiMac",
    dependencies: ["MaiCLI", "MaiCore", "MaiACP", "MaiMarkdown", "MaiUI", "MaiWorkspaceUI", "MaiStandardTools", "MaiDocuments", "MaiVoice",
      .product(name: "SwiftTerm", package: "SwiftTerm")]))
}
#endif

if var pending = testRoots {
  let targets = Dictionary(uniqueKeysWithValues: package.targets.map { ($0.name, $0) })
  var names = Set<String>()
  var dependencies = Set<String>()
  while let name = pending.popLast() {
    guard names.insert(name).inserted, let target = targets[name] else { continue }
    for dependency in target.dependencies {
      switch dependency {
      case .byNameItem(let name, _), .targetItem(let name, _):
        pending.append(name)
      case .productItem(_, let package?, _, _):
        dependencies.insert(package)
      default:
        fatalError("Specify the package for external products in focused builds")
      }
    }
  }
  package.targets.removeAll { !names.contains($0.name) }
  package.products.removeAll { !names.contains($0.name) }
  package.dependencies = dependencies.sorted().compactMap { packages[$0] }
}
