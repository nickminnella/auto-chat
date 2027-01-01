// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Mac",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../Core")],
    targets: [
        .target(name: "MacEngine", dependencies: [.product(name: "Core", package: "Core")]),
        .executableTarget(name: "autochat-engine",
                          dependencies: ["MacEngine", .product(name: "Core", package: "Core")]),
        .testTarget(name: "MacEngineTests", dependencies: ["MacEngine"]),
    ]
)
