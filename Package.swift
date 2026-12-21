// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "StarRaft",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "StarRaft", targets: ["BangCapture"]), .executable(name: "StarRaftJS", targets: ["StarRaftJS"])],
    targets: [
        .target(name: "CaptureCore"),
        .executableTarget(name: "StarRaftJS", exclude: ["Resources"]),
        .executableTarget(name: "BangCapture", dependencies: ["CaptureCore"]),
        .testTarget(name: "CaptureCoreTests", dependencies: ["CaptureCore"]),
        .testTarget(name: "BangCaptureTests", dependencies: ["BangCapture", "CaptureCore"])
    ]
)
