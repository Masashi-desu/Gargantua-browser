// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Gargantua",
    defaultLocalization: "ja",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        // Product names must not differ only by case on the default macOS filesystem; the CLI
        // intentionally owns `gargantua`, while packaging renames this binary to `Gargantua`.
        .executable(name: "GargantuaBrowser", targets: ["GargantuaApp"]),
        .executable(name: "gargantua-agent-server", targets: ["GargantuaAgentServer"]),
        .executable(name: "gargantua", targets: ["GargantuaCLI"]),
        .executable(name: "gargantua-mcp", targets: ["GargantuaMCP"]),
        .library(name: "GargantuaWebKit", targets: ["GargantuaWebKit"]),
        .library(name: "GargantuaBridge", targets: ["GargantuaBridge"]),
        .library(name: "GargantuaSync", targets: ["GargantuaSync"]),
        .library(name: "GargantuaCore", targets: ["GargantuaCore"]),
        .library(name: "GargantuaFiles", targets: ["GargantuaFiles"]),
        .library(name: "GargantuaData", targets: ["GargantuaData"]),
        .library(name: "GargantuaEngine", targets: ["GargantuaEngine"]),
        .library(name: "GargantuaNetworkService", targets: ["GargantuaNetworkService"]),
        .library(name: "GargantuaAutomation", targets: ["GargantuaAutomation"]),
        .library(name: "GargantuaDashboard", targets: ["GargantuaDashboard"]),
        .library(name: "GargantuaExtensions", targets: ["GargantuaExtensions"]),
        .library(name: "GargantuaWorkspace", targets: ["GargantuaWorkspace"]),
        .library(name: "GargantuaRuntime", targets: ["GargantuaRuntime"]),
    ],
    targets: [
        // macOS ships and services libsqlite3. Avoid Homebrew pkg-config here: a dylib built for a
        // newer OS would silently raise Gargantua's deployment target.
        .systemLibrary(name: "CSQLite"),
        .systemLibrary(name: "GargantuaCoreFFI"),
        .target(name: "GargantuaWebKit"),
        .target(name: "GargantuaBridge", dependencies: [
            .target(name: "GargantuaCoreFFI", condition: .when(platforms: [.iOS]))
        ]),
        .target(name: "GargantuaSync", dependencies: ["GargantuaBridge", "GargantuaCore"],
                resources: [.copy("ProviderIcons")]),
        .target(name: "GargantuaCore", dependencies: ["GargantuaBridge"]),
        .target(name: "GargantuaFiles"),
        .target(
            name: "GargantuaData",
            dependencies: ["GargantuaCore", "GargantuaBridge"]
        ),
        .target(
            name: "GargantuaEngine",
            dependencies: ["GargantuaCore", "GargantuaWebKit"]
        ),
        .target(
            name: "GargantuaNetworkService",
            dependencies: ["GargantuaCore", "GargantuaData"]
        ),
        .target(
            name: "GargantuaExtensions",
            dependencies: ["GargantuaCore", "GargantuaData"]
        ),
        .target(
            name: "GargantuaWorkspace",
            dependencies: ["GargantuaCore"]
        ),
        .target(name: "GargantuaAutomation"),
        .target(
            name: "GargantuaDashboard",
            dependencies: ["GargantuaCore", "GargantuaAutomation"]
        ),
        .target(
            name: "GargantuaRuntime",
            dependencies: [
                "GargantuaCore", "GargantuaData", "GargantuaEngine",
                "GargantuaNetworkService", "GargantuaAutomation",
                "GargantuaExtensions", "GargantuaWorkspace",
            ]
        ),
        .executableTarget(
            name: "GargantuaApp",
            dependencies: [
                "GargantuaFiles",
                "GargantuaCore", "GargantuaData", "GargantuaEngine", "GargantuaRuntime", "GargantuaWebKit", "GargantuaSync",
                "GargantuaNetworkService", "GargantuaAutomation",
                "GargantuaDashboard", "GargantuaExtensions", "GargantuaWorkspace",
            ],
            resources: [.process("Resources")]
        ),
        .executableTarget(
            name: "GargantuaAgentServer",
            dependencies: [
                "GargantuaCore", "GargantuaData", "GargantuaAutomation", "GargantuaRuntime",
                "GargantuaNetworkService", "GargantuaWorkspace",
            ]
        ),
        .executableTarget(
            name: "GargantuaCLI",
            dependencies: ["GargantuaAutomation"]
        ),
        .executableTarget(
            name: "GargantuaMCP",
            dependencies: ["GargantuaAutomation"]
        ),
        .testTarget(name: "GargantuaSyncTests", dependencies: ["GargantuaSync", "GargantuaBridge", "GargantuaCore"]),
        .testTarget(
            name: "GargantuaCoreTests",
            dependencies: ["GargantuaCore"]
        ),
        .testTarget(
            name: "GargantuaDataTests",
            dependencies: ["GargantuaData", "GargantuaCore", "CSQLite"]
        ),
        .testTarget(
            name: "GargantuaEngineTests",
            dependencies: ["GargantuaEngine", "GargantuaCore", "GargantuaDashboard"]
        ),
        .testTarget(
            name: "GargantuaNetworkServiceTests",
            dependencies: ["GargantuaNetworkService"]
        ),
        .testTarget(
            name: "GargantuaAutomationTests",
            dependencies: ["GargantuaAutomation"]
        ),
        .testTarget(
            name: "GargantuaDashboardTests",
            dependencies: ["GargantuaDashboard", "GargantuaCore"]
        ),
        .testTarget(
            name: "GargantuaExtensionsTests",
            dependencies: ["GargantuaExtensions", "GargantuaCore", "GargantuaData"]
        ),
        .testTarget(
            name: "GargantuaWorkspaceTests",
            dependencies: ["GargantuaWorkspace", "GargantuaCore"]
        ),
        .testTarget(
            name: "GargantuaRuntimeTests",
            dependencies: [
                "GargantuaRuntime", "GargantuaCore", "GargantuaData",
                "GargantuaAutomation", "GargantuaEngine", "GargantuaExtensions", "GargantuaWorkspace",
            ]
        ),
    ]
)
