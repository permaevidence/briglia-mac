// swift-tools-version: 5.10
import PackageDescription

// Briglia for Mac. `HostKit` is everything the starter does to the real
// system (files, processes, the socket, the lease); the rules it follows are
// the pure `StarterCore`. `BrigliaHost` is the starter, `Briglia` the app;
// `FakeBriglia` stands in for the CLI in tests and in the screenshot lab.
// A lab build (`-Xswiftc -DLAB`) has its own identifiers and folders and can
// neither register against nor adopt the real install.
let package = Package(
    name: "BrigliaMac",
    platforms: [.macOS("15.0")],
    dependencies: [.package(path: "../StarterCore")],
    targets: [
        // The CLI's own release verifier (`CLIInstall/ReleaseVerify.swift`, byte for byte) has its test keys, channels
        // and `-dev` versions only under TEST_RELEASE_POLICY: debug builds (the tests) and the lab bundle, never a
        // shipped flavour (Beta B design §3.2).
        .target(name: "HostKit", dependencies: ["StarterCore"],
                swiftSettings: [.define("TEST_RELEASE_POLICY", .when(configuration: .debug))]),
        .executableTarget(name: "BrigliaHost", dependencies: ["HostKit"]),
        .target(name: "BrigliaUI", dependencies: ["HostKit"]),
        .executableTarget(name: "Briglia", dependencies: ["BrigliaUI", "HostKit"]),
        .executableTarget(name: "FakeBriglia", dependencies: ["HostKit"]),
        .executableTarget(name: "ProcStandIn"),
        .target(name: "ChatTestSupport", path: "Tests/ChatTestSupport"),
        .testTarget(name: "HostKitTests", dependencies: ["HostKit", "ProcStandIn", "ChatTestSupport"], resources: [.copy("Resources")]),
        .testTarget(name: "BrigliaUITests", dependencies: ["BrigliaUI", "ProcStandIn", "ChatTestSupport"]),
    ]
)
