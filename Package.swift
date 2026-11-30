// swift-tools-version: 5.9
// Development package: builds the emulator core and a command line runner on
// Linux/macOS. The iPad app lives in SwiftLinux.swiftpm.
import PackageDescription

let package = Package(
    name: "SwiftLinuxDev",
    targets: [
        .target(
            name: "VMCore",
            path: "SwiftLinux.swiftpm/Core"
        ),
        .executableTarget(
            name: "rvemu",
            dependencies: ["VMCore"],
            path: "Tools/rvemu"
        ),
    ]
)
