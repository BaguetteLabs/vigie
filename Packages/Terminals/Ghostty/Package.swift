// swift-tools-version: 6.0
import PackageDescription

// AD-1: a terminal adapter depends only on AgentKit (which re-exports ModuleKit and Wire).
let package = Package(
    name: "GhosttyTerminal",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "GhosttyTerminal", targets: ["GhosttyTerminal"])
    ],
    dependencies: [
        .package(path: "../../AgentKit")
    ],
    targets: [
        .target(
            name: "GhosttyTerminal",
            dependencies: [
                .product(name: "AgentKit", package: "AgentKit")
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "GhosttyTerminalTests",
            dependencies: ["GhosttyTerminal"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
