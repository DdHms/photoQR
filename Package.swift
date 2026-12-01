// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PhotoQR",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "Quirc", exclude: ["LICENSE"]),
        .target(name: "PhotoQRCore", dependencies: ["CSQLite", "Quirc"]),
        .executableTarget(name: "PhotoQR", dependencies: ["PhotoQRCore"]),
        .executableTarget(name: "PhotoQRCoreChecks", dependencies: ["PhotoQRCore"], path: "Tests/PhotoQRCoreTests")
    ]
)
