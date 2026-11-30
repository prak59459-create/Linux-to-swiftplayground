// swift-tools-version: 5.9

// SwiftLinux: run real Linux (RISC-V 64) inside Swift Playgrounds.
// Standard variant: no extra compiler flags (always opens in Swift Playgrounds).
// For a much faster build see SwiftLinuxFast.swiftpm.

import PackageDescription
import AppleProductTypes

let package = Package(
    name: "SwiftLinux",
    platforms: [
        .iOS("16.0")
    ],
    products: [
        .iOSApplication(
            name: "SwiftLinux",
            targets: ["AppModule"],
            bundleIdentifier: "io.github.swiftlinux.vm",
            displayVersion: "1.0",
            bundleVersion: "1",
            appIcon: .placeholder(icon: .leaf),
            accentColor: .presetColor(.blue),
            supportedDeviceFamilies: [
                .pad,
                .phone
            ],
            supportedInterfaceOrientations: [
                .portrait,
                .landscapeRight,
                .landscapeLeft,
                .portraitUpsideDown(.when(deviceFamilies: [.pad]))
            ]
        )
    ],
    targets: [
        .executableTarget(
            name: "AppModule",
            path: ".",
            resources: [
                .process("Resources")
            ]
        )
    ]
)
