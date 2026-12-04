// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ShadowCutover",
    // Only the platforms CI builds: macOS (swift build / swift test) and iOS (xcodebuild).
    // iOS 17 / macOS 14 is the floor because ShadowCutoverUI uses the Observation framework.
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ShadowCutover", targets: ["ShadowCutover"]),
        .library(name: "ShadowCutoverUI", targets: ["ShadowCutoverUI"]),
    ],
    targets: [
        .target(name: "ShadowCutover"),
        .target(name: "ShadowCutoverUI", dependencies: ["ShadowCutover"]),
        .testTarget(name: "ShadowCutoverTests", dependencies: ["ShadowCutover"]),
        .testTarget(name: "ShadowCutoverUITests", dependencies: ["ShadowCutoverUI", "ShadowCutover"]),
    ]
)
