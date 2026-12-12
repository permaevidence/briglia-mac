// swift-tools-version: 5.10
import PackageDescription

// The starter's lifecycle rules as pure functions: stored records and
// observations in, effects out. No process, file or socket is touched here,
// so every table of the Beta A lifecycle design is a unit test.
let package = Package(
    name: "StarterCore",
    platforms: [.macOS("15.0")],
    products: [.library(name: "StarterCore", targets: ["StarterCore"])],
    targets: [
        .target(name: "StarterCore"),
        .testTarget(name: "StarterCoreTests", dependencies: ["StarterCore"]),
    ]
)
