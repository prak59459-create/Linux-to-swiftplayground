// Engine.swift
// The emulator compiled to WebAssembly. JavaScript (Node for testing, or a
// WKWebView on the iPad, where WebAssembly is JIT-compiled) drives it through
// the exported functions below.

import Foundation
import VMCore

#if !os(WASI)
print("WasmEngine is the WebAssembly build of the emulator: swift build --swift-sdk <wasm SDK> --product WasmEngine")
#else

// MARK: - Host functions (imported from JavaScript)

@_extern(wasm, module: "env", name: "host_console")
func hostConsole(_ bytes: UnsafePointer<UInt8>, _ count: Int32)

@_extern(wasm, module: "env", name: "host_log")
func hostLog(_ bytes: UnsafePointer<UInt8>, _ count: Int32)

/// Compiles a WebAssembly module, adds its function "f" to the function table
/// and returns the table index (0 on failure).
@_extern(wasm, module: "env", name: "jit_install")
func jitInstallImport(_ bytes: UnsafeRawPointer, _ count: Int32) -> UInt32

func log(_ s: String) {
    var b = Array(s.utf8)
    b.withUnsafeMutableBufferPointer { hostLog($0.baseAddress!, Int32($0.count)) }
}

// MARK: - State

nonisolated(unsafe) var machine: Machine?

struct EngineConfig: Decodable {
    var memoryMB: Int?
    var boot: String?                  // "uefi" (default) or "linux"
    var kernel: String?
    var initrd: String?
    var cmdline: String?
    var disks: [String]?
    var cdroms: [String]?
    var nvram: String?
    var jit: Bool?
}

// MARK: - Exports

@_expose(wasm, "engine_alloc")
public func engineAlloc(_ size: Int32) -> UnsafeMutableRawPointer {
    return UnsafeMutableRawPointer.allocate(byteCount: Int(max(size, 1)), alignment: 16)
}

@_expose(wasm, "engine_free")
public func engineFree(_ p: UnsafeMutableRawPointer) {
    p.deallocate()
}

/// Create the machine from a JSON configuration. Returns 0 on success.
@_expose(wasm, "engine_init")
public func engineInit(_ json: UnsafePointer<UInt8>, _ length: Int32) -> Int32 {
    let data = Data(bytes: json, count: Int(length))
    guard let cfg = try? JSONDecoder().decode(EngineConfig.self, from: data) else {
        log("engine_init: bad configuration")
        return -1
    }
    var mc = MachineConfig()
    mc.memoryMB = cfg.memoryMB ?? 512
    mc.cpus = 1
    mc.network = false
    mc.nvramPath = cfg.nvram
    mc.disks = (cfg.disks ?? []).map { DiskConfig(path: $0) }
        + (cfg.cdroms ?? []).map { DiskConfig(path: $0, readOnly: true, isCDROM: true) }
    if cfg.boot == "linux", let k = cfg.kernel {
        mc.boot = .linux(kernel: k, initrd: cfg.initrd, cmdline: cfg.cmdline ?? "console=ttyS0")
    } else {
        mc.boot = .uefi
    }
    do {
        let m = try Machine(config: mc)
        if case .uefi = mc.boot {
            m.firmware = UEFIFirmware(nvramPath: cfg.nvram)
        }
        m.onConsoleOutput = { bytes in
            bytes.withUnsafeBufferPointer { hostConsole($0.baseAddress!, Int32($0.count)) }
        }
        m.onLog = { s in log(s) }
        if cfg.jit ?? true {
            m.hart.jitInstall = { p, n in jitInstallImport(p, Int32(n)) }
        }
        machine = m
        return 0
    } catch {
        log("engine_init: \(error)")
        return -2
    }
}

/// Run up to `budget` instructions. Returns -1 when the machine powered off,
/// 0 to be called again right away, or n > 0: idle, call again within n ms.
@_expose(wasm, "engine_run")
public func engineRun(_ budget: Int32) -> Int32 {
    guard let m = machine else { return -1 }
    switch m.runSlice(maxInstructions: Int(budget)) {
    case .ran: return 0
    case .idle(let ms): return max(1, ms)
    case .poweredOff: return -1
    }
}

/// Bytes typed on the console.
@_expose(wasm, "engine_input")
public func engineInput(_ bytes: UnsafePointer<UInt8>, _ count: Int32) {
    machine?.sendConsoleInput(Array(UnsafeBufferPointer(start: bytes, count: Int(count))))
}

/// Instructions per second over the last second, in millions.
@_expose(wasm, "engine_mips")
public func engineMips() -> Double {
    return machine?.mips ?? 0
}

/// Total instructions executed.
@_expose(wasm, "engine_instructions")
public func engineInstructions() -> Double {
    return Double(machine?.instructionsExecuted ?? 0)
}

/// Bare-metal micro benchmark: run a raw RISC-V binary (loaded at 0x80000000,
/// M-mode, no OS) until pc reaches `done`. Returns instructions executed.
@_expose(wasm, "engine_loopbench")
public func engineLoopbench(_ path: UnsafePointer<UInt8>, _ pathLen: Int32, _ done: UInt64, _ jit: Int32) -> Double {
    let p = String(decoding: UnsafeBufferPointer(start: path, count: Int(pathLen)), as: UTF8.self)
    guard let data = FileManager.default.contents(atPath: p) else { return -1 }
    let bus = Bus()
    let ram = MemoryRegion(base: 0x8000_0000, size: 64 << 20)
    bus.addRAM(ram)
    bus.writeData(0x8000_0000, [UInt8](data))
    let h = Hart(bus: bus)
    if jit != 0 { h.jitInstall = { p, n in jitInstallImport(p, Int32(n)) } }
    h.reset(pc: 0x8000_0000)
    var n: UInt64 = 0
    while h.s.pointee.pc != done && n < 4_000_000_000 {
        n &+= UInt64(h.execute(1 << 16))
    }
    return Double(n)
}

#endif // os(WASI)
