// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ClimberTracker",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "ClimberCore"),
        .executableTarget(name: "ClimberTracker", dependencies: ["ClimberCore"]),
        .executableTarget(name: "climbertrack-cli", dependencies: ["ClimberCore"]),
        .testTarget(name: "ClimberCoreTests", dependencies: ["ClimberCore"]),
        .testTarget(name: "ClimberTrackerTests", dependencies: ["ClimberTracker", "ClimberCore"], resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v5]
)
