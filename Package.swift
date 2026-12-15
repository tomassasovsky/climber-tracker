// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ClimberTracker",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "ClimberCore"),
        .executableTarget(name: "ClimberTracker", dependencies: ["ClimberCore"]),
        .executableTarget(name: "climbertrack-cli", dependencies: ["ClimberCore"]),
    ],
    swiftLanguageModes: [.v5]
)
