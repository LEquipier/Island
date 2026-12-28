// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Island",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "IslandCore", targets: ["IslandCore"]),
        .executable(name: "Island", targets: ["IslandApp"]),
        .executable(name: "IslandBridgeCLI", targets: ["IslandCLI"]),
    ],
    targets: [
        .target(name: "IslandCore"),
        .target(name: "IslandIntegrations", dependencies: ["IslandCore"]),
        .target(name: "IslandCompanion", dependencies: ["IslandCore"]),
        .target(name: "IslandRemote", dependencies: ["IslandCore", "IslandIntegrations"]),
        .target(name: "IslandMonitor", dependencies: ["IslandCore"]),
        .target(name: "IslandUsage", dependencies: ["IslandCore"]),
        .executableTarget(
            name: "IslandCLI", dependencies: ["IslandCore", "IslandIntegrations", "IslandUsage", "IslandRemote"]),
        .executableTarget(
            name: "IslandApp",
            dependencies: [
                "IslandCore", "IslandIntegrations", "IslandMonitor", "IslandUsage", "IslandRemote", "IslandCompanion",
            ]),
        .testTarget(name: "IslandCoreTests", dependencies: ["IslandCore"]),
        .testTarget(name: "IslandIntegrationsTests", dependencies: ["IslandCore", "IslandIntegrations"]),
        .testTarget(name: "IslandCompanionTests", dependencies: ["IslandCore", "IslandCompanion"]),
        .testTarget(name: "IslandRemoteTests", dependencies: ["IslandCore", "IslandRemote", "IslandIntegrations"]),
        .testTarget(name: "IslandMonitorTests", dependencies: ["IslandCore", "IslandMonitor"]),
        .testTarget(name: "IslandUsageTests", dependencies: ["IslandCore", "IslandUsage"]),
        .testTarget(
            name: "IslandAppTests",
            dependencies: [
                "IslandApp", "IslandCore", "IslandIntegrations", "IslandMonitor", "IslandUsage", "IslandRemote",
                "IslandCompanion",
            ]),
    ]
)
