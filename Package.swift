// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Shepot",
    defaultLocalization: "ru",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Shepot", targets: ["Shepot"])],
    targets: [
        .target(name: "WhisperCore"),
        // macOS static libraries pinned to the sherpa-onnx 2.0.4 Swift package.
        .binaryTarget(
            name: "SherpaOnnxMacOS",
            url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/xcframework/sherpa-onnx-v2.0.4-macos-static.xcframework.zip",
            checksum: "6bf091daa974d63f63230b5f444d6439108d068e27d0f394e7465ab349e194b6"
        ),
        .binaryTarget(
            name: "OnnxruntimeMacOS",
            url: "https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.28.2/onnxruntime-macos-static-xcframework-1.28.2.xcframework.zip",
            checksum: "cb0b0bec912c77229517c463e28a3fac9674c521f9599919efff1ef2b42f3da0"
        ),
        .executableTarget(
            name: "Shepot", dependencies: ["WhisperCore", "SherpaOnnxMacOS", "OnnxruntimeMacOS"],
            resources: [.process("Resources")],
            linkerSettings: [.linkedLibrary("c++"), .linkedFramework("CoreML")]
        ),
        .testTarget(name: "WhisperCoreTests", dependencies: ["WhisperCore"]),
        .testTarget(name: "ShepotTests", dependencies: ["Shepot", "WhisperCore"])
    ]
)
