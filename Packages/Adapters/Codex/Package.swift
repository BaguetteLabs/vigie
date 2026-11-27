// swift-tools-version: 6.0
import PackageDescription

// AD-1: an agent adapter depends only on AgentKit (which re-exports ModuleKit and Wire).
let package = Package(
    name: "CodexAdapter",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "CodexAdapter", targets: ["CodexAdapter"])
    ],
    dependencies: [
        .package(path: "../../AgentKit")
    ],
    targets: [
        .target(
            name: "CodexAdapter",
            dependencies: [
                .product(name: "AgentKit", package: "AgentKit")
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "CodexAdapterTests",
            dependencies: ["CodexAdapter"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
