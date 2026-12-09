// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PackApp",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "PackMCPHTTPS", path: "Sources/PackMCPHTTPS", linkerSettings: [.linkedLibrary("curl")]),
        .target(name: "PackCore", dependencies: ["PackMCPHTTPS"], path: "Sources/PackCore"),
        .executableTarget(name: "PackApp", dependencies: ["PackCore"], path: "Sources/PackApp"),
        .testTarget(name: "PackCoreTests", dependencies: ["PackCore", "PackApp"], path: "Tests/PackCoreTests")
    ]
)
