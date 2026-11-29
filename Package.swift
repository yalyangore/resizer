// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Resizer",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "Resizer", targets: ["Resizer"]),
        .library(name: "ResizerCore", targets: ["ResizerCore"]),
    ],
    targets: [
        // Pure-Swift image completion engine (no AppKit), testable anywhere.
        .target(
            name: "ResizerCore",
            swiftSettings: [.unsafeFlags(["-Ounchecked"], .when(configuration: .release))]
        ),
        // SwiftUI macOS application.
        .executableTarget(
            name: "Resizer",
            dependencies: ["ResizerCore"]
        ),
        .testTarget(
            name: "ResizerCoreTests",
            dependencies: ["ResizerCore"]
        ),
    ]
)
