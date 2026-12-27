// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "JetsamGuard",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "JetsamGuardCore",
            targets: ["JetsamGuardCore"]
        ),
        .library(
            name: "JetsamGuardAdapters",
            targets: ["JetsamGuardAdapters"]
        ),
        .executable(
            name: "jetsam-guard-cli",
            targets: ["JetsamGuardCLI"]
        ),
    ],
    targets: [
        .target(
            name: "JetsamGuardCore",
            dependencies: [],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "JetsamGuardAdapters",
            dependencies: ["JetsamGuardCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .executableTarget(
            name: "JetsamGuardCLI",
            dependencies: ["JetsamGuardCore", "JetsamGuardAdapters"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "JetsamGuardTests",
            dependencies: ["JetsamGuardCore", "JetsamGuardAdapters"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
