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
        .target(
            name: "CognitiveMediatorLogic",
            dependencies: [
                .product(name: "CognitiveMediatorCore", package: "CognitiveMediatorCore")
            ],
            linkerSettings: [
                .linkedLibrary("knowledge_mapper"),
                // Absolute, so linking does not depend on the working directory (Xcode).
                .unsafeFlags(["-L\(Context.packageDirectory)/../../target/release"])
            ]
        ),
        .executableTarget(
            name: "CognitiveMediatorApp",
            dependencies: [
                "CognitiveMediatorLogic",
                .product(name: "CognitiveMediatorCore", package: "CognitiveMediatorCore")
            ]
        ),
        .testTarget(
            name: "CognitiveMediatorAppTests",
            dependencies: ["CognitiveMediatorApp", "CognitiveMediatorLogic"]
        )
    ]
)
