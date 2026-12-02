// UEFIFirmware.swift
// A UEFI 2.x implementation written in Swift (high-level emulation).
//
// Service tables and protocol structures live in guest memory like on a real
// machine, but every function pointer points into a "gate" region outside
// RAM. When the guest jumps there, the emulator calls the matching Swift
// handler, which reads arguments from a0..a7, does the work and returns to ra.

import Foundation

public final class UEFIFirmware: FirmwareHost {
    public internal(set) weak var machine: Machine?
    /// The hart that called into the firmware (runtime services may be called
    /// from any hart once the kernel runs).
    var currentHart: Hart?
    var hart: Hart { return currentHart ?? machine!.hart }
    var bus: Bus { return machine!.bus }
    public let memmap = EFIMemoryMap()

    // Gates
    private var gateHandlers: [(Hart) -> Void] = []
    /// Gates registered while building the runtime services table (always valid).
    private var runtimeGateLimit = 0

    // Tables
    var systemTable: UInt64 = 0
    var bootServicesTable: UInt64 = 0
    var runtimeServicesTable: UInt64 = 0
    var configTableArray: UInt64 = 0
    var configEntries: [(EFIGUID, UInt64)] = []
    static let maxConfigEntries = 32
    var vendorString: UInt64 = 0

    // Handles
    final class Handle {
        let id: UInt64
        var protocols: [EFIGUID: UInt64] = [:]
        var order: [EFIGUID] = []
        init(id: UInt64) { self.id = id }
    }
    var handles: [UInt64: Handle] = [:]
    var handleOrder: [UInt64] = []
    private var nextHandleID: UInt64 = 0x7E00_0000_0000

    /// Swift objects behind protocol instances (keyed by interface address).
    var instances: [UInt64: AnyObject] = [:]
    var fileGates: [Int: UInt64] = [:]

    // Images
    final class Image {
        let handle: UInt64
        var base: UInt64 = 0
        var pages: UInt64 = 0
        var entry: UInt64 = 0
        var size: UInt64 = 0
        var loadedImageProto: UInt64 = 0
        var started = false
        var loadOptions: UInt64 = 0
        init(handle: UInt64) { self.handle = handle }
    }
    var images: [UInt64: Image] = [:]

    struct SavedContext {
        var x: [UInt64]
        var f: [UInt64]
        var returnPC: UInt64
        var imageHandle: UInt64
        var exitStatusPtrs: (UInt64, UInt64)
    }
    var contextStack: [SavedContext] = []
    var imageReturnGate: UInt64 = 0
    var bootManagerGate: UInt64 = 0
    var firmwareStackTop: UInt64 = 0

    // Events
    final class Event {
        var type: UInt32
        var signaled = false
        var deadlineNs: UInt64 = 0
        var periodNs: UInt64 = 0
        var timerActive = false
        var isKeyEvent = false
        init(type: UInt32) { self.type = type }
    }
    var events: [UInt64: Event] = [:]
    private var nextEventID: UInt64 = 0x7E10_0000_0000
    var currentTPL: UInt64 = 4
    var monotonicCount: UInt64 = 0

    // State
    public internal(set) var exitedBootServices = false
    var virtualMap: [(phys: UInt64, virt: UInt64, size: UInt64)]? = nil

    // Components
    public internal(set) var console: EFIConsole!
    public let variables: EFIVariableStore
    public internal(set) var disks: [EFIBlockDevice] = []
    public internal(set) var bootManager: BootManager!
    var gop: EFIGraphicsOutput?
    var rngProto: UInt64 = 0
    var riscvBootProto: UInt64 = 0

    /// Optional direct-kernel EFI boot (kernel image path, initrd path, command line).
    public var directKernel: (kernel: String, initrd: String?, cmdline: String)?
    var initrdData: [UInt8]? = nil

    public var onLog: ((String) -> Void)?
    /// Boot menu state for the host UI: (option titles, selected index, waiting for a choice).
    /// Called on the emulator thread.
    public var onBootStatus: (([String], Int, Bool) -> Void)?

    public init(nvramPath: String?) {
        variables = EFIVariableStore(path: nvramPath)
    }

    func log(_ s: String) {
        onLog?(s)
        machine?.log("uefi: " + s)
    }

    // MARK: - Guest memory helpers (virtual addresses when paging is on)

    func phys(_ va: UInt64) -> UInt64 {
        if (hart.s.pointee.satp >> 60) == 0 { return va }
        return hart.probeTranslate(va) ?? va
    }

    func r8(_ a: UInt64) -> UInt8 { return bus.read8(phys(a)) }
    func r16(_ a: UInt64) -> UInt16 { return bus.read16(phys(a)) }
    func r32(_ a: UInt64) -> UInt32 { return bus.read32(phys(a)) }
    func r64(_ a: UInt64) -> UInt64 { return bus.read64(phys(a)) }
    func w8(_ a: UInt64, _ v: UInt8) { bus.write8(phys(a), v) }
    func w16(_ a: UInt64, _ v: UInt16) { bus.write16(phys(a), v) }
    func w32(_ a: UInt64, _ v: UInt32) { bus.write32(phys(a), v) }
    func w64(_ a: UInt64, _ v: UInt64) { bus.write64(phys(a), v) }

    /// Convert a guest-provided size to Int, rejecting values above `limit`.
    func size(_ v: UInt64, limit: Int = 1 << 30) -> Int? {
        return v <= UInt64(limit) ? Int(v) : nil
    }

    func readBytes(_ a: UInt64, _ n: Int) -> [UInt8] {
        if n <= 0 || n > (1 << 30) { return [] }
        if (hart.s.pointee.satp >> 60) == 0 { return bus.readData(a, n) ?? [UInt8](repeating: 0, count: n) }
        return hart.readVirtual(a, n) ?? [UInt8](repeating: 0, count: n)
    }

    func writeBytes(_ a: UInt64, _ b: [UInt8]) {
        if b.isEmpty { return }
        if (hart.s.pointee.satp >> 60) == 0 { bus.writeData(a, b) } else { hart.writeVirtual(a, b) }
    }

    func readGUID(_ a: UInt64) -> EFIGUID { return EFIGUID(bytes: readBytes(a, 16)) }

    func readUCS2(_ a: UInt64, max: Int = 4096) -> String {
        var units = [UInt16]()
        var p = a
        while units.count < max {
            let u = r16(p)
            if u == 0 { break }
            units.append(u)
            p += 2
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// Read a device path (until the end node) from guest memory.
    func readDevicePath(_ a: UInt64) -> [UInt8] {
        var out = [UInt8]()
        var p = a
        var guardN = 0
        while guardN < 64 {
            guardN += 1
            let hdr = readBytes(p, 4)
            let len = Int(hdr[2]) | (Int(hdr[3]) << 8)
            if len < 4 { break }
            out += readBytes(p, len)
            if hdr[0] == 0x7F && hdr[1] == 0xFF { break }
            p += UInt64(len)
        }
        return out
    }

    /// Allocate zeroed firmware memory.
    func alloc(_ size: Int, _ type: EFIMemoryType = .bootServicesData) -> UInt64 {
        guard let a = memmap.allocatePool(type: type, size: UInt64(size)) else { return 0 }
        bus.fill(a, 0, Int((UInt64(size) + 4095) & ~4095))
        return a
    }

    func allocBytes(_ b: [UInt8], _ type: EFIMemoryType = .bootServicesData) -> UInt64 {
        let a = alloc(max(b.count, 1), type)
        bus.writeData(a, b)
        return a
    }

    // MARK: - Gates

    /// Register a gate and return its address.
    func gate(_ handler: @escaping (Hart) -> Void) -> UInt64 {
        let idx = gateHandlers.count
        gateHandlers.append(handler)
        return MemMap.gateBase + UInt64(idx) * 4
    }

    public func gate(_ h: Hart, _ pa: UInt64) {
        currentHart = h
        defer { currentHart = nil }
        let idx = Int((pa - MemMap.gateBase) / 4)
        if idx < gateHandlers.count {
            gateHandlers[idx](h)
        } else {
            h.raiseException(Cause.instAccessFault, h.s.pointee.pc)
        }
    }

    @inline(__always) func arg(_ h: Hart, _ i: Int) -> UInt64 {
        if i < 8 { return h.x[10 + i] }
        return r64(h.x[2] + UInt64(8 * (i - 8)))
    }

    /// Return from a service call.
    @inline(__always) func ret(_ h: Hart, _ status: UInt64) {
        h.x[10] = status
        h.s.pointee.pc = h.x[1]
    }

    /// Re-execute the current gate after idling (blocking services).
    func retryLater(_ h: Hart, ms: Int32 = 20) {
        machine?.requestIdle(ms: ms)
    }

    /// Boot-services-only gate wrapper.
    func bsGate(_ handler: @escaping (Hart) -> Void) -> UInt64 {
        return gate { [unowned self] h in
            if self.exitedBootServices { self.ret(h, EFIStatus.unsupported); return }
            handler(h)
        }
    }

    // MARK: - Boot

    public func boot(machine m: Machine) throws {
        self.machine = m
        resetState()
        buildTables()
        console = EFIConsole(firmware: self)
        console.install()
        if m.vram != nil, let d = m.config.display {
            let g = EFIGraphicsOutput(firmware: self, width: d.width, height: d.height)
            g.install()
            gop = g
        }
        installMiscProtocols()
        scanDisks()
        installDeviceTree()
        bootManager = BootManager(firmware: self)
        // Prepare the CPU: S-mode, paging off, firmware stack.
        firmwareStackTop = alloc(1 << 20, .bootServicesData) + (1 << 20) - 16
        m.prepareSupervisorEntry(pc: bootManagerGate, a0: 0, a1: 0)
        hart.x[2] = firmwareStackTop
        // Enable FP for EFI applications.
        hart.s.pointee.mstatus |= (1 << MStatus.fsShift)
        bootManager.start()
    }

    func resetState() {
        gateHandlers.removeAll()
        fileGates.removeAll()
        handles.removeAll()
        handleOrder.removeAll()
        instances.removeAll()
        images.removeAll()
        events.removeAll()
        contextStack.removeAll()
        configEntries.removeAll()
        disks.removeAll()
        exitedBootServices = false
        virtualMap = nil
        currentTPL = 4
        memmap.reset(ramBase: MemMap.ramBase, ramSize: machine!.ramSize)
        // Gate region: runtime code (uncached, not RAM)
        memmap.addSpecial(EFIMemoryDescriptor(type: .runtimeServicesCode, start: MemMap.gateBase,
                                              pages: MemMap.gateSize / 4096,
                                              attribute: EFIMemAttr.UC | EFIMemAttr.RUNTIME))
        // UART / RTC / test devices used by runtime services: none needed (HLE).
    }

    func newHandle() -> Handle {
        let h = Handle(id: nextHandleID)
        nextHandleID += 0x10
        handles[h.id] = h
        handleOrder.append(h.id)
        return h
    }

    func install(_ handle: Handle, _ guid: EFIGUID, _ iface: UInt64) {
        if handle.protocols[guid] == nil { handle.order.append(guid) }
        handle.protocols[guid] = iface
    }

    func handlesWith(_ guid: EFIGUID) -> [UInt64] {
        return handleOrder.filter { handles[$0]?.protocols[guid] != nil }
    }

    func tableHeader(_ addr: UInt64, signature: UInt64, size: UInt32) {
        bus.write64(addr, signature)
        bus.write32(addr + 8, (2 << 16) | 100)   // UEFI 2.10
        bus.write32(addr + 12, size)
        bus.write32(addr + 16, 0)
        bus.write32(addr + 20, 0)
    }

    func updateCRC(_ addr: UInt64, size: Int) {
        bus.write32(addr + 16, 0)
        let data = bus.readData(addr, size) ?? []
        bus.write32(addr + 16, CRC32.checksum(data))
    }

    private func buildTables() {
        // ---- Runtime services (gates registered first)
        let rtFns: [(Hart) -> Void] = [
            { [unowned self] h in self.rtGetTime(h) },
            { [unowned self] h in self.rtSetTime(h) },
            { [unowned self] h in self.ret(h, EFIStatus.unsupported) },
            { [unowned self] h in self.ret(h, EFIStatus.unsupported) },
            { [unowned self] h in self.rtSetVirtualAddressMap(h) },
            { [unowned self] h in self.rtConvertPointer(h) },
            { [unowned self] h in self.rtGetVariable(h) },
            { [unowned self] h in self.rtGetNextVariableName(h) },
            { [unowned self] h in self.rtSetVariable(h) },
            { [unowned self] h in self.rtGetNextHighMonotonicCount(h) },
            { [unowned self] h in self.rtResetSystem(h) },
            { [unowned self] h in self.ret(h, EFIStatus.unsupported) },
            { [unowned self] h in self.ret(h, EFIStatus.unsupported) },
            { [unowned self] h in self.rtQueryVariableInfo(h) },
        ]
        let rtSize = 24 + 8 * rtFns.count
        runtimeServicesTable = alloc(rtSize, .runtimeServicesData)
        tableHeader(runtimeServicesTable, signature: 0x5652_4553_544E_5552, size: UInt32(rtSize))
        for (i, f) in rtFns.enumerated() {
            bus.write64(runtimeServicesTable + 24 + UInt64(8 * i), gate(f))
        }
        updateCRC(runtimeServicesTable, size: rtSize)
        runtimeGateLimit = gateHandlers.count

        // ---- Special gates
        imageReturnGate = gate { [unowned self] h in self.imageReturned(h, status: h.x[10]) }
        bootManagerGate = gate { [unowned self] h in self.bootManager.step(h) }

        // ---- Boot services
        let bsFns: [(Hart) -> Void] = [
            { [unowned self] h in self.bsRaiseTPL(h) },
            { [unowned self] h in self.bsRestoreTPL(h) },
            { [unowned self] h in self.bsAllocatePages(h) },
            { [unowned self] h in self.bsFreePages(h) },
            { [unowned self] h in self.bsGetMemoryMap(h) },
            { [unowned self] h in self.bsAllocatePool(h) },
            { [unowned self] h in self.bsFreePool(h) },
            { [unowned self] h in self.bsCreateEvent(h, ex: false) },
            { [unowned self] h in self.bsSetTimer(h) },
            { [unowned self] h in self.bsWaitForEvent(h) },
            { [unowned self] h in self.bsSignalEvent(h) },
            { [unowned self] h in self.bsCloseEvent(h) },
            { [unowned self] h in self.bsCheckEvent(h) },
            { [unowned self] h in self.bsInstallProtocolInterface(h) },
            { [unowned self] h in self.bsReinstallProtocolInterface(h) },
            { [unowned self] h in self.bsUninstallProtocolInterface(h) },
            { [unowned self] h in self.bsHandleProtocol(h) },
            { [unowned self] h in self.ret(h, EFIStatus.unsupported) },          // reserved
            { [unowned self] h in self.bsRegisterProtocolNotify(h) },
            { [unowned self] h in self.bsLocateHandle(h) },
            { [unowned self] h in self.bsLocateDevicePath(h) },
            { [unowned self] h in self.bsInstallConfigurationTable(h) },
            { [unowned self] h in self.bsLoadImage(h) },
            { [unowned self] h in self.bsStartImage(h) },
            { [unowned self] h in self.bsExit(h) },
            { [unowned self] h in self.bsUnloadImage(h) },
            { [unowned self] h in self.bsExitBootServices(h) },
            { [unowned self] h in self.bsGetNextMonotonicCount(h) },
            { [unowned self] h in self.bsStall(h) },
            { [unowned self] h in self.ret(h, EFIStatus.success) },             // SetWatchdogTimer
            { [unowned self] h in self.ret(h, EFIStatus.success) },             // ConnectController
            { [unowned self] h in self.ret(h, EFIStatus.success) },             // DisconnectController
            { [unowned self] h in self.bsOpenProtocol(h) },
            { [unowned self] h in self.ret(h, EFIStatus.success) },             // CloseProtocol
            { [unowned self] h in self.bsOpenProtocolInformation(h) },
            { [unowned self] h in self.bsProtocolsPerHandle(h) },
            { [unowned self] h in self.bsLocateHandleBuffer(h) },
            { [unowned self] h in self.bsLocateProtocol(h) },
            { [unowned self] h in self.bsInstallMultipleProtocolInterfaces(h) },
            { [unowned self] h in self.bsUninstallMultipleProtocolInterfaces(h) },
            { [unowned self] h in self.bsCalculateCrc32(h) },
            { [unowned self] h in self.bsCopyMem(h) },
            { [unowned self] h in self.bsSetMem(h) },
            { [unowned self] h in self.bsCreateEvent(h, ex: true) },
        ]
        let bsSize = 24 + 8 * bsFns.count
        bootServicesTable = alloc(bsSize, .bootServicesData)
        tableHeader(bootServicesTable, signature: 0x5652_4553_544F_4F42, size: UInt32(bsSize))
        for (i, f) in bsFns.enumerated() {
            bus.write64(bootServicesTable + 24 + UInt64(8 * i), bsGate(f))
        }
        updateCRC(bootServicesTable, size: bsSize)

        // ---- Configuration table array and system table
        configTableArray = alloc(24 * UEFIFirmware.maxConfigEntries, .runtimeServicesData)
        vendorString = allocBytes(UCS2.encode("SwiftVM UEFI"), .runtimeServicesData)
        systemTable = alloc(120, .runtimeServicesData)
        tableHeader(systemTable, signature: 0x5453_5953_2049_4249, size: 120)
        bus.write64(systemTable + 24, vendorString)
        bus.write32(systemTable + 32, 0x0001_0000)
        bus.write64(systemTable + 88, runtimeServicesTable)
        bus.write64(systemTable + 96, bootServicesTable)
        bus.write64(systemTable + 104, 0)
        bus.write64(systemTable + 112, configTableArray)
        updateSystemTableCRC()

        // RT properties table: everything we implement.
        let rtProp = alloc(8, .runtimeServicesData)
        bus.write16(rtProp, 1)
        bus.write16(rtProp + 2, 8)
        // GetTime, SetTime, GetVariable, GetNextVariableName, SetVariable, SetVirtualAddressMap,
        // ConvertPointer, GetNextHighMonotonicCount, ResetSystem, QueryVariableInfo
        let rtSupported: UInt32 = 0x27F3
        bus.write32(rtProp + 4, rtSupported)
        setConfigTable(.rtProperties, rtProp)
    }

    func updateSystemTableCRC() {
        updateCRC(systemTable, size: 120)
    }

    func setConfigTable(_ guid: EFIGUID, _ ptr: UInt64) {
        if let i = configEntries.firstIndex(where: { $0.0 == guid }) {
            if ptr == 0 { configEntries.remove(at: i) } else { configEntries[i].1 = ptr }
        } else if ptr != 0 && configEntries.count < UEFIFirmware.maxConfigEntries {
            configEntries.append((guid, ptr))
        }
        for (i, e) in configEntries.enumerated() {
            let a = configTableArray + UInt64(24 * i)
            bus.writeData(a, e.0.bytes)
            bus.write64(a + 16, e.1)
        }
        bus.write64(systemTable + 104, UInt64(configEntries.count))
        updateSystemTableCRC()
    }

    func installDeviceTree() {
        guard let m = machine else { return }
        let dt = m.makeDeviceTree(cmdline: "", includeFramebuffer: false)
        var dtb = DeviceTree.build(dt)
        // leave room for the OS loader to grow the tree
        dtb += [UInt8](repeating: 0, count: 0)
        let addr = alloc(dtb.count + 0x10000, .bootServicesData)
        bus.writeData(addr, dtb)
        setConfigTable(.deviceTree, addr)
    }

    private func installMiscProtocols() {
        // EFI_RNG_PROTOCOL
        rngProto = alloc(16)
        bus.write64(rngProto, gate { [unowned self] h in
            // GetInfo(this, *size, *list)
            let sizePtr = h.x[11], list = h.x[12]
            let have = self.r64(sizePtr)
            self.w64(sizePtr, 16)
            if have < 16 || list == 0 { self.ret(h, EFIStatus.bufferTooSmall); return }
            self.writeBytes(list, EFIGUID.rngAlgorithmRaw.bytes)
            self.ret(h, EFIStatus.success)
        })
        bus.write64(rngProto + 8, gate { [unowned self] h in
            // GetRNG(this, algo*, len, buf)
            let buf = h.x[13]
            guard let len = self.size(h.x[12], limit: 1 << 20) else { self.ret(h, EFIStatus.invalidParameter); return }
            var g = SystemRandomNumberGenerator()
            var bytes = [UInt8](repeating: 0, count: len)
            for i in 0..<len { bytes[i] = UInt8.random(in: 0...255, using: &g) }
            self.writeBytes(buf, bytes)
            self.ret(h, EFIStatus.success)
        })
        let rngHandle = newHandle()
        install(rngHandle, .rng, rngProto)

        // RISCV_EFI_BOOT_PROTOCOL
        riscvBootProto = alloc(16)
        bus.write64(riscvBootProto, 1)
        bus.write64(riscvBootProto + 8, gate { [unowned self] h in
            self.w64(h.x[11], 0)
            self.ret(h, EFIStatus.success)
        })
        let rb = newHandle()
        install(rb, .riscvBoot, riscvBootProto)
    }

    // MARK: - Boot services: TPL, memory

    func bsRaiseTPL(_ h: Hart) {
        let old = currentTPL
        currentTPL = h.x[10]
        h.x[10] = old
        h.s.pointee.pc = h.x[1]
    }

    func bsRestoreTPL(_ h: Hart) {
        currentTPL = h.x[10]
        h.s.pointee.pc = h.x[1]
    }

    func bsAllocatePages(_ h: Hart) {
        let allocType = Int(h.x[10])
        guard let type = EFIMemoryType(rawValue: UInt32(truncatingIfNeeded: h.x[11])) else {
            // OEM / OS reserved types are treated as loader data
            allocPagesCommon(h, allocType, .loaderData); return
        }
        allocPagesCommon(h, allocType, type)
    }

    private func allocPagesCommon(_ h: Hart, _ allocType: Int, _ type: EFIMemoryType) {
        let pages = h.x[12]
        let ptr = h.x[13]
        let addr = r64(ptr)
        if allocType > 2 || type == .conventional { ret(h, EFIStatus.invalidParameter); return }
        if let a = memmap.allocatePages(allocType: allocType, type: type, pages: pages, address: addr) {
            w64(ptr, a)
            ret(h, EFIStatus.success)
        } else {
            ret(h, allocType == 2 ? EFIStatus.notFound : EFIStatus.outOfResources)
        }
    }

    func bsFreePages(_ h: Hart) {
        ret(h, memmap.freePages(h.x[10], h.x[11]) ? EFIStatus.success : EFIStatus.notFound)
    }

    func writeMemoryMap(_ mapPtr: UInt64) {
        let descSize = EFIMemoryMap.descriptorSize
        var buf = [UInt8](repeating: 0, count: memmap.regions.count * Int(descSize))
        for (i, r) in memmap.regions.enumerated() {
            let o = i * Int(descSize)
            func put(_ off: Int, _ v: UInt64, _ n: Int) { for k in 0..<n { buf[o + off + k] = UInt8((v >> (8 * UInt64(k))) & 0xFF) } }
            put(0, UInt64(r.type.rawValue), 4)
            put(8, r.start, 8)
            put(16, r.virtualStart, 8)
            put(24, r.pages, 8)
            put(32, r.attribute, 8)
        }
        writeBytes(mapPtr, buf)
    }

    func bsGetMemoryMap(_ h: Hart) {
        let sizePtr = h.x[10], mapPtr = h.x[11], keyPtr = h.x[12], descSizePtr = h.x[13], verPtr = h.x[14]
        let needed = UInt64(memmap.regions.count) * EFIMemoryMap.descriptorSize
        let have = r64(sizePtr)
        if descSizePtr != 0 { w64(descSizePtr, EFIMemoryMap.descriptorSize) }
        if verPtr != 0 { w32(verPtr, 1) }
        if have < needed || mapPtr == 0 {
            w64(sizePtr, needed + 2 * EFIMemoryMap.descriptorSize)
            ret(h, EFIStatus.bufferTooSmall)
            return
        }
        w64(sizePtr, needed)
        writeMemoryMap(mapPtr)
        if keyPtr != 0 { w64(keyPtr, memmap.mapKey) }
        ret(h, EFIStatus.success)
    }

    func bsAllocatePool(_ h: Hart) {
        let type = EFIMemoryType(rawValue: UInt32(truncatingIfNeeded: h.x[10])) ?? .loaderData
        let size = h.x[11], ptr = h.x[12]
        if let a = memmap.allocatePool(type: type, size: size) {
            w64(ptr, a)
            ret(h, EFIStatus.success)
        } else {
            ret(h, EFIStatus.outOfResources)
        }
    }

    func bsFreePool(_ h: Hart) {
        ret(h, memmap.freePool(h.x[10]) ? EFIStatus.success : EFIStatus.invalidParameter)
    }

    // MARK: - Events and timers

    static let evtTimer: UInt32 = 0x8000_0000
    static let evtNotifyWait: UInt32 = 0x100
    static let evtNotifySignal: UInt32 = 0x200

    func createEvent(type: UInt32) -> UInt64 {
        let id = nextEventID
        nextEventID += 0x10
        events[id] = Event(type: type)
        return id
    }

    func bsCreateEvent(_ h: Hart, ex: Bool) {
        let type = UInt32(truncatingIfNeeded: h.x[10])
        let out = ex ? h.x[15] : h.x[14]
        let id = createEvent(type: type)
        w64(out, id)
        ret(h, EFIStatus.success)
    }

    func bsSetTimer(_ h: Hart) {
        guard let e = events[h.x[10]] else { ret(h, EFIStatus.invalidParameter); return }
        let type = h.x[11]
        let t100ns = h.x[12]
        let now = Machine.monotonicNs()
        switch type {
        case 0:
            e.timerActive = false
        case 1:
            e.timerActive = true
            e.periodNs = max(t100ns * 100, 1_000_000)
            e.deadlineNs = now + e.periodNs
        case 2:
            e.timerActive = true
            e.periodNs = 0
            e.deadlineNs = now + t100ns * 100
        default:
            ret(h, EFIStatus.invalidParameter); return
        }
        ret(h, EFIStatus.success)
    }

    /// Update timer/key events; returns true if `e` is signaled.
    func poll(_ e: Event) -> Bool {
        if e.timerActive && Machine.monotonicNs() >= e.deadlineNs {
            e.signaled = true
            if e.periodNs > 0 { e.deadlineNs += e.periodNs } else { e.timerActive = false }
        }
        if e.isKeyEvent && console.keyAvailable { e.signaled = true }
        return e.signaled
    }

    func bsWaitForEvent(_ h: Hart) {
        let arr = h.x[11], idxPtr = h.x[12]
        guard let n = size(h.x[10], limit: 4096), n > 0 else { ret(h, EFIStatus.invalidParameter); return }
        console.pumpInput()
        for i in 0..<n {
            let id = r64(arr + UInt64(8 * i))
            guard let e = events[id] else { w64(idxPtr, UInt64(i)); ret(h, EFIStatus.invalidParameter); return }
            if poll(e) {
                if !e.isKeyEvent { e.signaled = false }
                w64(idxPtr, UInt64(i))
                ret(h, EFIStatus.success)
                return
            }
        }
        retryLater(h)
    }

    func bsSignalEvent(_ h: Hart) {
        if let e = events[h.x[10]] { e.signaled = true; ret(h, EFIStatus.success) } else { ret(h, EFIStatus.invalidParameter) }
    }

    func bsCloseEvent(_ h: Hart) {
        events.removeValue(forKey: h.x[10])
        ret(h, EFIStatus.success)
    }

    func bsCheckEvent(_ h: Hart) {
        guard let e = events[h.x[10]] else { ret(h, EFIStatus.invalidParameter); return }
        if (e.type & UEFIFirmware.evtNotifySignal) != 0 { ret(h, EFIStatus.invalidParameter); return }
        console.pumpInput()
        if poll(e) {
            if !e.isKeyEvent { e.signaled = false }
            ret(h, EFIStatus.success)
        } else {
            ret(h, EFIStatus.notReady)
        }
    }

    func bsStall(_ h: Hart) {
        let us = h.x[10]
        if us <= 50_000 {
            if us >= 1000 { usleep(useconds_t(us)) }
            ret(h, EFIStatus.success)
        } else {
            usleep(50_000)
            h.x[10] = us - 50_000   // re-execute the gate with the remaining time
            machine?.flushConsoleNow()
        }
    }

    func bsGetNextMonotonicCount(_ h: Hart) {
        monotonicCount += 1
        w64(h.x[10], monotonicCount)
        ret(h, EFIStatus.success)
    }

    // MARK: - Protocol handler services

    func bsInstallProtocolInterface(_ h: Hart) {
        let handlePtr = h.x[10], guid = readGUID(h.x[11]), iface = h.x[13]
        var handle: Handle
        let existing = r64(handlePtr)
        if existing == 0 {
            handle = newHandle()
            w64(handlePtr, handle.id)
        } else if let hd = handles[existing] {
            handle = hd
        } else { ret(h, EFIStatus.invalidParameter); return }
        install(handle, guid, iface)
        ret(h, EFIStatus.success)
    }

    func bsReinstallProtocolInterface(_ h: Hart) {
        guard let handle = handles[h.x[10]] else { ret(h, EFIStatus.notFound); return }
        let guid = readGUID(h.x[11])
        guard handle.protocols[guid] != nil else { ret(h, EFIStatus.notFound); return }
        handle.protocols[guid] = h.x[13]
        ret(h, EFIStatus.success)
    }

    func bsUninstallProtocolInterface(_ h: Hart) {
        guard let handle = handles[h.x[10]] else { ret(h, EFIStatus.notFound); return }
        let guid = readGUID(h.x[11])
        guard handle.protocols[guid] != nil else { ret(h, EFIStatus.notFound); return }
        handle.protocols.removeValue(forKey: guid)
        handle.order.removeAll { $0 == guid }
        if handle.protocols.isEmpty { removeHandle(handle.id) }
        ret(h, EFIStatus.success)
    }

    func removeHandle(_ id: UInt64) {
        handles.removeValue(forKey: id)
        handleOrder.removeAll { $0 == id }
    }

    func bsHandleProtocol(_ h: Hart) {
        guard let handle = handles[h.x[10]] else { ret(h, EFIStatus.invalidParameter); return }
        let guid = readGUID(h.x[11])
        guard let iface = handle.protocols[guid] else { ret(h, EFIStatus.unsupported); return }
        if h.x[12] != 0 { w64(h.x[12], iface) }
        ret(h, EFIStatus.success)
    }

    func bsOpenProtocol(_ h: Hart) {
        let attributes = h.x[15]
        guard let handle = handles[h.x[10]] else { ret(h, EFIStatus.invalidParameter); return }
        let guid = readGUID(h.x[11])
        guard let iface = handle.protocols[guid] else {
            if h.x[12] != 0 && attributes != 4 { w64(h.x[12], 0) }
            ret(h, EFIStatus.unsupported); return
        }
        if h.x[12] != 0 && attributes != 4 { w64(h.x[12], iface) }
        ret(h, EFIStatus.success)
    }

    func bsOpenProtocolInformation(_ h: Hart) {
        // No open-protocol tracking: report zero entries.
        let bufPtr = h.x[12], countPtr = h.x[13]
        let a = alloc(24)
        w64(bufPtr, a)
        w64(countPtr, 0)
        ret(h, EFIStatus.success)
    }

    func bsRegisterProtocolNotify(_ h: Hart) {
        w64(h.x[12], 0x7E20_0000_0000)
        ret(h, EFIStatus.success)
    }

    func locate(_ searchType: UInt64, _ guidPtr: UInt64) -> [UInt64]? {
        switch searchType {
        case 0: return handleOrder
        case 2:
            if guidPtr == 0 { return nil }
            return handlesWith(readGUID(guidPtr))
        default:
            return []
        }
    }

    func bsLocateHandle(_ h: Hart) {
        guard let list = locate(h.x[10], h.x[11]) else { ret(h, EFIStatus.invalidParameter); return }
        let sizePtr = h.x[13], buf = h.x[14]
        if list.isEmpty { w64(sizePtr, 0); ret(h, EFIStatus.notFound); return }
        let needed = UInt64(list.count * 8)
        let have = r64(sizePtr)
        w64(sizePtr, needed)
        if have < needed || buf == 0 { ret(h, EFIStatus.bufferTooSmall); return }
        for (i, id) in list.enumerated() { w64(buf + UInt64(8 * i), id) }
        ret(h, EFIStatus.success)
    }

    func bsLocateHandleBuffer(_ h: Hart) {
        guard let list = locate(h.x[10], h.x[11]) else { ret(h, EFIStatus.invalidParameter); return }
        let countPtr = h.x[13], bufPtr = h.x[14]
        if list.isEmpty { w64(countPtr, 0); ret(h, EFIStatus.notFound); return }
        guard let a = memmap.allocatePool(type: .bootServicesData, size: UInt64(list.count * 8)) else {
            ret(h, EFIStatus.outOfResources); return
        }
        for (i, id) in list.enumerated() { w64(a + UInt64(8 * i), id) }
        w64(countPtr, UInt64(list.count))
        w64(bufPtr, a)
        ret(h, EFIStatus.success)
    }

    func bsLocateProtocol(_ h: Hart) {
        let guid = readGUID(h.x[10])
        for id in handleOrder {
            if let iface = handles[id]?.protocols[guid] {
                w64(h.x[12], iface)
                ret(h, EFIStatus.success)
                return
            }
        }
        w64(h.x[12], 0)
        ret(h, EFIStatus.notFound)
    }

    func devicePathOf(_ id: UInt64) -> [UInt8]? {
        guard let p = handles[id]?.protocols[.devicePath], p != 0 else { return nil }
        return readDevicePath(p)
    }

    func bsLocateDevicePath(_ h: Hart) {
        let guid = readGUID(h.x[10])
        let dpPtrPtr = h.x[11], devPtr = h.x[12]
        let dpAddr = r64(dpPtrPtr)
        let target = readDevicePath(dpAddr)
        let targetNodes = DevicePath.nodes(target)
        var best: (UInt64, Int)? = nil
        for id in handlesWith(guid) {
            guard let dp = devicePathOf(id) else { continue }
            let nodes = DevicePath.nodes(dp)
            if nodes.count <= targetNodes.count && Array(targetNodes.prefix(nodes.count)) == nodes {
                if best == nil || nodes.count > best!.1 { best = (id, nodes.count) }
            }
        }
        guard let b = best else { ret(h, EFIStatus.notFound); return }
        var consumed = 0
        for n in targetNodes.prefix(b.1) { consumed += n.count }
        w64(dpPtrPtr, dpAddr + UInt64(consumed))
        w64(devPtr, b.0)
        ret(h, EFIStatus.success)
    }

    func bsInstallConfigurationTable(_ h: Hart) {
        setConfigTable(readGUID(h.x[10]), h.x[11])
        ret(h, EFIStatus.success)
    }

    func bsProtocolsPerHandle(_ h: Hart) {
        guard let handle = handles[h.x[10]] else { ret(h, EFIStatus.invalidParameter); return }
        let n = handle.order.count
        let guids = alloc(max(16 * n, 16))
        let arr = alloc(max(8 * n, 8))
        for (i, g) in handle.order.enumerated() {
            bus.writeData(guids + UInt64(16 * i), g.bytes)
            bus.write64(arr + UInt64(8 * i), guids + UInt64(16 * i))
        }
        w64(h.x[11], arr)
        w64(h.x[12], UInt64(n))
        ret(h, EFIStatus.success)
    }

    func bsInstallMultipleProtocolInterfaces(_ h: Hart) {
        let handlePtr = arg(h, 0)
        var handle: Handle
        let existing = r64(handlePtr)
        if existing == 0 {
            handle = newHandle()
            w64(handlePtr, handle.id)
        } else if let hd = handles[existing] {
            handle = hd
        } else { ret(h, EFIStatus.invalidParameter); return }
        var i = 1
        while i < 64 {
            let g = arg(h, i)
            if g == 0 { break }
            let iface = arg(h, i + 1)
            install(handle, readGUID(g), iface)
            i += 2
        }
        ret(h, EFIStatus.success)
    }

    func bsUninstallMultipleProtocolInterfaces(_ h: Hart) {
        guard let handle = handles[arg(h, 0)] else { ret(h, EFIStatus.invalidParameter); return }
        var i = 1
        while i < 64 {
            let g = arg(h, i)
            if g == 0 { break }
            let guid = readGUID(g)
            handle.protocols.removeValue(forKey: guid)
            handle.order.removeAll { $0 == guid }
            i += 2
        }
        if handle.protocols.isEmpty { removeHandle(handle.id) }
        ret(h, EFIStatus.success)
    }

    // MARK: - Misc services

    func bsCalculateCrc32(_ h: Hart) {
        guard let n = size(h.x[11]) else { ret(h, EFIStatus.invalidParameter); return }
        let data = readBytes(h.x[10], n)
        w32(h.x[12], CRC32.checksum(data))
        ret(h, EFIStatus.success)
    }

    func bsCopyMem(_ h: Hart) {
        let dst = h.x[10], src = h.x[11]
        guard let len = size(h.x[12]) else { h.s.pointee.pc = h.x[1]; return }
        if len > 0 {
            if let s = bus.hostPointer(phys(src), length: UInt64(len)), let d = bus.hostPointer(phys(dst), length: UInt64(len)) {
                bus.noteWrite(phys(dst), len)
                memmove(d, s, len)
            } else {
                writeBytes(dst, readBytes(src, len))
            }
        }
        h.s.pointee.pc = h.x[1]
    }

    func bsSetMem(_ h: Hart) {
        let buf = h.x[10], v = UInt8(truncatingIfNeeded: h.x[12])
        guard let len = size(h.x[11]) else { h.s.pointee.pc = h.x[1]; return }
        if len > 0 {
            if let d = bus.hostPointer(phys(buf), length: UInt64(len)) {
                bus.noteWrite(phys(buf), len)
                memset(d, Int32(v), len)
            }
            else { writeBytes(buf, [UInt8](repeating: v, count: len)) }
        }
        h.s.pointee.pc = h.x[1]
    }

    func bsExitBootServices(_ h: Hart) {
        if h.x[11] != memmap.mapKey {
            ret(h, EFIStatus.invalidParameter)
            return
        }
        exitedBootServices = true
        log("ExitBootServices")
        machine?.flushConsoleNow()
        ret(h, EFIStatus.success)
    }

    // MARK: - Runtime services

    func rtGetTime(_ h: Hart) {
        let tPtr = h.x[10], capPtr = h.x[11]
        if tPtr == 0 { ret(h, EFIStatus.invalidParameter); return }
        let ns = machine?.rtc.nowNs() ?? 0
        let secs = time_t(ns / 1_000_000_000)
        var tmv = tm()
        var s = secs
        gmtime_r(&s, &tmv)
        var b = [UInt8](repeating: 0, count: 16)
        let year = UInt16(tmv.tm_year + 1900)
        b[0] = UInt8(year & 0xFF); b[1] = UInt8(year >> 8)
        b[2] = UInt8(tmv.tm_mon + 1)
        b[3] = UInt8(tmv.tm_mday)
        b[4] = UInt8(tmv.tm_hour)
        b[5] = UInt8(tmv.tm_min)
        b[6] = UInt8(tmv.tm_sec)
        let nano = UInt32(ns % 1_000_000_000)
        b[8] = UInt8(nano & 0xFF); b[9] = UInt8((nano >> 8) & 0xFF); b[10] = UInt8((nano >> 16) & 0xFF); b[11] = UInt8(nano >> 24)
        b[12] = 0xFF; b[13] = 0x07  // EFI_UNSPECIFIED_TIMEZONE (0x07FF)
        writeBytes(tPtr, b)
        if capPtr != 0 {
            w32(capPtr, 1)
            w32(capPtr + 4, 50_000_000)
            w8(capPtr + 8, 0)
        }
        ret(h, EFIStatus.success)
    }

    func rtSetTime(_ h: Hart) {
        let b = readBytes(h.x[10], 16)
        var tmv = tm()
        tmv.tm_year = Int32(Int(b[0]) | (Int(b[1]) << 8)) - 1900
        tmv.tm_mon = Int32(b[2]) - 1
        tmv.tm_mday = Int32(b[3])
        tmv.tm_hour = Int32(b[4])
        tmv.tm_min = Int32(b[5])
        tmv.tm_sec = Int32(b[6])
        let secs = timegm(&tmv)
        machine?.rtc.setTime(ns: UInt64(secs) * 1_000_000_000)
        ret(h, EFIStatus.success)
    }

    func virtualize(_ pa: UInt64) -> UInt64? {
        guard let map = virtualMap else { return pa }
        for m in map where pa >= m.phys && pa < m.phys + m.size {
            return m.virt + (pa - m.phys)
        }
        return nil
    }

    func rtSetVirtualAddressMap(_ h: Hart) {
        if virtualMap != nil || !exitedBootServices { ret(h, EFIStatus.unsupported); return }
        let mapPtr = h.x[13]
        guard let mapSize = size(h.x[10], limit: 1 << 20), let descSize = size(h.x[11], limit: 4096), descSize >= 40 else {
            ret(h, EFIStatus.invalidParameter); return
        }
        var map: [(UInt64, UInt64, UInt64)] = []
        let raw = readBytes(mapPtr, mapSize)
        var o = 0
        while o + 40 <= raw.count {
            func get(_ off: Int) -> UInt64 {
                var v: UInt64 = 0
                for k in 0..<8 { v |= UInt64(raw[o + off + k]) << (8 * UInt64(k)) }
                return v
            }
            let attr = get(32)
            if attr & EFIMemAttr.RUNTIME != 0 {
                map.append((get(8), get(16), get(24) * 4096))
            }
            o += descSize
        }
        virtualMap = map.map { (phys: $0.0, virt: $0.1, size: $0.2) }
        // Convert runtime pointers (tables live in RAM, written physically).
        for i in 0..<14 {
            let a = runtimeServicesTable + 24 + UInt64(8 * i)
            let p = bus.read64(a)
            if let v = virtualize(p) { bus.write64(a, v) }
        }
        updateCRC(runtimeServicesTable, size: 24 + 8 * 14)
        if let v = virtualize(runtimeServicesTable) { bus.write64(systemTable + 88, v) }
        if let v = virtualize(vendorString) { bus.write64(systemTable + 24, v) }
        // Configuration table entries stay physical (OSes map them themselves).
        if let v = virtualize(configTableArray) { bus.write64(systemTable + 112, v) }
        bus.write64(systemTable + 96, 0)
        for off in stride(from: 40, through: 80, by: 8) { bus.write64(systemTable + UInt64(off), 0) }
        updateSystemTableCRC()
        log("SetVirtualAddressMap: \(map.count) runtime regions")
        ret(h, EFIStatus.success)
    }

    func rtConvertPointer(_ h: Hart) {
        let ptr = h.x[11]
        let p = r64(ptr)
        if let v = virtualize(p) { w64(ptr, v); ret(h, EFIStatus.success) } else { ret(h, EFIStatus.notFound) }
    }

    func rtGetVariable(_ h: Hart) {
        let name = readUCS2(h.x[10]), guid = readGUID(h.x[11])
        let attrPtr = h.x[12], sizePtr = h.x[13], data = h.x[14]
        guard let v = variables.get(name, guid) else { ret(h, EFIStatus.notFound); return }
        if exitedBootServices && (v.attributes & 4) == 0 { ret(h, EFIStatus.notFound); return }
        let have = r64(sizePtr)
        w64(sizePtr, UInt64(v.data.count))
        if attrPtr != 0 { w32(attrPtr, v.attributes) }
        if have < UInt64(v.data.count) || (data == 0 && !v.data.isEmpty) { ret(h, EFIStatus.bufferTooSmall); return }
        writeBytes(data, v.data)
        ret(h, EFIStatus.success)
    }

    func rtGetNextVariableName(_ h: Hart) {
        let sizePtr = h.x[10], namePtr = h.x[11], guidPtr = h.x[12]
        let curName = readUCS2(namePtr)
        let curGUID = readGUID(guidPtr)
        guard let next = variables.next(after: curName.isEmpty ? nil : (curName, curGUID), runtimeOnly: exitedBootServices) else {
            ret(h, EFIStatus.notFound); return
        }
        let enc = UCS2.encode(next.0)
        let have = r64(sizePtr)
        w64(sizePtr, UInt64(enc.count))
        if have < UInt64(enc.count) { ret(h, EFIStatus.bufferTooSmall); return }
        writeBytes(namePtr, enc)
        writeBytes(guidPtr, next.1.bytes)
        ret(h, EFIStatus.success)
    }

    func rtSetVariable(_ h: Hart) {
        let name = readUCS2(h.x[10]), guid = readGUID(h.x[11])
        let attrs = UInt32(truncatingIfNeeded: h.x[12]), data = h.x[14]
        guard let size = size(h.x[13], limit: 1 << 20) else { ret(h, EFIStatus.outOfResources); return }
        if name.isEmpty { ret(h, EFIStatus.invalidParameter); return }
        if (attrs & 0x30) != 0 { ret(h, EFIStatus.securityViolation); return }  // authenticated writes
        if exitedBootServices && size > 0 && (attrs & 4) == 0 { ret(h, EFIStatus.invalidParameter); return }
        let bytes = size > 0 ? readBytes(data, size) : []
        let st = variables.set(name, guid, attrs, bytes)
        ret(h, st)
    }

    func rtQueryVariableInfo(_ h: Hart) {
        w64(h.x[11], 1 << 20)
        w64(h.x[12], 1 << 19)
        w64(h.x[13], 64 << 10)
        ret(h, EFIStatus.success)
    }

    func rtGetNextHighMonotonicCount(_ h: Hart) {
        w32(h.x[10], 1)
        ret(h, EFIStatus.success)
    }

    func rtResetSystem(_ h: Hart) {
        let type = h.x[10]
        machine?.flushConsoleNow()
        if type == 2 { machine?.requestPowerOff() } else { machine?.requestReboot() }
        // Spin on the gate until the machine acts.
        machine?.requestIdle(ms: 10)
    }
}
