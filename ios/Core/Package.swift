// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SmoothCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "SmoothCore", targets: ["SmoothCore"])],
    targets: [
        .target(name: "SmoothCore"),
        .testTarget(name: "SmoothCoreTests", dependencies: ["SmoothCore"]),
    ]
)
