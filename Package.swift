// swift-tools-version: 6.2
// Built by build.sh through xcodebuild: plain `swift build` cannot compile MLX's Metal shaders.
import PackageDescription

let tinyasr = "\(Context.packageDirectory)/vendor/tinyasr"

let package = Package(
    name: "KehDo",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.33.0", traits: []),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0"),
    ],
    targets: [
        .executableTarget(
            name: "KehDo",
            dependencies: [
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ],
            path: "Sources",
            exclude: ["Bridge.h"],
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-import-objc-header", "\(Context.packageDirectory)/Sources/Bridge.h", "-Xcc", "-I\(tinyasr)/include"]),
            ],
            linkerSettings: [.unsafeFlags(["\(tinyasr)/target/release/libtinyasr.a"])]
        ),
    ]
)
