// swift-tools-version: 5.9
import PackageDescription

// Intentionally separate from the production PackApp package and installer.
let package = Package(
    name: "PackDesktopTest",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "PackDesktopTestHelper", targets: ["PackDesktopTestHelper"]),
        .executable(name: "PackDesktopTestWindow", targets: ["PackDesktopTestWindow"])
    ],
    targets: [
        .target(name: "DesktopReadOnlyCore"),
        .executableTarget(name: "PackDesktopTestHelper", dependencies: ["DesktopReadOnlyCore"]),
        .executableTarget(name: "PackDesktopTestWindow", dependencies: ["DesktopReadOnlyCore"]),
        .testTarget(name: "DesktopReadOnlyCoreTests", dependencies: ["DesktopReadOnlyCore"])
    ]
)
