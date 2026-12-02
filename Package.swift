// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentVault",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "AgentVaultCore", targets: ["AgentVaultCore"]),
        .library(name: "AgentVaultTimeline", targets: ["AgentVaultTimeline"]),
        .executable(name: "av", targets: ["av"]),
        .executable(name: "AgentVaultApp", targets: ["AgentVaultApp"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "6.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0")
    ],
    targets: [
        .target(
            name: "AgentVaultCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift")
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
                "AgentVaultTimeline"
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
