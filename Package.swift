// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WaveMeter",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "WaveMeterCore",
            targets: ["WaveMeterCore"]
        ),
        .executable(
            name: "WaveMeter",
            targets: ["WaveMeterApp"]
        )
    ],
    targets: [
        .target(
            name: "WaveMeterCore",
            path: "Sources/WaveMeterCore"
        ),
        .executableTarget(
            name: "WaveMeterApp",
            dependencies: ["WaveMeterCore"],
            path: "Sources/WaveMeterApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore")
            ]
        ),
        .testTarget(
            name: "WaveMeterCoreTests",
            dependencies: ["WaveMeterCore"],
            path: "Tests/WaveMeterCoreTests"
        )
    ]
)
