// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Hippocampus",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Hippocampus", path: "Sources/Hippocampus"),
    ]
)
