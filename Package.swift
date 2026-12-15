// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MeetingPony",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "MeetingPony", targets: ["MeetingPony"])
    ],
    dependencies: [
        // On-device neural speaker embeddings (pyannote/WeSpeaker CoreML) for speaker recognition.
        // Only the Diarizer trait is compiled in (no TTS / text-normalization binaries).
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5", traits: ["Diarizer"])
    ],
    targets: [
        .executableTarget(
            name: "MeetingPony",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio")
            ],
            path: "Sources/MeetingPony",
            resources: [
                .copy("Resources")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "MeetingPonyTests",
            dependencies: ["MeetingPony"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
