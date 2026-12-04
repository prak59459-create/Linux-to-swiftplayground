// Machine.swift
// The virtual machine: a QEMU "virt"-like RISC-V board with RV64GC harts.
// Every hart runs on its own host thread; hart 0's thread also services the
// devices (network, console, input from the app).

import Foundation

/// Physical memory map (compatible with QEMU's virt machine where it matters).
public enum MemMap {
    public static let testBase: UInt64 = 0x0010_0000
    public static let rtcBase: UInt64 = 0x0010_1000
    public static let clintBase: UInt64 = 0x0200_0000
    public static let gateBase: UInt64 = 0x0300_0000
    public static let gateSize: UInt64 = 0x0001_0000
    public static let plicBase: UInt64 = 0x0C00_0000
    public static let uartBase: UInt64 = 0x1000_0000
    public static let virtioBase: UInt64 = 0x1000_1000
    public static let virtioStride: UInt64 = 0x1000
    public static let virtioSlots = 16
    public static let fbBase: UInt64 = 0x4000_0000
    public static let ramBase: UInt64 = 0x8000_0000
    public static let uartIRQ = 10
    public static let rtcIRQ = 11
    public static let virtioIRQBase = 32
}

public enum PowerState {
    case running
    case paused
    case poweredOff
}

/// How the machine starts.
public enum BootMode {
    /// Boot a Linux kernel Image directly (DT boot protocol), SBI emulated.
    case linux(kernel: String, initrd: String?, cmdline: String)
    /// Built-in UEFI firmware (boots EFI applications from disks).
    case uefi
    /// A raw M-mode firmware image (e.g. OpenSBI) loaded at the start of RAM.
    case firmware(path: String, payload: String?, initrd: String?, cmdline: String)
}

public struct DiskConfig {
    public var path: String
    public var readOnly: Bool
    public var isCDROM: Bool
    public init(path: String, readOnly: Bool = false, isCDROM: Bool = false) {
        self.path = path; self.readOnly = readOnly; self.isCDROM = isCDROM
    }
}

public struct MachineConfig {
    public var memoryMB: Int = 512
    public var boot: BootMode = .uefi
    public var disks: [DiskConfig] = []
    public var network: Bool = true
    public var portForwards: [(host: UInt16, guest: UInt16)] = []
    public var display: (width: Int, height: Int)? = nil
    public var sharedFolder: String? = nil
    public var nvramPath: String? = nil
    public var extraCmdline: String = ""
    /// Number of virtual CPUs (harts). Each runs on its own host thread.
    public var cpus: Int = 1
    /// Network card backend to use instead of the built-in NAT (WebAssembly build).
    public var networkBackend: NetworkBackend? = nil
    public init() {}
}

public final class Machine {
    public let config: MachineConfig
    public let bus = Bus()
    /// All harts; hart 0 boots the machine.
    public let harts: [Hart]
    /// The boot hart.
    public var hart: Hart { return harts[0] }
    public var cpuCount: Int { return harts.count }
    /// More than one hart: devices are protected by `ioLock`.
    public let smp: Bool
    /// Serializes device access when several harts run.
    let ioLock = NSRecursiveLock()
    public let ram: MemoryRegion
    public let uart = UART16550()
    public let plic: PLIC
    public let clint: CLINT
    public let rtc = GoldfishRTC()
    public let testDev = SiFiveTest()
    public private(set) var sbi: SBI!
    public private(set) var virtio: [VirtioMMIO?] = Array(repeating: nil, count: MemMap.virtioSlots)
    public private(set) var blockDevices: [VirtioBlock] = []
    public private(set) var vram: MemoryRegion?
    public var firmware: FirmwareHost?

    // Optional devices (set up by extensions)
    public var net: VirtioNet?
    #if !os(WASI)
    public var nat: NATStack?
    #endif
    public var keyboard: VirtioInput?
    public var tablet: VirtioInput?
    #if !os(WASI)
    public var p9: Virtio9P?
    #endif

    /// Console output callback (called on the emulator thread with buffered bytes).
    public var onConsoleOutput: (([UInt8]) -> Void)?
    /// Power state change callback (emulator thread).
    public var onPowerStateChange: ((PowerState) -> Void)?
    /// Diagnostic log.
    public var onLog: ((String) -> Void)?

    public private(set) var powerState: PowerState = .paused
    private var thread: Thread?
    private let lock = NSLock()
    private var posted: [() -> Void] = []
    private var waiter: EventWaiter { return harts[0].waiter }
    private let consoleLock = NSLock()
    // Parking of secondary harts (reset, pause, power off)
    private let parkCond = NSCondition()
    private var parkRequested = false
    private var parkedCount = 0
    private var secondaryRunning = 0
    private var stopRequested = false
    private var pauseRequested = false
    private var rebootRequested = false
    private var powerOffRequested = false
    private var consoleBuffer = [UInt8]()
    private var idleRequestMs: Int32 = -1
    private var lastConsoleFlush: UInt64 = 0
    private let bootNs: UInt64
    /// Instructions run by all harts.
    public var instructionsExecuted: UInt64 {
        var n: UInt64 = 0
        for h in harts { n &+= h.executed }
        return n
    }
    /// Instructions per second measured over the last second.
    public private(set) var mips: Double = 0
    private var mipsWindowStart: UInt64 = 0
    private var mipsWindowCount: UInt64 = 0

    /// The host's clock in nanoseconds (WebAssembly engine): the same clock
    /// translated code reads for rdtime (see BlockTranslator.clockBase).
    public static var hostClock: (() -> UInt64)?

    public static func monotonicNs() -> UInt64 {
        #if os(WASI)
        if let c = hostClock { return c() }
        return UInt64(Date().timeIntervalSinceReferenceDate * 1e9)
        #else
        return DispatchTime.now().uptimeNanoseconds
        #endif
    }

    public init(config: MachineConfig) throws {
        self.config = config
        bootNs = Machine.monotonicNs()
        BlockTranslator.clockBase = bootNs
        let ramSize = UInt64(max(64, config.memoryMB)) * 1024 * 1024
        #if os(WASI)
        // As much of the requested memory as the browser gives (at least 128 MB).
        if let (p, n) = MemoryRegion.reserveLinear(upTo: ramSize, minimum: 128 << 20) {
            ram = MemoryRegion(base: MemMap.ramBase, size: n & ~UInt64(0xF_FFFF), zeroedHost: p)
        } else {
            ram = MemoryRegion(base: MemMap.ramBase, size: min(ramSize, 1024 << 20))
        }
        #else
        ram = MemoryRegion(base: MemMap.ramBase, size: ramSize)
        #endif
        bus.addRAM(ram)
        var n = max(1, min(8, config.cpus))
        if case .firmware = config.boot { n = 1 }     // M-mode firmware: single hart
        var hs = [Hart]()
        for i in 0..<n { hs.append(Hart(bus: bus, hartID: UInt64(i))) }
        harts = hs
        smp = n > 1
        for h in hs { h.smp = n > 1 }
        plic = PLIC(contexts: 2 * n)
        clint = CLINT(harts: n)
        #if !os(WASI)
        // (WebAssembly: harts on several workers run Swift code under one lock.)
        if n > 1 { bus.mmioLock = ioLock }
        #endif
        if n > 1 {
            bus.peerPurge = { [unowned self] from, page in
                for h in self.harts where h !== from { h.purgeWriteTLB(page, keepHost: true) }
            }
        }
        sbi = SBI(machine: self)
        setupDevices()
        try setupVirtio()
    }

    deinit {
        stopRequested = true
    }

    /// mtime in 10 MHz ticks.
    @inline(__always) public func mtime() -> UInt64 {
        return (Machine.monotonicNs() &- bootNs) / 100
    }

    private func setupDevices() {
        let t: () -> UInt64 = { [unowned self] in self.mtime() }
        for h in harts { h.timeSource = t }
        clint.timeSource = t
        bus.map(testDev, base: MemMap.testBase, size: 0x1000)
        bus.map(rtc, base: MemMap.rtcBase, size: 0x1000)
        bus.map(clint, base: MemMap.clintBase, size: 0x10000)
        bus.map(plic, base: MemMap.plicBase, size: 0x60_0000)
        bus.map(uart, base: MemMap.uartBase, size: 0x100)
        bus.gateBase = MemMap.gateBase
        bus.gateSize = MemMap.gateSize

        plic.output = { [unowned self] ctx, level in
            let h = self.harts[ctx / 2]
            h.setExternalIRQ(ctx % 2 == 0 ? IRQ.MEIP : IRQ.SEIP, level)
        }
        uart.irq = { [unowned self] level in self.plic.setIRQ(MemMap.uartIRQ, level) }
        uart.output = { [unowned self] b in self.consoleWrite([b]) }
        rtc.irq = { [unowned self] level in self.plic.setIRQ(MemMap.rtcIRQ, level) }
        clint.changed = { [unowned self] i in
            // Only the hart's own thread updates its timer bits.
            if i < self.harts.count { self.harts[i].s.pointee.breakBatch = true; self.harts[i].waiter.wake() }
        }
        testDev.onPowerOff = { [unowned self] in self.requestPowerOff() }
        testDev.onReset = { [unowned self] in self.requestReboot() }
        for h in harts {
            h.ecallHook = { [unowned self] h in self.sbi.handle(h) }
            h.gateHook = { [unowned self] h, pa in
                if let fw = self.firmware { fw.gate(h, pa) } else { h.raiseException(Cause.instAccessFault, h.s.pointee.pc) }
            }
            h.machineTrapHook = { [unowned self] _, cause, tval, pc in
                self.log(String(format: "unexpected M-mode trap cause=%llx tval=%llx pc=%llx", cause, tval, pc))
            }
        }
        if let d = config.display {
            let size = UInt64(d.width * d.height * 4 + 4095) & ~UInt64(4095)
            let v = MemoryRegion(base: MemMap.fbBase, size: size)
            bus.addRegion(v)
            vram = v
        }
    }

    /// Attach a virtio backend to a slot.
    public func attachVirtio(_ backend: VirtioBackend, slot: Int) {
        let t = VirtioMMIO(backend: backend, bus: bus)
        let irqNum = MemMap.virtioIRQBase + slot
        t.irq = { [unowned self] level in self.plic.setIRQ(irqNum, level) }
        virtio[slot] = t
        bus.map(t, base: MemMap.virtioBase + UInt64(slot) * MemMap.virtioStride, size: MemMap.virtioStride)
    }

    private func setupVirtio() throws {
        var slot = 0
        for (i, d) in config.disks.enumerated() {
            guard let storage = FileDisk(path: d.path, readOnly: d.readOnly || d.isCDROM) else {
                throw MachineError.cannotOpenDisk(d.path)
            }
            let blk = VirtioBlock(storage: storage, serial: d.isCDROM ? "cdrom\(i)" : "disk\(i)")
            blockDevices.append(blk)
            attachVirtio(blk, slot: slot)
            slot += 1
        }
        attachVirtio(VirtioRNG(), slot: 8)
        if let backend = config.networkBackend {
            let v = VirtioNet(nat: backend)
            net = v
            attachVirtio(v, slot: 9)
        } else if config.network {
            #if !os(WASI)
            let n = NATStack()
            n.post = { [unowned self] block in self.post(block) }
            n.onLog = { [unowned self] s in self.log("net: " + s) }
            for pf in config.portForwards { n.addPortForward(hostPort: pf.host, guestPort: pf.guest) }
            let v = VirtioNet(nat: n)
            nat = n
            net = v
            attachVirtio(v, slot: 9)
            #endif
        }
        #if !os(WASI)
        if let share = config.sharedFolder {
            let p = Virtio9P(rootPath: share, tag: "hostshare")
            p9 = p
            attachVirtio(p, slot: 10)
        }
        #endif
        if config.display != nil {
            let k = VirtioInput(kind: .keyboard)
            let t = VirtioInput(kind: .tablet)
            keyboard = k
            tablet = t
            attachVirtio(k, slot: 11)
            attachVirtio(t, slot: 12)
        }
    }

    public func log(_ s: String) {
        onLog?(s)
    }

    // MARK: - Console

    /// Guest -> host console bytes (any hart thread).
    public func consoleWrite(_ bytes: [UInt8]) {
        consoleLock.lock()
        consoleBuffer.append(contentsOf: bytes)
        let full = consoleBuffer.count >= 4096
        consoleLock.unlock()
        // Several workers: only the boot hart's worker sends console output,
        // which keeps it in order.
        if full && WorkerSMP.currentHart == 0 { flushConsole() }
    }

    func flushConsole() {
        consoleLock.lock()
        if consoleBuffer.isEmpty { consoleLock.unlock(); return }
        let out = consoleBuffer
        consoleBuffer.removeAll(keepingCapacity: true)
        lastConsoleFlush = Machine.monotonicNs()
        consoleLock.unlock()
        onConsoleOutput?(out)
    }

    /// Run device code: holds the I/O lock when several harts run.
    @inline(__always) func withDevices<T>(_ body: () throws -> T) rethrows -> T {
        #if os(WASI)
        return try body()
        #else
        if !smp { return try body() }
        ioLock.lock()
        defer { ioLock.unlock() }
        return try body()
        #endif
    }

    /// Pending console input not yet delivered to the UART.
    private var consoleInput = [UInt8]()

    /// SBI console read (emulator thread).
    func consoleReadByte() -> UInt8? {
        if !consoleInput.isEmpty { return consoleInput.removeFirst() }
        return nil
    }

    /// Host -> guest console input (any thread).
    public func sendConsoleInput(_ bytes: [UInt8]) {
        post { [unowned self] in
            self.consoleInput.append(contentsOf: bytes)
            self.feedUART()
        }
    }

    /// Firmware: take all pending console input (from the host queue and the UART FIFO).
    public func takeConsoleInput() -> [UInt8] {
        var out = uart.drainInput()
        out += consoleInput
        consoleInput.removeAll()
        return out
    }

    /// Ask the run loop to sleep up to `ms` milliseconds (woken early by input).
    public func requestIdle(ms: Int32) {
        idleRequestMs = ms
        hart.s.pointee.breakBatch = true
    }

    public func flushConsoleNow() { flushConsole() }

    private func feedUART() {
        if consoleInput.isEmpty || !uart.canAcceptInput { return }
        let n = min(consoleInput.count, 64)
        uart.receive(Array(consoleInput.prefix(n)))
        consoleInput.removeFirst(n)
    }

    // MARK: - Threading

    /// Run a closure on the emulator thread.
    public func post(_ block: @escaping () -> Void) {
        lock.lock()
        posted.append(block)
        lock.unlock()
        waiter.wake()
    }

    private func drainPosted() {
        lock.lock()
        let blocks = posted
        posted.removeAll()
        lock.unlock()
        for b in blocks { b() }
    }

    // MARK: - Power control

    public func requestPowerOff() {
        powerOffRequested = true
        hart.s.pointee.breakBatch = true
        waiter.wake()
    }

    public func requestReboot() {
        rebootRequested = true
        hart.s.pointee.breakBatch = true
        waiter.wake()
    }

    /// Start (or resume) execution on a background thread.
    public func start() {
        if thread != nil {
            post { [unowned self] in self.pauseRequested = false }
            return
        }
        stopRequested = false
        // The thread keeps the machine alive until it has completely finished.
        let t = Thread { self.threadMain() }
        t.stackSize = 16 << 20
        t.name = "riscv-hart0"
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
    }

    public func pause() {
        post { [unowned self] in self.pauseRequested = true }
    }

    public func resume() {
        post { [unowned self] in self.pauseRequested = false }
    }

    /// Stop the emulator threads (hard power off).
    public func stop() {
        stopRequested = true
        for h in harts { h.waiter.wake() }
        parkCond.lock()
        parkCond.broadcast()
        parkCond.unlock()
    }

    public func reboot() {
        post { [unowned self] in self.rebootRequested = true }
    }

    // MARK: - Boot

    /// Reset all state and load the boot payload.
    public func reset() throws {
        ram.clear()
        bus.resetCodeTracking()
        if let v = vram { memset(v.host, 0, Int(v.size)) }
        for h in harts {
            h.s.pointee.ipiPending = 0
            h.s.pointee.asyncReq = 0
            h.s.pointee.doneSeq = h.s.pointee.reqSeq
            h.s.pointee.hwipExt = 0
            h.s.pointee.hsmState = h.index == 0 ? HartRunState.started : HartRunState.stopped
            h.reset(pc: MemMap.ramBase)
        }
        uart.reset()
        plic.reset()
        clint.reset()
        for v in virtio { v?.reset() }
        consoleInput.removeAll()
        switch config.boot {
        case .linux(let kernel, let initrd, let cmdline):
            try LinuxLoader.boot(machine: self, kernelPath: kernel, initrdPath: initrd, cmdline: cmdline)
        case .uefi:
            guard let fw = firmware else { throw MachineError.noFirmware }
            try fw.boot(machine: self)
        case .firmware(let path, let payload, let initrd, let cmdline):
            try LinuxLoader.bootFirmware(machine: self, firmwarePath: path, payloadPath: payload,
                                         initrdPath: initrd, cmdline: cmdline)
        }
    }

    private func threadMain() {
        do {
            try withDevices { try reset() }
        } catch {
            log("boot failed: \(error)")
            consoleWrite(Array("\r\n[SwiftVM] boot failed: \(error)\r\n".utf8))
            flushConsole()
            thread = nil
            setPower(.poweredOff)
            return
        }
        setPower(.running)
        startSecondaryThreads()
        mipsWindowStart = Machine.monotonicNs()
        var mipsWindowBase = instructionsExecuted
        var lastPoll: UInt64 = 0
        let h = hart
        let hs = h.s
        while !stopRequested {
            withDevices { drainPosted() }
            if powerOffRequested {
                powerOffRequested = false
                break
            }
            if rebootRequested {
                rebootRequested = false
                flushConsole()
                parkSecondaries()
                var ok = true
                withDevices {
                    do { try reset() } catch {
                        log("reboot failed: \(error)")
                        ok = false
                    }
                }
                unparkSecondaries()
                if !ok { break }
                continue
            }
            if pauseRequested {
                if powerState != .paused {
                    flushConsole()
                    parkSecondaries()
                    setPower(.paused)
                }
                waiter.wait(timeoutMs: 100, extra: nil)
                continue
            } else if powerState == .paused {
                unparkSecondaries()
                setPower(.running)
            }
            withDevices { feedUART() }

            h.serviceRemote()
            let stopped = h.runState == HartRunState.stopped
            if hs.pointee.wfi || stopped {
                updateTimers(h)
                if !stopped && h.pendingBits != 0 {
                    hs.pointee.wfi = false
                } else {
                    flushConsole()
                    let timeout = stopped ? 50 : msUntilNextTimer(h)
                    #if !os(WASI)
                    if let n = nat {
                        if smp {
                            let fds = withDevices { n.waitDescriptors() }
                            if !h.hasRemoteWork { waiter.wait(timeoutMs: timeout, extra: fds) }
                            withDevices { n.poll(timeoutMs: 0, waiter: nil) }
                        } else {
                            n.poll(timeoutMs: timeout, waiter: waiter)
                        }
                    } else if !h.hasRemoteWork {
                        waiter.wait(timeoutMs: timeout, extra: nil)
                    }
                    #else
                    if !h.hasRemoteWork { waiter.wait(timeoutMs: timeout, extra: nil) }
                    #endif
                    updateTimers(h)
                    continue
                }
            }

            let n = h.execute(16384)
            h.executed &+= UInt64(n)
            if idleRequestMs >= 0 {
                let ms = idleRequestMs
                idleRequestMs = -1
                flushConsole()
                waiter.wait(timeoutMs: ms, extra: nil)
            }
            updateTimers(h)
            h.serviceRemote()
            h.checkInterrupts()

            let now = Machine.monotonicNs()
            if now &- lastPoll > 2_000_000 {
                lastPoll = now
                #if !os(WASI)
                if let n = nat { withDevices { n.poll(timeoutMs: 0, waiter: nil) } }
                #endif
                if now &- lastConsoleFlush > 15_000_000 { flushConsole() }
                if now &- mipsWindowStart > 1_000_000_000 {
                    let total = instructionsExecuted
                    mips = Double(total &- mipsWindowBase) / (Double(now &- mipsWindowStart) / 1e9) / 1e6
                    mipsWindowStart = now
                    mipsWindowBase = total
                }
            }
        }
        flushConsole()
        stopSecondaryThreads()
        thread = nil
        // Must be the last thing the thread does: observers may release the machine.
        setPower(.poweredOff)
    }

    // MARK: - Running without threads (WebAssembly host)

    /// Result of `runSlice`.
    public enum SliceResult {
        /// Instructions ran; call again soon.
        case ran
        /// Nothing to do for up to this many milliseconds (or until input).
        case idle(Int32)
        case poweredOff
    }

    private var sliceStarted = false
    private var sliceMipsBase: UInt64 = 0

    /// One step of a single-threaded run loop (boot hart only), for hosts
    /// that drive the machine themselves instead of using `start()`.
    public func runSlice(maxInstructions: Int) -> SliceResult {
        if !sliceStarted {
            sliceStarted = true
            do {
                try reset()
            } catch {
                log("boot failed: \(error)")
                consoleWrite(Array("\r\n[SwiftVM] boot failed: \(error)\r\n".utf8))
                flushConsole()
                stopRequested = true
                setPower(.poweredOff)
                return .poweredOff
            }
            setPower(.running)
            mipsWindowStart = Machine.monotonicNs()
            sliceMipsBase = instructionsExecuted
        }
        if stopRequested { return .poweredOff }
        drainPosted()
        if powerOffRequested {
            powerOffRequested = false
            flushConsole()
            stopRequested = true
            setPower(.poweredOff)
            return .poweredOff
        }
        if rebootRequested {
            rebootRequested = false
            flushConsole()
            parkWorkers()
            do { try reset() } catch {
                log("reboot failed: \(error)")
                stopRequested = true
                setPower(.poweredOff)
                return .poweredOff
            }
            unparkWorkers()
            return .ran
        }
        feedUART()
        if smp { for v in virtio { v?.runDeferred() } }
        let h = hart
        let hs = h.s
        h.serviceRemote()
        updateSliceMips()
        if hs.pointee.wfi {
            updateTimers(h)
            if h.pendingBits != 0 {
                hs.pointee.wfi = false
            } else {
                flushConsole()
                return .idle(msUntilNextTimer(h))
            }
        }
        var executed = 0
        // Translated code runs longer stretches between timer checks.
        let chunk = h.jitInstall != nil ? 65536 : 16384
        while executed < maxInstructions {
            let n = h.execute(min(chunk, maxInstructions - executed))
            executed += n
            h.executed &+= UInt64(n)
            if idleRequestMs >= 0 {
                let ms = idleRequestMs
                idleRequestMs = -1
                flushConsole()
                updateTimers(h)
                h.checkInterrupts()
                return .idle(ms)
            }
            updateTimers(h)
            h.serviceRemote()
            h.checkInterrupts()
            if hs.pointee.wfi || powerOffRequested || rebootRequested || n == 0 { break }
            yieldIfContended()
            lock.lock()
            let more = !posted.isEmpty
            lock.unlock()
            if more { break }
        }
        h.jitTick()
        let now = Machine.monotonicNs()
        if now &- lastConsoleFlush > 15_000_000 { flushConsole() }
        updateSliceMips()
        return .ran
    }

    private func updateSliceMips() {
        let now = Machine.monotonicNs()
        if now &- mipsWindowStart > 1_000_000_000 {
            let total = instructionsExecuted
            mips = Double(total &- sliceMipsBase) / (Double(now &- mipsWindowStart) / 1e9) / 1e6
            mipsWindowStart = now
            sliceMipsBase = total
        }
    }

    // MARK: - Harts on other workers (multi-core WebAssembly engine)

    /// Lets another worker run Swift code (releases the global lock for a
    /// moment; see WorkerSMP). Set by the WebAssembly host.
    nonisolated(unsafe) public static var smpYield: (() -> Void)? = nil
    /// The whole machine is paused (secondary harts wait).
    public var smpPaused = false
    /// Secondary harts inside runHartSlice (bit per hart).
    private var smpInside: UInt64 = 0

    /// Harts on other workers wait for the global lock: let them have it
    /// (between two batches of instructions, so that interpreted code does
    /// not keep it for long).
    @inline(__always) private func yieldIfContended() {
        if WorkerSMP.contended, let y = Machine.smpYield { y() }
    }

    /// Stop all secondary harts before the boot hart resets the machine.
    private func parkWorkers() {
        guard smp, WorkerSMP.control != nil else { return }
        parkRequested = true
        for h in harts.dropFirst() {
            h.s.pointee.breakBatch = true
            h.jitCtx.pointee.stop = 1
            h.waiter.wake()
        }
        let deadline = Machine.monotonicNs() &+ 5_000_000_000
        while smpInside != 0 && Machine.monotonicNs() < deadline {
            guard let y = Machine.smpYield else { break }
            y()
        }
    }

    private func unparkWorkers() {
        guard smp, WorkerSMP.control != nil else { return }
        parkRequested = false
        for h in harts.dropFirst() { h.waiter.wake() }
    }

    /// One step of the run loop of secondary hart `i` on its own worker.
    /// Returns -1 when the machine is off, 0 to be called again right away,
    /// or n > 0: nothing to do for up to n ms (or until the hart's waiter is woken).
    public func runHartSlice(_ i: Int, maxInstructions: Int) -> Int32 {
        guard i > 0 && i < harts.count else { return -1 }
        if stopRequested { return -1 }
        if !sliceStarted || parkRequested || smpPaused { return 50 }
        let bit = UInt64(1) << UInt64(i)
        smpInside |= bit
        defer { smpInside &= ~bit }
        let h = harts[i]
        let hs = h.s
        h.serviceRemote()
        var st = h.runState
        if st == HartRunState.startPending {
            let pc = hs.pointee.startAddr, opaque = hs.pointee.startOpaque
            h.reset(pc: pc)
            prepareSupervisorEntry(hart: h, pc: pc, a0: UInt64(h.index), a1: opaque)
            h.runState = HartRunState.started
            st = HartRunState.started
        }
        if st != HartRunState.started { return h.hasRemoteWork ? 0 : 100 }
        if hs.pointee.wfi {
            updateTimers(h)
            if h.pendingBits != 0 {
                hs.pointee.wfi = false
            } else if h.hasRemoteWork {
                return 0
            } else {
                return max(1, msUntilNextTimer(h))
            }
        }
        var executed = 0
        let chunk = h.jitInstall != nil ? 65536 : 16384
        while executed < maxInstructions {
            let n = h.execute(min(chunk, maxInstructions - executed))
            executed += n
            h.executed &+= UInt64(n)
            updateTimers(h)
            h.serviceRemote()
            h.checkInterrupts()
            if hs.pointee.wfi || stopRequested || parkRequested || smpPaused || n == 0 { break }
            yieldIfContended()
        }
        h.jitTick()
        return 0
    }

    // MARK: - Secondary harts

    private func startSecondaryThreads() {
        if harts.count < 2 { return }
        parkCond.lock()
        secondaryRunning = harts.count - 1
        parkCond.unlock()
        for h in harts.dropFirst() {
            let t = Thread { self.secondaryMain(h) }
            t.stackSize = 4 << 20
            t.name = "riscv-hart\(h.index)"
            t.qualityOfService = .userInitiated
            t.start()
        }
    }

    /// Stop all secondary threads and wait for them to finish.
    private func stopSecondaryThreads() {
        if harts.count < 2 { return }
        stopRequested = true
        for h in harts.dropFirst() { h.s.pointee.breakBatch = true; h.waiter.wake() }
        parkCond.lock()
        parkCond.broadcast()
        let deadline = Date().addingTimeInterval(3)
        while secondaryRunning > 0 && Date() < deadline {
            _ = parkCond.wait(until: Date().addingTimeInterval(0.05))
        }
        parkCond.unlock()
    }

    /// Bring all secondary harts to a halt (they wait until unparked).
    private func parkSecondaries() {
        if harts.count < 2 { return }
        parkCond.lock()
        parkRequested = true
        parkCond.unlock()
        let deadline = Date().addingTimeInterval(3)
        while true {
            for h in harts.dropFirst() { h.s.pointee.breakBatch = true; h.waiter.wake() }
            parkCond.lock()
            let done = parkedCount >= secondaryRunning
            if !done { _ = parkCond.wait(until: Date().addingTimeInterval(0.01)) }
            parkCond.unlock()
            if done || Date() > deadline { break }
        }
    }

    private func unparkSecondaries() {
        if harts.count < 2 { return }
        parkCond.lock()
        parkRequested = false
        parkCond.broadcast()
        parkCond.unlock()
    }

    private func parkIfRequested() {
        parkCond.lock()
        if parkRequested && !stopRequested {
            parkedCount += 1
            parkCond.broadcast()
            while parkRequested && !stopRequested {
                _ = parkCond.wait(until: Date().addingTimeInterval(0.1))
            }
            parkedCount -= 1
        }
        parkCond.unlock()
    }

    /// Run loop of harts 1...n-1. They start stopped and are started by the
    /// guest through the SBI hart state management extension.
    private func secondaryMain(_ h: Hart) {
        let hs = h.s
        while !stopRequested {
            if parkRequested { parkIfRequested(); continue }
            h.serviceRemote()
            let st = h.runState
            if st == HartRunState.startPending {
                let pc = hs.pointee.startAddr, opaque = hs.pointee.startOpaque
                h.reset(pc: pc)
                prepareSupervisorEntry(hart: h, pc: pc, a0: UInt64(h.index), a1: opaque)
                h.runState = HartRunState.started
                continue
            }
            if st != HartRunState.started {
                if !h.hasRemoteWork { h.waiter.wait(timeoutMs: 100, extra: nil) }
                continue
            }
            if hs.pointee.wfi {
                updateTimers(h)
                if h.pendingBits != 0 { hs.pointee.wfi = false; continue }
                if h.hasRemoteWork { continue }
                h.waiter.wait(timeoutMs: msUntilNextTimer(h), extra: nil)
                updateTimers(h)
                continue
            }
            let n = h.execute(16384)
            h.executed &+= UInt64(n)
            updateTimers(h)
            h.serviceRemote()
            h.checkInterrupts()
        }
        parkCond.lock()
        secondaryRunning -= 1
        parkCond.broadcast()
        parkCond.unlock()
    }

    private func setPower(_ st: PowerState) {
        powerState = st
        onPowerStateChange?(st)
    }

    /// Update a hart's timer interrupt lines from the current time (its own thread).
    public func updateTimers(_ h: Hart) {
        let t = mtime()
        let hs = h.s
        let i = h.index
        h.setHardwareIRQ(IRQ.MTIP, t >= clint.mtimecmp[i])
        h.setHardwareIRQ(IRQ.MSIP, clint.msip[i] != 0)
        if (hs.pointee.menvcfg >> 63) != 0 {
            h.setHardwareIRQ(IRQ.STIP, t >= hs.pointee.stimecmp)
        }
        if h.hleSBI && t >= hs.pointee.sbiTimecmp && (hs.pointee.mip & IRQ.STIP) == 0 {
            hs.pointee.mip |= IRQ.STIP
            hs.pointee.sbiTimecmp = UInt64.max
            hs.pointee.breakBatch = true
        }
    }

    /// Boot hart timers (kept for callers outside the run loop).
    public func updateTimers() { updateTimers(hart) }

    private func msUntilNextTimer(_ h: Hart) -> Int32 {
        let hs = h.s
        var next = clint.mtimecmp[h.index]
        if (hs.pointee.menvcfg >> 63) != 0 { next = min(next, hs.pointee.stimecmp) }
        if h.hleSBI { next = min(next, hs.pointee.sbiTimecmp) }
        let now = mtime()
        if next <= now { return 0 }
        let ticks = next - now
        let ms = ticks / 10_000 + 1
        return Int32(min(ms, 50))
    }

    // MARK: - Device tree

    public var ramSize: UInt64 { return ram.size }

    /// Build the device tree describing this machine.
    public func makeDeviceTree(cmdline: String, initrd: (UInt64, UInt64)? = nil, includeFramebuffer: Bool = true) -> DTNode {
        let root = DTNode("")
        root.prop("#address-cells", u32: 2)
        root.prop("#size-cells", u32: 2)
        root.prop("compatible", strings: ["riscv-virtio", "swiftvm,virt"])
        root.prop("model", "SwiftVM RISC-V Virtual Machine")

        let chosen = root.child("chosen")
        chosen.prop("bootargs", cmdline)
        chosen.prop("stdout-path", "/soc/serial@10000000")
        var seed = [UInt8](repeating: 0, count: 64)
        var g = SystemRandomNumberGenerator()
        for i in 0..<64 { seed[i] = UInt8.random(in: 0...255, using: &g) }
        chosen.prop("rng-seed", bytes: seed)
        if let (s, e) = initrd {
            chosen.prop("linux,initrd-start", u64: [s])
            chosen.prop("linux,initrd-end", u64: [e])
        }
        chosen.prop("boot-hartid", u32: 0)

        let mem = root.child("memory@80000000")
        mem.prop("device_type", "memory")
        mem.reg(MemMap.ramBase, ram.size)

        let cpus = root.child("cpus")
        cpus.prop("#address-cells", u32: 1)
        cpus.prop("#size-cells", u32: 0)
        cpus.prop("timebase-frequency", u32: 10_000_000)
        var clintIRQs = [UInt32]()
        var plicIRQs = [UInt32]()
        for h in harts {
            // Interrupt controller phandles: 1 for hart 0, 100 + n for the others.
            let ph: UInt32 = h.index == 0 ? 1 : UInt32(100 + h.index)
            let cpu = cpus.child("cpu@\(h.index)")
            cpu.prop("device_type", "cpu")
            cpu.prop("reg", u32: UInt32(h.index))
            cpu.prop("status", "okay")
            cpu.prop("compatible", "riscv")
            cpu.prop("riscv,isa", "rv64imafdcv_zicntr_zicsr_zifencei_zihintntl_zihintpause_zimop_zicond_zicboz_zfa_zfhmin_zca_zcb_zcd_zcmop_zba_zbb_zbc_zbs_zkt_zvbb_zvkb_zvkt_zvfhmin_sstc")
            cpu.prop("riscv,isa-base", "rv64i")
            cpu.prop("riscv,isa-extensions", strings: ["i", "m", "a", "f", "d", "c", "v", "zicntr", "zicsr", "zifencei",
                                                        "zihintntl", "zihintpause", "zimop", "zicond", "zicboz",
                                                        "zfa", "zfhmin", "zca", "zcb", "zcd", "zcmop",
                                                        "zba", "zbb", "zbc", "zbs", "zkt",
                                                        "zvbb", "zvkb", "zvkt", "zvfhmin", "sstc"])
            cpu.prop("riscv,cboz-block-size", u32: 64)
            cpu.prop("mmu-type", "riscv,sv39")
            let intc = cpu.child("interrupt-controller")
            intc.prop("#interrupt-cells", u32: 1)
            intc.prop("interrupt-controller")
            intc.prop("compatible", "riscv,cpu-intc")
            intc.prop("phandle", u32: ph)
            clintIRQs += [ph, 3, ph, 7]
            plicIRQs += [ph, 11, ph, 9]
        }

        let soc = root.child("soc")
        soc.prop("#address-cells", u32: 2)
        soc.prop("#size-cells", u32: 2)
        soc.prop("compatible", "simple-bus")
        soc.prop("ranges")

        let clintNode = soc.child("clint@2000000")
        clintNode.prop("compatible", strings: ["sifive,clint0", "riscv,clint0"])
        clintNode.reg(MemMap.clintBase, 0x10000)
        clintNode.prop("interrupts-extended", u32: clintIRQs)

        let plicNode = soc.child("plic@c000000")
        plicNode.prop("compatible", strings: ["sifive,plic-1.0.0", "riscv,plic0"])
        plicNode.reg(MemMap.plicBase, 0x60_0000)
        plicNode.prop("#interrupt-cells", u32: 1)
        plicNode.prop("#address-cells", u32: 0)
        plicNode.prop("interrupt-controller")
        plicNode.prop("interrupts-extended", u32: plicIRQs)
        plicNode.prop("riscv,ndev", u32: UInt32(PLIC.numSources - 1))
        plicNode.prop("phandle", u32: 2)

        let serial = soc.child("serial@10000000")
        serial.prop("compatible", "ns16550a")
        serial.reg(MemMap.uartBase, 0x100)
        serial.prop("clock-frequency", u32: 3_686_400)
        serial.prop("interrupts", u32: UInt32(MemMap.uartIRQ))
        serial.prop("interrupt-parent", u32: 2)

        let rtcNode = soc.child("rtc@101000")
        rtcNode.prop("compatible", "google,goldfish-rtc")
        rtcNode.reg(MemMap.rtcBase, 0x1000)
        rtcNode.prop("interrupts", u32: UInt32(MemMap.rtcIRQ))
        rtcNode.prop("interrupt-parent", u32: 2)

        let test = soc.child("test@100000")
        test.prop("compatible", strings: ["sifive,test1", "sifive,test0", "syscon"])
        test.reg(MemMap.testBase, 0x1000)
        test.prop("phandle", u32: 3)
        let poweroff = soc.child("poweroff")
        poweroff.prop("compatible", "syscon-poweroff")
        poweroff.prop("regmap", u32: 3)
        poweroff.prop("offset", u32: 0)
        poweroff.prop("value", u32: 0x5555)
        let rebootNode = soc.child("reboot")
        rebootNode.prop("compatible", "syscon-reboot")
        rebootNode.prop("regmap", u32: 3)
        rebootNode.prop("offset", u32: 0)
        rebootNode.prop("value", u32: 0x7777)

        for slot in 0..<MemMap.virtioSlots where virtio[slot] != nil {
            let base = MemMap.virtioBase + UInt64(slot) * MemMap.virtioStride
            let v = soc.child(String(format: "virtio_mmio@%llx", base))
            v.prop("compatible", "virtio,mmio")
            v.reg(base, MemMap.virtioStride)
            v.prop("interrupts", u32: UInt32(MemMap.virtioIRQBase + slot))
            v.prop("interrupt-parent", u32: 2)
        }

        if includeFramebuffer, let d = config.display, let v = vram {
            let fb = chosen.child(String(format: "framebuffer@%llx", MemMap.fbBase))
            fb.prop("compatible", "simple-framebuffer")
            fb.reg(MemMap.fbBase, v.size)
            fb.prop("width", u32: UInt32(d.width))
            fb.prop("height", u32: UInt32(d.height))
            fb.prop("stride", u32: UInt32(d.width * 4))
            fb.prop("format", "a8r8g8b8")
            fb.prop("status", "okay")
        }
        return root
    }

    /// Default kernel command line fragments.
    public var defaultConsoleArgs: String {
        var s = "console=ttyS0"
        if config.display != nil { s = "console=tty0 console=ttyS0" }
        return s
    }

    /// Configure the emulated M-mode state for an S-mode payload (HLE SBI).
    public func prepareSupervisorEntry(pc: UInt64, a0: UInt64, a1: UInt64) {
        prepareSupervisorEntry(hart: hart, pc: pc, a0: a0, a1: a1)
    }

    public func prepareSupervisorEntry(hart: Hart, pc: UInt64, a0: UInt64, a1: UInt64) {
        let s = hart.s
        hart.hleSBI = true
        s.pointee.priv = Priv.S
        s.pointee.pc = pc
        hart.x[10] = a0
        hart.x[11] = a1
        s.pointee.mideleg = IRQ.SSIP | IRQ.STIP | IRQ.SEIP
        s.pointee.medeleg = 0xB1FF
        s.pointee.mcounteren = 0xFFFF_FFFF
        let envcfg: UInt64 = 0x8000_0000_0000_00D0   // STCE | CBZE | CBCFE | CBIE=01
        s.pointee.menvcfg = envcfg
        s.pointee.mie = 0
        s.pointee.satp = 0
        s.pointee.mstatus = (s.pointee.mstatus & ~(MStatus.MPP | MStatus.SPP | MStatus.SIE | MStatus.MIE))
        hart.flushTLB()
    }
}

public enum MachineError: Error, CustomStringConvertible {
    case cannotOpenDisk(String)
    case cannotReadFile(String)
    case badImage(String)
    case noFirmware
    case noBootableDevice

    public var description: String {
        switch self {
        case .cannotOpenDisk(let p): return "cannot open disk image: \(p)"
        case .cannotReadFile(let p): return "cannot read file: \(p)"
        case .badImage(let m): return "invalid image: \(m)"
        case .noFirmware: return "no firmware loaded"
        case .noBootableDevice: return "no bootable device"
        }
    }
}

/// Firmware that can boot the machine and service gate calls (UEFI).
public protocol FirmwareHost: AnyObject {
    func boot(machine: Machine) throws
    func gate(_ hart: Hart, _ pa: UInt64)
}

/// Sleep/wake primitive based on poll(2) and a self-pipe.
public final class EventWaiter {
    private var fds: [Int32] = [-1, -1]

    public init() {
        #if !os(WASI)
        _ = fds.withUnsafeMutableBufferPointer { pipe($0.baseAddress!) }
        for fd in fds where fd >= 0 {
            let flags = fcntl(fd, F_GETFL)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        #endif
    }

    deinit {
        for fd in fds where fd >= 0 { close(fd) }
    }

    public var readFD: Int32 { return fds[0] }

    /// Wakes the hart's worker instead of the pipe (multi-core WebAssembly engine).
    public var onWake: (() -> Void)?

    public func wake() {
        if let w = onWake { w(); return }
        var b: UInt8 = 1
        _ = write(fds[1], &b, 1)
    }

    public func drain() {
        var buf = [UInt8](repeating: 0, count: 64)
        while buf.withUnsafeMutableBytes({ read(fds[0], $0.baseAddress!, 64) }) > 0 {}
    }

    /// Wait until woken, an extra fd is ready, or the timeout expires.
    @discardableResult
    public func wait(timeoutMs: Int32, extra: [pollfd]?) -> [pollfd] {
        var pfds = [pollfd(fd: fds[0], events: Int16(POLLIN), revents: 0)]
        if let e = extra { pfds.append(contentsOf: e) }
        let r = pfds.withUnsafeMutableBufferPointer { poll($0.baseAddress!, nfds_t($0.count), timeoutMs) }
        if r > 0 && (pfds[0].revents & Int16(POLLIN)) != 0 { drain() }
        return Array(pfds.dropFirst())
    }
}
