// swift-tools-version: 5.9
// Development package: builds the emulator core, the app's model layer and a
// command line runner on Linux/macOS. The iPad app is SwiftLinux.swiftpm.
import PackageDescription

let package = Package(
    name: "SwiftLinuxDev",
    targets: [
        .target(
            name: "VMCore",
            path: "SwiftLinux.swiftpm/Core"
        ),
        .target(
            name: "AppModel",
            dependencies: ["VMCore"],
            path: "SwiftLinux.swiftpm/App/Model",
            swiftSettings: [.unsafeFlags(["-enable-testing"])]
        ),
        .executableTarget(
            name: "rvemu",
            dependencies: ["VMCore", "AppModel"],
            path: "Tools/rvemu"
        ),
    ]
)
