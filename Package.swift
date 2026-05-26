// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Biscuits",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "Biscuits", targets: ["Biscuits"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.9.0"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.19"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.0.0"),
    ],
    targets: [
        .target(
            name: "BiscuitsEvals",
            path: "Sources/BiscuitsEvals"
        ),
        .executableTarget(
            name: "Biscuits",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
                .product(name: "Yams", package: "Yams"),
                "BiscuitsEvals",
            ],
            path: "Sources/Biscuits",
            resources: [
                .copy("Evals/BundledCases"),
                .copy("Resources/BundledSkills"),
                .copy("Resources/BundledMCPTools"),
            ],
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency=minimal")]
        ),
        .testTarget(
            name: "BiscuitsTests",
            dependencies: ["Biscuits"],
            path: "Tests/BiscuitsTests"
        ),
    ]
)
