// swift-tools-version:5.9
import PackageDescription

// A command-line check of the SDK against a real VoiceKit edge, run on a Mac:
//   swift run LiveCheck <token.json> [target]
// token.json is an sdk-token response. The default target, *43, is the echo test.
let package = Package(
    name: "LiveCheck",
    platforms: [.macOS(.v12)],
    dependencies: [.package(path: "../..")],
    targets: [
        .executableTarget(name: "LiveCheck", dependencies: [.product(name: "VoiceKit", package: "ios")]),
    ]
)
