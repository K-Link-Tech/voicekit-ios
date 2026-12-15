// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "VoiceKit",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        // The softphone SDK: SIP over secure WebSocket plus WebRTC audio, CallKit and push.
        .library(name: "VoiceKit", targets: ["VoiceKit"]),
        // Signalling only, with a pluggable media engine (no WebRTC binary).
        .library(name: "VoiceKitCore", targets: ["VoiceKitCore"]),
    ],
    dependencies: [
        // Google's libwebrtc, built by LiveKit with prefixed symbols (LKRTC...), so it never
        // clashes with another WebRTC copy in the same app. MIT / BSD licensed.
        .package(url: "https://github.com/livekit/webrtc-xcframework.git", exact: "150.7871.10"),
    ],
    targets: [
        .target(name: "VoiceKitCore", path: "Sources/VoiceKitCore"),
        .target(
            name: "VoiceKit",
            dependencies: ["VoiceKitCore", .product(name: "LiveKitWebRTC", package: "webrtc-xcframework")],
            path: "Sources/VoiceKit"
        ),
        .testTarget(name: "VoiceKitCoreTests", dependencies: ["VoiceKitCore"], path: "Tests/VoiceKitCoreTests"),
        .testTarget(name: "VoiceKitTests", dependencies: ["VoiceKit", .product(name: "LiveKitWebRTC", package: "webrtc-xcframework")], path: "Tests/VoiceKitTests"),
    ]
)
