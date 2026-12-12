// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Stow",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "MDMCore"),
        .target(name: "StowOrganizer", dependencies: ["MDMCore"]),
        .executableTarget(
            name: "Stow",
            dependencies: ["MDMCore", "StowOrganizer"],
            resources: [.copy("Resources")]
        ),
        .executableTarget(name: "StowCLI", dependencies: ["MDMCore"]),
        .testTarget(name: "MDMCoreTests", dependencies: ["MDMCore", "StowOrganizer"], resources: [.copy("Fixtures")]),
        .testTarget(name: "StowOrganizerTests", dependencies: ["StowOrganizer", "MDMCore"]),
    ]
)
