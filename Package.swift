// swift-tools-version:6.0
import PackageDescription

// Built on a Command Line Tools-only machine (no Xcode): its Testing/XCTest
// modules are absent or incomplete, so tests live in a plain executable
// target with a micro-harness, run via `swift run ClaudeMeterTestRunner`
// (wrapped by scripts/test.sh).
let package = Package(
    name: "ClaudeMeter",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "ClaudeMeterCore"),
        .executableTarget(
            name: "ClaudeMeter",
            dependencies: ["ClaudeMeterCore"],
            resources: [.process("Resources")]
        ),
        .executableTarget(
            name: "ClaudeMeterTestRunner",
            dependencies: ["ClaudeMeterCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
