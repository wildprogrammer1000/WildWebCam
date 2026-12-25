// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "WildWebCam",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "RelayWire", path: "Shared"),
        .executableTarget(name: "WildWebCam", dependencies: ["RelayWire"], path: "Mac/Sources/WildWebCam"),
        .testTarget(name: "WildWebCamTests", dependencies: ["WildWebCam", "RelayWire"], path: "Mac/Tests/WildWebCamTests")
    ]
)
