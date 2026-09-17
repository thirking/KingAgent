// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KingAgent",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.20.0"),
    ],
    targets: [
        .executableTarget(
            name: "KingAgent",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            path: "Sources/KingAgent",
            resources: [
                .copy("Resources/AppIcon.png"),
                .copy("Resources/claude.png"),
                .copy("Resources/grok.png"),
                .copy("Resources/codex.png"),
                .copy("Resources/mascot.png"),
                .copy("Resources/macos.png"),
                .copy("Resources/windows.png"),
            ]
        )
    ]
)
