// swift-tools-version: 6.0
import PackageDescription

// AD-1: a module depends only on ModuleKit and VigieUI (AgentKit and Wire are for agent modules).
let package = Package(
    name: "Notes",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "Notes", targets: ["Notes"])
    ],
    dependencies: [
        .package(path: "../../ModuleKit"),
        .package(path: "../../VigieUI"),
        // AD-16: note Markdown (secret syntax).
        .package(url: "https://github.com/swiftlang/swift-markdown", .upToNextMinor(from: "0.8.0")),
    ],
    targets: [
        .target(
            name: "Notes",
            dependencies: [
                .product(name: "ModuleKit", package: "ModuleKit"),
                .product(name: "VigieUI", package: "VigieUI"),
                .product(name: "Markdown", package: "swift-markdown"),
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "NotesTests",
            dependencies: ["Notes", .product(name: "VigieUI", package: "VigieUI")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
