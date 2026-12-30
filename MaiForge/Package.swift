// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "MaiForge",
  platforms: [.iOS(.v18), .macOS(.v15)],
  products: [.library(name: "MaiForge", targets: ["MaiForge"])],
  targets: [.target(name: "MaiForge"), .testTarget(name: "MaiForgeTests", dependencies: ["MaiForge"])]
)
