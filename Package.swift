// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "MDM",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "MDMCore"),
        .executableTarget(name: "MDM", dependencies: ["MDMCore"]),
        .testTarget(name: "MDMCoreTests", dependencies: ["MDMCore"], resources: [.copy("Fixtures")]),
    ]
)
