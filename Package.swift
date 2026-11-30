// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DurableTasks",
    // Only the platforms CI builds: macOS (swift build / swift test) and the iOS Simulator SDK.
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "DurableTasks", targets: ["DurableTasks"]),
    ],
    targets: [
        .target(name: "DurableTasks"),
        .testTarget(name: "DurableTasksTests", dependencies: ["DurableTasks"]),
    ]
)
