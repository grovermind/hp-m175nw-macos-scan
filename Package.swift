// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "m175nw",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "M175Core"),
        .executableTarget(name: "m175-bridge", dependencies: ["M175Core"]),
        .testTarget(name: "M175CoreTests", dependencies: ["M175Core"]),
    ],
    swiftLanguageModes: [.v5]
)
