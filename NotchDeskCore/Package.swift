// Swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NotchDeskCore",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "NotchDeskCore", targets: ["NotchDeskCore"]),
    ],
    targets: [
        .target(name: "NotchDeskCore", path: "Sources/NotchDeskCore"),
        .testTarget(name: "NotchDeskCoreTests", dependencies: ["NotchDeskCore"], path: "Tests/NotchDeskCoreTests"),
    ]
)
