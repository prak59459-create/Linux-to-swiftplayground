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

/// Compiles a WebAssembly module, adds its functions "f0"..."f<count-1>" to the
/// function table and returns the table index of the first (0 on failure).
@_extern(wasm, module: "env", name: "jit_install")
func jitInstallImport(_ bytes: UnsafeRawPointer, _ length: Int32, _ count: Int32) -> UInt32

/// Starts compiling a module in the background; the host calls
/// engine_jit_done(token, base) when it is installed. Returns 1 if started.
@_extern(wasm, module: "env", name: "jit_install_async")
func jitInstallAsyncImport(_ bytes: UnsafeRawPointer, _ length: Int32, _ count: Int32, _ token: Int32) -> Int32

/// An Ethernet frame sent by the guest (to the app's NAT).
@_extern(wasm, module: "env", name: "host_net_tx")
func hostNetTx(_ bytes: UnsafePointer<UInt8>, _ count: Int32)

/// Events for the app as JSON (UEFI boot menu state).
@_extern(wasm, module: "env", name: "host_event")
func hostEvent(_ bytes: UnsafePointer<UInt8>, _ count: Int32)

/// The functions base..<base+count of a module installed by the calling
/// worker's hart are no longer used (its translation cache dropped them): the
/// host clears their table slots (to reuse them) and can free the module.
@_extern(wasm, module: "env", name: "jit_free")
func jitFreeImport(_ base: UInt32, _ count: UInt32)

/// KB of modules freed with jit_free that the browser has not freed yet (its
/// garbage collector frees them some time later).
@_extern(wasm, module: "env", name: "jit_garbage")
func jitGarbageImport() -> Int32

/// The host's clock: nanoseconds since the machine started (about), as a
/// Double, that never go back, one clock for all workers (also read by
/// translated code for rdtime). (A Double, not an Int64: the host would make
/// a BigInt, garbage, for every reading.)
@_extern(wasm, module: "env", name: "host_clock")
func hostClockImport() -> Double

/// Several workers: wake the worker of hart `hart` (interrupt, IPI, start).
@_extern(wasm, module: "env", name: "host_wake")
func hostWake(_ hart: Int32)

/// Several workers: release the global lock for a moment so that other
/// workers can run Swift code (see WorkerSMP), then take it again.
@_extern(wasm, module: "env", name: "host_yield")
func hostYield()

struct BootEvent: Encodable {
    var t = "boot"
    var titles: [String]
    var selection: Int
    var active: Bool
}

func sendEvent<T: Encodable>(_ event: T) {
    guard let data = try? JSONEncoder().encode(event) else { return }
    let b = [UInt8](data)
    b.withUnsafeBufferPointer { hostEvent($0.baseAddress!, Int32($0.count)) }
}

/// Network card backend that hands frames to the host page.
final class FrameBridge: NetworkBackend {
    var deliver: (([UInt8]) -> Void)?
    func receiveFromGuest(_ frame: [UInt8]) {
        frame.withUnsafeBufferPointer { hostNetTx($0.baseAddress!, Int32($0.count)) }
    }
}

nonisolated(unsafe) var bridge: FrameBridge?

func log(_ s: String) {
    var b = Array(s.utf8)
    b.withUnsafeMutableBufferPointer { hostLog($0.baseAddress!, Int32($0.count)) }
}

// MARK: - State

nonisolated(unsafe) var machine: Machine?
/// The hart whose translated code runs (TLB fills, see `jit_tlb`).
nonisolated(unsafe) var jitHart: Hart?

/// The hart of the worker running now: with several workers, the one holding
/// the global lock (WorkerSMP.currentHart).
@inline(__always) func currentHart() -> Hart? {
    if WorkerSMP.control != nil, let m = machine {
        let i = WorkerSMP.currentHart
        return i < m.harts.count ? m.harts[i] : nil
    }
    return jitHart
}

struct Drive: Decodable {
    var path: String
    var readOnly: Bool?
    var cdrom: Bool?
}

struct EngineConfig: Decodable {
    var memoryMB: Int?
    var boot: String?                  // "uefi" (default) or "linux"
    var kernel: String?
    var firmware: String?
    var initrd: String?
    var cmdline: String?
    var disks: [String]?
    var cdroms: [String]?
    var drives: [Drive]?               // in order (used instead of disks/cdroms)
    var nvram: String?
    var jit: Bool?
    var net: Bool?
    var display: [Int]?                // [width, height]
    var jitThreshold: Int?
    var jitHelper: Int?
    var jitSidePaths: Bool?
    var jitFollow: Bool?
    var jitFloat: Bool?
    var jitLoops: Int?
    var jitDebug: [Int]?
    var jitAsync: Bool?
    var jitCodeMB: Int?                // translation cache of each hart, MB of modules (see Hart.jitCodeBudget)
    var jitTables: Int?                // JIT tables of each hart (8 KB each)
    var jitGarbageMB: Int?             // freed modules not yet freed by the browser, per hart
    /// Harts (more than one needs a shared memory: several workers).
    var cpus: Int?
    /// The memory is a shared WebAssembly memory (crossOriginIsolated pages).
    var sharedMemory: Bool?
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
    let shared = cfg.sharedMemory ?? false
    WorkerSMP.sharedMemory = shared
    // Several harts need a shared memory (one worker per hart). At most 7:
    // Bus.codeFlags has a bit per hart besides the JIT bit.
    mc.cpus = shared ? max(1, min(7, cfg.cpus ?? 1)) : 1
    mc.network = false
    if cfg.net ?? false {
        let b = FrameBridge()
        bridge = b
        mc.networkBackend = b
    }
    mc.nvramPath = cfg.nvram
    if let d = cfg.display, d.count == 2, d[0] > 0, d[1] > 0 {
        mc.display = (d[0], d[1])
    }
    if let drives = cfg.drives {
        mc.disks = drives.map { DiskConfig(path: $0.path, readOnly: ($0.readOnly ?? false) || ($0.cdrom ?? false), isCDROM: $0.cdrom ?? false) }
    } else {
        mc.disks = (cfg.disks ?? []).map { DiskConfig(path: $0) }
            + (cfg.cdroms ?? []).map { DiskConfig(path: $0, readOnly: true, isCDROM: true) }
    }
    if cfg.boot == "linux", let k = cfg.kernel {
        mc.boot = .linux(kernel: k, initrd: cfg.initrd, cmdline: cfg.cmdline ?? "console=ttyS0")
    } else if cfg.boot == "firmware", let f = cfg.firmware {
        mc.boot = .firmware(path: f, payload: cfg.kernel, initrd: cfg.initrd, cmdline: cfg.cmdline ?? "console=ttyS0")
    } else {
        mc.boot = .uefi
    }
    do {
        Machine.hostClock = {
            let t = hostClockImport()
            return t > 0 && t < 1.8e19 ? UInt64(t) : 0
        }
        let m = try Machine(config: mc)
        if case .uefi = mc.boot {
            let fw = UEFIFirmware(nvramPath: cfg.nvram)
            fw.onBootStatus = { titles, selection, active in
                sendEvent(BootEvent(titles: titles, selection: selection, active: active))
            }
            m.firmware = fw
        }
        m.onConsoleOutput = { bytes in
            bytes.withUnsafeBufferPointer { hostConsole($0.baseAddress!, Int32($0.count)) }
        }
        m.onLog = { s in log(s) }
        let gotMB = Int(m.ram.size >> 20)
        if gotMB < mc.memoryMB {
            let note = "JIT エンジンで使えるメモリは \(gotMB) MB です（設定は \(mc.memoryMB) MB）。足りない場合はエンジンを「ネイティブ」にしてください。"
            log(note)
            let text = Array("\r\n[SwiftLinux] \(note)\r\n".utf8)
            text.withUnsafeBufferPointer { hostConsole($0.baseAddress!, Int32($0.count)) }
        }
        for h in m.harts {
            if let t = cfg.jitThreshold, t > 0 { h.jitThreshold = UInt32(min(t, 1 << 20)) }
            if let hp = cfg.jitHelper { h.jitHelper = hp }
            if let sp = cfg.jitSidePaths { h.jitSidePaths = sp }
            if let f = cfg.jitFollow { h.jitFollow = f }
            if let f = cfg.jitFloat { h.jitFloat = f }
            if let f = cfg.jitLoops { h.jitInnerLoops = f }
            if let f = cfg.jitDebug { h.jitDebug = f }
            // (Each worker compiles into its own function table: the imports
            // reach the JavaScript of the worker that runs the hart.)
            if cfg.jitAsync ?? false {
                h.jitInstallAsync = { p, n, c, token in
                    jitInstallAsyncImport(p, Int32(n), Int32(c), Int32(bitPattern: token)) != 0
                }
            }
            if cfg.jit ?? true {
                h.jitInstall = { p, n, c in jitInstallImport(p, Int32(n), Int32(c)) }
                h.jitFree = { base, count in jitFreeImport(base, count) }
                h.jitGarbage = { Int(jitGarbageImport()) }
            }
            // The translation cache of each hart. The browser keeps about
            // seven bytes of machine code and data per byte of module, for
            // every hart, in the same process as the guest memory (and for
            // dropped modules too, until its garbage collector frees them,
            // up to half the cache): the larger the guest memory, the less
            // is left for translations.
            let harts = max(1, mc.cpus)
            let big = mc.memoryMB >= 1536
            let totalMB = big ? 24 : mc.memoryMB >= 1024 ? 40 : 64
            let cacheMB = max(4, cfg.jitCodeMB ?? min(32, max(6, totalMB / harts)))
            h.jitCodeBudget = cacheMB << 20
            h.jitGarbageLimit = max(1, cfg.jitGarbageMB ?? max(2, cacheMB / 2)) << 10
            h.jitTableBudget = max(256, cfg.jitTables ?? min(3072, max(768, (big ? 4096 : 6144) / harts)))
        }
        #if JITPROFILE
        Hart.stepLog = { s in log(s) }
        #endif
        if cfg.jit ?? true { jitHart = m.hart }
        if m.harts.count > 1 {
            // One worker per hart (see WorkerSMP and the exports below).
            let c = UnsafeMutableRawPointer.allocate(byteCount: WorkerSMP.controlSize, alignment: 64)
            memset(c, 0, WorkerSMP.controlSize)
            WorkerSMP.control = c.assumingMemoryBound(to: Int32.self)
            for h in m.harts {
                let i = Int32(h.index)
                h.waiter.onWake = { hostWake(i) }
            }
            Machine.smpYield = { hostYield() }
            // Disks and the network are reached from the boot hart's worker only.
            VirtioMMIO.deferIO = { WorkerSMP.currentHart != 0 }
            VirtioMMIO.onDeferred = { hostWake(0) }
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

/// Number of harts (one worker each).
@_expose(wasm, "engine_cpus")
public func engineCpus() -> Int32 {
    return Int32(machine?.harts.count ?? 1)
}

/// Several workers: address of the control block (see WorkerSMP), or 0.
@_expose(wasm, "engine_smp_ctl")
public func engineSmpCtl() -> UnsafeMutableRawPointer? {
    return WorkerSMP.control.map { UnsafeMutableRawPointer($0) }
}

/// Run hart `hart` (1...cpus-1) on its own worker, like engine_run.
@_expose(wasm, "engine_run_hart")
public func engineRunHart(_ hart: Int32, _ budget: Int32) -> Int32 {
    guard let m = machine else { return -1 }
    return m.runHartSlice(Int(hart), maxInstructions: Int(budget))
}

/// Instructions executed by hart `hart`.
@_expose(wasm, "engine_hart_instructions")
public func engineHartInstructions(_ hart: Int32) -> Double {
    guard let m = machine, hart >= 0, Int(hart) < m.harts.count else { return 0 }
    return Double(m.harts[Int(hart)].executed)
}

/// Pause (1) or resume (0) the harts on the other workers.
@_expose(wasm, "engine_set_paused")
public func engineSetPaused(_ paused: Int32) {
    guard let m = machine else { return }
    m.smpPaused = paused != 0
    if paused == 0 { for h in m.harts.dropFirst() { h.waiter.wake() } }
}

/// An Ethernet frame for the guest.
@_expose(wasm, "engine_net_rx")
public func engineNetRx(_ bytes: UnsafePointer<UInt8>, _ count: Int32) {
    let frame = Array(UnsafeBufferPointer(start: bytes, count: Int(count)))
    bridge?.deliver?(frame)
}

/// TLB miss in translated code: returns the host address, or 0 to leave.
@_expose(wasm, "jit_tlb")
public func jitTLB(_ va: UInt64, _ write: Int32) -> UInt32 {
    #if JITEXITPROF
    if write >= 16 {
        exitProfile[va << 4 | UInt64(write - 16), default: 0] += 1
        return 1
    }
    #endif
    guard let h = currentHart() else { return 0 }
    return UInt32(truncatingIfNeeded: h.jitTLBFill(va, write: write != 0))
}

/// A module started with jit_install_async is installed (base 0 = failed).
@_expose(wasm, "engine_jit_done")
public func engineJitDone(_ token: Int32, _ base: Int32) {
    currentHart()?.jitCompiled(token: UInt32(bitPattern: token), base: UInt32(bitPattern: base))
}

/// Translated code runs an instruction it does not translate (see Hart.jitStep).
@_expose(wasm, "jit_step")
public func jitStepExport(_ pc: UInt64, _ raw: Int32) -> Int32 {
    guard let h = currentHart() else { return 1 }
    return h.jitStep(pc, UInt32(bitPattern: raw))
}

@_expose(wasm, "jit_fp")
public func jitFPExport(_ pc: UInt64, _ raw: Int32) -> Int32 {
    guard let h = currentHart() else { return 1 }
    return h.jitFP(pc, UInt32(bitPattern: raw))
}

/// Machine control: 1 reboot, 2 power off (hard), 3 boot the n-th UEFI boot
/// option, 4 open the firmware menu, 5/6 key down/up (Linux key code),
/// 7/8 pointer button down/up, 9 wheel.
@_expose(wasm, "engine_control")
public func engineControl(_ cmd: Int32, _ arg: Int32) {
    guard let m = machine else { return }
    switch cmd {
    case 1: m.reboot()
    case 2: m.stop()
    case 3: (m.firmware as? UEFIFirmware)?.bootManager?.hostChoice = Int(arg)
    case 4: (m.firmware as? UEFIFirmware)?.bootManager?.hostOpenMenu = true
    case 5, 6:
        if let kb = m.keyboard, kb.isReady { kb.key(UInt16(truncatingIfNeeded: arg), down: cmd == 5) }
    case 7, 8:
        if let t = m.tablet, t.isReady { t.button(UInt16(truncatingIfNeeded: arg), down: cmd == 7) }
    case 9:
        if let t = m.tablet, t.isReady { t.wheel(arg) }
    default: break
    }
}

/// Absolute pointer position (0...1).
@_expose(wasm, "engine_pointer")
public func enginePointer(_ x: Double, _ y: Double) {
    if let t = machine?.tablet, t.isReady { t.pointer(x: x, y: y) }
}

/// Bit 0: the guest's keyboard driver is ready; bit 1: the tablet's.
@_expose(wasm, "engine_status")
public func engineStatus() -> Int32 {
    guard let m = machine else { return 0 }
    return ((m.keyboard?.isReady ?? false) ? 1 : 0) | ((m.tablet?.isReady ?? false) ? 2 : 0)
}

/// Address of the framebuffer (BGRX, width * height * 4 bytes), or 0.
@_expose(wasm, "engine_fb")
public func engineFB() -> UnsafeMutableRawPointer? {
    return machine?.vram?.host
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

/// JIT statistics: 0 entries into translated code, 1 instructions run there.
@_expose(wasm, "engine_jit_stat")
public func engineJitStat(_ i: Int32) -> Double {
    guard let h = machine?.hart else { return 0 }
    return Double(i == 0 ? h.jitEntries : h.jitInstructions)
}

#if JITPROFILE
#if JITEXITPROF
nonisolated(unsafe) var exitProfile = [UInt64: Int]()

/// Log the most frequent exits of translated code (source pc, reason).
@_expose(wasm, "engine_exit_profile")
public func engineExitProfile() {
    let kinds = ["end", "branch", "jump", "jalr", "spec-miss", "ret-miss", "page", "tlb", "step", "budget"]
    let total = exitProfile.values.reduce(0, +)
    var out = "[exit sites] total \(total)\n"
    for (k, v) in exitProfile.sorted(by: { $0.value > $1.value }).prefix(60) {
        let kind = Int(k & 15)
        out += String(format: "  %16llx %-9@ %8d (%.1f%%)\n", k >> 4, kind < kinds.count ? kinds[kind] : "?", v, 100.0 * Double(v) / Double(max(1, total)))
    }
    log(out)
}
#endif

@_expose(wasm, "engine_miss_profile")
public func engineMissProfile() {
    var out = "[untranslated targets]\n"
    if let h = machine?.hart { out += "  " + h.jitSlotCounts() + "\n" }
    for (pc, n) in Hart.missProfile.sorted(by: { $0.value > $1.value }).prefix(25) {
        var info = ""
        if let h = machine?.hart, let j = h.jitTableInfo(pc) { info = j } else if let j = Hart.missInfo[pc] { info = "at miss: " + j }
        out += String(format: "  %16llx %8d %@\n", pc, n, info)
    }
    log(out)
}

@_expose(wasm, "engine_profile")
public func engineProfile(_ i: Int32) -> Double {
    if i == 2000 { return Double(machine?.hart.s.pointee.pc ?? 0) }
    if i >= 3000 && i < 3016 { return Double(machine?.hart.jitCtx.pointee.exitStats?[Int(i - 3000)] ?? 0) }
    if i == 1000 { return Double(machine?.hart.jitCtx.pointee.calls ?? 0) }
    if i == 1001 { return Double(machine?.hart.jitCtx.pointee.samePage ?? 0) }
    return Double(Hart.profile[Int(i)])
}
#endif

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
    if jit != 0 {
        h.jitInstall = { p, n, c in jitInstallImport(p, Int32(n), Int32(c)) }
        h.jitFree = { base, count in jitFreeImport(base, count) }
        h.jitGarbage = { Int(jitGarbageImport()) }
        jitHart = h
        if jit & 3 == 2 { h.jitFollow = false }
        // Test options: 4 side paths, 8 no inner loops, 16 no calls translated again.
        if jit & 4 != 0 { h.jitSidePaths = true }
        if jit & 8 != 0 { h.jitInnerLoops &= ~1 }
        if jit & 16 != 0 { h.jitInnerLoops &= ~2 }
    }
    h.reset(pc: 0x8000_0000)
    var n: UInt64 = 0
    while h.s.pointee.pc != done && n < 4_000_000_000 {
        n &+= UInt64(h.execute(1 << 16))
        h.jitTick()
    }
    loopbenchA0 = h.x[10]
    return Double(n)
}

nonisolated(unsafe) var loopbenchA0: UInt64 = 0

/// a0 after the last engine_loopbench run (low and high 32 bits).
@_expose(wasm, "engine_loopbench_a0")
public func engineLoopbenchA0(_ high: Int32) -> Double {
    return Double(high != 0 ? loopbenchA0 >> 32 : loopbenchA0 & 0xFFFF_FFFF)
}

#endif // os(WASI)
