// swift-tools-version: 6.2
import PackageDescription

let approachableConcurrencySettings: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances")
]

let package = Package(
    name: "PlayCoverModules",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "PlayCoverCore", targets: ["PlayCoverCore"]),
        .library(name: "PlayCoverMachO", targets: ["PlayCoverMachO"]),
        .library(name: "PlayCoverKeymapping", targets: ["PlayCoverKeymapping"]),
        .library(name: "PlayCoverNetwork", targets: ["PlayCoverNetwork"]),
        .library(name: "PlayCoverSandbox", targets: ["PlayCoverSandbox"]),
        .library(name: "PlayCoverInstaller", targets: ["PlayCoverInstaller"]),
        .library(name: "PlayCoverUI", targets: ["PlayCoverUI"]),
        .library(name: "PlayCoverMCP", targets: ["PlayCoverMCP"]),
        .library(name: "PlayCoverTelemetry", targets: ["PlayCoverTelemetry"]),
        .library(name: "PlayCoverLumine", targets: ["PlayCoverLumine"]),
        .library(name: "MacOverVPhone", targets: ["MacOverVPhone"]),
        .executable(name: "macover-mcp", targets: ["macover-mcp"]),
        .executable(name: "macover", targets: ["macover"])
    ],
    targets: [
        .target(
            name: "CPlayCoverNetRules"
        ),
        .target(
            name: "PlayCoverCore",
            dependencies: ["CPlayCoverNetRules"],
            swiftSettings: approachableConcurrencySettings
        ),
        .target(
            name: "PlayCoverMachO",
            dependencies: ["PlayCoverCore"],
            swiftSettings: approachableConcurrencySettings
        ),
        .target(
            name: "PlayCoverKeymapping",
            dependencies: ["PlayCoverCore"],
            swiftSettings: approachableConcurrencySettings
        ),
        .target(
            name: "PlayCoverNetwork",
            dependencies: ["PlayCoverCore"],
            swiftSettings: approachableConcurrencySettings
        ),
        .target(
            name: "PlayCoverSandbox",
            dependencies: ["PlayCoverCore"],
            swiftSettings: approachableConcurrencySettings
        ),
        .target(
            name: "PlayCoverInstaller",
            dependencies: ["PlayCoverCore", "PlayCoverMachO"],
            swiftSettings: approachableConcurrencySettings
        ),
        .target(
            name: "PlayCoverUI",
            dependencies: ["PlayCoverCore"],
            swiftSettings: approachableConcurrencySettings
        ),
        .target(
            name: "PlayCoverMCP",
            dependencies: [
                "PlayCoverCore",
                "PlayCoverMachO",
                "PlayCoverKeymapping",
                "PlayCoverNetwork",
                "MacOverVPhone"
            ],
            swiftSettings: approachableConcurrencySettings
        ),
        .target(
            name: "CPlayCoverTelemetryShm"
        ),
        .target(
            name: "PlayCoverTelemetry",
            dependencies: [
                "CPlayCoverTelemetryShm",
                "PlayCoverCore",
                "PlayCoverNetwork"
            ],
            swiftSettings: approachableConcurrencySettings
        ),
        .testTarget(
            name: "PlayCoverTelemetrySPMTests",
            dependencies: [
                "PlayCoverTelemetry",
                "PlayCoverCore",
                "PlayCoverNetwork"
            ],
            swiftSettings: approachableConcurrencySettings
        ),
        .executableTarget(
            name: "macover-mcp",
            dependencies: [
                "PlayCoverMCP",
                "PlayCoverCore",
                "PlayCoverMachO",
                "MacOverVPhone"
            ],
            swiftSettings: approachableConcurrencySettings
        ),
        .target(
            name: "CPlayCoverLumineShm"
        ),
        .target(
            name: "PlayCoverLumine",
            dependencies: [
                "CPlayCoverLumineShm",
                "PlayCoverCore",
                "PlayCoverKeymapping"
            ],
            swiftSettings: approachableConcurrencySettings
        ),
        .testTarget(
            name: "PlayCoverLumineSPMTests",
            dependencies: [
                "PlayCoverLumine",
                "PlayCoverCore",
                "PlayCoverKeymapping"
            ],
            resources: [
                .copy("Fixtures")
            ],
            swiftSettings: approachableConcurrencySettings
        ),
        .target(
            name: "MacOverVPhone",
            dependencies: ["PlayCoverCore"],
            swiftSettings: approachableConcurrencySettings
        ),
        .executableTarget(
            name: "macover",
            dependencies: [
                "MacOverVPhone",
                "PlayCoverCore"
            ],
            swiftSettings: approachableConcurrencySettings
        ),
        .testTarget(
            name: "MacOverVPhoneSPMTests",
            dependencies: [
                "MacOverVPhone",
                "PlayCoverCore"
            ],
            swiftSettings: approachableConcurrencySettings
        ),
        .testTarget(
            name: "PlayCoverCoreSPMTests",
            dependencies: ["PlayCoverCore"],
            swiftSettings: approachableConcurrencySettings
        ),
        .testTarget(
            name: "PlayCoverMachOSPMTests",
            dependencies: ["PlayCoverMachO", "PlayCoverCore"],
            swiftSettings: approachableConcurrencySettings
        ),
        .testTarget(
            name: "PlayCoverNetworkSPMTests",
            dependencies: ["PlayCoverNetwork", "PlayCoverCore"],
            swiftSettings: approachableConcurrencySettings
        ),
        .testTarget(
            name: "PlayCoverSandboxSPMTests",
            dependencies: ["PlayCoverSandbox", "PlayCoverCore"],
            swiftSettings: approachableConcurrencySettings
        ),
        .testTarget(
            name: "PlayCoverInstallerSPMTests",
            dependencies: ["PlayCoverInstaller", "PlayCoverMachO", "PlayCoverCore"],
            swiftSettings: approachableConcurrencySettings
        ),
        .testTarget(
            name: "PlayCoverUISPMTests",
            dependencies: ["PlayCoverUI", "PlayCoverCore"],
            swiftSettings: approachableConcurrencySettings
        ),
        .testTarget(
            name: "PlayCoverMCPSPMTests",
            dependencies: [
                "PlayCoverMCP",
                "PlayCoverCore",
                "PlayCoverMachO",
                "PlayCoverKeymapping",
                "PlayCoverNetwork",
                "MacOverVPhone"
            ],
            swiftSettings: approachableConcurrencySettings
        )
    ],
    swiftLanguageModes: [.v6]
)
