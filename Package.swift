// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KingAgent",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "KingAgent",
            path: "Sources/KingAgent"
        )
    ]
)
