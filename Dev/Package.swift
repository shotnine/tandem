// swift-tools-version: 6.0
// Command-line front end to TandemCore, used by check.sh to compare it with other tools.
import PackageDescription

let package = Package(
    name: "tandem-dev",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "..")],
    targets: [
        .executableTarget(name: "tandem-dev", dependencies: [.product(name: "TandemCore", package: "tandem")]),
    ],
    swiftLanguageModes: [.v5]
)
