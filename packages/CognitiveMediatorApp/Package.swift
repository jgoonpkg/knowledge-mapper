// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CognitiveMediatorApp",
    platforms: [
        .macOS(.v13)
    ],
    dependencies: [
        .package(path: "../CognitiveMediatorCore")
    ],
    targets: [
        .executableTarget(
            name: "CognitiveMediatorApp",
            dependencies: [
                .product(name: "CognitiveMediatorCore", package: "CognitiveMediatorCore")
            ],
            path: "Sources",
            linkerSettings: [
                .linkedLibrary("knowledge_mapper"),
                .unsafeFlags(["-L../../target/release"])
            ]
        )
    ]
)
