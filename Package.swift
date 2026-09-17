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
                .copy("Resources/mascot.png"),
                .copy("Resources/Claude.pdf"),
                .copy("Resources/Grok.pdf"),
                .copy("Resources/Codex.pdf"),
                .copy("Resources/MacOS.pdf"),
                .copy("Resources/Windows.pdf"),
            ]
        )
    ]
)
