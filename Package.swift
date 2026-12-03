// swift-tools-version: 5.9
// Development package: builds the emulator core, the app's model layer and a
// command line runner on Linux/macOS. The iPad app is SwiftLinux.swiftpm.
import PackageDescription

// WebAssembly: atomics and bulk memory, so that several workers can share the
// engine's memory (see WorkerSMP).
let wasmCodegen: [SwiftSetting] = [.unsafeFlags(["-Xcc", "-matomics", "-Xcc", "-mbulk-memory"], .when(platforms: [.wasi]))]

let package = Package(
    name: "SwiftLinuxDev",
    targets: [
        .target(
            name: "VMCore",
            path: "SwiftLinux.swiftpm/Core",
            swiftSettings: wasmCodegen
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
            swiftSettings: [.unsafeFlags(["-enable-experimental-feature", "Extern"])] + wasmCodegen,
            // The memory is imported and may be shared (one worker per hart;
            // the host gives a single worker an ordinary memory). Further
            // workers set their own stack pointer.
            linkerSettings: [.unsafeFlags(["-Xclang-linker", "-mexec-model=reactor",
                                           "-Xlinker", "--export-table", "-Xlinker", "--growable-table",
                                           "-Xlinker", "-z", "-Xlinker", "stack-size=8388608",
                                           "-Xlinker", "--import-memory", "-Xlinker", "--shared-memory",
                                           "-Xlinker", "--max-memory=4294967296", "-Xlinker", "--no-check-features",
                                           "-Xlinker", "--export=__stack_pointer"],
                                          .when(platforms: [.wasi]))]
        ),
        .executableTarget(
            name: "rvemu",
            dependencies: ["VMCore", "AppModel"],
            path: "Tools/rvemu"
        ),
    ]
)
