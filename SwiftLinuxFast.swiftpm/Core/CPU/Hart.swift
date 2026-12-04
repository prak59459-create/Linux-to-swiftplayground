// Hart.swift
// RV64GC hart: storage, address translation (Sv39/Sv48) and memory access.

import Foundation

public final class Hart {
    /// Integer registers x0..x31.
    public let x: UnsafeMutablePointer<UInt64>
    /// FP registers f0..f31 (raw bits, singles are NaN-boxed).
    public let f: UnsafeMutablePointer<UInt64>
    /// Vector registers v0..v31 (VLEN = 128 bits, 16 bytes each, contiguous
    /// so that a register group is a single array of elements).
    public let v: UnsafeMutableRawPointer
    /// CSRs and bookkeeping.
    public let s: UnsafeMutablePointer<HartState>
    public let bus: Bus

    // Software TLB storage. Each set of `tlbSize` entries is made of groups
    // of two (two ways), chosen by the low bits of the virtual page number:
    // fast paths look at the first entry of the group, misses at the second
    // (see tlbPromote / tlbDemote). Two pages in use whose numbers share the
    // low bits (a program and a library, say) do not keep evicting each other.
    static let tlbBits = 10
    static let tlbSize = 1 << tlbBits
    /// Index of the first entry of the group of virtual page `vpn`.
    @inline(__always) static func tlbIndex(_ vpn: UInt64) -> Int {
        return Int(truncatingIfNeeded: (vpn &<< 1) & UInt64(tlbSize - 2))
    }
    static let dataSets = 7      // U, U+MXR, S, S+SUM, S+MXR, S+SUM+MXR, physical
    static let fetchSets = 3     // U, S, physical
    let tlb: UnsafeMutablePointer<TLBEntry>
    let tlbCount: Int
    /// Decoded-instruction cache (see Decoded.swift).
    let decoded: UnsafeMutablePointer<DecodedPage>
    /// This hart's bit in `Bus.codeFlags`.
    let codeBit: UInt8

    /// Physical memory protection registers (stored, not enforced).
    var pmpcfg = [UInt64](repeating: 0, count: 16)
    var pmpaddr = [UInt64](repeating: 0, count: 64)

    /// When true, ECALLs from S-mode are serviced by `ecallHook` (high level SBI).
    public var hleSBI: Bool = true
    /// Index of this hart (equal to mhartid).
    public let index: Int
    /// Several harts run on different host threads: use atomic memory operations.
    public var smp = false
    /// Sleep / wake-up for this hart's thread.
    public let waiter = EventWaiter()
    /// Instructions run by this hart (updated by its own thread).
    public var executed: UInt64 = 0
    /// Installs a WebAssembly module with translated blocks (bytes, length,
    /// number of functions "f0"...) and returns the function table index of
    /// the first, or 0 on failure. Set by the WebAssembly host to enable the JIT.
    public var jitInstall: ((UnsafeRawPointer, Int, Int) -> UInt32)? {
        didSet {
            storeCheckMask = codeBit | (jitInstall != nil ? Hart.jitBit : 0)
            if jitInstall != nil && jalrHints == nil {
                let h = UnsafeMutablePointer<UInt64>.allocate(capacity: Hart.hintCount * 2)
                h.initialize(repeating: UInt64.max, count: Hart.hintCount * 2)
                jalrHints = h
            }
        }
    }
    /// Last target of indirect jumps by address (pairs: pc, target).
    var jalrHints: UnsafeMutablePointer<UInt64>?
    /// Entry points run this many times before they are translated.
    public var jitThreshold: UInt32 = Hart.defaultJITThreshold
    /// Instruction classes that translated code runs through jitStep (mask):
    /// CSR accesses, atomics, other integer instructions, cbo (floating point
    /// is faster through the interpreter).
    public var jitHelper = 1 | 2 | 8 | 16
    /// Translate side paths for branches out of blocks (experimental).
    public var jitSidePaths = true
    /// Blocks follow jumps into other pages and indirect jumps.
    public var jitFollow = true
    /// Translate floating-point instructions (loads, stores and moves inline,
    /// arithmetic through jitFP).
    public var jitFloat = true
    /// Translate loops inside blocks and calls again (see BlockTranslator.Source).
    public var jitInnerLoops = 3
    /// See jitDebugSelect.
    public var jitDebug: [Int] = []
    /// Blocks checked against the interpreter (profiling builds, see jitDebug).
    var jitVerifyBlocks = Set<UInt64>()
    var jitVerifyCount = 0
    /// Bits of `Bus.codeFlags` that make this hart's stores take the slow path.
    var storeCheckMask: UInt8
    /// `Bus.codeFlags` bit for pages with translated code (JIT builds; they
    /// always have a single hart).
    static let jitBit: UInt8 = Bus.jitBit
    /// Per RAM page: JIT table (see `jitTable`), and code generation / epoch.
    var jitTables: UnsafeMutablePointer<UnsafeMutablePointer<UInt32>?>?
    var jitGens: UnsafeMutablePointer<UInt32>?
    /// Limits of this hart's translation cache: bytes of live WebAssembly
    /// modules and JIT tables (8 KB each). Beyond them the modules and tables
    /// used least recently are dropped (see `jitEvict`), so the memory of
    /// translated code (and of the browser's compiled code) stays bounded
    /// however much code the guest runs, while hot code stays translated.
    public var jitCodeBudget = 24 << 20
    public var jitTableBudget = 3072
    var jitCodeBytes = 0
    var jitTableCount = 0
    /// Live modules of translated blocks, by id (`base` 0: a free entry), and
    /// the module of each function table index.
    var jitModules: [JITModule] = []
    var jitFreeModules: [Int] = []
    var jitSlotModule: [Int32] = []
    var jitModuleSeq: UInt32 = 0
    /// Age of translations: modules and pages carry the clock of their last
    /// use; it advances as code is translated (see `jitAdvanceClock`).
    var jitClock: UInt32 = 1
    var jitClockBytes = 0
    var jitClockTables = 0
    var jitPageStamp: UnsafeMutablePointer<UInt32>?
    /// Modules and tables dropped to stay within the limits (statistics).
    public internal(set) var jitEvictedModules = 0
    public internal(set) var jitEvictedTables = 0
    /// Tells the host that the functions base..<base+count of a module are no
    /// longer used (it can free the module). Set by the WebAssembly host.
    public var jitFree: ((UInt32, UInt32) -> Void)?
    /// KB of freed modules the host still holds (until its garbage collector
    /// frees them); beyond `jitGarbageLimit` nothing is compiled.
    public var jitGarbage: (() -> Int)?
    public var jitGarbageLimit = 16 << 10
    var jitPausedNs: UInt64 = 0
    /// While translations are dropped again and again (the hot code does not
    /// fit), only hotter code is compiled: `jitThreshold` rises, up to 8 times
    /// `jitBaseThreshold`, and comes back down when the cache settles.
    var jitBaseThreshold: UInt32 = 0
    var jitLastEvictNs: UInt64 = 0
    var jitCalmTicks = 0
    /// Starts compiling a module with translated blocks in the background
    /// (bytes, length, number of functions, token); the host later calls
    /// `jitCompiled(token:base:)`. Returns false if it cannot.
    public var jitInstallAsync: ((UnsafeRawPointer, Int, Int, UInt32) -> Bool)?
    /// Translations being compiled in the background, by token.
    var jitInFlight: [UInt32: [PendingBlock]] = [:]
    var jitNextToken: UInt32 = 0
    /// Translations waiting to be compiled together (see `queueBlock`).
    var jitPending: [PendingBlock] = []
    var jitPendingBytes = 0
    var jitPendingAge = 0
    /// Per RAM page: nonzero when this hart may have a write-TLB entry for it
    /// (lets `purgeWriteTLB` skip the scan for pages never written through it).
    var writeMapped: UnsafeMutablePointer<UInt8>?
    /// Translate without raising page / access faults (TLB fills for translated code).
    var suppressFaults = false
    /// Incremented whenever decoded or translated code is dropped (translated
    /// code that ran an instruction through `jitStep` must then stop).
    var jitCodeEpoch: UInt32 = 0
    /// Set by `jitStep` when translated code stopped because state that the
    /// interpreter caches changed (privilege, address translation, code).
    var jitResync = false
    /// JIT statistics: entries into translated code and instructions run there.
    public var jitEntries: UInt64 = 0
    public var jitInstructions: UInt64 = 0
    /// Context passed to translated blocks.
    public let jitCtx: UnsafeMutablePointer<JITContext>
    /// Jump cache for translated blocks (allocated with the first translation).
    var jitCache: UnsafeMutablePointer<JITCacheEntry>?
    /// Generation of the jump cache (see clearJITCache).
    var jitCacheGen: UInt32 = 1
    /// Function index of the dispatcher (0 = not created yet).
    var jitDispatcher: UInt32 = 0
    // Raw pointers to fields of `s` that other threads access atomically.
    let ipiPtr: UnsafeMutableRawPointer
    let asyncPtr: UnsafeMutableRawPointer
    let reqSeqPtr: UnsafeMutableRawPointer
    let doneSeqPtr: UnsafeMutableRawPointer
    let hsmPtr: UnsafeMutableRawPointer
    /// SBI implementation. Returns true when the call was handled.
    public var ecallHook: ((Hart) -> ECallResult)?
    /// Firmware gate (instruction fetch from the gate region).
    public var gateHook: ((Hart, UInt64) -> Void)?
    /// Current value of the machine timer (mtime), 10 MHz.
    public var timeSource: () -> UInt64 = { 0 }
    /// Optional debug hook for unknown instructions.
    public var illegalHook: ((Hart, UInt32) -> Void)?
    /// Called when a trap is taken into M-mode while M-mode is emulated (diagnostics).
    public var machineTrapHook: ((Hart, UInt64, UInt64, UInt64) -> Void)?

    public init(bus: Bus, hartID: UInt64 = 0) {
        self.bus = bus
        // x[32] is a scratch register that absorbs writes to x0.
        x = .allocate(capacity: 34)
        x.initialize(repeating: 0, count: 34)
        f = .allocate(capacity: 32)
        f.initialize(repeating: 0, count: 32)
        v = UnsafeMutableRawPointer.allocate(byteCount: Hart.vregBytes, alignment: 16)
        memset(v, 0, Hart.vregBytes)
        s = .allocate(capacity: 1)
        s.initialize(to: HartState())
        index = Int(hartID)
        jitCtx = .allocate(capacity: 1)
        jitCtx.initialize(to: JITContext(x: x))
        let base = UnsafeMutableRawPointer(s)
        ipiPtr = base + MemoryLayout<HartState>.offset(of: \HartState.ipiPending)!
        asyncPtr = base + MemoryLayout<HartState>.offset(of: \HartState.asyncReq)!
        reqSeqPtr = base + MemoryLayout<HartState>.offset(of: \HartState.reqSeq)!
        doneSeqPtr = base + MemoryLayout<HartState>.offset(of: \HartState.doneSeq)!
        hsmPtr = base + MemoryLayout<HartState>.offset(of: \HartState.hsmState)!
        tlbCount = (Hart.dataSets * 2 + Hart.fetchSets) * Hart.tlbSize
        tlb = .allocate(capacity: tlbCount)
        tlb.initialize(repeating: TLBEntry(tag: UInt64.max, host: nil), count: tlbCount)
        decoded = .allocate(capacity: Hart.decodedPageCount)
        decoded.initialize(repeating: DecodedPage(), count: Hart.decodedPageCount)
        codeBit = UInt8(truncatingIfNeeded: 1 << Int(hartID & 7))
        storeCheckMask = codeBit
        s.pointee.mhartid = hartID
        reset(pc: 0x1000)
    }

    deinit {
        x.deallocate()
        f.deallocate()
        v.deallocate()
        s.deallocate()
        tlb.deallocate()
        var i = 0
        while i < Hart.decodedPageCount {
            if let sl = decoded[i].slots { sl.deallocate() }
            i += 1
        }
        decoded.deallocate()
    }

    /// Reset architectural state.
    public func reset(pc: UInt64) {
        let hartid = s.pointee.mhartid
        // Cross-hart fields survive a reset of the architectural state.
        let ipi = s.pointee.ipiPending, req = s.pointee.asyncReq
        let reqSeq = s.pointee.reqSeq, doneSeq = s.pointee.doneSeq
        let hsm = s.pointee.hsmState, start = s.pointee.startAddr, opaque = s.pointee.startOpaque
        s.pointee = HartState()
        s.pointee.mhartid = hartid
        s.pointee.ipiPending = ipi
        s.pointee.asyncReq = req
        s.pointee.reqSeq = reqSeq
        s.pointee.doneSeq = doneSeq
        s.pointee.hsmState = hsm
        s.pointee.startAddr = start
        s.pointee.startOpaque = opaque
        for i in 0..<32 { x[i] = 0; f[i] = 0 }
        memset(v, 0, Hart.vregBytes)
        s.pointee.pc = pc
        s.pointee.priv = Priv.M
        // RV64 with A C D F I M S U V
        let ext: UInt64 = 0x34_112D   // bits A(0) C(2) D(3) F(5) I(8) M(12) S(18) U(20) V(21)
        let mxl64: UInt64 = 0x8000_0000_0000_0000   // MXL = 2 (64-bit)
        s.pointee.misa = mxl64 | ext
        let xl64: UInt64 = 0xA_0000_0000   // UXL = SXL = 2 (64-bit)
        s.pointee.mstatus = xl64
        s.pointee.stimecmp = UInt64.max
        s.pointee.sbiTimecmp = UInt64.max
        pmpcfg = [UInt64](repeating: 0, count: 16)
        pmpaddr = [UInt64](repeating: 0, count: 64)
        flushTLB()
        flushDecodedCode()
    }

    // MARK: - TLB management

    @inline(__always) func dataSet(_ i: Int, write: Bool) -> UnsafeMutablePointer<TLBEntry> {
        return tlb + ((i * 2 + (write ? 1 : 0)) << Hart.tlbBits)
    }

    @inline(__always) func fetchSet(_ i: Int) -> UnsafeMutablePointer<TLBEntry> {
        return tlb + ((Hart.dataSets * 2 + i) << Hart.tlbBits)
    }

    /// Invalidate all cached translations.
    public func flushTLB() {
        #if JITPROFILE
        Hart.profile[507] &+= 1
        #endif
        let p = UnsafeMutableRawPointer(tlb)
        // Setting every byte to 0xFF makes every tag UInt64.max (invalid).
        memset(p, 0xFF, tlbCount * MemoryLayout<TLBEntry>.stride)
        s.pointee.fetchBase = UInt64.max
        s.pointee.fetchHost = nil
        s.pointee.decBase = UInt64.max
        clearJITCache()
        updateContext()
    }

    /// Invalidate translations of a single virtual page in all sets.
    public func flushTLBPage(_ va: UInt64) {
        let vpn = va &>> 12
        let idx = Hart.tlbIndex(vpn)
        let sets = Hart.dataSets * 2 + Hart.fetchSets
        for set in 0..<sets {
            let e = tlb + ((set << Hart.tlbBits) + idx)
            if e.pointee.tag == vpn { e.pointee.tag = UInt64.max; e.pointee.host = nil }
            if e[1].tag == vpn { e[1].tag = UInt64.max; e[1].host = nil }
        }
        s.pointee.fetchBase = UInt64.max
        s.pointee.fetchHost = nil
        s.pointee.decBase = UInt64.max
        clearJITCache(page: vpn)
    }

    /// Forget the jump cache entries of code in one virtual page (its mapping
    /// changed). They all sit in one window of 2048 sets of the cache.
    func clearJITCache(page vpn: UInt64) {
        guard let c = jitCache else { return }
        let start = JITCache.set(vpn << 12)
        for i in start..<(start + min(4096, JITCache.count)) where (c[i].pc >> 12) == vpn {
            c[i].pc = UInt64.max
        }
    }

    /// Forget all jump cache entries (translations or mappings changed).
    @inline(__always) func clearJITCache() {
        // Entries carry the generation in their privilege field: a new
        // generation invalidates them all without touching the cache.
        jitCacheGen &+= 1
        #if JITPROFILE
        Hart.profile[506] &+= 1
        #endif
        if jitCacheGen >= 1 << 29, let c = jitCache {
            memset(UnsafeMutableRawPointer(c), 0xFF, JITCache.count * MemoryLayout<JITCacheEntry>.stride)
            jitCacheGen = 1
        }
    }

    /// Recompute which TLB sets are active (after priv/satp/mstatus changes).
    public func updateContext() {
        let st = s.pointee
        let bare = (st.satp &>> 60) == 0
        // fetch context
        if st.priv == Priv.M || bare {
            s.pointee.xTLB = fetchSet(2)
        } else if st.priv == Priv.S {
            s.pointee.xTLB = fetchSet(1)
        } else {
            s.pointee.xTLB = fetchSet(0)
        }
        // data context
        var eff = st.priv
        if eff == Priv.M && (st.mstatus & MStatus.MPRV) != 0 {
            eff = (st.mstatus & MStatus.MPP) >> MStatus.mppShift
        }
        let mxr = (st.mstatus & MStatus.MXR) != 0
        let sum = (st.mstatus & MStatus.SUM) != 0
        var set: Int
        if eff == Priv.M || bare {
            set = 6
        } else if eff == Priv.U {
            set = mxr ? 1 : 0
        } else {
            set = 2 + (sum ? 1 : 0) + (mxr ? 2 : 0)
        }
        s.pointee.rTLB = dataSet(set, write: false)
        s.pointee.wTLB = dataSet(set, write: true)
        s.pointee.fetchBase = UInt64.max
        s.pointee.fetchHost = nil
        s.pointee.decBase = UInt64.max
    }

    // MARK: - Address translation

    /// Access types
    static let accFetch = 0
    static let accLoad = 1
    static let accStore = 2

    /// Translate a virtual address. On failure the exception is raised and nil returned.
    public func translate(_ va: UInt64, _ acc: Int) -> UInt64? {
        let st = s.pointee
        var eff = st.priv
        if acc != Hart.accFetch && eff == Priv.M && (st.mstatus & MStatus.MPRV) != 0 {
            eff = (st.mstatus & MStatus.MPP) >> MStatus.mppShift
        }
        let mode = st.satp &>> 60
        if eff == Priv.M || mode == 0 {
            return va
        }
        let levels: Int
        if mode == 8 {
            levels = 3
            let top = Int64(bitPattern: va) &>> 38
            if top != 0 && top != -1 { pageFault(va, acc); return nil }
        } else if mode == 9 {
            levels = 4
            let top = Int64(bitPattern: va) &>> 47
            if top != 0 && top != -1 { pageFault(va, acc); return nil }
        } else {
            pageFault(va, acc); return nil
        }
        var a = (st.satp & 0x0000_0FFF_FFFF_FFFF) &<< 12
        var i = levels - 1
        while i >= 0 {
            let vpnI = (va >> (12 + 9 * UInt64(i))) & 0x1FF
            let pteAddr = a &+ vpnI &* 8
            guard let hp = bus.hostPointer(pteAddr) else {
                accessFault(va, acc); return nil
            }
            var pte = hp.load(as: UInt64.self)
            if (pte & 1) == 0 || ((pte & 2) == 0 && (pte & 4) != 0) {
                pageFault(va, acc); return nil
            }
            // Reserved bits 60:54 must be zero (ignore PBMT/N for leniency)
            let r = (pte & 2) != 0
            let w = (pte & 4) != 0
            let xbit = (pte & 8) != 0
            if r || xbit {
                // leaf
                let u = (pte & 16) != 0
                if acc == Hart.accFetch {
                    if !xbit { pageFault(va, acc); return nil }
                    if eff == Priv.U { if !u { pageFault(va, acc); return nil } }
                    else if u { pageFault(va, acc); return nil }
                } else {
                    if eff == Priv.U {
                        if !u { pageFault(va, acc); return nil }
                    } else if u && (st.mstatus & MStatus.SUM) == 0 {
                        pageFault(va, acc); return nil
                    }
                    if acc == Hart.accLoad {
                        if !r && !((st.mstatus & MStatus.MXR) != 0 && xbit) { pageFault(va, acc); return nil }
                    } else {
                        if !w { pageFault(va, acc); return nil }
                    }
                }
                let ppn = (pte &>> 10) & 0x0000_0FFF_FFFF_FFFF
                // superpage alignment
                if i > 0 {
                    let mask: UInt64 = (UInt64(1) << (9 * UInt64(i))) - 1
                    if (ppn & mask) != 0 { pageFault(va, acc); return nil }
                }
                // Accessed / dirty bits (hardware update)
                var newPte = pte | 0x40
                if acc == Hart.accStore { newPte |= 0x80 }
                if newPte != pte {
                    pte = newPte
                    hp.storeBytes(of: pte, as: UInt64.self)
                }
                let pageMask: UInt64 = (UInt64(1) << (12 + 9 * UInt64(i))) - 1
                return ((ppn &<< 12) & ~pageMask) | (va & pageMask)
            }
            a = ((pte &>> 10) & 0x0000_0FFF_FFFF_FFFF) &<< 12
            i -= 1
        }
        pageFault(va, acc)
        return nil
    }

    @inline(never) func pageFault(_ va: UInt64, _ acc: Int) {
        if suppressFaults { return }
        let cause: UInt64 = acc == Hart.accFetch ? Cause.instPageFault : (acc == Hart.accLoad ? Cause.loadPageFault : Cause.storePageFault)
        raiseException(cause, va)
    }

    @inline(never) func accessFault(_ va: UInt64, _ acc: Int) {
        if suppressFaults { return }
        let cause: UInt64 = acc == Hart.accFetch ? Cause.instAccessFault : (acc == Hart.accLoad ? Cause.loadAccessFault : Cause.storeAccessFault)
        raiseException(cause, va)
    }

    // MARK: - Data access (fast path + slow path)

    @inline(__always) func rEntry(_ va: UInt64) -> UnsafeMutablePointer<TLBEntry> {
        return s.pointee.rTLB! + Hart.tlbIndex(va &>> 12)
    }

    @inline(__always) func wEntry(_ va: UInt64) -> UnsafeMutablePointer<TLBEntry> {
        return s.pointee.wTLB! + Hart.tlbIndex(va &>> 12)
    }

    /// A miss in the first entry `e` of the group of page `vpn`: when the
    /// second entry holds the page, swap the two (the page is in use) and
    /// return true.
    @inline(__always) func tlbPromote(_ e: UnsafeMutablePointer<TLBEntry>, _ vpn: UInt64) -> Bool {
        guard e[1].tag == vpn, e[1].host != nil else { return false }
        let t = e.pointee
        e.pointee = e[1]
        e[1] = t
        return true
    }

    /// Before the first entry `e` of a group is filled for page `vpn`: keep
    /// the page it holds in the second entry (whose page goes).
    @inline(__always) func tlbDemote(_ e: UnsafeMutablePointer<TLBEntry>, _ vpn: UInt64) {
        if e.pointee.tag != vpn && e.pointee.tag != UInt64.max { e[1] = e.pointee }
    }

    /// Load `size` bytes from host address `hp`.
    @inline(__always) func loadHost(_ hp: UnsafeMutableRawPointer, _ size: Int) -> UInt64 {
        switch size {
        case 1: return UInt64(hp.load(as: UInt8.self))
        case 2: return UInt64(hp.assumingMemoryBound(to: UInt16.self).pointee)
        case 4: return UInt64(hp.assumingMemoryBound(to: UInt32.self).pointee)
        default: return hp.assumingMemoryBound(to: UInt64.self).pointee
        }
    }

    /// Store the low `size` bytes of `v` at host address `hp`.
    @inline(__always) func storeHost(_ hp: UnsafeMutableRawPointer, _ size: Int, _ v: UInt64) {
        switch size {
        case 1: hp.storeBytes(of: UInt8(truncatingIfNeeded: v), as: UInt8.self)
        case 2: hp.assumingMemoryBound(to: UInt16.self).pointee = UInt16(truncatingIfNeeded: v)
        case 4: hp.assumingMemoryBound(to: UInt32.self).pointee = UInt32(truncatingIfNeeded: v)
        default: hp.assumingMemoryBound(to: UInt64.self).pointee = v
        }
    }

    public func load8(_ va: UInt64) -> UInt64? {
        let e = rEntry(va)
        if e.pointee.tag == va &>> 12 {
            return UInt64(e.pointee.host!.load(fromByteOffset: Int(truncatingIfNeeded: va & 0xFFF), as: UInt8.self))
        }
        return loadSlow(va, 1)
    }

    public func load16(_ va: UInt64) -> UInt64? {
        let e = rEntry(va)
        if e.pointee.tag == va &>> 12 && (va & 1) == 0 {
            return UInt64((e.pointee.host! + Int(truncatingIfNeeded: va & 0xFFF)).assumingMemoryBound(to: UInt16.self).pointee)
        }
        return loadSlow(va, 2)
    }

    public func load32(_ va: UInt64) -> UInt64? {
        let e = rEntry(va)
        if e.pointee.tag == va &>> 12 && (va & 3) == 0 {
            return UInt64((e.pointee.host! + Int(truncatingIfNeeded: va & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee)
        }
        return loadSlow(va, 4)
    }

    public func load64(_ va: UInt64) -> UInt64? {
        let e = rEntry(va)
        if e.pointee.tag == va &>> 12 && (va & 7) == 0 {
            return (e.pointee.host! + Int(truncatingIfNeeded: va & 0xFFF)).assumingMemoryBound(to: UInt64.self).pointee
        }
        return loadSlow(va, 8)
    }

    public func store8(_ va: UInt64, _ v: UInt64) -> Bool {
        let e = wEntry(va)
        if e.pointee.tag == va &>> 12 {
            e.pointee.host!.storeBytes(of: UInt8(truncatingIfNeeded: v), toByteOffset: Int(truncatingIfNeeded: va & 0xFFF), as: UInt8.self)
            return true
        }
        return storeSlow(va, 1, v)
    }

    public func store16(_ va: UInt64, _ v: UInt64) -> Bool {
        let e = wEntry(va)
        if e.pointee.tag == va &>> 12 && (va & 1) == 0 {
            (e.pointee.host! + Int(truncatingIfNeeded: va & 0xFFF)).assumingMemoryBound(to: UInt16.self).pointee = UInt16(truncatingIfNeeded: v)
            return true
        }
        return storeSlow(va, 2, v)
    }

    public func store32(_ va: UInt64, _ v: UInt64) -> Bool {
        let e = wEntry(va)
        if e.pointee.tag == va &>> 12 && (va & 3) == 0 {
            (e.pointee.host! + Int(truncatingIfNeeded: va & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee = UInt32(truncatingIfNeeded: v)
            return true
        }
        return storeSlow(va, 4, v)
    }

    public func store64(_ va: UInt64, _ v: UInt64) -> Bool {
        let e = wEntry(va)
        if e.pointee.tag == va &>> 12 && (va & 7) == 0 {
            (e.pointee.host! + Int(truncatingIfNeeded: va & 0xFFF)).assumingMemoryBound(to: UInt64.self).pointee = v
            return true
        }
        return storeSlow(va, 8, v)
    }

    @inline(never) func loadSlow(_ va: UInt64, _ size: Int) -> UInt64? {
        if (va & UInt64(size - 1)) != 0 {
            // Misaligned: assemble from bytes (may cross pages).
            var v: UInt64 = 0
            var i = 0
            while i < size {
                guard let b = loadSlow(va &+ UInt64(i), 1) else { return nil }
                v |= b << UInt64(8 * i)
                i += 1
            }
            return v
        }
        let vpn = va &>> 12
        let e = rEntry(va)
        if tlbPromote(e, vpn) { return loadHost(e.pointee.host! + Int(truncatingIfNeeded: va & 0xFFF), size) }
        guard let pa = translate(va, Hart.accLoad) else { return nil }
        if let hp = bus.hostPointer(pa) {
            tlbDemote(e, vpn)
            e.pointee.tag = vpn
            e.pointee.host = hp - Int(truncatingIfNeeded: pa & 0xFFF)
            return loadHost(hp, size)
        }
        s.pointee.breakBatch = true
        guard let v = bus.read(pa, size) else {
            raiseException(Cause.loadAccessFault, va)
            return nil
        }
        return v
    }

    @inline(never) func storeSlow(_ va: UInt64, _ size: Int, _ v: UInt64) -> Bool {
        if (va & UInt64(size - 1)) != 0 {
            // Misaligned: check both pages first so we do not partially write on fault.
            if translate(va, Hart.accStore) == nil { return false }
            if ((va &+ UInt64(size - 1)) &>> 12) != (va &>> 12) {
                if translate(va &+ UInt64(size - 1), Hart.accStore) == nil { return false }
            }
            var i = 0
            while i < size {
                if !storeSlow(va &+ UInt64(i), 1, v >> UInt64(8 * i)) { return false }
                i += 1
            }
            return true
        }
        let vpn = va &>> 12
        let we = wEntry(va)
        if tlbPromote(we, vpn) {
            storeHost(we.pointee.host! + Int(truncatingIfNeeded: va & 0xFFF), size, v)
            return true
        }
        guard let pa = translate(va, Hart.accStore) else { return false }
        if let hp = bus.hostPointer(pa), bus.isWritableRAM(pa) {
            let page = hp - Int(truncatingIfNeeded: pa & 0xFFF)
            var cacheable = true
            let ppn = ramPageNumber(page)
            if ppn >= 0 && (bus.codeFlags[ppn] & storeCheckMask) != 0 {
                // The page holds decoded (or translated) instructions of this hart.
                cacheable = storeToCodePage(page, ppn, Int(truncatingIfNeeded: pa & 0xFFF), size)
            }
            if cacheable {
                tlbDemote(we, vpn)
                we.pointee.tag = vpn
                we.pointee.host = page
                if ppn >= 0 { noteWriteMapped(ppn) }
            }
            storeHost(hp, size, v)
            return true
        }
        s.pointee.breakBatch = true
        if !bus.write(pa, size, v) {
            raiseException(Cause.storeAccessFault, va)
            return false
        }
        return true
    }

    // MARK: - Instruction fetch

    /// Slow instruction fetch. Returns nil if an exception was raised or a
    /// firmware gate redirected execution.
    @inline(never) func fetchSlow() -> UInt32? {
        let pc = s.pointee.pc
        let vpn = pc &>> 12
        let xe = s.pointee.xTLB! + Hart.tlbIndex(vpn)
        var page: UnsafeMutableRawPointer
        if xe.pointee.tag == vpn, let h = xe.pointee.host {
            page = h
        } else if tlbPromote(xe, vpn) {
            page = xe.pointee.host!
        } else {
            guard let pa = translate(pc, Hart.accFetch) else { return nil }
            if bus.isGate(pa) {
                if let g = gateHook { g(self, pa) } else { raiseException(Cause.instAccessFault, pc) }
                return nil
            }
            guard let hp = bus.hostPointer(pa) else {
                raiseException(Cause.instAccessFault, pc)
                return nil
            }
            page = hp - Int(truncatingIfNeeded: pa & 0xFFF)
            tlbDemote(xe, vpn)
            xe.pointee.tag = vpn
            xe.pointee.host = page
        }
        s.pointee.fetchBase = vpn &<< 12
        s.pointee.fetchHost = page
        let off = Int(truncatingIfNeeded: pc & 0xFFF)
        let lo = UInt32((page + off).assumingMemoryBound(to: UInt16.self).pointee)
        if (lo & 3) != 3 { return lo }
        if off <= 0xFFC {
            return lo | (UInt32((page + off + 2).assumingMemoryBound(to: UInt16.self).pointee) &<< 16)
        }
        // 32-bit instruction crossing a page boundary
        let pc2 = pc &+ 2
        guard let pa2 = translate(pc2, Hart.accFetch) else { return nil }
        guard let hp2 = bus.hostPointer(pa2) else {
            raiseException(Cause.instAccessFault, pc2)
            return nil
        }
        // Do not cache: next fetch will re-validate.
        s.pointee.fetchBase = UInt64.max
        s.pointee.fetchHost = nil
        return lo | (UInt32(hp2.assumingMemoryBound(to: UInt16.self).pointee) &<< 16)
    }

    // MARK: - Virtual memory helpers for firmware / debugger

    /// Translate without side effects on failure (no exception raised). Uses S-mode rules with SUM.
    public func probeTranslate(_ va: UInt64) -> UInt64? {
        let mode = s.pointee.satp &>> 60
        if mode == 0 { return va }
        let levels = mode == 9 ? 4 : 3
        var a = (s.pointee.satp & 0x0000_0FFF_FFFF_FFFF) &<< 12
        var i = levels - 1
        while i >= 0 {
            let vpnI = (va >> (12 + 9 * UInt64(i))) & 0x1FF
            guard let hp = bus.hostPointer(a &+ vpnI &* 8) else { return nil }
            let pte = hp.load(as: UInt64.self)
            if (pte & 1) == 0 { return nil }
            if (pte & 0xA) != 0 {
                let ppn = (pte &>> 10) & 0x0000_0FFF_FFFF_FFFF
                let pageMask: UInt64 = (UInt64(1) << (12 + 9 * UInt64(i))) - 1
                return ((ppn &<< 12) & ~pageMask) | (va & pageMask)
            }
            a = ((pte &>> 10) & 0x0000_0FFF_FFFF_FFFF) &<< 12
            i -= 1
        }
        return nil
    }

    /// Read guest virtual memory (current address space) into a byte array.
    public func readVirtual(_ va: UInt64, _ count: Int) -> [UInt8]? {
        var out = [UInt8]()
        out.reserveCapacity(count)
        var addr = va
        var remaining = count
        while remaining > 0 {
            guard let pa = probeTranslate(addr) else { return nil }
            let chunk = min(remaining, 4096 - Int(addr & 0xFFF))
            guard let bytes = bus.readData(pa, chunk) else { return nil }
            out.append(contentsOf: bytes)
            addr &+= UInt64(chunk)
            remaining -= chunk
        }
        return out
    }

    /// Write guest virtual memory (current address space).
    @discardableResult
    public func writeVirtual(_ va: UInt64, _ data: [UInt8]) -> Bool {
        var addr = va
        var idx = 0
        while idx < data.count {
            guard let pa = probeTranslate(addr) else { return false }
            let chunk = min(data.count - idx, 4096 - Int(addr & 0xFFF))
            if !bus.writeData(pa, Array(data[idx..<(idx + chunk)])) { return false }
            addr &+= UInt64(chunk)
            idx += chunk
        }
        return true
    }
}
