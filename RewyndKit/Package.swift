// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RewyndKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "Media", targets: ["Media"]),
        .library(name: "Buffer", targets: ["Buffer"]),
        .library(name: "Transport", targets: ["Transport"]),
        .library(name: "Capture", targets: ["Capture"]),
        .library(name: "Playback", targets: ["Playback"]),
    ],
    targets: [
        // Shared value types: timestamps, stream format, encoded samples.
        .target(name: "Media"),
        // Ring buffer and playback cursor. No UI, no networking.
        .target(name: "Buffer", dependencies: ["Media"]),
        // Discovery, wire protocol, connections.
        .target(name: "Transport", dependencies: ["Media"]),
        // Camera, synthetic test source, HEVC encoder.
        .target(name: "Capture", dependencies: ["Media"]),
        // Sample buffer creation and display.
        .target(name: "Playback", dependencies: ["Media", "Buffer"]),

        .testTarget(name: "BufferTests", dependencies: ["Buffer", "Media"]),
        .testTarget(name: "TransportTests", dependencies: ["Transport", "Media"]),
        .testTarget(name: "CaptureTests", dependencies: ["Capture", "Media"]),
        .testTarget(name: "PlaybackTests", dependencies: ["Playback", "Capture", "Buffer", "Transport", "Media"]),
    ]
)
