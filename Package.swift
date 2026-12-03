// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentVault",
    platforms: [
        .macOS(.v15),
        .visionOS(.v2)
    ],
    products: [
        .library(name: "AgentVaultCore", targets: ["AgentVaultCore"]),
        .library(name: "AgentVaultTimeline", targets: ["AgentVaultTimeline"]),
        .executable(name: "av", targets: ["av"]),
        .executable(name: "AgentVaultApp", targets: ["AgentVaultApp"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "6.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        .package(url: "https://github.com/kon-rad/luminalog-oss.git", revision: "7551b970a7caf087ac290842efd9d346bbde9b1d")
    ],
    targets: [
        .target(
            name: "AgentVaultCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "ArgoSpeech", package: "luminalog-oss")
            ]
        ),
        .target(
            name: "AgentVaultTimeline",
            dependencies: [
                "AgentVaultCore",
                .product(name: "GRDB", package: "GRDB.swift")
            ]
        ),
        .executableTarget(
            name: "av",
            dependencies: [
                "AgentVaultCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser")
            ]
        ),
        .executableTarget(
            name: "AgentVaultApp",
            dependencies: [
                "AgentVaultCore",
                "AgentVaultTimeline",
                .product(name: "ArgoSpeech", package: "luminalog-oss")
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Resources/Info.plist"
                ])
            ]
        ),
        .testTarget(
            name: "AgentVaultCoreTests",
            dependencies: ["AgentVaultCore"]
        ),
        .testTarget(name: "AgentVaultAppTests", dependencies: ["AgentVaultApp"]),
        .testTarget(
            name: "AgentVaultTimelineTests",
            dependencies: ["AgentVaultTimeline", "AgentVaultCore"]
        )
    ]
)
