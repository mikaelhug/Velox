// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Velox",
    platforms: [
        .macOS("27.0")
    ],
    products: [
        .library(name: "VeloxCore", targets: ["VeloxCore"]),
        .executable(name: "velox", targets: ["velox"]),
        .executable(name: "VeloxApp", targets: ["VeloxApp"]),
        .executable(name: "velox-porthelper", targets: ["velox-porthelper"])
    ],
    targets: [
        // Shared engine + Docker-API core. Links Virtualization.framework; both
        // the CLI and the GUI app depend on it.
        .target(
            name: "VeloxCore",
            path: "Sources/VeloxCore",
            linkerSettings: [
                .linkedFramework("Virtualization")
            ]
        ),
        // The `velox` CLI (start/status/version/update). Was the old single target.
        .executableTarget(
            name: "velox",
            dependencies: ["VeloxCore"],
            path: "Sources/velox"
        ),
        // The native SwiftUI desktop app (menu bar + dashboards + settings).
        .executableTarget(
            name: "VeloxApp",
            dependencies: ["VeloxCore"],
            path: "Sources/VeloxApp"
        ),
        // The only privileged component: a tiny root LaunchDaemon that binds loopback
        // ports <1024 and passes the listening fd back (CLAUDE.md §2 sanctioned
        // exception). Pure Darwin — no VeloxCore/Virtualization — to stay minimal.
        .executableTarget(
            name: "velox-porthelper",
            path: "Sources/velox-porthelper"
        ),
        // Dependency-free test runner (the repo targets Command Line Tools, which
        // ships no XCTest). Run with `swift run velox-selftest`.
        .executableTarget(
            name: "velox-selftest",
            dependencies: ["VeloxCore"],
            path: "Tests/SelfTest"
        )
    ]
)
