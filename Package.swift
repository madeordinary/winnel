// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Winnel",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Winnel", targets: ["WinnelApp"]),
        .executable(name: "WinnelFixture", targets: ["WinnelFixture"]),
        .library(name: "WinnelCore", targets: ["WinnelCore"]),
        .library(name: "WinnelStorage", targets: ["WinnelStorage"]),
        .library(name: "WinnelPlatform", targets: ["WinnelPlatform"])
    ],
    targets: [
        // Optional, user-initiated updates (owner decision 2026-12-02). Same pinned release as the
        // sibling Within app; SwiftPM verifies the archive against this checksum.
        .binaryTarget(name: "Sparkle",
                      url: "https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-for-Swift-Package-Manager.zip",
                      checksum: "4c2e48a3e50ebcc2c88a58a4c7264a1a99c3c31857ce754357afb9cdb323022a"),
        .target(name: "WinnelCore"),
        .executableTarget(name: "WinnelFixture"),
        .target(name: "WinnelStorage", dependencies: ["WinnelCore"]),
        .target(name: "WinnelPlatform", dependencies: ["WinnelCore"]),
        .executableTarget(name: "WinnelApp", dependencies: ["WinnelCore", "WinnelStorage", "WinnelPlatform", "Sparkle"], resources: [.process("Resources")],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .testTarget(name: "WinnelAppTests", dependencies: ["WinnelApp"]),
        .testTarget(name: "WinnelCoreTests", dependencies: ["WinnelCore"]),
        .testTarget(name: "WinnelStorageTests", dependencies: ["WinnelStorage"]),
        .testTarget(name: "WinnelPlatformTests", dependencies: ["WinnelPlatform"])
    ],
    swiftLanguageModes: [.v6]
)
