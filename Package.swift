// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PocketFinder",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CDisk"),
        .target(name: "FatCore", dependencies: ["CDisk"]),
        .executableTarget(name: "PocketFinder", dependencies: ["FatCore", "CDisk"]),
        // Command-line front end to FatCore, used by scripts/fuzz.py.
        .executableTarget(name: "fattool", dependencies: ["FatCore"]),
    ]
)
