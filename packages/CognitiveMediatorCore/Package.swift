// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CognitiveMediatorCore",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "CognitiveMediatorCore",
            targets: ["CognitiveMediatorCore"]
        ),
    ],
    targets: [
        .target(
            name: "knowledge_mapperFFI",
            path: "Sources/knowledge_mapperFFI",
            publicHeadersPath: "include"
        ),
        .target(
            name: "CognitiveMediatorCore",
            dependencies: ["knowledge_mapperFFI"],
            path: "Sources/CognitiveMediatorCore",
            linkerSettings: [
                .linkedLibrary("knowledge_mapper"),
                .unsafeFlags(["-L../../target/release"])
            ]
        ),
        .executableTarget(
            name: "CognitiveMediatorCLI",
            dependencies: ["CognitiveMediatorCore"],
            path: "Sources/CognitiveMediatorCLI"
        ),
        .testTarget(
            name: "CognitiveMediatorCoreTests",
            dependencies: ["CognitiveMediatorCore"],
            path: "Tests/CognitiveMediatorCoreTests"
        ),
    ]
)
