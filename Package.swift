// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WatchWatch",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .watchOS(.v11),
    ],
    products: [
        .library(name: "WatchWatchCore", targets: ["WatchWatchCore"]),
        .executable(name: "watchwatch-server", targets: ["WatchWatchServer"]),
        .executable(name: "WatchWatchMac", targets: ["WatchWatchMac"]),
    ],
    targets: [
        .target(
            name: "WatchWatchCore",
            path: "Sources/WatchWatchCore"
        ),
        .executableTarget(
            name: "WatchWatchServer",
            dependencies: ["WatchWatchCore"],
            path: "Sources/WatchWatchServer"
        ),
        .executableTarget(
            name: "WatchWatchMac",
            dependencies: ["WatchWatchCore"],
            path: "Sources/WatchWatchMac"
        ),
        .testTarget(
            name: "WatchWatchCoreTests",
            dependencies: ["WatchWatchCore"],
            path: "Tests/WatchWatchCoreTests"
        ),
    ]
)
