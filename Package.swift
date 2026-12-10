// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Wallglobe",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "Wallglobe",
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "WallglobeTests",
            dependencies: ["Wallglobe"]
        ),
    ]
)
