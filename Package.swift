// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GrokGroundedKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "GrokGroundedKit",
            targets: ["GrokGroundedKit"]
        )
    ],
    targets: [
        .target(
            name: "GrokGroundedKit"
        ),
        .testTarget(
            name: "GrokGroundedKitTests",
            dependencies: ["GrokGroundedKit"]
        )
    ]
)
