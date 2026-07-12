// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NetPeekCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "NetPeekCore", targets: ["NetPeekCore"])
    ],
    targets: [
        // C shim: libproc / sysctl / kernel-control headers Swift can't
        // import directly, plus self-defined ntstat wire structs (§3.2).
        .target(name: "CNetPeek"),
        .target(
            name: "NetPeekCore",
            dependencies: ["CNetPeek"],
            // OS-provided SQLite (import SQLite3); no third-party wrapper.
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(name: "NetPeekCoreTests", dependencies: ["NetPeekCore"]),
    ]
)
