// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "AudioNexus",
    platforms: [
        .macOS("27.0"),
        .iOS("27.0"),
    ],
    products: [
        .library(
            name: "AudioNexusCore",
            targets: ["AudioNexusCore"]
        ),
        .library(
            name: "AudioNexusCapture",
            targets: ["AudioNexusCapture"]
        ),
        .library(
            name: "AudioNexusTranscription",
            targets: ["AudioNexusTranscription"]
        ),
        .library(
            name: "AudioNexusParakeet",
            targets: ["AudioNexusParakeet"]
        ),
    ],
    dependencies: [
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            from: "0.18.5"
        ),
    ],
    targets: [
        .target(name: "AudioNexusCore"),
        .target(
            name: "AudioNexusCapture",
            dependencies: ["AudioNexusCore"]
        ),
        .target(
            name: "AudioNexusTranscription",
            dependencies: ["AudioNexusCore"]
        ),
        .target(
            name: "AudioNexusParakeet",
            dependencies: [
                "AudioNexusCore",
                "AudioNexusTranscription",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
        .testTarget(
            name: "AudioNexusCoreTests",
            dependencies: ["AudioNexusCore"]
        ),
        .testTarget(
            name: "AudioNexusCaptureTests",
            dependencies: ["AudioNexusCapture"]
        ),
        .testTarget(
            name: "AudioNexusTranscriptionTests",
            dependencies: ["AudioNexusTranscription"]
        ),
        .testTarget(
            name: "AudioNexusParakeetTests",
            dependencies: ["AudioNexusParakeet"]
        ),
    ]
)
