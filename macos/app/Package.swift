// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The oldest macOS this build runs on, set by macos/bundle per kind of Mac:
// 15.0 for Apple silicon, 13.3 for Intel (older Intel Macs; llama.cpp's
// framework needs 13.3). It's a build setting, not just a label: built for
// 13.3, llama.cpp's Metal code on Apple silicon picked GPU kernels its
// library doesn't have and crashed on the first embedding.
let minMacOS = ProcessInfo.processInfo.environment["HIPPOCAMPUS_MIN_MACOS"] ?? "15.0"

let package = Package(
    name: "Hippocampus",
    platforms: [.macOS(minMacOS)],
    targets: [
        // llama.cpp's own prebuilt XCFramework, pinned to the release whose
        // embeddings were checked against Ollama's (ModelStore.swift).
        .binaryTarget(
            name: "llama",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b12977/llama-b12977-xcframework.zip",
            checksum: "d67f2446d7ba353cd7145f4fc5ff36f1b92698334ee1fefed81de4bacfbad322"
        ),
        .executableTarget(
            name: "Hippocampus",
            dependencies: ["llama"],
            path: "Sources/Hippocampus",
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
    ],
    // Swift 6's strict concurrency checking fights the llama.cpp C pointers;
    // the app keeps them on one queue instead.
    swiftLanguageModes: [.v5]
)
