// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Hippocampus",
    platforms: [.macOS(.v14)],
    targets: [
        // llama.cpp's own prebuilt XCFramework, pinned to the release whose
        // embeddings were checked against Ollama's (macos/llama/fetch-model).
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
