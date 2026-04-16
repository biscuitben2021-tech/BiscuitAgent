// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Biscuits",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.9.0"),
    ],
    targets: [
        // Pure schema + JSON loaders for the agent eval harness. Has no
        // dependencies on Biscuits internals so it can be linked from anywhere
        // (the in-process runner inside Biscuits, future remote graders, etc.).
        .target(
            name: "BiscuitsEvals",
            path: "Sources/BiscuitsEvals"
        ),
        .executableTarget(
            name: "Biscuits",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "WhisperKit", package: "WhisperKit"),
                "BiscuitsEvals",
            ],
            path: "Sources/Biscuits",
            exclude: [
                "ARCHITECTURE.md",
            ],
            resources: [
                .copy("Evals/BundledCases"),
            ],
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency=minimal")]
        ),
        .testTarget(
            name: "BiscuitsTests",
            dependencies: ["Biscuits"],
            path: "Tests/BiscuitsTests"
        )
    ]
)
