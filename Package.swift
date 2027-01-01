// swift-tools-version: 6.2
import PackageDescription
import Foundation

let executableInfoPlist = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("Config/Info.plist").path

let package = Package(
    name: "Astation",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "astation",
            targets: ["Menubar"]
        )
    ],
    dependencies: [
        .package(path: "native-remote"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.0.0"),
        .package(url: "https://github.com/AgoraIO/AgoraRtcEngine_macOS.git", exact: "4.7.0"),
        // Signaling. Not AgoraRtm_Apple: that one brings an aosl of its own beside the one of the voice library.
        .package(url: "https://github.com/AgoraIO/AgoraRtm_macOS.git", exact: "2.3.1"),
        // ASR uses no NeMo text normalization; omit its additional Rust runtime.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.17.5", traits: []),
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", exact: "0.18.0"),
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.1.9")
    ],
    targets: [
        .target(
            name: "CStationCore",
            path: "Sources/CStationCore",
            publicHeadersPath: "include"
        ),
        .target(name: "CAtemCore", path: "Sources/CAtemCore", publicHeadersPath: "include"),
        .executableTarget(
            name: "Menubar",
            dependencies: [
                "CStationCore",
                "CAtemCore",
                .product(name: "AstationRemote", package: "native-remote"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "RtcBasic", package: "AgoraRtcEngine_macOS"),
                .product(name: "VideoCodecEnc", package: "AgoraRtcEngine_macOS"),
                .product(name: "AINS", package: "AgoraRtcEngine_macOS"),
                .product(name: "AgoraRTM", package: "AgoraRtm_macOS"),
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "Hub", package: "swift-transformers"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ],
            path: "Sources/Menubar",
            resources: [.copy("Resources/transcription-model.json"), .copy("Resources/whisper-large-v3-turbo-coreml-v1.json"),
                        .copy("Resources/whisper-large-v3-coreml-v1.json"), .copy("Resources/RemoteTerminal")],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                              "-Xlinker", executableInfoPlist]),
                .unsafeFlags(["-L", "build"]),
                .linkedLibrary("astation_core"),
                .linkedLibrary("atem_core_ffi"),
                .linkedLibrary("iconv"),
                .linkedLibrary("z"),
                .linkedLibrary("c++"),
            ]
        ),
        .testTarget(
            name: "AstationTests",
            dependencies: ["Menubar"],
            path: "Tests/AstationTests",
            resources: [.copy("Fixtures")]
        )
    ],
    swiftLanguageModes: [.v5]
)
