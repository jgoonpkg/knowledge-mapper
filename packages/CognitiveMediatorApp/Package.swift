// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "CognitiveMediatorApp",
    platforms: [
        .macOS(.v26)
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
                .unsafeFlags(["-L\(Context.packageDirectory)/../../target/release"]),
            ]
        ),
        .executableTarget(
            name: "CognitiveMediatorApp",
            dependencies: [
                "CognitiveMediatorLogic",
                .product(name: "CognitiveMediatorCore", package: "CognitiveMediatorCore"),
            ]
        ),
        .testTarget(
            name: "CognitiveMediatorAppTests",
            dependencies: ["CognitiveMediatorApp", "CognitiveMediatorLogic"]
        ),
    ],
    // Tools 6.2 is needed for .v26; the code stays in the Swift 5 language mode.
    swiftLanguageModes: [.v5]
)
