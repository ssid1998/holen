// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Holen",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "HolenCore"),
        .target(name: "HolenOrganizer", dependencies: ["HolenCore"]),
        .target(name: "HolenAppSupport", dependencies: ["HolenCore", "HolenOrganizer"]),
        .executableTarget(
            name: "Holen",
            dependencies: ["HolenCore", "HolenOrganizer", "HolenAppSupport"],
            resources: [.copy("Resources")]
        ),
        .executableTarget(name: "HolenCLI", dependencies: ["HolenCore"]),
        .testTarget(name: "HolenCoreTests", dependencies: ["HolenCore", "HolenOrganizer"], resources: [.copy("Fixtures")]),
        .testTarget(name: "HolenOrganizerTests", dependencies: ["HolenOrganizer", "HolenCore"]),
        .testTarget(name: "HolenAppTests", dependencies: ["HolenAppSupport", "HolenCore", "HolenOrganizer"]),
    ]
)
