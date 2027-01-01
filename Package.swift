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
        // 7-Zip's engine with a small C interface.
        .target(name: "C7z", exclude: ["DOC", "README.md"], publicHeadersPath: "include",
                cSettings: [.define("NDEBUG"), .define("_REENTRANT"), .unsafeFlags(["-O2", "-w"])],
                cxxSettings: [.define("NDEBUG"), .define("_REENTRANT"), .unsafeFlags(["-O2", "-w"])],
                // Formats register themselves when the app starts. Nothing calls them by name, so the linker would leave them out.
                linkerSettings: [.unsafeFlags(["-Xlinker", "-all_load"], .when(platforms: [.iOS]))]),
        .target(name: "TandemCore", dependencies: ["CZ", "C7z"]),
        .target(name: "Tandem", dependencies: ["TandemCore"], resources: [.copy("Fonts")]),
    ],
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .gnucxx17
)
