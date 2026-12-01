// Machine.swift
// The virtual machine: a QEMU "virt"-like RISC-V board with one RV64GC hart.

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
    public init() {}
}

public final class Machine {
    public let config: MachineConfig
    public let bus = Bus()
    public let hart: Hart
    public let ram: MemoryRegion
    public let uart = UART16550()
    public let plic = PLIC()
    public let clint = CLINT()
    public let rtc = GoldfishRTC()
    public let testDev = SiFiveTest()
    public private(set) var sbi: SBI!
    public private(set) var virtio: [VirtioMMIO?] = Array(repeating: nil, count: MemMap.virtioSlots)
    public private(set) var blockDevices: [VirtioBlock] = []
    public private(set) var vram: MemoryRegion?
    public var firmware: FirmwareHost?

    // Optional devices (set up by extensions)
    public var net: VirtioNet?
    public var nat: NATStack?
    public var keyboard: VirtioInput?
    public var tablet: VirtioInput?
    public var p9: Virtio9P?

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
    private let waiter = EventWaiter()
    private var stopRequested = false
    private var pauseRequested = false
    private var rebootRequested = false
    private var powerOffRequested = false
    private var consoleBuffer = [UInt8]()
    private var idleRequestMs: Int32 = -1
    private var lastConsoleFlush: UInt64 = 0
    private let bootNs: UInt64
    public private(set) var instructionsExecuted: UInt64 = 0
    /// Instructions per second measured over the last second.
    public private(set) var mips: Double = 0
    private var mipsWindowStart: UInt64 = 0
    private var mipsWindowCount: UInt64 = 0

    public static func monotonicNs() -> UInt64 {
        return DispatchTime.now().uptimeNanoseconds
    }

    public init(config: MachineConfig) throws {
        self.config = config
        bootNs = Machine.monotonicNs()
        let ramSize = UInt64(max(64, config.memoryMB)) * 1024 * 1024
        ram = MemoryRegion(base: MemMap.ramBase, size: ramSize)
        bus.addRAM(ram)
        hart = Hart(bus: bus)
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
        hart.timeSource = t
        clint.timeSource = t
        bus.map(testDev, base: MemMap.testBase, size: 0x1000)
        bus.map(rtc, base: MemMap.rtcBase, size: 0x1000)
        bus.map(clint, base: MemMap.clintBase, size: 0x10000)
        bus.map(plic, base: MemMap.plicBase, size: 0x60_0000)
        bus.map(uart, base: MemMap.uartBase, size: 0x100)
        bus.gateBase = MemMap.gateBase
        bus.gateSize = MemMap.gateSize

        plic.output = { [unowned self] ctx, level in
            self.hart.setHardwareIRQ(ctx == 0 ? IRQ.MEIP : IRQ.SEIP, level)
        }
        uart.irq = { [unowned self] level in self.plic.setIRQ(MemMap.uartIRQ, level) }
        uart.output = { [unowned self] b in self.consoleWrite([b]) }
        rtc.irq = { [unowned self] level in self.plic.setIRQ(MemMap.rtcIRQ, level) }
        clint.changed = { [unowned self] in self.updateTimers() }
        testDev.onPowerOff = { [unowned self] in self.requestPowerOff() }
        testDev.onReset = { [unowned self] in self.requestReboot() }
        hart.ecallHook = { [unowned self] h in self.sbi.handle(h) }
        hart.gateHook = { [unowned self] h, pa in
            if let fw = self.firmware { fw.gate(h, pa) } else { h.raiseException(Cause.instAccessFault, h.s.pointee.pc) }
        }
        hart.machineTrapHook = { [unowned self] _, cause, tval, pc in
            self.log(String(format: "unexpected M-mode trap cause=%llx tval=%llx pc=%llx", cause, tval, pc))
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
        if config.network {
            let n = NATStack()
            n.post = { [unowned self] block in self.post(block) }
            n.onLog = { [unowned self] s in self.log("net: " + s) }
            for pf in config.portForwards { n.addPortForward(hostPort: pf.host, guestPort: pf.guest) }
            let v = VirtioNet(nat: n)
            nat = n
            net = v
            attachVirtio(v, slot: 9)
        }
        if let share = config.sharedFolder {
            let p = Virtio9P(rootPath: share, tag: "hostshare")
            p9 = p
            attachVirtio(p, slot: 10)
        }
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

    /// Guest -> host console bytes (emulator thread).
    public func consoleWrite(_ bytes: [UInt8]) {
        consoleBuffer.append(contentsOf: bytes)
        if consoleBuffer.count >= 4096 { flushConsole() }
    }

    func flushConsole() {
        if consoleBuffer.isEmpty { return }
        let out = consoleBuffer
        consoleBuffer.removeAll(keepingCapacity: true)
        lastConsoleFlush = Machine.monotonicNs()
        onConsoleOutput?(out)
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
    }

    public func requestReboot() {
        rebootRequested = true
        hart.s.pointee.breakBatch = true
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

    /// Stop the emulator thread (hard power off).
    public func stop() {
        stopRequested = true
        waiter.wake()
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
        hart.reset(pc: MemMap.ramBase)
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
            try reset()
        } catch {
            log("boot failed: \(error)")
            consoleWrite(Array("\r\n[SwiftVM] boot failed: \(error)\r\n".utf8))
            flushConsole()
            thread = nil
            setPower(.poweredOff)
            return
        }
        setPower(.running)
        mipsWindowStart = Machine.monotonicNs()
        var lastPoll: UInt64 = 0
        while !stopRequested {
            drainPosted()
            if powerOffRequested {
                powerOffRequested = false
                break
            }
            if rebootRequested {
                rebootRequested = false
                flushConsole()
                do { try reset() } catch {
                    log("reboot failed: \(error)")
                    break
                }
                continue
            }
            if pauseRequested {
                if powerState != .paused { flushConsole(); setPower(.paused) }
                waiter.wait(timeoutMs: 100, extra: nil)
                continue
            } else if powerState == .paused {
                setPower(.running)
            }
            feedUART()

            let hs = hart.s
            if hs.pointee.wfi {
                updateTimers()
                if hart.pendingBits != 0 {
                    hs.pointee.wfi = false
                } else {
                    flushConsole()
                    let timeout = msUntilNextTimer()
                    if let n = nat {
                        n.poll(timeoutMs: timeout, waiter: waiter)
                    } else {
                        waiter.wait(timeoutMs: timeout, extra: nil)
                    }
                    updateTimers()
                    continue
                }
            }

            let n = hart.execute(16384)
            instructionsExecuted &+= UInt64(n)
            if idleRequestMs >= 0 {
                let ms = idleRequestMs
                idleRequestMs = -1
                flushConsole()
                waiter.wait(timeoutMs: ms, extra: nil)
            }
            mipsWindowCount &+= UInt64(n)
            updateTimers()
            hart.checkInterrupts()

            let now = Machine.monotonicNs()
            if now &- lastPoll > 2_000_000 {
                lastPoll = now
                if let n = nat { n.poll(timeoutMs: 0, waiter: nil) }
                if now &- lastConsoleFlush > 15_000_000 { flushConsole() }
                if now &- mipsWindowStart > 1_000_000_000 {
                    mips = Double(mipsWindowCount) / (Double(now &- mipsWindowStart) / 1e9) / 1e6
                    mipsWindowStart = now
                    mipsWindowCount = 0
                }
            }
        }
        flushConsole()
        thread = nil
        // Must be the last thing the thread does: observers may release the machine.
        setPower(.poweredOff)
    }

    private func setPower(_ st: PowerState) {
        powerState = st
        onPowerStateChange?(st)
    }

    /// Update timer interrupt lines from the current time.
    public func updateTimers() {
        let t = mtime()
        let hs = hart.s
        hart.setHardwareIRQ(IRQ.MTIP, t >= clint.mtimecmp)
        hart.setHardwareIRQ(IRQ.MSIP, clint.msip != 0)
        if (hs.pointee.menvcfg >> 63) != 0 {
            hart.setHardwareIRQ(IRQ.STIP, t >= hs.pointee.stimecmp)
        }
        if hart.hleSBI && t >= hs.pointee.sbiTimecmp && (hs.pointee.mip & IRQ.STIP) == 0 {
            hs.pointee.mip |= IRQ.STIP
            hs.pointee.sbiTimecmp = UInt64.max
            hs.pointee.breakBatch = true
        }
    }

    private func msUntilNextTimer() -> Int32 {
        let hs = hart.s
        var next = clint.mtimecmp
        if (hs.pointee.menvcfg >> 63) != 0 { next = min(next, hs.pointee.stimecmp) }
        if hart.hleSBI { next = min(next, hs.pointee.sbiTimecmp) }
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
        let cpu = cpus.child("cpu@0")
        cpu.prop("device_type", "cpu")
        cpu.prop("reg", u32: 0)
        cpu.prop("status", "okay")
        cpu.prop("compatible", "riscv")
        cpu.prop("riscv,isa", "rv64imafdc_zicntr_zicsr_zifencei_zihintpause_zba_zbb_zbc_zbs_zicond_zicboz_sstc")
        cpu.prop("riscv,isa-base", "rv64i")
        cpu.prop("riscv,isa-extensions", strings: ["i", "m", "a", "f", "d", "c", "zicntr", "zicsr", "zifencei",
                                                    "zihintpause", "zba", "zbb", "zbc", "zbs", "zicond", "zicboz", "sstc"])
        cpu.prop("riscv,cboz-block-size", u32: 64)
        cpu.prop("mmu-type", "riscv,sv39")
        let intc = cpu.child("interrupt-controller")
        intc.prop("#interrupt-cells", u32: 1)
        intc.prop("interrupt-controller")
        intc.prop("compatible", "riscv,cpu-intc")
        intc.prop("phandle", u32: 1)

        let soc = root.child("soc")
        soc.prop("#address-cells", u32: 2)
        soc.prop("#size-cells", u32: 2)
        soc.prop("compatible", "simple-bus")
        soc.prop("ranges")

        let clintNode = soc.child("clint@2000000")
        clintNode.prop("compatible", strings: ["sifive,clint0", "riscv,clint0"])
        clintNode.reg(MemMap.clintBase, 0x10000)
        clintNode.prop("interrupts-extended", u32: [1, 3, 1, 7])

        let plicNode = soc.child("plic@c000000")
        plicNode.prop("compatible", strings: ["sifive,plic-1.0.0", "riscv,plic0"])
        plicNode.reg(MemMap.plicBase, 0x60_0000)
        plicNode.prop("#interrupt-cells", u32: 1)
        plicNode.prop("#address-cells", u32: 0)
        plicNode.prop("interrupt-controller")
        plicNode.prop("interrupts-extended", u32: [1, 11, 1, 9])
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
        _ = fds.withUnsafeMutableBufferPointer { pipe($0.baseAddress!) }
        for fd in fds where fd >= 0 {
            let flags = fcntl(fd, F_GETFL)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    deinit {
        for fd in fds where fd >= 0 { close(fd) }
    }

    public var readFD: Int32 { return fds[0] }

    public func wake() {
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
