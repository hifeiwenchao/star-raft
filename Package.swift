// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "StarRaft",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "StarRaft", targets: ["BangCapture"])],
    targets: [
        .target(name: "CaptureCore"),
        .executableTarget(name: "BangCapture", dependencies: ["CaptureCore"]),
        .testTarget(name: "CaptureCoreTests", dependencies: ["CaptureCore"])
    ]
)
