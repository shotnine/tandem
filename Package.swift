// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Tandem",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        // xtool bundles this library product into the iOS app.
        .library(name: "Tandem", targets: ["Tandem"]),
        // Archives, PDF, music tags: plain Swift, also tested on Linux by Dev/.
        .library(name: "TandemCore", targets: ["TandemCore"]),
    ],
    targets: [
        .systemLibrary(name: "CZ"),
        .target(name: "TandemCore", dependencies: ["CZ"]),
        .target(name: "Tandem", dependencies: ["TandemCore"]),
    ],
    swiftLanguageModes: [.v5]
)
