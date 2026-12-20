// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SayIt",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(name: "SayItCore", targets: ["SayItCore"]),
        .executable(name: "SayIt", targets: ["SayIt"]),
    ],
    dependencies: [
        .package(url: "https://github.com/soniqo/speech-swift.git", branch: "main"),
    ],
    targets: [
        .target(
            name: "SayItCore",
            path: "Sources/SayItCore"
        ),
        .executableTarget(
            name: "SayIt",
            dependencies: [
                "SayItCore",
                .product(name: "Qwen3ASR", package: "speech-swift"),
            ],
            path: "Sources/SayIt"
        ),
        .testTarget(
            name: "SayItCoreTests",
            dependencies: ["SayItCore"],
            path: "Tests/SayItCoreTests"
        ),
    ]
)
