// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ThermalPulse",
    platforms: [.macOS("27.0")],
    targets: [
        .target(name: "ThermalPulseShared"),
        .executableTarget(
            name: "ThermalPulse",
            dependencies: ["ThermalPulseShared"]
        ),
        .executableTarget(
            name: "ThermalPulseHelper",
            dependencies: ["ThermalPulseShared"]
        ),
    ]
)
