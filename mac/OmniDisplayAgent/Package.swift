// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "OmniDisplayAgent",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "OmniDisplayAgent",
            path: "Sources/OmniDisplayAgent"
        )
    ]
)
