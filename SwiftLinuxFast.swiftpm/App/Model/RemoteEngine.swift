// RemoteEngine.swift
// An emulator that does not run on this process's own threads: the
// WebAssembly build of the emulator (with its RISC-V -> WebAssembly JIT) in a
// web view. VMSession drives it through this interface; the web view side is
// JITEngine (UI layer, WebKit).

import Foundation

/// What the engine needs to boot a machine (sent to it as JSON).
struct RemoteEngineConfig: Encodable {
    struct Drive: Encodable {
        var path: String
        var readOnly: Bool
        var cdrom: Bool
    }
    var memoryMB: Int
    var boot: String                 // "uefi", "linux" or "firmware"
    var kernel: String?
    var initrd: String?
    var firmware: String?
    var cmdline: String?
    var drives: [Drive]
    var nvram: String?
    var net: Bool
    var display: [Int]?
    var jitThreshold: Int?
    /// CPUs (harts), one web worker each; a page that is not cross-origin
    /// isolated runs one.
    var cpus: Int?
}

enum RemoteEngineState: Equatable {
    case starting
    case running
    case paused
    case poweredOff
}

protocol RemoteEngine: AnyObject {
    /// Callbacks, all on the main thread.
    var onConsole: (([UInt8]) -> Void)? { get set }
    var onLog: ((String) -> Void)? { get set }
    var onStats: ((Double) -> Void)? { get set }
    var onBootStatus: (([String], Int, Bool) -> Void)? { get set }
    /// Screen update: first row, number of rows, pixels (BGRX, full rows).
    var onFramebuffer: ((Int, Int, Data) -> Void)? { get set }
    var onState: ((RemoteEngineState) -> Void)? { get set }

    /// Whether the guest has drivers for the virtual keyboard / tablet.
    var keyboardReady: Bool { get }
    var tabletReady: Bool { get }

    /// Boot. `folder` is the only place the engine may read and write files.
    func start(_ config: RemoteEngineConfig, folder: URL, portForwards: [(host: UInt16, guest: UInt16)])
    func sendInput(_ bytes: [UInt8])
    /// 1 reboot, 2 power off, 3 boot option n, 4 firmware menu, 5/6 key down/up,
    /// 7/8 pointer button down/up, 9 wheel.
    func control(_ command: Int, _ argument: Int)
    func pointer(x: Double, y: Double, button: UInt16?, down: Bool)
    func pause()
    func resume()
    func stop()
}

enum RemoteEngineCommand {
    static let reboot = 1, powerOff = 2, bootOption = 3, firmwareMenu = 4
    static let keyDown = 5, keyUp = 6, buttonDown = 7, buttonUp = 8, wheel = 9
}
