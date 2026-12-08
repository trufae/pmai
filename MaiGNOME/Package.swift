// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "MaiGNOME",
  platforms: [.macOS(.v15)],
  products: [.executable(name: "pmai-gnome", targets: ["MaiGNOME"])],
  dependencies: [.package(path: "../MaiCore")],
  targets: [
    .systemLibrary(name: "CGNOME", pkgConfig: "libadwaita-1", providers: [
      .apt(["libgtk-4-dev", "libadwaita-1-dev"]),
      .yum(["gtk4-devel", "libadwaita-devel"]),
    ]),
    .systemLibrary(name: "CWebKitGTK", pkgConfig: "webkitgtk-6.0", providers: [
      .apt(["libwebkitgtk-6.0-dev"]), .yum(["webkitgtk6.0-devel"]),
    ]),
    .executableTarget(name: "MaiGNOME", dependencies: [
      "CGNOME",
      .target(name: "CWebKitGTK", condition: .when(platforms: [.linux])),
      .product(name: "MaiCore", package: "MaiCore"),
      .product(name: "MaiACP", package: "MaiCore"),
      .product(name: "MaiMarkdown", package: "MaiCore"),
      .product(name: "MaiDocuments", package: "MaiCore"),
    ]),
  ])
