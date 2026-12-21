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
        .package(url: "https://github.com/ml-explore/mlx-swift", from: "0.31.4"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.31.4"),
        .package(url: "https://github.com/huggingface/swift-huggingface.git", from: "1.0.2"),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.4.0"),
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
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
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
