// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Stow",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "MDMCore"),
        .target(name: "StowOrganizer"),
        .executableTarget(name: "Stow", dependencies: ["MDMCore", "StowOrganizer"]),
        .testTarget(name: "MDMCoreTests", dependencies: ["MDMCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "StowOrganizerTests", dependencies: ["StowOrganizer"]),
    ]
)
