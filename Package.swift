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
        // The emulator as a WebAssembly module (build with --swift-sdk ..._wasm).
        .executableTarget(
            name: "WasmEngine",
            dependencies: ["VMCore"],
            path: "Wasm/Engine",
            swiftSettings: [.unsafeFlags(["-enable-experimental-feature", "Extern"])],
            linkerSettings: [.unsafeFlags(["-Xclang-linker", "-mexec-model=reactor",
                                           "-Xlinker", "--export-table", "-Xlinker", "--growable-table",
                                           "-Xlinker", "-z", "-Xlinker", "stack-size=8388608"],
                                          .when(platforms: [.wasi]))]
        ),
        .executableTarget(
            name: "rvemu",
            dependencies: ["VMCore", "AppModel"],
            path: "Tools/rvemu"
        ),
    ]
)
