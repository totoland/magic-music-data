// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NeonCueKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "NeonCueKit", targets: ["NeonCueKit"])
    ],
    targets: [
        .target(name: "NeonCueKit"),
        // macOS CLI: verifies click routing on a real audio interface (see its header).
        .executableTarget(name: "NeonCueHardwareCheck", dependencies: ["NeonCueKit"]),
        .testTarget(name: "NeonCueKitTests", dependencies: ["NeonCueKit"])
    ]
)
