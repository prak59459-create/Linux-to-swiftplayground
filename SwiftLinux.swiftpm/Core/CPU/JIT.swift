// JIT.swift
// Dynamic translation of RISC-V code into WebAssembly functions. Used by the
// WebAssembly build of the emulator: the host (a WKWebView on the iPad, or
// Node) compiles each generated module with its own JIT, so hot guest code
// runs as native machine code.
//
// A translated block starts at a decoded slot and covers straight-line code,
// continuing past conditional branches (they leave the block only when taken).
// A branch back to the block's first instruction becomes a loop inside the
// function. Guest registers live in WebAssembly locals and are written back
// whenever the block exits. Loads and stores use the software TLB inline; a TLB
// miss (or anything unusual) leaves the block *before* that instruction, and
// the interpreter carries on from there.

import Foundation

/// A translation waiting to be compiled (see `Hart.queueBlock`).
struct PendingBlock {
    /// RAM page and slot of the entry point.
    var ppn: Int
    /// Translation epoch of the page when translated (see `Hart.jitTable`).
    var epoch: UInt32
    var index: Int
    var body: [UInt8]
    /// Other RAM pages the translation continues into.
    var deps: [Int] = []
}

/// State shared between the interpreter and translated blocks.
public struct JITContext {
    public var x: UnsafeMutablePointer<UInt64>
    public var rTLB: UnsafeMutablePointer<TLBEntry>?
    public var wTLB: UnsafeMutablePointer<TLBEntry>?
    /// Instruction TLB (translations that continue into other pages check it).
    public var xTLB: UnsafeMutablePointer<TLBEntry>?
    /// Maximum number of instructions a block may run (loops check it).
    public var budget: Int32 = 0
    /// In: address of the block's first instruction. Out: next pc.
    public var pc: UInt64 = 0
    /// Current privilege level (part of the jump cache key).
    public var priv: UInt32 = 0
    /// Jump cache: virtual pc -> translated block (see `JITCacheEntry`).
    public var cache: UnsafeMutablePointer<JITCacheEntry>?
    /// Set by Hart.jitStep: the dispatcher must return to the interpreter.
    public var stop: Int32 = 0
    /// Profiling builds: exits of translated code by reason (see exitKind).
    public var exitStats: UnsafeMutablePointer<UInt64>? = nil
    /// Statistics of profiling builds: blocks run by the dispatcher, and how
    /// many of them continued in the same page.
    public var calls: UInt64 = 0
    public var samePage: UInt64 = 0
}

/// Jump cache entry: lets translated blocks follow each other without going
/// back to the interpreter. Keyed by virtual pc and privilege level; cleared
/// whenever translations or decoded code change.
public struct JITCacheEntry {
    public var pc: UInt64 = UInt64.max
    public var fn: UInt32 = 0
    public var priv: UInt32 = 0
}

/// A compiled module of translated blocks (one batch, see `Hart.flushJIT`).
struct JITModule {
    /// Function table index of its first function (0: unused entry).
    var base: UInt32 = 0
    var count: UInt32 = 0
    var bytes = 0
    /// `Hart.jitClock` when one of its blocks was last entered, and the order
    /// of installation (the older goes first among equally old).
    var stamp: UInt32 = 0
    var seq: UInt32 = 0
    /// JIT table slot of each function (ppn << 11 | slot), UInt64.max for
    /// functions that were not installed (their page changed meanwhile).
    var blocks: [UInt64] = []
}

/// Sets of two entries, chosen by the pc; a pc may sit in either entry of its
/// set, so two hot blocks whose addresses share a set (in a program and a
/// library, say) do not keep evicting each other.
enum JITCache {
    static let setBits = 12
    static let sets = 1 << setBits
    static let count = 2 * sets
    /// Index of the first entry of the set of `pc`.
    @inline(__always) static func set(_ pc: UInt64) -> Int {
        return Int(truncatingIfNeeded: (pc &>> 1) & UInt64(sets - 1)) &<< 1
    }
}

/// Several harts on several WebAssembly workers sharing one memory (the
/// multi-core JIT engine). The Swift runtime and the memory allocator of the
/// WebAssembly build are made for one thread, so Swift code runs under one
/// global lock: a worker holds it while it runs Swift code and releases it
/// while its hart runs translated code (see `BlockTranslator.dispatcherModule`).
public enum WorkerSMP {
    /// Control block in shared memory, nil with a single worker. Int32 words:
    /// [0] next ticket of the lock, [1] hart of the worker holding it, [2, 3]
    /// the host's clock (a Float64, see host_clock in engine-worker.js),
    /// [servingIndex] ticket being served (the lock is free when it equals the
    /// next ticket), [sleepersIndex] workers sleeping until their ticket is
    /// served, [6] lock of the clock, [wakeIndex(k)] wake-up counter of hart k,
    /// [wakeIndex(k) + 1...7] statistics: times the translated code of hart k
    /// took the lock (all, after spinning, after sleeping), calls of jit_tlb,
    /// jit_step and jit_fp, failed TLB fills.
    ///
    /// A ticket lock hands the lock to the workers in the order they asked for
    /// it: a worker that keeps taking it (a hart spinning in the guest, say)
    /// cannot keep the others out, and the boot hart's worker (screen, input)
    /// always gets its turn. Sleeps are limited to a few milliseconds, so a
    /// lost wake-up cannot stop a worker.
    nonisolated(unsafe) public static var control: UnsafeMutablePointer<Int32>? = nil
    public static let servingIndex = 4
    public static let sleepersIndex = 5
    /// The memory is a shared WebAssembly memory: translated modules import it
    /// as such, and FENCE becomes a host memory barrier.
    nonisolated(unsafe) public static var sharedMemory = false
    /// Bytes of the control block.
    public static let controlSize = 64 * 10
    /// Hart of the worker running Swift code now (0 with a single worker).
    @inline(__always) public static var currentHart: Int { return control.map { Int($0[1]) } ?? 0 }
    public static func wakeIndex(_ hart: Int) -> Int { return 16 * (hart + 1) }
    /// Other workers wait for the lock (asked holding it).
    @inline(__always) public static var contended: Bool {
        guard let c = control else { return false }
        return c[0] &- c[servingIndex] > 1
    }
}

/// Small WebAssembly binary writer.
struct WasmWriter {
    var bytes: [UInt8] = []

    mutating func byte(_ b: UInt8) { bytes.append(b) }
    mutating func op(_ b: UInt8) { bytes.append(b) }

    mutating func u32(_ v: UInt32) {
        var x = v
        repeat {
            var b = UInt8(x & 0x7F)
            x >>= 7
            if x != 0 { b |= 0x80 }
            bytes.append(b)
        } while x != 0
    }

    mutating func s32(_ v: Int32) {
        var x = Int64(v)
        while true {
            let b = UInt8(truncatingIfNeeded: x & 0x7F)
            x >>= 7
            let signBit = (b & 0x40) != 0
            if (x == 0 && !signBit) || (x == -1 && signBit) {
                bytes.append(b)
                return
            }
            bytes.append(b | 0x80)
        }
    }

    mutating func s64(_ v: Int64) {
        var x = v
        while true {
            let b = UInt8(truncatingIfNeeded: x & 0x7F)
            x >>= 7
            let signBit = (b & 0x40) != 0
            if (x == 0 && !signBit) || (x == -1 && signBit) {
                bytes.append(b)
                return
            }
            bytes.append(b | 0x80)
        }
    }

    mutating func i32const(_ v: Int32) { op(0x41); s32(v) }
    mutating func i64const(_ v: Int64) { op(0x42); s64(v) }
    mutating func get(_ l: UInt32) { op(0x20); u32(l) }
    mutating func set(_ l: UInt32) { op(0x21); u32(l) }
    mutating func tee(_ l: UInt32) { op(0x22); u32(l) }
    mutating func load(_ opcode: UInt8, align: UInt32, offset: UInt32) { op(opcode); u32(align); u32(offset) }
    mutating func store(_ opcode: UInt8, align: UInt32, offset: UInt32) { op(opcode); u32(align); u32(offset) }
    mutating func section(_ id: UInt8, _ content: [UInt8]) {
        byte(id)
        u32(UInt32(content.count))
        bytes += content
    }
}

/// WebAssembly opcodes used by the translator.
enum W {
    static let block: UInt8 = 0x02, loop: UInt8 = 0x03, if_: UInt8 = 0x04, else_: UInt8 = 0x05, end: UInt8 = 0x0B
    static let br: UInt8 = 0x0C, brIf: UInt8 = 0x0D, ret: UInt8 = 0x0F, drop: UInt8 = 0x1A, select: UInt8 = 0x1B
    static let void: UInt8 = 0x40, i32: UInt8 = 0x7F, i64: UInt8 = 0x7E
    static let i32load: UInt8 = 0x28, i64load: UInt8 = 0x29
    static let i64load8s: UInt8 = 0x30, i64load8u: UInt8 = 0x31, i64load16s: UInt8 = 0x32, i64load16u: UInt8 = 0x33
    static let i64load32s: UInt8 = 0x34, i64load32u: UInt8 = 0x35
    static let i32store: UInt8 = 0x36, i64store: UInt8 = 0x37
    static let i64store8: UInt8 = 0x3C, i64store16: UInt8 = 0x3D, i64store32: UInt8 = 0x3E
    static let i32eqz: UInt8 = 0x45, i32eq: UInt8 = 0x46, i32ne: UInt8 = 0x47, i32ltS: UInt8 = 0x48, i32geS: UInt8 = 0x4E
    static let i64eqz: UInt8 = 0x50, i64eq: UInt8 = 0x51, i64ne: UInt8 = 0x52, i64ltS: UInt8 = 0x53, i64ltU: UInt8 = 0x54
    static let i64gtS: UInt8 = 0x55, i64gtU: UInt8 = 0x56, i64geS: UInt8 = 0x59, i64geU: UInt8 = 0x5A
    static let i32add: UInt8 = 0x6A, i32sub: UInt8 = 0x6B, i32mul: UInt8 = 0x6C, i32divS: UInt8 = 0x6D, i32divU: UInt8 = 0x6E
    static let i32remS: UInt8 = 0x6F, i32remU: UInt8 = 0x70, i32and: UInt8 = 0x71, i32or: UInt8 = 0x72
    static let i32shl: UInt8 = 0x74, i32shrS: UInt8 = 0x75, i32shrU: UInt8 = 0x76, i32rotl: UInt8 = 0x77, i32rotr: UInt8 = 0x78
    static let i32clz: UInt8 = 0x67, i32ctz: UInt8 = 0x68, i32popcnt: UInt8 = 0x69
    static let i64clz: UInt8 = 0x79, i64ctz: UInt8 = 0x7A, i64popcnt: UInt8 = 0x7B
    static let i64add: UInt8 = 0x7C, i64sub: UInt8 = 0x7D, i64mul: UInt8 = 0x7E, i64divS: UInt8 = 0x7F, i64divU: UInt8 = 0x80
    static let i64remS: UInt8 = 0x81, i64remU: UInt8 = 0x82, i64and: UInt8 = 0x83, i64or: UInt8 = 0x84, i64xor: UInt8 = 0x85
    static let i64shl: UInt8 = 0x86, i64shrS: UInt8 = 0x87, i64shrU: UInt8 = 0x88, i64rotl: UInt8 = 0x89, i64rotr: UInt8 = 0x8A
    static let i32wrap: UInt8 = 0xA7, i64extendS: UInt8 = 0xAC, i64extendU: UInt8 = 0xAD
    static let i64ext8s: UInt8 = 0xC2, i64ext16s: UInt8 = 0xC3, i64ext32s: UInt8 = 0xC4
}

/// Code addresses of a translation being built: which were visited, and the
/// first and last instruction at each (open addressing; far cheaper than
/// Dictionary/Set for the translator's many small lookups).
struct CodeMap {
    static let bits = 10
    private var keys = [UInt64](repeating: UInt64.max, count: 1 << CodeMap.bits)
    /// first index (bits 0...11), last index (12...23), visited (24); 0xFFF = none
    private var vals = [UInt32](repeating: 0, count: 1 << CodeMap.bits)

    @inline(__always) private func find(_ k: UInt64) -> Int {
        let mask = (1 << CodeMap.bits) - 1
        var i = Int(truncatingIfNeeded: (k &* 0x9E37_79B9_7F4A_7C15) >> UInt64(64 - CodeMap.bits))
        while keys[i] != k && keys[i] != UInt64.max { i = (i + 1) & mask }
        return i
    }

    mutating func visit(_ va: UInt64) {
        let i = find(va)
        if keys[i] == UInt64.max { keys[i] = va; vals[i] = 0xFF_FFFF }
        vals[i] |= 1 << 24
    }

    func visited(_ va: UInt64) -> Bool {
        let i = find(va)
        return keys[i] == va && (vals[i] & (1 << 24)) != 0
    }

    /// Record instruction `index` at va; returns the previous one there (or -1).
    mutating func add(_ va: UInt64, _ index: Int) -> Int {
        let i = find(va)
        if keys[i] == UInt64.max { keys[i] = va; vals[i] = 0xFF_FFFF }
        let v = vals[i]
        let prev = Int((v >> 12) & 0xFFF)
        var first = v & 0xFFF
        if first == 0xFFF { first = UInt32(index) }
        vals[i] = (v & (1 << 24)) | (UInt32(index) << 12) | first
        return prev == 0xFFF ? -1 : prev
    }

    func first(_ va: UInt64) -> Int? {
        let i = find(va)
        guard keys[i] == va else { return nil }
        let f = Int(vals[i] & 0xFFF)
        return f == 0xFFF ? nil : f
    }

    func last(_ va: UInt64) -> Int {
        let i = find(va)
        guard keys[i] == va else { return -1 }
        let l = Int((vals[i] >> 12) & 0xFFF)
        return l == 0xFFF ? -1 : l
    }
}

/// A code page a translation reads (see BlockTranslator.Source.page).
struct CodePageInfo {
    var vp: UInt64
    var host: UnsafeMutableRawPointer
    var ppn: Int
    var gen: UInt32
}

/// A call the translation follows: where to continue after the callee returns.
struct CallFrame {
    var local: UInt32
    var base: UInt64
    var offCont: Int32
    var seg: UInt64
    var inBase: Bool
    var call: Int
}

/// Context of a conditional branch (for side paths).
struct BranchCtx {
    var index: Int
    var target: UInt64
    var base: UInt64
    var seg: UInt64
    var inBase: Bool
    var call: CallFrame?
}

/// Translates guest code starting at one decoded slot into a WebAssembly module.
struct BlockTranslator {
    static let maxInstructions = 160

    // Local variable layout.
    // Parameters: (ctx, x, read TLB, write TLB, budget, pc) -> (count, next pc).
    static let lCtx: UInt32 = 0        // param: JITContext*
    static let lX: UInt32 = 1          // param i32: x register file
    static let lRT: UInt32 = 2         // param i32: read TLB
    static let lWT: UInt32 = 3         // param i32: write TLB
    static let lBudget: UInt32 = 4     // param i32: instructions the block may run
    static let lPC: UInt32 = 5         // param i64: pc of the first instruction
    static let lCnt: UInt32 = 6        // i32: instructions completed in earlier loop iterations
    static let lHost: UInt32 = 7       // i32: scratch address
    static let lExitCnt: UInt32 = 8    // i32: instructions run when leaving (shared exit path)
    static let lA: UInt32 = 9          // i64: scratch
    static let lB: UInt32 = 10         // i64: scratch
    static let lAddr: UInt32 = 11      // i64: memory address
    static let lExitPC: UInt32 = 12    // i64: next pc when leaving
    static let lReg0: UInt32 = 13      // i64: first local for guest registers
    static let maxCallDepth = 4
    static let numI32Locals: UInt32 = 3
    static let numF64Locals: UInt32 = 12
    /// Locals after the fixed ones are allocated per block (only what it
    /// uses): guest registers, lSkip, return addresses of followed calls.
    var regMap = [UInt32](repeating: 0, count: 33)
    var lSkip: UInt32 = 0
    var lRetBase: UInt32 = 0
    var numI64Locals: UInt32 = 5
    /// Page caches for loads / stores through a base register used by
    /// several of them: virtual page number (i64 local, -1 = none) and host
    /// address of the page (i32 local). Index 0 = none.
    var memUses = [Int](repeating: 0, count: 66)        // [2 * r + k]
    var pageVP = [UInt32](repeating: 0, count: 66)
    var pageHost = [UInt32](repeating: 0, count: 66)
    var numCacheI32: UInt32 = 0
    /// Accesses through one base register (not written in between) in
    /// straight-line code share one page check: per instruction its group's
    /// first access (-1: none); per first access the offset range.
    var groupLeader = [Int]()
    var groupMin = [Int32]()
    var groupSpan = [Int32]()
    /// i32 local with the host address of base + groupMin, per [2 * r + k].
    var groupHost = [UInt32](repeating: 0, count: 66)

    let ctxPC: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.pc)!)
    let ctxXT: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.xTLB)!)
    let tlbHost: UInt32 = UInt32(MemoryLayout<TLBEntry>.offset(of: \TLBEntry.host)!)
    let tlbShift: Int32 = Int32(MemoryLayout<TLBEntry>.stride.trailingZeroBitCount)
    /// Offset of the second entry of a TLB group from the first (see Hart.tlbIndex).
    let tlbWay: UInt32 = UInt32(MemoryLayout<TLBEntry>.stride)

    var w = WasmWriter()
    /// Floating point: register file and mstatus addresses (see Source),
    /// whether the block has floating-point instructions translated inline
    /// (it checks mstatus.FS on entry) and whether they write registers.
    var fRegs: UInt32 = 0
    var mstatusAddr: UInt32 = 0
    var nativeFP = false
    var writesFP = false
    var fflagsAddr: UInt32 = 0
    var frmAddr: UInt32 = 0
    /// Address of the hart's HartState (see Source.state).
    var stateAddr: UInt32 = 0
    /// f64 scratch locals (inline floating-point arithmetic), 0 = none.
    var lF64: UInt32 = 0
    var usesF64 = false
    var used = [Bool](repeating: false, count: 33)
    var written = [Bool](repeating: false, count: 33)
    var hasLoop = false

    /// Instructions of the block: (slot, byte offset from the block start).
    var insts: [(DInst, Int32)] = []
    /// Indices in `insts` of jumps the block follows (it continues at the target).
    var followed = Set<Int>()
    static let maxFollowedJumps = 8
    /// Branches to a later instruction of the block: index -> target index.
    /// They stay inside the function (a WebAssembly block ends at the target).
    var forward = [Int: Int]()
    /// Structured control constructs open at the current position (besides
    /// the `if`s counted by loopDepth), innermost last: the exit block, the
    /// block's main loop, blocks ending at forward targets, inner loops.
    enum Ctl: Equatable {
        case exit, top, fwd(Int), loop(Int)
    }
    var ctl = [Ctl]()
    /// Loops inside the block: first instruction -> last instruction (a
    /// branch back to the first). They nest properly.
    var innerLoops = [Int: Int]()
    /// Branches back to the first instruction of an inner loop: index -> loop start.
    var innerBack = [Int: Int]()
    /// Forward targets by the innermost inner loop containing them (-1: none);
    /// their blocks open right after that loop starts.
    var fwdGroup = [Int: [Int]]()
    /// Calls to code the block already contains, translated again with
    /// offsets of their own: index -> (target, offset of the target).
    var rebased = [Int: Rebase]()
    struct Rebase { var target: UInt64; var base: Int32 }
    /// Short forward jumps (j) that the block steps over instead of following.
    static let maxForwardJump: Int32 = 512
    /// Jumps into another page: the code there is checked before continuing.
    var crossings = [Int: CrossGuard]()
    /// Indirect jumps followed to their usual target: index -> (target,
    /// offset of the target in the block's offset space).
    var speculated = [Int: Spec]()
    struct Spec { var target: UInt64; var base: Int32; var rel: Int64 }
    /// Index of the first speculated jump (offsets restart after it).
    var firstRebase = Int.max
    /// Per instruction: offsets count from the block's first instruction
    /// (branches back to offset 0 are loops).
    var baseSpace = [Bool]()
    /// Calls followed by the block: index -> local that keeps the return address.
    var saveLink = [Int: UInt32]()
    /// Returns to a call followed by the block: index -> (local with the
    /// return address, offset of the instruction after the call).
    var returns = [Int: Ret]()
    struct Ret { var local: UInt32; var offCont: Int32 }

    /// Where a side path continues: a later instruction of the block, the
    /// block's start (next loop iteration), or a later instruction after
    /// returning from a followed call.
    enum SideEnd {
        case merge(Int)
        case loop
        case ret(local: UInt32, offCont: Int32, merge: Int)
    }

    /// Code run when a branch to code outside the block is taken: a short
    /// path that comes back into the block, translated inline instead of
    /// leaving the block.
    struct SidePath {
        var insts: [(DInst, Int32)] = []
        var end = SideEnd.loop
        /// Branches of the path that stay in the block when taken (index in
        /// insts -> where they continue); the others leave it.
        var branchEnds = [Int: SideEnd]()
    }
    var sidePaths = [Int: SidePath]()
    static let maxSidePath = 24
    /// lSkip is used (forward branches or side paths).
    var usesSkip = false
    /// Other RAM pages the block continues into.
    var deps = Set<Int>()

    /// Check made when a block continues into another page: the virtual page
    /// must still map to the same RAM page (instruction TLB) and the code
    /// there must not have changed (its code generation).
    struct CrossGuard {
        var host: UInt32
        var genAddress: UInt32
        var gen: UInt32
        /// Virtual page of the target as translated: every check of the same
        /// page gives the same answer during one run of the block.
        var vpage: UInt64 = 0
    }
    /// i32 local per checked page (vpage): set once its check passed.
    var guardFlags = [UInt64: UInt32]()
    /// Instructions that cross into the next page: index -> check of that page.
    var splitGuard = [Int: CrossGuard]()

    /// What the translator needs from the emulator.
    struct Source {
        /// Decoded slots of the block's page and a function that decodes one.
        var slots: UnsafeMutablePointer<DInst>
        var decode: (Int) -> Void
        /// Virtual address of the first instruction.
        var startVA: UInt64
        /// Code page for a virtual address (see Hart.jitCodePage).
        var page: (UInt64) -> (host: UnsafeMutableRawPointer, ppn: Int, gen: UInt32)?
        /// Usual target of the indirect jump at an address.
        var hint: (UInt64) -> UInt64?
        /// Address of Bus.codeGen.
        var codeGen: UnsafeMutablePointer<UInt32>
        /// Run untranslated instructions through Hart.jitStep (bit mask of
        /// instruction classes, see viaHelper).
        var helper = -1
        /// Translate side paths (SidePath) for branches out of the block.
        var sidePaths = false
        /// Follow jumps into other pages and indirect jumps to their usual target.
        var follow = true
        /// Addresses of the floating-point registers (Hart.f) and of mstatus;
        /// 0 = floating-point instructions are not translated.
        var fRegs: UInt32 = 0
        var mstatus: UInt32 = 0
        /// Addresses of fflags and frm (inline floating-point arithmetic).
        var fflags: UInt32 = 0
        var frm: UInt32 = 0
        /// Address of the hart's HartState (privilege, envcfg and the LR/SC
        /// reservation for atomics and cbo.zero translated inline), 0 = none.
        var state: UInt32 = 0
        /// Loops inside the block (branches back to an earlier instruction)
        /// and calls translated again.
        var innerLoops = true
        var reinline = true
        /// Debugging: receives a listing of the translation.
        var log: ((String) -> Void)? = nil
    }

    func regLocal(_ r: Int) -> UInt32 { return regMap[r] }

    /// Assign locals to the registers the block uses (call after `used` is known).
    mutating func allocateLocals(retDepth: Int) {
        var next = BlockTranslator.lReg0
        for r in 1..<32 where used[r] {
            regMap[r] = next
            next += 1
        }
        lSkip = next
        if usesSkip { next += 1 }
        lRetBase = next
        next += UInt32(retDepth)
        var caches = [(Int, Int)]()
        for r in 1..<32 {
            // In loops every access repeats: cache the page of each base register.
            for k in 0..<2 where memUses[2 * r + k] >= ((hasLoop || !innerLoops.isEmpty) ? 1 : 2) || groupHost[2 * r + k] != 0 {
                pageVP[2 * r + k] = next
                next += 1
                caches.append((r, k))
            }
        }
        numI64Locals = next - BlockTranslator.lA
        // i32 locals come after the i64 ones (a third group).
        var host = next
        for (r, k) in caches {
            pageHost[2 * r + k] = host
            host += 1
        }
        for (r, k) in caches where groupHost[2 * r + k] != 0 {
            groupHost[2 * r + k] = host
            host += 1
        }
        for g in (Array(crossings.values) + Array(splitGuard.values)).sorted(by: { $0.vpage < $1.vpage }) where guardFlags[g.vpage] == nil {
            guardFlags[g.vpage] = host
            host += 1
        }
        numCacheI32 = host - next
        if usesF64 { lF64 = host }
    }

    /// Whether the translator handles this operation.
    static func supported(_ op: DOp) -> Bool {
        switch op {
        case .lui, .luiC, .auipc, .jal, .jalr,
             .beq, .beqC, .bne, .bneC, .blt, .bge, .bltu, .bgeu,
             .lb, .lh, .lw, .lwC, .ld, .ldC, .lbu, .lhu, .lwu,
             .sb, .sh, .sw, .swC, .sd, .sdC,
             .addi, .addiC, .slti, .sltiu, .xori, .ori, .andi, .andiC, .slli, .slliC, .srli, .srliC, .srai, .sraiC,
             .addiw, .addiwC, .slliw, .srliw, .sraiw,
             .add, .addC, .sub, .subC, .sll, .slt, .sltu, .xor, .xorC, .srl, .sra, .or, .orC, .and, .andC,
             .addw, .addwC, .subw, .subwC, .sllw, .srlw, .sraw,
             .mul, .mulw, .div, .divu, .rem, .remu, .divw, .divuw, .remw, .remuw,
             .sh1add, .sh2add, .sh3add, .adduw, .andn, .orn, .xnor, .min, .minu, .max, .maxu,
             .clz, .ctz, .cpop, .sextb, .sexth, .zexth, .czeroeqz, .czeronez, .fence,
             .rol, .ror, .rori, .rolw, .rorw, .roriw, .bclr, .bclri, .bext, .bexti, .binv, .binvi, .bset, .bseti,
             .sh1adduw, .sh2adduw, .sh3adduw, .slliuw, .clzw, .ctzw, .cpopw, .orcb, .rev8,
             .amow, .amod, .cbozero:
            return true
        default:
            return false
        }
    }

    /// Instructions that blocks run through the emulator (`Hart.jitStep`)
    /// instead of leaving: CSR accesses, atomics, floating point, remaining
    /// M and bit-manipulation instructions. Not: ecall, ebreak, xRET, WFI,
    /// SFENCE.VMA, FENCE.I.
    static func viaHelper(_ d: DInst) -> Bool {
        return viaHelperClass(d) != 0
    }

    /// 0 when the instruction cannot go through jitStep, otherwise its class:
    /// 1 CSR, 2 atomics, 4 floating point, 8 other integer, 16 cbo.
    static func viaHelperClass(_ d: DInst) -> Int {
        switch d.op {
        case .undecoded, .pageEnd, .fencei, .jal, .jalr:
            return 0
        case .legacy:
            var inst = d.raw
            if d.len == 2 {
                inst = RVC.table[Int(truncatingIfNeeded: inst & 0xFFFF)]
                if inst == 0 { return 0 }
            }
            let f3 = (inst &>> 12) & 7
            switch inst & 0x7F {
            case 0x73: return f3 != 0 && f3 != 4 ? 1 : 0      // CSR instructions
            case 0x2F: return 2
            case 0x07, 0x27, 0x43, 0x47, 0x4B, 0x4F, 0x53: return 4
            case 0x33, 0x3B, 0x13, 0x1B: return 8
            case 0x0F: return f3 == 2 ? 16 : 0                // cbo.*
            default: return 0
            }
        case .amow, .amod: return 2
        case .cbozero: return 16
        case .fld, .flw, .fsd, .fsw, .fmaddd, .fmsubd, .fnmsubd, .fnmaddd, .faddd, .fsubd, .fmuld, .fdivd,
             .fmadds, .fmsubs, .fnmsubs, .fnmadds, .fadds, .fsubs, .fmuls, .fdivs,
             .fsgnjd, .fsgnjnd, .fsgnjxd, .fmvxd, .fmvdx, .fldC, .fsdC: return 4
        default:
            return supported(d.op) ? 0 : 8
        }
    }

    /// Floating-point instructions: 0 none, 1 translated inline (loads,
    /// stores, sign injection, moves), 2 run through Hart.jitFP (arithmetic,
    /// conversions, comparisons).
    static func fpKind(_ d: DInst) -> Int {
        switch d.op {
        case .fld, .flw, .fsd, .fsw, .fldC, .fsdC, .fsgnjd, .fsgnjnd, .fsgnjxd, .fmvxd, .fmvdx:
            return 1
        case .fmaddd, .fmsubd, .fnmsubd, .fnmaddd, .faddd, .fsubd, .fmuld, .fdivd,
             .fmadds, .fmsubs, .fnmsubs, .fnmadds, .fadds, .fsubs, .fmuls, .fdivs:
            return 2
        case .legacy:
            if d.len != 4 { return 0 }
            switch d.raw & 0x7F {
            case 0x43, 0x47, 0x4B, 0x4F, 0x53: return 2
            default: return 0
            }
        default:
            return 0
        }
    }

    /// Integer registers an instruction reads (two, 0 = none) and writes
    /// (0 or 32 = none).
    static func intOperands(_ d: DInst) -> (Int, Int, Int) {
        switch d.op {
        case .fld, .flw, .fldC, .fsd, .fsw, .fsdC, .fmvdx:
            return (Int(d.rs1), 0, 32)
        case .fmvxd:
            return (0, 0, Int(d.rd))
        case .fsgnjd, .fsgnjnd, .fsgnjxd, .fmaddd, .fmsubd, .fnmsubd, .fnmaddd, .faddd, .fsubd, .fmuld, .fdivd,
             .fmadds, .fmsubs, .fnmsubs, .fnmadds, .fadds, .fsubs, .fmuls, .fdivs:
            return (0, 0, 32)
        case .legacy where fpKind(d) == 2:
            let rd = Int((d.raw >> 7) & 31)
            let rs1 = Int((d.raw >> 15) & 31)
            if (d.raw & 0x7F) != 0x53 { return (0, 0, 32) }
            switch d.raw >> 25 {
            case 0x68, 0x69, 0x78, 0x79, 0x7A: return (rs1, 0, 32)
            case 0x50, 0x51, 0x60, 0x61, 0x70, 0x71, 0x72: return (0, 0, rd == 0 ? 32 : rd)
            default: return (0, 0, 32)
            }
        default:
            return (Int(d.rs1), Int(d.rs2), Int(d.rd))
        }
    }

    /// Base register, kind (0 load, 1 store) and size of a memory access.
    static func memInfo(_ d: DInst) -> (r: Int, k: Int, size: Int)? {
        let r = Int(d.rs1)
        switch d.op {
        case .lb, .lbu: return (r, 0, 1)
        case .lh, .lhu: return (r, 0, 2)
        case .lw, .lwC, .lwu, .flw: return (r, 0, 4)
        case .ld, .ldC, .fld, .fldC: return (r, 0, 8)
        case .sb: return (r, 1, 1)
        case .sh: return (r, 1, 2)
        case .sw, .swC, .fsw: return (r, 1, 4)
        case .sd, .sdC, .fsd, .fsdC: return (r, 1, 8)
        default: return nil
        }
    }

    /// Find access groups (see groupLeader). `isTarget`: instructions other
    /// code of the block can branch to.
    mutating func findGroups(isTarget: [Bool]) {
        let n = insts.count
        groupLeader = [Int](repeating: -1, count: n)
        groupMin = [Int32](repeating: 0, count: n)
        groupSpan = [Int32](repeating: 0, count: n)
        var members = [Int](repeating: 0, count: n)
        var groupEnd = [Int32](repeating: 0, count: n)
        var open = [Int](repeating: -1, count: 66)
        for k in 0..<n {
            if isTarget[k] { for i in 0..<66 { open[i] = -1 } }
            let d = insts[k].0
            if let m = BlockTranslator.memInfo(d), m.r > 0 && m.r < 32 {
                let slot = 2 * m.r + m.k
                let lo = d.imm, hi = d.imm + Int32(m.size)
                if open[slot] >= 0 {
                    let l = open[slot]
                    let nlo = min(groupMin[l], lo), nhi = max(groupEnd[l], hi)
                    if nhi - nlo <= 512 {
                        groupLeader[k] = l; groupMin[l] = nlo; groupEnd[l] = nhi; members[l] += 1
                    } else {
                        open[slot] = k; groupLeader[k] = k; groupMin[k] = lo; groupEnd[k] = hi
                    }
                } else {
                    open[slot] = k; groupLeader[k] = k; groupMin[k] = lo; groupEnd[k] = hi
                }
            }
            let (_, _, rd) = BlockTranslator.intOperands(d)
            if rd > 0 && rd < 32 { open[2 * rd] = -1; open[2 * rd + 1] = -1 }
        }
        for k in 0..<n where groupLeader[k] == k {
            if members[k] < 2 {
                groupLeader[k] = -1
            } else {
                groupSpan[k] = groupEnd[k] - groupMin[k]
                let m = BlockTranslator.memInfo(insts[k].0)!
                groupHost[2 * m.r + m.k] = 1        // allocated in allocateLocals
            }
        }
        for k in 0..<n where groupLeader[k] >= 0 && groupLeader[groupLeader[k]] != groupLeader[k] { groupLeader[k] = -1 }
    }

    static func isBranch(_ op: DOp) -> Bool {
        switch op {
        case .beq, .bne, .blt, .bge, .bltu, .bgeu, .beqC, .bneC: return true
        default: return false
        }
    }

    static func endsBlock(_ op: DOp) -> Bool {
        return op == .jal || op == .jalr
    }

    // MARK: Register access

    mutating func readReg(_ r: Int) {
        if r == 0 || r == 32 { w.i64const(0) } else { w.get(regLocal(r)) }
    }

    /// Stores the value on the stack into rd (dropped for x0).
    mutating func writeReg(_ rd: Int) {
        if rd == 0 || rd == 32 { w.op(W.drop) } else { w.set(regLocal(rd)) }
    }

    // MARK: Exits

    /// Leave the block: record the next pc (pushed by `pushPC`) and the
    /// instruction count, then branch to the shared exit code, which writes
    /// the registers back.
    /// Reason recorded by profiling builds for the next exit: 0 end of block,
    /// 1 branch, 2 jump, 3 indirect jump, 4 indirect jump to another target,
    /// 5 return address changed, 6 other page changed, 7 TLB miss / misaligned,
    /// 8 jitStep, 9 out of budget.
    var exitKind = 0
    /// Offset of the instruction being translated (exit profiling).
    var curOff: Int32 = 0
    /// Position of the instruction being translated (-1 in side paths).
    var curIndex = -1

    mutating func exit(count: Int, pushPC: (inout WasmWriter) -> Void) {
        #if JITPROFILE
        let ctxStats = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.exitStats)!)
        w.get(BlockTranslator.lCtx); w.load(W.i32load, align: 2, offset: ctxStats)
        w.get(BlockTranslator.lCtx); w.load(W.i32load, align: 2, offset: ctxStats)
        w.load(W.i64load, align: 3, offset: UInt32(8 * exitKind))
        w.i64const(1); w.op(W.i64add)
        w.store(W.i64store, align: 3, offset: UInt32(8 * exitKind))
        #endif
        #if JITEXITPROF
        w.get(BlockTranslator.lPC); w.i64const(Int64(curOff)); w.op(W.i64add)
        w.i32const(Int32(16 + exitKind)); w.i32const(0); w.i32const(0)
        w.op(0x10); w.u32(0); w.op(W.drop)
        #endif
        exitKind = 0
        pushPC(&w)
        w.set(BlockTranslator.lExitPC)
        w.get(BlockTranslator.lCnt)
        if count != 0 {
            w.i32const(Int32(count))
            w.op(W.i32add)
        }
        if usesSkip {
            w.get(lSkip); w.op(W.i32wrap); w.op(W.i32sub)
        }
        w.set(BlockTranslator.lExitCnt)
        w.op(W.br)
        w.u32(depth(.exit))
    }

    mutating func exitAt(_ count: Int, pcOffset: Int32) {
        exit(count: count) { w in
            w.get(BlockTranslator.lPC)
            if pcOffset != 0 {
                w.i64const(Int64(pcOffset))
                w.op(W.i64add)
            }
        }
    }

    /// Taken branch to the first instruction: next loop iteration (or exit when out of budget).
    mutating func loopBack(_ index: Int) {
        loopBack(count: index + 1)
    }

    /// Next iteration of the block's loop after `count` instructions (by
    /// position) of this iteration; leaves when out of budget.
    mutating func loopBack(count: Int) {
        w.get(BlockTranslator.lCnt)
        w.i32const(Int32(count))
        w.op(W.i32add)
        if usesSkip {
            w.get(lSkip); w.op(W.i32wrap); w.op(W.i32sub)
            w.i64const(0); w.set(lSkip)
        }
        w.set(BlockTranslator.lCnt)
        w.get(BlockTranslator.lCnt)
        w.get(BlockTranslator.lBudget)
        w.op(W.i32geS)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        exitKind = 9
        exitAt(0, pcOffset: 0)
        loopDepth -= 1
        w.op(W.end)
        w.op(W.br)
        w.u32(depth(.top))
    }

    /// Branch from instruction j back to the first instruction i of an
    /// inner loop; leaves when out of budget.
    mutating func innerLoopBack(from j: Int, to i: Int) {
        let L = BlockTranslator.self
        // Instructions i...j run again: count them by lowering lSkip.
        w.get(lSkip); w.i64const(Int64(j + 1 - i)); w.op(W.i64sub); w.set(lSkip)
        w.get(L.lCnt); w.i32const(Int32(i)); w.op(W.i32add)
        w.get(lSkip); w.op(W.i32wrap); w.op(W.i32sub)
        w.get(L.lBudget); w.op(W.i32geS)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        exitKind = 9
        exitAt(i, pcOffset: insts[i].1)
        loopDepth -= 1
        w.op(W.end)
        w.op(W.br)
        w.u32(depth(.loop(i)))
    }

    /// Run the instruction through Hart.jitStep: registers it may read are
    /// stored first, its destination is reloaded after.
    mutating func helperStep(_ d: DInst, index: Int, off: Int32) {
        let L = BlockTranslator.self
        let regs = Set([Int(d.rs1), Int(d.rs2), Int(d.rd)].filter { $0 > 0 && $0 < 32 })
        for r in regs.sorted() {
            w.get(L.lX); w.get(regLocal(r)); w.store(W.i64store, align: 3, offset: UInt32(8 * r))
        }
        w.get(L.lPC); w.i64const(Int64(off)); w.op(W.i64add)
        w.i32const(Int32(bitPattern: d.raw)); w.i32const(0); w.i32const(0)
        w.op(0x10); w.u32(1)                   // call $jit_step
        if d.rd > 0 && d.rd < 32 {
            w.get(L.lX); w.load(W.i64load, align: 3, offset: UInt32(8 * Int(d.rd))); w.set(regLocal(Int(d.rd)))
        }
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        let pcField = ctxPC
        exitKind = 8
        exit(count: index + 1) { w in
            w.get(L.lCtx); w.load(W.i64load, align: 3, offset: pcField)
        }
        loopDepth -= 1
        w.op(W.end)
    }

    /// The block continues at the address in lA, in another page: leave
    /// unless the instruction TLB maps it to the same RAM page as when it was
    /// translated and the code there has not changed.
    mutating func crossGuard(_ g: CrossGuard, count: Int, exitOffset: Int32? = nil) {
        let L = BlockTranslator.self
        // Checked once per run of the block (locals start at 0).
        let flag = guardFlags[g.vpage]!
        w.get(flag); w.op(W.i32eqz)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        // The group of the page (Hart.tlbIndex): leave unless one of its two
        // entries maps the page to the RAM page of the translation.
        w.get(L.lCtx); w.load(W.i32load, align: 2, offset: ctxXT)
        w.get(L.lA); w.i64const(11); w.op(W.i64shrU)
        w.op(W.i32wrap); w.i32const(Int32(Hart.tlbSize - 2)); w.op(W.i32and)
        w.i32const(tlbShift); w.op(W.i32shl)
        w.op(W.i32add)
        w.set(L.lHost)
        for way in [UInt32(0), tlbWay] {
            w.get(L.lHost); w.load(W.i64load, align: 3, offset: way)
            w.get(L.lA); w.i64const(12); w.op(W.i64shrU)
            w.op(W.i64ne)
            w.get(L.lHost); w.load(W.i32load, align: 2, offset: way + tlbHost)
            w.i32const(Int32(bitPattern: g.host)); w.op(W.i32ne)
            w.op(W.i32or)
        }
        w.op(W.i32and)
        w.i32const(Int32(bitPattern: g.genAddress)); w.load(W.i32load, align: 2, offset: 0)
        w.i32const(Int32(bitPattern: g.gen)); w.op(W.i32ne)
        w.op(W.i32or)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        exitKind = 6
        if let o = exitOffset {
            exitAt(count, pcOffset: o)
        } else {
            exit(count: count) { w in w.get(L.lA) }
        }
        loopDepth -= 1
        w.op(W.end)
        w.i32const(1); w.set(flag)
        loopDepth -= 1
        w.op(W.end)
    }

    /// Branch to instruction `target` of the block (a later one): count the
    /// instructions jumped over and leave the WebAssembly block that ends there.
    mutating func branchForward(from index: Int, to target: Int) {
        let skipped = target - index - 1
        if skipped > 0 {
            w.get(lSkip); w.i64const(Int64(skipped)); w.op(W.i64add); w.set(lSkip)
        }
        w.op(W.br)
        w.u32(depth(.fwd(target)))
    }

    /// Nesting depth of the current position relative to the main loop.
    var loopDepth: UInt32 = 0

    /// Branch depth of an open construct.
    func depth(_ c: Ctl) -> UInt32 {
        return loopDepth + UInt32(ctl.count - 1 - ctl.lastIndex(of: c)!)
    }

    /// Function type of translated blocks:
    /// (ctx, x, read TLB, write TLB, budget, pc) -> (instructions run, next pc).
    /// Function indices of the dispatcher's tlb_slow and time in translated
    /// modules (after jit_tlb, jit_step and jit_fp).
    static let fnTLBSlow: UInt32 = 3
    static let fnTime: UInt32 = 4
    /// Machine.bootNs: mtime = (host clock - clockBase) / 100 (see the
    /// dispatcher's time).
    public static var clockBase: UInt64 = 0
    static let blockType: [UInt8] = [0x60, 0x06, W.i32, W.i32, W.i32, W.i32, W.i32, W.i64, 0x02, W.i32, W.i64]

    // MARK: Translation

    /// Translate a block into a function body (locals and code) for
    /// `batchModule`. Returns nil when the first instruction is not supported.
    static func translateBody(_ src: Source) -> (body: [UInt8], deps: [Int])? {
        var t = BlockTranslator()
        t.fRegs = src.fRegs
        t.mstatusAddr = src.mstatus
        t.fflagsAddr = src.fflags
        t.frmAddr = src.frm
        t.stateAddr = src.state
        let startPage = src.startVA >> 12
        var off: Int32 = 0
        // Virtual address of offset 0 for the current part of the block.
        var base = src.startVA
        // Virtual page of the code being read (checked when entered).
        var segPage = startPage
        var map = CodeMap()
        map.visit(src.startVA)
        var pages = [CodePageInfo]()
        var nextBase: Int32 = 1 << 24
        var inBase = true
        // Calls being followed: where to continue after the callee returns.
        var retStack = [CallFrame]()
        // For side paths: position of each instruction by address, the context
        // of each conditional branch, and where the block continued after
        // each followed call returned.
        var branchCtx = [BranchCtx]()
        var continuation = [Int](repeating: -1, count: maxInstructions + 1)
        // Previous instruction at the same address (or -1).
        var prevSameVA = [Int]()
        // Value of `base` for each instruction: code after a merge must use
        // the same offsets (pc = lPC + offset) as the side path.
        var baseOf = [UInt64]()
        // Innermost followed call each instruction runs in (-1: none).
        var callOf = [Int]()
        func codePage(_ vp: UInt64) -> CodePageInfo? {
            for p in pages where p.vp == vp { return p }
            guard let p = src.page(vp << 12) else { return nil }
            let info = CodePageInfo(vp: vp, host: p.host, ppn: p.ppn, gen: p.gen)
            pages.append(info)
            return info
        }
        func guardFor(_ p: CodePageInfo) -> CrossGuard {
            return CrossGuard(host: UInt32(truncatingIfNeeded: UInt(bitPattern: p.host)),
                              genAddress: UInt32(truncatingIfNeeded: UInt(bitPattern: src.codeGen + p.ppn)),
                              gen: p.gen, vpage: p.vp)
        }
        while t.insts.count < maxInstructions {
            let va = base &+ UInt64(bitPattern: Int64(off))
            let vp = va >> 12
            // Straight-line code that runs into another page is not followed.
            if vp != segPage { break }
            var d: DInst
            if vp == startPage {
                let i = Int(va & 0xFFF) >> 1
                if src.slots[i].op == .undecoded { src.decode(i) }
                d = src.slots[i]
            } else {
                guard let p = codePage(vp) else { break }
                d = Decoder.decodeInstruction(p.host, Int(va & 0xFFF))
            }
            if d.len == 4 && (va & 0xFFF) > 0xFFC {
                // A 4-byte instruction that crosses into the next page: decode
                // it with that page (checked before the instruction runs).
                guard src.follow, let here = codePage(vp), let next = codePage(vp + 1) else { break }
                let lo = UInt32((here.host + Int(va & 0xFFF)).assumingMemoryBound(to: UInt16.self).pointee)
                let hi = UInt32(next.host.assumingMemoryBound(to: UInt16.self).pointee)
                let inst = lo | (hi << 16)
                d = Decoder.decode(inst, raw: inst, len: 4)
                if d.op == .jal || d.op == .jalr { break }
                t.splitGuard[t.insts.count] = guardFor(next)
                if next.ppn >= 0 { t.deps.insert(next.ppn) }
            }
            if !supported(d.op) {
                let fp = src.fRegs != 0 ? fpKind(d) : 0
                if fp == 0 && (viaHelperClass(d) & src.helper) == 0 { break }
                if fp == 1 {
                    t.nativeFP = true
                    switch d.op {
                    case .fsd, .fsw, .fsdC, .fmvxd: break
                    default: t.writesFP = true
                    }
                } else if fp == 2 && src.fflags != 0 && inlineArith(d) {
                    t.nativeFP = true
                    t.writesFP = true
                    t.usesF64 = true
                } else if fp == 2 && src.fflags != 0 && inlineConvert(d) {
                    t.nativeFP = true
                    t.writesFP = true
                }
            }
            t.insts.append((d, off))
            t.baseSpace.append(inBase)
            baseOf.append(base)
            callOf.append(retStack.last?.call ?? -1)
            let index = t.insts.count - 1
            prevSameVA.append(map.add(va, index))
            if isBranch(d.op) {
                branchCtx.append(BranchCtx(index: index, target: va &+ UInt64(bitPattern: Int64(d.imm)), base: base, seg: vp,
                                           inBase: inBase, call: retStack.last))
            }
            if d.op == .jalr && d.rd == 32 && d.rs1 == 1 && d.imm == 0, let call = retStack.last {
                // Return from a call the block followed: the target is the
                // saved return address; continue after the call.
                retStack.removeLast()
                t.returns[index] = Ret(local: call.local, offCont: call.offCont)
                t.followed.insert(index)
                continuation[call.call] = index + 1
                base = call.base
                off = call.offCont
                segPage = call.seg
                inBase = call.inBase
                continue
            }
            if (d.op == .jal || d.op == .jalr) && d.rd == 1 && retStack.count < maxCallDepth {
                // A call: remember where to continue when the callee returns.
                let local = UInt32(retStack.count)
                retStack.append(CallFrame(local: local, base: base, offCont: off + Int32(d.len), seg: vp, inBase: inBase, call: index))
                t.saveLink[index] = local
            }
            if d.op == .jal {
                let target = va &+ UInt64(bitPattern: Int64(d.imm))
                let tp = target >> 12
                if d.rd == 32 && d.imm > 0 && d.imm <= maxForwardJump && tp == vp {
                    // A short jump forward (e.g. over an else part): keep
                    // translating in order; if the target is reached it becomes
                    // a branch inside the function.
                } else if off + d.imm != 0 && !map.visited(target) && t.followed.count < maxFollowedJumps {
                    // Follow direct jumps and calls: the block goes on at the
                    // target. Another page is checked when the block gets there.
                    if tp != vp {
                        guard src.follow, let p = codePage(tp) else { break }
                        t.crossings[index] = guardFor(p)
                        if p.ppn >= 0 { t.deps.insert(p.ppn) }
                    }
                    t.followed.insert(index)
                    map.visit(target)
                    off += d.imm
                    segPage = tp
                    continue
                } else if src.reinline && d.rd == 1 && off + d.imm != 0 && t.followed.count < maxFollowedJumps && retStack.last?.call == index {
                    // A call to code the block already contains (the same
                    // function called again): translate it once more, with
                    // offsets of its own.
                    if tp != vp {
                        guard src.follow, let p = codePage(tp) else { break }
                        t.crossings[index] = guardFor(p)
                        if p.ppn >= 0 { t.deps.insert(p.ppn) }
                    }
                    let nb = nextBase
                    nextBase += 1 << 20
                    t.rebased[index] = Rebase(target: target, base: nb)
                    t.followed.insert(index)
                    base = target &- UInt64(bitPattern: Int64(nb))
                    off = nb
                    segPage = tp
                    inBase = false
                    continue
                } else {
                    break
                }
            } else if d.op == .jalr {
                // Follow an indirect jump (return, call through a pointer) to
                // the target it usually has; the block checks the target.
                guard src.follow, t.followed.count < maxFollowedJumps, let target = src.hint(va),
                      (!map.visited(target) || (src.reinline && d.rd == 1 && retStack.last?.call == index)), target & 1 == 0 else { break }
                let tp = target >> 12
                if tp != vp {
                    guard let p = codePage(tp) else { break }
                    t.crossings[index] = guardFor(p)
                    if p.ppn >= 0 { t.deps.insert(p.ppn) }
                }
                let nb = nextBase
                nextBase += 1 << 20
                // The target relative to the offset space of the jump: the
                // check holds wherever the code is mapped (shared libraries).
                t.speculated[index] = Spec(target: target, base: nb, rel: Int64(bitPattern: target &- base))
                t.firstRebase = min(t.firstRebase, index)
                t.followed.insert(index)
                map.visit(target)
                base = target &- UInt64(bitPattern: Int64(nb))
                off = nb
                segPage = tp
                inBase = false
                continue
            } else if endsBlock(d.op) {
                break
            }
            off += Int32(d.len)
            map.visit(base &+ UInt64(bitPattern: Int64(off)))
        }
        if t.insts.isEmpty { return nil }
        // Last instruction at address va in the offset space of `base`.
        func position(_ base: UInt64, _ va: UInt64) -> Int? {
            var k = map.last(va)
            while k >= 0 {
                if baseOf[k] == base { return k }
                k = prevSameVA[k]
            }
            return nil
        }
        // Side paths for branches whose target is not in the block.
        for ctx in branchCtx where src.sidePaths {
            let b = ctx.index
            let d0 = t.insts[b].0
            if let j = position(ctx.base, ctx.target), j > b { continue }        // forward branch inside the block
            if t.insts[b].1 + d0.imm == 0 && t.baseSpace[b] { continue }          // loop
            var sp = SidePath()
            var va = ctx.target
            var ok = false
            func offsetOf(_ a: UInt64) -> Int32 { return Int32(truncatingIfNeeded: Int64(bitPattern: a &- ctx.base)) }
            walk: while sp.insts.count < maxSidePath {
                if va >> 12 != ctx.seg { break }
                if let m = map.first(va) {
                    if m > b && m < t.insts.count && baseOf[m] == ctx.base {
                        sp.end = .merge(m)
                        ok = true
                    } else if m == 0 && t.baseSpace[0] && ctx.inBase && t.baseSpace[b] {
                        sp.end = .loop
                        ok = true
                    }
                    break
                }
                let d: DInst
                if va >> 12 == startPage {
                    let i = Int(va & 0xFFF) >> 1
                    if src.slots[i].op == .undecoded { src.decode(i) }
                    d = src.slots[i]
                } else {
                    guard let p = codePage(va >> 12) else { break }
                    d = Decoder.decodeInstruction(p.host, Int(va & 0xFFF))
                }
                if !supported(d.op) {
                    if (viaHelperClass(d) & src.helper) == 0 || (d.len == 4 && (va & 0xFFF) > 0xFFC) { break }
                }
                if d.op == .jalr {
                    if d.rd == 32 && d.rs1 == 1 && d.imm == 0, let call = ctx.call,
                       case let c = continuation[call.call], c > b, c < t.insts.count {
                        sp.insts.append((d, offsetOf(va)))
                        sp.end = .ret(local: call.local, offCont: call.offCont, merge: c)
                        ok = true
                    }
                    break walk
                }
                if d.op == .jal {
                    if d.rd != 32 { break }
                    sp.insts.append((d, offsetOf(va)))
                    va = va &+ UInt64(bitPattern: Int64(d.imm))
                    continue
                }
                if isBranch(d.op) {
                    // Taken: back to the block's start (next iteration) or on
                    // to a later instruction of the block, else leave.
                    let tva = va &+ UInt64(bitPattern: Int64(d.imm))
                    if let m = map.first(tva) {
                        if m > b && m < t.insts.count && baseOf[m] == ctx.base {
                            sp.branchEnds[sp.insts.count] = .merge(m)
                        } else if m == 0 && t.baseSpace[0] && ctx.inBase && t.baseSpace[b] {
                            sp.branchEnds[sp.insts.count] = .loop
                        }
                    }
                }
                sp.insts.append((d, offsetOf(va)))
                va = va &+ UInt64(d.len)
            }
            if ok { t.sidePaths[b] = sp }
        }
        // Registers used by the block.
        func noteUses(_ d: DInst) {
            let (r1, r2, rd) = intOperands(d)
            t.used[r1] = true
            t.used[r2] = true
            if rd != 32 { t.used[rd] = true; t.written[rd] = true }
        }
        for item in t.insts { noteUses(item.0) }
        for sp in t.sidePaths.values { for item in sp.insts { noteUses(item.0) } }
        for (k, item) in t.insts.enumerated() where t.baseSpace[k] {
            let (d, o) = item
            if (d.op == .beq || d.op == .bne || d.op == .blt || d.op == .bge || d.op == .bltu ||
                d.op == .bgeu || d.op == .beqC || d.op == .bneC || d.op == .jal) && o + d.imm == 0 {
                t.hasLoop = true
            }
        }
        // Branches to other instructions of the block (same offset space).
        var loopEnd = [Int: Int]()
        var backCand = [Int: Int]()
        for (k, item) in t.insts.enumerated() where !t.followed.contains(k) {
            let d = item.0
            switch d.op {
            case .beq, .bne, .blt, .bge, .bltu, .bgeu, .beqC, .bneC, .jal:
                guard let j = position(baseOf[k], baseOf[k] &+ UInt64(bitPattern: Int64(item.1 + d.imm))) else { break }
                if j > k {
                    t.forward[k] = j
                } else if src.innerLoops && !(item.1 + d.imm == 0 && t.baseSpace[k]) &&
                            !(d.op == .jal && d.rd != 32) && callOf[j] == callOf[k] {
                    // (Not for calls, and only within one followed call: the
                    // checks of returns rely on each call running before
                    // its return.)
                    // Back to an earlier instruction (not the block's first):
                    // an inner loop.
                    backCand[k] = j
                    loopEnd[j] = max(loopEnd[j] ?? -1, k)
                }
            default:
                break
            }
        }
        // Keep the inner loops that nest properly.
        var open = [(Int, Int)]()
        for (st, en) in loopEnd.sorted(by: { $0.key < $1.key }) {
            while let top = open.last, top.1 < st { open.removeLast() }
            if let top = open.last, en > top.1 { continue }
            open.append((st, en))
            t.innerLoops[st] = en
        }
        for (k, j) in backCand where t.innerLoops[j] != nil { t.innerBack[k] = j }
        // Innermost inner loop containing instruction p after its first one
        // (later starts are nested deeper), -1 for none.
        let sortedLoops = t.innerLoops.sorted(by: { $0.key < $1.key })
        func groupOf(_ p: Int) -> Int {
            var r = -1
            for (st, en) in sortedLoops where st < p && p <= en { r = st }
            return r
        }
        // A forward branch (or side path) must not jump into an inner loop
        // from outside: those leave the block instead.
        func valid(_ k: Int, _ j: Int) -> Bool {
            let g = groupOf(j)
            return g < 0 || (g <= k && k <= t.innerLoops[g]!)
        }
        var groups = [Int: Set<Int>]()
        for (k, j) in t.forward {
            if valid(k, j) { groups[groupOf(j), default: []].insert(j) } else { t.forward[k] = nil }
        }
        for (b, sp0) in t.sidePaths {
            var sp = sp0
            for (k, e) in sp.branchEnds {
                if case .merge(let m) = e {
                    if valid(b, m) { groups[groupOf(m), default: []].insert(m) } else { sp.branchEnds[k] = nil }
                }
            }
            t.sidePaths[b] = sp
            var m = -1
            switch sp.end {
            case .merge(let x): m = x
            case .ret(_, _, let x): m = x
            case .loop: break
            }
            if m < 0 { continue }
            if valid(b, m) { groups[groupOf(m), default: []].insert(m) } else { t.sidePaths[b] = nil }
        }
        for (g, js) in groups { t.fwdGroup[g] = Array(js) }
        t.usesSkip = !t.forward.isEmpty || !t.sidePaths.isEmpty || !t.innerLoops.isEmpty
        func noteMemory(_ d: DInst) {
            switch d.op {
            case .lb, .lh, .lw, .lwC, .ld, .ldC, .lbu, .lhu, .lwu, .fld, .flw, .fldC:
                if d.rs1 > 0 && d.rs1 < 32 { t.memUses[2 * Int(d.rs1)] += 1 }
            case .sb, .sh, .sw, .swC, .sd, .sdC, .fsd, .fsw, .fsdC:
                if d.rs1 > 0 && d.rs1 < 32 { t.memUses[2 * Int(d.rs1) + 1] += 1 }
            default:
                break
            }
        }
        for item in t.insts { noteMemory(item.0) }
        for sp in t.sidePaths.values { for item in sp.insts { noteMemory(item.0) } }
        var isTarget = [Bool](repeating: false, count: t.insts.count)
        isTarget[0] = true
        for js in t.fwdGroup.values { for j in js { isTarget[j] = true } }
        for st in t.innerLoops.keys { isTarget[st] = true }
        t.findGroups(isTarget: isTarget)
        t.allocateLocals(retDepth: (t.saveLink.values.max().map { Int($0) + 1 }) ?? 0)
        if let log = src.log {
            var out = String(format: "block %llx: %d instructions\n", src.startVA, t.insts.count)
            for (k, item) in t.insts.enumerated() {
                let va = baseOf[k] &+ UInt64(bitPattern: Int64(item.1))
                var notes = ""
                if let j = t.forward[k] { notes += " fwd->\(j)" }
                if let j = t.innerBack[k] { notes += " back->\(j)" }
                if let e = t.innerLoops[k] { notes += " loop[..\(e)]" }
                if t.followed.contains(k) { notes += " followed" }
                if let r = t.rebased[k] { notes += String(format: " rebased(%llx,%d)", r.target, r.base) }
                if let r = t.speculated[k] { notes += String(format: " spec(%llx,%d)", r.target, r.base) }
                if let r = t.returns[k] { notes += " ret(local \(r.local), cont \(r.offCont))" }
                if let l = t.saveLink[k] { notes += " link->\(l)" }
                if let sp = t.sidePaths[k] {
                    notes += " side[" + sp.insts.map { String(format: "%x@%d", $0.0.raw, $0.1) }.joined(separator: " ") + "] end=\(sp.end)"
                }
                out += String(format: "  %3d %llx off %d base %llx raw %08x op %d%@\n", k, va, item.1, baseOf[k], item.0.raw, Int(item.0.op.rawValue), notes)
            }
            log(out)
        }
        t.emitBody()
        var body = WasmWriter()
        body.u32(2 + (t.numCacheI32 > 0 ? 1 : 0) + (t.usesF64 ? 1 : 0))
        body.u32(BlockTranslator.numI32Locals); body.byte(W.i32)
        body.u32(t.numI64Locals); body.byte(W.i64)
        if t.numCacheI32 > 0 { body.u32(t.numCacheI32); body.byte(W.i32) }
        if t.usesF64 { body.u32(BlockTranslator.numF64Locals); body.byte(0x7C) }
        body.bytes += t.w.bytes
        if let log = src.log {
            log("body " + body.bytes.map { String(format: "%02x", $0) }.joined())
        }
        return (body.bytes, Array(t.deps))
    }

    /// A module with translated blocks as functions "f0", "f1"... of type
    /// (JITContext*) -> instructions executed, importing env.memory and
    /// env.jit_tlb (TLB fills, see `Hart.jitTLBFill`).
    /// Import of the emulator's memory ("env" "memory"): shared with several workers.
    static func memoryImport(_ imp: inout WasmWriter) {
        imp.u32(3); imp.bytes += Array("env".utf8)
        imp.u32(6); imp.bytes += Array("memory".utf8)
        imp.byte(0x02)
        if WorkerSMP.sharedMemory {
            imp.byte(0x03); imp.u32(0); imp.u32(65536)
        } else {
            imp.byte(0x00); imp.u32(0)
        }
    }

    static func batchModule(_ bodies: [[UInt8]]) -> [UInt8] {
        var m = WasmWriter()
        m.bytes = [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]
        // type 0: blocks (BlockTranslator.blockType); type 1: jit_tlb / jit_step.
        // Swift functions take two more i32s on WebAssembly (self and error).
        // Type 2: the dispatcher's tlb_slow (address, TLB entry, size | write << 12);
        // type 3: its time () -> mtime.
        let importTypes: [UInt8] = [0x60, 0x04, W.i64, W.i32, W.i32, W.i32, 0x01, W.i32,
                                    0x60, 0x03, W.i64, W.i32, W.i32, 0x01, W.i32,
                                    0x60, 0x00, 0x01, W.i64]
        var types: [UInt8] = [0x04]
        types.append(contentsOf: BlockTranslator.blockType)
        types.append(contentsOf: importTypes)
        m.section(1, types)
        var imp = WasmWriter()
        imp.u32(6)
        memoryImport(&imp)
        for (name, type) in [("jit_tlb", 1), ("jit_step", 1), ("jit_fp", 1), ("jit_tlbslow", 2), ("jit_time", 3)] {   // functions 0...4
            imp.u32(3); imp.bytes += Array("env".utf8)
            imp.u32(UInt32(name.utf8.count)); imp.bytes += Array(name.utf8)
            imp.byte(0x00); imp.u32(UInt32(type))
        }
        m.section(2, imp.bytes)
        var fns = WasmWriter()
        fns.u32(UInt32(bodies.count))
        for _ in bodies { fns.u32(0) }
        m.section(3, fns.bytes)
        var exp = WasmWriter()
        exp.u32(UInt32(bodies.count))
        for i in 0..<bodies.count {
            let name = Array("f\(i)".utf8)
            exp.u32(UInt32(name.count)); exp.bytes += name
            exp.byte(0x00); exp.u32(UInt32(i + 5))   // functions 0...4 are imports
        }
        m.section(7, exp.bytes)
        var code = WasmWriter()
        code.u32(UInt32(bodies.count))
        for b in bodies {
            code.u32(UInt32(b.count))
            code.bytes += b
        }
        m.section(10, code.bytes)
        return m.bytes
    }

    mutating func emitBody() {
        // Prologue
        if nativeFP {
            // Floating point disabled (mstatus.FS = Off): the interpreter runs
            // the block (and raises the illegal-instruction exception).
            w.i32const(0); w.load(W.i64load, align: 3, offset: mstatusAddr); w.tee(BlockTranslator.lA)
            w.i64const(Int64(bitPattern: MStatus.FS)); w.op(W.i64and); w.op(W.i64eqz)
            w.op(W.if_); w.byte(W.void)
            w.i32const(0); w.get(BlockTranslator.lPC); w.op(W.ret)
            w.op(W.end)
            if writesFP {
                // The block may write floating-point registers: mark them dirty.
                w.i32const(0)
                w.get(BlockTranslator.lA); w.i64const(Int64(bitPattern: MStatus.FS | MStatus.SD)); w.op(W.i64or)
                w.store(W.i64store, align: 3, offset: mstatusAddr)
            }
        }
        for r in 1..<32 where used[r] {
            w.get(BlockTranslator.lX)
            w.load(W.i64load, align: 3, offset: UInt32(8 * r))
            w.set(regLocal(r))
        }
        if usesSkip { w.i64const(0); w.set(lSkip) }
        for r in 1..<32 {
            // (An address no code uses: non-canonical in every paging mode.)
            for k in 0..<2 where pageVP[2 * r + k] != 0 { w.i64const(Int64.min); w.set(pageVP[2 * r + k]) }
        }
        w.op(W.block); w.byte(W.void)    // $exit
        w.op(W.loop); w.byte(W.void)     // $top
        ctl = [.exit, .top]
        loopDepth = 0
        // One WebAssembly block per forward target, opened at the start of the
        // innermost loop containing the target and ended right before the
        // target instruction (so they nest).
        openForward(-1)
        var lastEnds = false
        for (index, item) in insts.enumerated() {
            while case .fwd(let t)? = ctl.last, t == index {
                w.op(W.end)
                ctl.removeLast()
            }
            if innerLoops[index] != nil {
                w.op(W.loop); w.byte(W.void)
                ctl.append(.loop(index))
                openForward(index)
            }
            emit(item.0, index: index, off: item.1)
            while case .loop(let st)? = ctl.last, innerLoops[st] == index {
                w.op(W.end)
                ctl.removeLast()
            }
            lastEnds = BlockTranslator.endsBlock(item.0.op) && !followed.contains(index)
        }
        if !lastEnds {
            // Fall through to the next instruction (or the target of a jump
            // the block followed when the code there could not be added).
            let lastIndex = insts.count - 1
            let last = insts[lastIndex]
            let next: Int32
            if let r = returns[lastIndex] {
                next = r.offCont
            } else if let sp = speculated[lastIndex] {
                next = sp.base
            } else if let rb = rebased[lastIndex] {
                next = rb.base
            } else if followed.contains(lastIndex) {
                next = last.1 + last.0.imm
            } else {
                next = last.1 + Int32(last.0.len)
            }
            exitAt(insts.count, pcOffset: next)
        }
        w.op(W.end)             // loop
        w.op(W.end)             // $exit
        // Shared exit: write back registers, store pc, return the count.
        for r in 1..<32 where written[r] {
            w.get(BlockTranslator.lX)
            w.get(regLocal(r))
            w.store(W.i64store, align: 3, offset: UInt32(8 * r))
        }
        w.get(BlockTranslator.lExitCnt)
        w.get(BlockTranslator.lExitPC)
        w.op(W.end)             // function
    }

    /// Open the blocks of the forward targets in group g (see fwdGroup).
    mutating func openForward(_ g: Int) {
        for t in (fwdGroup[g] ?? []).sorted(by: >) {
            w.op(W.block); w.byte(W.void)
            ctl.append(.fwd(t))
        }
    }

    /// The dispatcher: runs translated blocks back to back while the jump cache
    /// knows the next pc. (JITContext*) -> instructions executed.
    static func dispatcherModule(hart: Int = 0) -> [UInt8] {
        let ctxBudget = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.budget)!)
        let ctxPC = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.pc)!)
        let ctxPriv = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.priv)!)
        let ctxCache = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.cache)!)
        let ctxX = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.x)!)
        let ctxR = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.rTLB)!)
        let ctxW = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.wTLB)!)
        let ctxStop = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.stop)!)
        let eFn = UInt32(MemoryLayout<JITCacheEntry>.offset(of: \JITCacheEntry.fn)!)
        let ePriv = UInt32(MemoryLayout<JITCacheEntry>.offset(of: \JITCacheEntry.priv)!)
        let eShift = Int32(MemoryLayout<JITCacheEntry>.stride.trailingZeroBitCount)
        // locals: 0 ctx | i32: 1 total, 2 limit, 3 entry, 4 n, 6 x, 7 read TLB,
        // 8 write TLB, 9 priv, 10 cache | i64: 5 pc
        var w = WasmWriter()
        let smp = WorkerSMP.control
        // With several workers: functions 4 dispatcher, 5 lock, 6 unlock (see below).
        if smp != nil { w.op(0x10); w.u32(6) }     // translated code runs without the lock
        w.get(0); w.load(W.i32load, align: 2, offset: ctxBudget); w.set(2)
        w.get(0); w.load(W.i64load, align: 3, offset: ctxPC); w.set(5)
        w.get(0); w.load(W.i32load, align: 2, offset: ctxX); w.set(6)
        w.get(0); w.load(W.i32load, align: 2, offset: ctxR); w.set(7)
        w.get(0); w.load(W.i32load, align: 2, offset: ctxW); w.set(8)
        w.get(0); w.load(W.i32load, align: 2, offset: ctxPriv); w.set(9)
        w.get(0); w.load(W.i32load, align: 2, offset: ctxCache); w.set(10)
        #if JITPROFILE
        // Count why the dispatcher returns (exitStats[10...13]).
        func count(_ k: UInt32, _ w: inout WasmWriter) {
            let ctxStats = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.exitStats)!)
            w.get(0); w.load(W.i32load, align: 2, offset: ctxStats)
            w.get(0); w.load(W.i32load, align: 2, offset: ctxStats)
            w.load(W.i64load, align: 3, offset: 8 * k); w.i64const(1); w.op(W.i64add)
            w.store(W.i64store, align: 3, offset: 8 * k)
        }
        #endif
        // Leaves the i32 "entry 3 is not pc's" (entry.pc != pc || entry.priv != priv).
        func differs(_ w: inout WasmWriter) {
            w.get(3); w.load(W.i64load, align: 3, offset: 0); w.get(5); w.op(W.i64ne)
            w.get(3); w.load(W.i32load, align: 2, offset: ePriv); w.get(9); w.op(W.i32ne)
            w.op(W.i32or)
        }
        w.op(W.block); w.byte(W.void)
        w.op(W.loop); w.byte(W.void)
        // entry = cache + ((pc >> 1) & (sets - 1)) << (shift + 1): the first of its set
        w.get(10)
        w.get(5); w.i64const(1); w.op(W.i64shrU); w.op(W.i32wrap)
        w.i32const(Int32(JITCache.sets - 1)); w.op(W.i32and)
        w.i32const(eShift + 1); w.op(W.i32shl)
        w.op(W.i32add)
        w.set(3)
        differs(&w)
        w.op(W.if_); w.byte(W.void)
        // Not the first entry: the second, or a miss.
        w.get(3); w.i32const(Int32(MemoryLayout<JITCacheEntry>.stride)); w.op(W.i32add); w.set(3)
        differs(&w)
        #if JITPROFILE
        w.op(W.if_); w.byte(W.void); count(10, &w); w.op(W.br); w.u32(3); w.op(W.end)
        #else
        w.op(W.brIf); w.u32(2)
        #endif
        w.op(W.end)
        // (n, pc) = call_indirect(entry.fn)(ctx, x, rTLB, wTLB, limit - total, pc)
        w.get(0); w.get(6); w.get(7); w.get(8)
        w.get(2); w.get(1); w.op(W.i32sub)
        w.get(5)
        w.get(3); w.load(W.i32load, align: 2, offset: eFn)
        w.op(0x11); w.u32(0); w.u32(0)          // call_indirect type 0, table 0
        w.set(5)
        w.tee(4)
        #if JITPROFILE
        let ctxCalls = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.calls)!)
        w.get(0); w.get(0); w.load(W.i64load, align: 3, offset: ctxCalls); w.i64const(1); w.op(W.i64add)
        w.store(W.i64store, align: 3, offset: ctxCalls)
        #endif
        #if JITPROFILE
        w.op(W.i32eqz); w.op(W.if_); w.byte(W.void); count(11, &w); w.op(W.br); w.u32(2); w.op(W.end)
        w.get(1); w.get(4); w.op(W.i32add); w.set(1)
        w.get(0); w.load(W.i32load, align: 2, offset: ctxStop)
        w.op(W.if_); w.byte(W.void); count(12, &w); w.op(W.br); w.u32(2); w.op(W.end)
        w.get(1); w.get(2); w.op(W.i32ltS)
        w.op(W.brIf); w.u32(0)
        count(13, &w)
        #else
        w.op(W.i32eqz); w.op(W.brIf); w.u32(1)  // no progress: back to the interpreter
        w.get(1); w.get(4); w.op(W.i32add); w.set(1)
        w.get(0); w.load(W.i32load, align: 2, offset: ctxStop)
        w.op(W.brIf); w.u32(1)                  // jitStep asked to stop
        w.get(1); w.get(2); w.op(W.i32ltS)
        w.op(W.brIf); w.u32(0)                  // budget left: next block
        #endif
        w.op(W.end)                             // loop
        w.op(W.end)                             // block
        w.get(0); w.get(5); w.store(W.i64store, align: 3, offset: ctxPC)
        if smp != nil { w.op(0x10); w.u32(5) }     // back to Swift: take the lock
        w.get(1)
        w.op(W.end)

        var m = WasmWriter()
        m.bytes = [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]
        var body = WasmWriter()
        body.u32(3)
        body.u32(4); body.byte(W.i32)
        body.u32(1); body.byte(W.i64)
        body.u32(5); body.byte(W.i32)
        body.bytes += w.bytes
        // tlb_slow(address, TLB entry, size | write << 12) -> host address, or
        // 0 when the emulator must do the access: the part of the TLB lookup
        // that translated blocks leave out (see tlbLookup).
        func tlbSlow(call tlbFn: UInt32) -> [UInt8] {
            let tlbHost = UInt32(MemoryLayout<TLBEntry>.offset(of: \TLBEntry.host)!)
            let tlbWay = UInt32(MemoryLayout<TLBEntry>.stride)
            var f = WasmWriter()
            f.u32(0)
            // Crossing into the next page: the interpreter assembles it.
            f.get(0); f.op(W.i32wrap); f.i32const(0xFFF); f.op(W.i32and)
            f.get(2); f.i32const(0xFFF); f.op(W.i32and); f.op(W.i32add)
            f.i32const(4096); f.op(0x4B)                               // i32.gt_u
            f.op(W.if_); f.byte(W.void); f.i32const(0); f.op(W.ret); f.op(W.end)
            // The second entry of the page's group.
            f.get(1); f.load(W.i64load, align: 3, offset: tlbWay)
            f.get(0); f.i64const(12); f.op(W.i64shrU); f.op(W.i64eq)
            f.op(W.if_); f.byte(W.void)
            f.get(1); f.load(W.i32load, align: 2, offset: tlbWay + tlbHost)
            f.get(0); f.op(W.i32wrap); f.i32const(0xFFF); f.op(W.i32and); f.op(W.i32add)
            f.op(W.ret)
            f.op(W.end)
            // A miss: the emulator fills an entry.
            f.get(0); f.get(2); f.i32const(12); f.op(W.i32shrU); f.i32const(0); f.i32const(0)
            f.op(0x10); f.u32(tlbFn)
            f.op(W.end)
            return f.bytes
        }
        let slowType: [UInt8] = [0x60, 0x03, W.i64, W.i32, W.i32, 0x01, W.i32]
        let helperType: [UInt8] = [0x60, 0x04, W.i64, W.i32, W.i32, W.i32, 0x01, W.i32]
        let timeType: [UInt8] = [0x60, 0x00, 0x01, W.i64]
        let clockType: [UInt8] = [0x60, 0x00, 0x01, 0x7C]               // host_clock: () -> f64
        // time() -> mtime (10 MHz) from the host's clock, as Machine.mtime
        // computes it (no lock needed: the host's clock never goes back).
        func timeFn(call clockFn: UInt32) -> [UInt8] {
            var f = WasmWriter()
            f.u32(0)
            f.op(0x10); f.u32(clockFn)
            f.op(0xFC); f.u32(0x07)                                       // i64.trunc_sat_f64_u
            f.i64const(Int64(bitPattern: clockBase)); f.op(0x7D)        // i64.sub
            f.i64const(100); f.op(0x80)                                   // i64.div_u
            f.op(W.end)
            return f.bytes
        }
        // (Joined by a function, not by `+`: long chains of `+` and array
        // literals take some compilers too long to type-check.)
        func joined(_ parts: [UInt8]...) -> [UInt8] {
            var r: [UInt8] = []
            for p in parts { r.append(contentsOf: p) }
            return r
        }
        let dispatcherType: [UInt8] = [0x60, 0x01, W.i32, 0x01, W.i32]
        func importFn(_ imp: inout WasmWriter, _ name: String, type: UInt32) {
            imp.u32(3); imp.bytes += Array("env".utf8)
            imp.u32(UInt32(name.utf8.count)); imp.bytes += Array(name.utf8)
            imp.byte(0x00); imp.u32(type)
        }
        guard let control = smp else {
            // Types: 0 blocks, 1 the dispatcher (JITContext*) -> instructions
            // run, 2 jit_tlb, 3 tlb_slow, 4 time, 5 host_clock. Functions:
            // 0 jit_tlb, 1 host_clock, 2 dispatcher, 3 tlb_slow, 4 time.
            m.section(1, joined([0x06], blockType, dispatcherType, helperType, slowType, timeType, clockType))
            var imp = WasmWriter()
            imp.u32(4)
            memoryImport(&imp)
            imp.u32(3); imp.bytes += Array("env".utf8)
            imp.u32(5); imp.bytes += Array("table".utf8)
            imp.byte(0x01); imp.byte(0x70); imp.byte(0x00); imp.u32(0)   // funcref table, min 0
            importFn(&imp, "jit_tlb", type: 2)
            importFn(&imp, "host_clock", type: 5)
            m.section(2, imp.bytes)
            m.section(3, [0x03, 0x01, 0x03, 0x04])
            var exp = WasmWriter()
            exp.u32(3)
            for (name, fn) in [("f0", 2), ("tlb_slow", 3), ("time", 4)] {
                exp.u32(UInt32(name.utf8.count)); exp.bytes += Array(name.utf8)
                exp.byte(0x00); exp.u32(UInt32(fn))
            }
            m.section(7, exp.bytes)
            var code = WasmWriter()
            code.u32(3)
            code.u32(UInt32(body.bytes.count))
            code.bytes += body.bytes
            let slow = tlbSlow(call: 0)
            code.u32(UInt32(slow.count)); code.bytes += slow
            let time = timeFn(call: 1)
            code.u32(UInt32(time.count)); code.bytes += time
            m.section(10, code.bytes)
            return m.bytes
        }
        // Several workers: the module also holds the global lock (see WorkerSMP)
        // and wrappers of jit_tlb, jit_step and jit_fp that take it around the
        // call, for the translated blocks of this worker.
        // Types: 0 blocks, 1 dispatcher, 2 helpers (i64, i32, i32, i32) -> i32, 3 () -> (),
        // 4 tlb_slow, 5 time, 6 host_clock.
        let voidType: [UInt8] = [0x60, 0x00, 0x00]
        m.section(1, joined([0x07], blockType, dispatcherType, helperType, voidType, slowType, timeType, clockType))
        var imp = WasmWriter()
        imp.u32(6)
        memoryImport(&imp)
        imp.u32(3); imp.bytes += Array("env".utf8)
        imp.u32(5); imp.bytes += Array("table".utf8)
        imp.byte(0x01); imp.byte(0x70); imp.byte(0x00); imp.u32(0)
        for name in ["jit_tlb", "jit_step", "jit_fp"] {      // functions 0, 1, 2: the emulator's
            importFn(&imp, name, type: 2)
        }
        importFn(&imp, "host_clock", type: 6)                   // function 3
        m.section(2, imp.bytes)
        // 4 dispatcher, 5 lock, 6 unlock, 7...9 wrappers, 10 tlb_slow, 11 time
        m.section(3, [0x08, 0x01, 0x03, 0x03, 0x02, 0x02, 0x02, 0x04, 0x05])
        var exp = WasmWriter()
        exp.u32(6)
        for (name, fn) in [("f0", 4), ("w_tlb", 7), ("w_step", 8), ("w_fp", 9), ("tlb_slow", 10), ("time", 11)] {
            exp.u32(UInt32(name.utf8.count)); exp.bytes += Array(name.utf8)
            exp.byte(0x00); exp.u32(UInt32(fn))
        }
        m.section(7, exp.bytes)
        let gil = Int32(bitPattern: UInt32(truncatingIfNeeded: UInt(bitPattern: control)))
        let owner = gil &+ 4
        // The lock is a ticket lock (see WorkerSMP): take a ticket, wait until
        // it is served (spin a while, then sleep in steps of 2 ms at most).
        let serving = UInt32(4 * WorkerSMP.servingIndex), sleepers = UInt32(4 * WorkerSMP.sleepersIndex)
        func atomic(_ w: inout WasmWriter, _ op: UInt32, offset: UInt32) {
            w.op(0xFE); w.u32(op); w.u32(2); w.u32(offset)
        }
        var lk = WasmWriter()
        lk.u32(1); lk.u32(3); lk.byte(W.i32)                       // locals 0 ticket, 1 spins, 2 served
        // Statistics (see WorkerSMP.control), counted holding the lock.
        let stats = gil &+ Int32(4 * WorkerSMP.wakeIndex(hart))
        func acquired(_ w: inout WasmWriter, _ kind: Int) {
            w.i32const(owner); w.i32const(Int32(hart)); atomic(&w, 0x17, offset: 0)       // i32.atomic.store
            for k in 1...kind {
                w.i32const(stats); w.i32const(stats); w.load(W.i32load, align: 2, offset: UInt32(4 * k))
                w.i32const(1); w.op(W.i32add); w.store(W.i32store, align: 2, offset: UInt32(4 * k))
            }
            w.op(W.ret)
        }
        func isServed(_ w: inout WasmWriter, keep: Bool) {
            w.i32const(gil); atomic(&w, 0x10, offset: serving)                             // i32.atomic.load
            if keep { w.tee(2) }
            w.get(0); w.op(W.i32eq)
        }
        lk.i32const(gil); lk.i32const(1); atomic(&lk, 0x1E, offset: 0); lk.set(0)       // i32.atomic.rmw.add
        isServed(&lk, keep: false)
        lk.op(W.if_); lk.byte(W.void); acquired(&lk, 1); lk.op(W.end)
        lk.i32const(20000); lk.set(1)
        lk.op(W.loop); lk.byte(W.void)
        isServed(&lk, keep: false)
        lk.op(W.if_); lk.byte(W.void); acquired(&lk, 2); lk.op(W.end)
        lk.get(1); lk.i32const(1); lk.op(W.i32sub); lk.tee(1)
        lk.op(W.brIf); lk.u32(0)
        lk.op(W.end)
        lk.op(W.loop); lk.byte(W.void)
        isServed(&lk, keep: true)
        lk.op(W.if_); lk.byte(W.void); acquired(&lk, 3); lk.op(W.end)
        lk.i32const(gil); lk.i32const(1); atomic(&lk, 0x1E, offset: sleepers); lk.op(W.drop)
        lk.i32const(gil); lk.get(2); lk.i64const(2_000_000)
        atomic(&lk, 0x01, offset: serving); lk.op(W.drop)                                // memory.atomic.wait32
        lk.i32const(gil); lk.i32const(1); atomic(&lk, 0x25, offset: sleepers); lk.op(W.drop)   // i32.atomic.rmw.sub
        lk.op(W.br); lk.u32(0)
        lk.op(W.end)
        lk.op(W.end)
        // unlock: serve the next ticket; wake the sleepers (each checks its ticket).
        var ul = WasmWriter()
        ul.u32(0)
        ul.i32const(gil); ul.i32const(1); atomic(&ul, 0x1E, offset: serving); ul.op(W.drop)
        ul.i32const(gil); atomic(&ul, 0x10, offset: sleepers)
        ul.op(W.if_); ul.byte(W.void)
        ul.i32const(gil); ul.i32const(-1); atomic(&ul, 0x00, offset: serving); ul.op(W.drop)  // memory.atomic.notify
        ul.op(W.end)
        ul.op(W.end)
        var code = WasmWriter()
        code.u32(8)
        code.u32(UInt32(body.bytes.count)); code.bytes += body.bytes
        code.u32(UInt32(lk.bytes.count)); code.bytes += lk.bytes
        code.u32(UInt32(ul.bytes.count)); code.bytes += ul.bytes
        for fn in 0..<3 {
            var wr = WasmWriter()
            wr.u32(1); wr.u32(1); wr.byte(W.i32)                   // local 4: result
            wr.op(0x10); wr.u32(5)
            wr.i32const(stats); wr.i32const(stats); wr.load(W.i32load, align: 2, offset: UInt32(16 + 4 * fn))
            wr.i32const(1); wr.op(W.i32add); wr.store(W.i32store, align: 2, offset: UInt32(16 + 4 * fn))
            wr.get(0); wr.get(1); wr.get(2); wr.get(3)
            wr.op(0x10); wr.u32(UInt32(fn))
            wr.set(4)
            if fn == 0 {
                // TLB fills that failed (page fault, MMIO, store to a code page).
                wr.get(4); wr.op(W.i32eqz)
                wr.op(W.if_); wr.byte(W.void)
                wr.i32const(stats); wr.i32const(stats); wr.load(W.i32load, align: 2, offset: 28)
                wr.i32const(1); wr.op(W.i32add); wr.store(W.i32store, align: 2, offset: 28)
                wr.op(W.end)
            }
            wr.op(0x10); wr.u32(6)
            wr.get(4)
            wr.op(W.end)
            code.u32(UInt32(wr.bytes.count)); code.bytes += wr.bytes
        }
        let slow = tlbSlow(call: 7)          // through w_tlb, which takes the lock
        code.u32(UInt32(slow.count)); code.bytes += slow
        let time = timeFn(call: 3)
        code.u32(UInt32(time.count)); code.bytes += time
        m.section(10, code.bytes)
        return m.bytes
    }

    // MARK: Instructions

    mutating func binop(_ d: DInst, _ op: UInt8) {
        readReg(Int(d.rs1)); readReg(Int(d.rs2)); w.op(op); writeReg(Int(d.rd))
    }

    mutating func immop(_ d: DInst, _ op: UInt8) {
        if op == W.i64add && (d.rs1 == 0 || d.imm == 0) {
            // li / mv
            if d.rs1 == 0 { w.i64const(Int64(d.imm)) } else { readReg(Int(d.rs1)) }
            writeReg(Int(d.rd))
            return
        }
        readReg(Int(d.rs1)); w.i64const(Int64(d.imm)); w.op(op); writeReg(Int(d.rd))
    }

    /// 32-bit operation on the low halves, sign-extended to 64 bits.
    mutating func wop(_ d: DInst, _ op: UInt8, imm: Bool) {
        readReg(Int(d.rs1)); w.op(W.i32wrap)
        if imm { w.i32const(d.imm) } else { readReg(Int(d.rs2)); w.op(W.i32wrap) }
        w.op(op)
        w.op(W.i64extendS)
        writeReg(Int(d.rd))
    }

    mutating func setcc(_ d: DInst, _ op: UInt8, imm: Bool) {
        readReg(Int(d.rs1))
        if imm { w.i64const(Int64(d.imm)) } else { readReg(Int(d.rs2)) }
        w.op(op)
        w.op(W.i64extendU)
        writeReg(Int(d.rd))
    }

    /// Conditional branch: leaves the block (or loops) when taken.
    mutating func branch(_ d: DInst, index: Int, off: Int32, _ op: UInt8) {
        readReg(Int(d.rs1)); readReg(Int(d.rs2)); w.op(op)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        if let target = forward[index] {
            branchForward(from: index, to: target)
        } else if off + d.imm == 0 && baseSpace[index] {
            loopBack(index)
        } else if let i = innerBack[index] {
            innerLoopBack(from: index, to: i)
        } else if let sp = sidePaths[index] {
            emitSide(sp, from: index)
        } else {
            exitKind = 1
            exitAt(index + 1, pcOffset: off + d.imm)
        }
        loopDepth -= 1
        w.op(W.end)
    }

    /// The taken path of branch `b`, inline (see SidePath).
    mutating func emitSide(_ sp: SidePath, from b: Int) {
        let L = BlockTranslator.self
        for (k, item) in sp.insts.enumerated() {
            let (d, off) = item
            let cnt = b + 1 + k
            if L.isBranch(d.op) {
                readReg(Int(d.rs1)); readReg(Int(d.rs2))
                switch d.op {
                case .beq, .beqC: w.op(W.i64eq)
                case .bne, .bneC: w.op(W.i64ne)
                case .blt: w.op(W.i64ltS)
                case .bge: w.op(W.i64geS)
                case .bltu: w.op(W.i64ltU)
                default: w.op(W.i64geU)
                }
                w.op(W.if_); w.byte(W.void)
                loopDepth += 1
                switch sp.branchEnds[k] {
                case .loop?:
                    loopBack(count: cnt + 1)
                case .merge(let m)?:
                    addSkip(m - (cnt + 1))
                    w.op(W.br); w.u32(depth(.fwd(m)))
                default:
                    exitKind = 1
                    exitAt(cnt + 1, pcOffset: off + d.imm)
                }
                loopDepth -= 1
                w.op(W.end)
            } else if d.op == .jal || d.op == .jalr {
                // A jump within the path (j) or the final return: no code here.
            } else {
                emit(d, index: -1, off: off, count: cnt)
            }
        }
        let total = b + 1 + sp.insts.count
        switch sp.end {
        case .merge(let m):
            addSkip(m - total)
            w.op(W.br); w.u32(depth(.fwd(m)))
        case .loop:
            loopBack(count: total)
        case .ret(let local, let offCont, let m):
            readReg(1); w.i64const(-2); w.op(W.i64and); w.set(L.lA)
            w.get(L.lA); w.get(lRetBase + local); w.op(W.i64ne)
            w.op(W.if_); w.byte(W.void)
            loopDepth += 1
            exitKind = 5
            exit(count: total) { w in w.get(L.lA) }
            loopDepth -= 1
            w.op(W.end)
            w.get(L.lA); w.i64const(Int64(offCont)); w.op(W.i64sub); w.set(L.lPC)
            addSkip(m - total)
            w.op(W.br); w.u32(depth(.fwd(m)))
        }
    }

    mutating func addSkip(_ n: Int) {
        if n == 0 { return }
        w.get(lSkip); w.i64const(Int64(n)); w.op(W.i64add); w.set(lSkip)
    }

    /// Software TLB lookup for `addr` (in lAddr). Leaves the block before this
    /// instruction on a miss it cannot fill or when the access crosses into
    /// the next page (misaligned accesses inside a page are done directly);
    /// afterwards lHost holds the host address.
    mutating func tlb(write: Bool, size: Int, index: Int, off: Int32, base: Int = 0) {
        let L = BlockTranslator.self
        let k = write ? 1 : 0
        if base > 0 && base < 32 && pageVP[2 * base + k] != 0 {
            // Same page as the last access through this register: no lookup.
            // pageVP holds the page's virtual address, pageHost its host address.
            let vb = pageVP[2 * base + k], hp = pageHost[2 * base + k]
            w.get(L.lAddr); w.get(vb); w.op(W.i64sub); w.tee(L.lB)
            w.i64const(Int64(4096 - size)); w.op(W.i64gtU)
            w.op(W.if_); w.byte(W.void)
            loopDepth += 1
            tlbLookup(write: write, size: size, index: index, off: off)
            loopDepth -= 1
            w.get(L.lAddr); w.i64const(-4096); w.op(W.i64and); w.set(vb)
            w.get(L.lHost); w.get(L.lAddr); w.op(W.i32wrap); w.i32const(0xFFF); w.op(W.i32and); w.op(W.i32sub)
            w.set(hp)
            w.op(W.else_)
            w.get(hp); w.get(L.lB); w.op(W.i32wrap); w.op(W.i32add); w.set(L.lHost)
            w.op(W.end)
            return
        }
        tlbLookup(write: write, size: size, index: index, off: off)
    }

    /// Software TLB lookup of lAddr into lHost: the first entry of the page's
    /// group inline, the rest (second entry, filling the entry, accesses that
    /// cross into the next page) in the dispatcher's tlb_slow. Leaves the
    /// block when the emulator must do the access.
    mutating func tlbLookup(write: Bool, size: Int, index: Int, off: Int32) {
        let L = BlockTranslator.self
        // entry = tlb + (((addr >> 11) & (size - 2)) << shift): the first of
        // the page's group (Hart.tlbIndex)
        w.get(write ? L.lWT : L.lRT)
        w.get(L.lAddr); w.i64const(11); w.op(W.i64shrU)
        w.op(W.i32wrap); w.i32const(Int32(Hart.tlbSize - 2)); w.op(W.i32and)
        w.i32const(tlbShift); w.op(W.i32shl)
        w.op(W.i32add)
        w.tee(L.lHost)
        w.load(W.i64load, align: 3, offset: 0)
        // The entry holds the page of the access's last byte: the access is
        // within that page (an entry never holds the next page).
        w.get(L.lAddr)
        if size > 1 { w.i64const(Int64(size - 1)); w.op(W.i64add) }
        w.i64const(12); w.op(W.i64shrU)
        w.op(W.i64eq)
        w.op(W.if_); w.byte(W.i32)
        // host = entry.host + (addr & 0xFFF)
        w.get(L.lHost); w.load(W.i32load, align: 2, offset: tlbHost)
        w.get(L.lAddr); w.op(W.i32wrap); w.i32const(0xFFF); w.op(W.i32and)
        w.op(W.i32add)
        w.op(W.else_)
        loopDepth += 1
        w.get(L.lAddr); w.get(L.lHost); w.i32const(Int32(size | (write ? 0x1000 : 0)))
        w.op(0x10); w.u32(BlockTranslator.fnTLBSlow)       // call $jit_tlbslow
        w.tee(L.lHost)
        w.op(W.i32eqz)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        exitKind = 7
        exitAt(index, pcOffset: off)
        loopDepth -= 1
        w.op(W.end)
        w.get(L.lHost)
        loopDepth -= 1
        w.op(W.end)
        w.set(L.lHost)
    }

    mutating func address(_ d: DInst) {
        readReg(Int(d.rs1)); w.i64const(Int64(d.imm)); w.op(W.i64add); w.set(BlockTranslator.lAddr)
    }

    /// Push the host address for the access of d (instruction `index`, at
    /// offset `off`) and return the immediate offset for the load / store.
    mutating func memAddr(_ d: DInst, index: Int, off: Int32, size: Int, write: Bool) -> UInt32 {
        let L = BlockTranslator.self
        let k = write ? 1 : 0
        let r = Int(d.rs1)
        let pos = curIndex
        let leader = pos >= 0 && pos < groupLeader.count ? groupLeader[pos] : -1
        if leader < 0 {
            address(d)
            tlb(write: write, size: size, index: index, off: off, base: r)
            w.get(L.lHost)
            return 0
        }
        let gh = groupHost[2 * r + k]
        if leader == pos {
            // First access of the group: one check for the whole offset range.
            let lo = groupMin[pos], span = Int(groupSpan[pos])
            let vb = pageVP[2 * r + k], hp = pageHost[2 * r + k]
            let delta = Int32(d.imm - lo)
            readReg(r); w.i64const(Int64(lo)); w.op(W.i64add); w.set(L.lAddr)
            w.get(L.lAddr); w.get(vb); w.op(W.i64sub); w.tee(L.lB)
            w.i64const(Int64(4096 - span)); w.op(W.i64gtU)
            w.op(W.if_); w.byte(W.i32)
            loopDepth += 1
            w.get(L.lAddr); w.op(W.i32wrap); w.i32const(0xFFF); w.op(W.i32and)
            w.i32const(Int32(4096 - span)); w.op(0x4B)                  // i32.gt_u
            w.op(W.if_); w.byte(W.i32)
            loopDepth += 1
            // The range crosses into the next page: this access alone, and
            // the rest of the group leaves the block (gh = 0).
            w.i32const(0); w.set(gh)
            address(d)
            tlbLookup(write: write, size: size, index: index, off: off)
            w.get(L.lHost)
            w.op(W.else_)
            tlbLookup(write: write, size: span, index: index, off: off)
            w.get(L.lAddr); w.i64const(-4096); w.op(W.i64and); w.set(vb)
            w.get(L.lHost); w.get(L.lAddr); w.op(W.i32wrap); w.i32const(0xFFF); w.op(W.i32and); w.op(W.i32sub)
            w.set(hp)
            w.get(L.lHost); w.tee(gh)
            w.i32const(delta); w.op(W.i32add)
            loopDepth -= 1
            w.op(W.end)
            w.op(W.else_)
            w.get(hp); w.get(L.lB); w.op(W.i32wrap); w.op(W.i32add); w.tee(gh)
            w.i32const(delta); w.op(W.i32add)
            loopDepth -= 1
            w.op(W.end)
            return 0
        }
        // Later access of the group: leave if the group's range crossed a
        // page (rare; the leader made progress).
        w.get(gh); w.op(W.i32eqz)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        exitKind = 7
        exitAt(index, pcOffset: off)
        loopDepth -= 1
        w.op(W.end)
        w.get(gh)
        return UInt32(d.imm - groupMin[leader])
    }

    mutating func loadOp(_ d: DInst, index: Int, off: Int32, size: Int, _ opcode: UInt8, align: UInt32) {
        let o = memAddr(d, index: index, off: off, size: size, write: false)
        w.load(opcode, align: align, offset: o)
        writeReg(Int(d.rd))
    }

    mutating func storeOp(_ d: DInst, index: Int, off: Int32, size: Int, _ opcode: UInt8, align: UInt32) {
        let o = memAddr(d, index: index, off: off, size: size, write: true)
        readReg(Int(d.rs2))
        w.store(opcode, align: align, offset: o)
    }

    // MARK: Floating point

    /// Floating-point register r (in Hart.f) onto the stack.
    mutating func readF(_ r: Int) {
        w.i32const(0); w.load(W.i64load, align: 3, offset: fRegs + UInt32(8 * r))
    }

    /// Store the value on the stack into floating-point register r; the
    /// address (i32 0) must have been pushed before the value.
    mutating func storeF(_ r: Int) {
        w.store(W.i64store, align: 3, offset: fRegs + UInt32(8 * r))
    }

    /// Floating-point loads, stores, sign injection and moves.
    mutating func emitFP(_ d: DInst, index: Int, off: Int32) {
        let L = BlockTranslator.self
        let sign = Int64.min
        switch d.op {
        case .fld, .fldC, .flw:
            let wide = d.op != .flw
            let o = memAddr(d, index: index, off: off, size: wide ? 8 : 4, write: false)
            w.set(L.lHost)
            w.i32const(0)
            w.get(L.lHost)
            if wide {
                w.load(W.i64load, align: 3, offset: o)
            } else {
                w.load(W.i64load32u, align: 2, offset: o)
                w.i64const(Int64(bitPattern: 0xFFFF_FFFF_0000_0000)); w.op(W.i64or)
            }
            storeF(Int(d.rd))
        case .fsd, .fsdC, .fsw:
            let wide = d.op != .fsw
            let o = memAddr(d, index: index, off: off, size: wide ? 8 : 4, write: true)
            readF(Int(d.rs2))
            if wide { w.store(W.i64store, align: 3, offset: o) } else { w.store(W.i64store32, align: 2, offset: o) }
        case .fsgnjd, .fsgnjnd, .fsgnjxd:
            w.i32const(0)
            if d.op == .fsgnjxd {
                readF(Int(d.rs1))
                readF(Int(d.rs2)); w.i64const(sign); w.op(W.i64and)
                w.op(W.i64xor)
            } else {
                readF(Int(d.rs1)); w.i64const(Int64.max); w.op(W.i64and)
                readF(Int(d.rs2))
                if d.op == .fsgnjnd { w.i64const(-1); w.op(W.i64xor) }
                w.i64const(sign); w.op(W.i64and)
                w.op(W.i64or)
            }
            storeF(Int(d.rd))
        case .fmvxd:
            readF(Int(d.rs1)); writeReg(Int(d.rd))
        default: // .fmvdx
            w.i32const(0); readReg(Int(d.rs1)); storeF(Int(d.rd))
        }
    }

    /// Double-precision arithmetic translated inline (round to nearest even;
    /// anything unusual goes through Hart.jitFP).
    static func inlineArith(_ d: DInst) -> Bool {
        switch d.op {
        case .faddd, .fsubd, .fmuld, .fmaddd, .fmsubd, .fnmsubd, .fnmaddd:
            return d.rm == 0 || d.rm == 7
        default:
            return false
        }
    }

    /// fcvt.d.w / fcvt.d.wu / fcvt.d.l / fcvt.d.lu with a valid static
    /// rounding mode (or the dynamic one): translated inline by emitConvert.
    static func inlineConvert(_ d: DInst) -> Bool {
        guard d.op == .legacy, d.len == 4, d.raw & 0x7F == 0x53, d.raw >> 25 == 0x69 else { return false }
        let rm = (d.raw >> 12) & 7
        return (d.raw >> 20) & 31 <= 3 && rm != 5 && rm != 6
    }

    /// Integer to double conversions that are exact (all 32-bit values,
    /// 64-bit ones within ±2^53): the rounding mode does not matter and no
    /// flag is raised. Others go through Hart.jitFP.
    mutating func emitConvert(_ d: DInst, index: Int, off: Int32) {
        let rs1 = Int((d.raw >> 15) & 31), rd = Int((d.raw >> 7) & 31)
        let kind = (d.raw >> 20) & 31          // 0 w, 1 wu, 2 l, 3 lu
        w.op(W.block); w.byte(W.void)          // $done
        w.op(W.block); w.byte(W.void)          // $slow
        if (d.raw >> 12) & 7 == 7 {
            // Dynamic rounding mode: frm must hold a valid one.
            w.i32const(0); w.load(W.i64load, align: 3, offset: frmAddr); w.i64const(5); w.op(W.i64geU)
            w.op(W.brIf); w.u32(0)
        }
        if kind >= 2 {
            readReg(rs1)
            if kind == 2 { w.i64const(1 << 53); w.op(W.i64add) }
            w.i64const(kind == 2 ? 1 << 54 : 1 << 53); w.op(W.i64gtU)
            w.op(W.brIf); w.u32(0)
        }
        w.i32const(0)
        readReg(rs1)
        switch kind {
        case 0: w.op(W.i32wrap); w.op(0xB7)    // f64.convert_i32_s
        case 1: w.op(W.i32wrap); w.op(0xB8)    // f64.convert_i32_u
        case 2: w.op(0xB9)                      // f64.convert_i64_s
        default: w.op(0xBA)                     // f64.convert_i64_u
        }
        w.op(0xBD); storeF(rd)                  // i64.reinterpret_f64
        w.op(W.br); w.u32(1)                   // $done
        w.op(W.end)                            // $slow
        loopDepth += 1
        fpStep(d, index: index, off: off)
        loopDepth -= 1
        w.op(W.end)                            // $done
    }

    mutating func f64const(_ v: Double) {
        w.op(0x44)
        var b = v.bitPattern
        for _ in 0..<8 { w.byte(UInt8(b & 0xFF)); b >>= 8 }
    }

    /// f64 value of floating-point register r onto the stack.
    mutating func readFD(_ r: Int) {
        w.i32const(0); w.load(0x2B, align: 3, offset: fRegs + UInt32(8 * r))
    }

    /// Leave the inline path (to the helper) unless the f64 in local l has an
    /// exponent field in [lo, lo + span).
    mutating func exponentCheck(_ l: UInt32, lo: Int32, span: Int32, depth: UInt32) {
        w.get(l); w.op(0xBD); w.i64const(52); w.op(W.i64shrU); w.op(W.i32wrap)
        w.i32const(0x7FF); w.op(W.i32and)
        w.i32const(lo); w.op(W.i32sub); w.i32const(span); w.op(0x4F)     // i32.ge_u
        w.op(W.brIf); w.u32(depth)
    }

    /// (p, pe) = exact product of locals a and b (see exactProduct).
    mutating func exactProduct(_ a: UInt32, _ b: UInt32, p: UInt32, pe: UInt32, t: UInt32) {
        let ah = t, al = t + 1, bh = t + 2, bl = t + 3
        w.get(a); w.get(b); w.op(0xA2); w.set(p)
        for (x, h, l) in [(a, ah, al), (b, bh, bl)] {
            f64const(134217729.0); w.get(x); w.op(0xA2); w.tee(h)            // tx
            w.get(h); w.get(x); w.op(0xA1); w.op(0xA1); w.set(h)              // h = tx - (tx - x)
            w.get(x); w.get(h); w.op(0xA1); w.set(l)                          // l = x - h
        }
        // pe = ((ah*bh - p) + ah*bl + al*bh) + al*bl
        w.get(ah); w.get(bh); w.op(0xA2); w.get(p); w.op(0xA1)
        w.get(ah); w.get(bl); w.op(0xA2); w.op(0xA0)
        w.get(al); w.get(bh); w.op(0xA2); w.op(0xA0)
        w.get(al); w.get(bl); w.op(0xA2); w.op(0xA0)
        w.set(pe)
    }

    /// Pushes 1 when the f64 in local l is finite (not infinity or NaN).
    mutating func isFinite(_ l: UInt32) {
        w.get(l); w.op(0xBD); w.i64const(0x7FF0_0000_0000_0000); w.op(W.i64and)
        w.i64const(0x7FF0_0000_0000_0000); w.op(W.i64ne)
    }

    /// Pushes 1 when the f64 in local l is +0 or -0.
    mutating func isZero(_ l: UInt32) {
        w.get(l); w.op(0xBD); w.i64const(Int64.max); w.op(W.i64and); w.op(W.i64eqz)
    }

    /// Inside emitArith's $slow block: when a or b is zero and the other
    /// finite (and the addend finite), the product is an exact zero and the
    /// result a * b (+ c) is exact: store it to rd and leave to $done.
    mutating func zeroProduct(_ a: UInt32, _ b: UInt32, addend c: UInt32?, rd: Int) {
        isZero(a); isFinite(b); w.op(W.i32and)
        isZero(b); isFinite(a); w.op(W.i32and)
        w.op(W.i32or)
        if let c = c { isFinite(c); w.op(W.i32and) }
        w.op(W.if_); w.byte(W.void)
        w.i32const(0)
        w.get(a); w.get(b); w.op(0xA2)                                          // f64.mul (exact ±0)
        if let c = c { w.get(c); w.op(0xA0) }                                  // f64.add
        w.op(0xBD); storeF(rd)
        w.op(W.br); w.u32(2)                                                    // $done
        w.op(W.end)
    }

    /// fflags |= NX when the f64 in local l is not zero.
    mutating func inexactIf(_ l: UInt32) {
        w.get(l); f64const(0); w.op(0x62)                                       // f64.ne
        w.op(W.if_); w.byte(W.void)
        w.i32const(0)
        w.i32const(0); w.load(W.i64load, align: 3, offset: fflagsAddr); w.i64const(1); w.op(W.i64or)
        w.store(W.i64store, align: 3, offset: fflagsAddr)
        w.op(W.end)
    }

    /// Inline faddd / fsubd / fmuld / fused multiply-add (double).
    mutating func emitArith(_ d: DInst, index: Int, off: Int32) {
        let A = lF64, B = lF64 + 1, C = lF64 + 2, R = lF64 + 3, P = lF64 + 4, PE = lF64 + 5
        let T = lF64 + 6, U = lF64 + 7, V = lF64 + 8, E = lF64 + 10
        w.op(W.block); w.byte(W.void)          // $done
        w.op(W.block); w.byte(W.void)          // $slow
        if d.rm == 7 {
            w.i32const(0); w.load(W.i64load, align: 3, offset: frmAddr); w.op(W.i64eqz); w.op(W.i32eqz)
            w.op(W.brIf); w.u32(0)
        }
        readFD(Int(d.rs1)); w.set(A)
        readFD(Int(d.rs2)); w.set(B)
        switch d.op {
        case .faddd, .fsubd:
            w.get(A); w.get(B); w.op(d.op == .faddd ? 0xA0 : 0xA1); w.set(R)
            // Not finite (NaN, infinity, overflow): helper.
            w.get(R); w.op(0xBD); w.i64const(0x7FF0_0000_0000_0000); w.op(W.i64and)
            w.i64const(0x7FF0_0000_0000_0000); w.op(W.i64eq); w.op(W.brIf); w.u32(0)
            if d.op == .fsubd { w.get(B); w.op(0x9A); w.set(B) }               // a - b = a + (-b)
            // Rounding error (TwoSum): bb = r - a; e = (a - (r - bb)) + (b - bb)
            w.get(R); w.get(A); w.op(0xA1); w.set(T)
            w.get(A); w.get(R); w.get(T); w.op(0xA1); w.op(0xA1)
            w.get(B); w.get(T); w.op(0xA1); w.op(0xA0); w.set(E)
            inexactIf(E)
        case .fmuld:
            zeroProduct(A, B, addend: nil, rd: Int(d.rd))
            exponentCheck(A, lo: 1023 - 449, span: 898, depth: 0)
            exponentCheck(B, lo: 1023 - 449, span: 898, depth: 0)
            exactProduct(A, B, p: R, pe: PE, t: T)
            inexactIf(PE)
        default: // fused multiply-add family
            readFD(Int(d.aux)); w.set(C)
            if d.op == .fnmsubd || d.op == .fnmaddd { w.get(A); w.op(0x9A); w.set(A) }
            if d.op == .fmsubd || d.op == .fnmaddd { w.get(C); w.op(0x9A); w.set(C) }
            zeroProduct(A, B, addend: C, rd: Int(d.rd))
            exponentCheck(A, lo: 1023 - 449, span: 898, depth: 0)
            exponentCheck(B, lo: 1023 - 449, span: 898, depth: 0)
            // c must be zero or in range
            w.get(C); w.op(0xBD); w.i64const(Int64.max); w.op(W.i64and); w.op(W.i64eqz)
            w.op(W.if_); w.byte(W.void)
            w.op(W.else_)
            exponentCheck(C, lo: 1023 - 899, span: 1898, depth: 1)
            w.op(W.end)
            // Emulated FMA (see Hart.fmaD).
            exactProduct(A, B, p: P, pe: PE, t: T)
            let TH = A, TL = B                                                  // a, b no longer needed
            w.get(C); w.get(P); w.op(0xA0); w.set(TH)                           // th = c + p
            w.get(TH); w.get(C); w.op(0xA1); w.set(T)                           // bb = th - c
            w.get(C); w.get(TH); w.get(T); w.op(0xA1); w.op(0xA1)
            w.get(P); w.get(T); w.op(0xA1); w.op(0xA0); w.set(TL)               // tl
            w.get(TL); w.get(PE); w.op(0xA0); w.set(V)                          // v = tl + pe
            w.get(V); w.get(TL); w.op(0xA1); w.set(T)                           // vb = v - tl
            w.get(TL); w.get(V); w.get(T); w.op(0xA1); w.op(0xA1)
            w.get(PE); w.get(T); w.op(0xA1); w.op(0xA0); w.set(E)               // ve
            // Round to odd: if ve != 0 and v even, step v one ulp toward ve.
            w.get(V); w.op(0xBD)
            w.i64const(1); w.i64const(-1)
            w.get(E); f64const(0); w.op(0x64)                                    // ve > 0
            w.get(V); f64const(0); w.op(0x64)                                    // v > 0
            w.op(W.i32eq); w.op(W.select)
            w.i64const(0)
            w.get(E); f64const(0); w.op(0x62)                                    // ve != 0
            w.get(V); w.op(0xBD); w.i64const(1); w.op(W.i64and); w.op(W.i64eqz)
            w.op(W.i32and); w.op(W.select)
            w.op(W.i64add); w.op(0xBF); w.set(V)
            w.get(TH); w.get(V); w.op(0xA0); w.set(R)                           // r = th + v
            // residual ((th - r) + tl) + pe
            w.get(TH); w.get(R); w.op(0xA1); w.get(TL); w.op(0xA0); w.get(PE); w.op(0xA0); w.set(U)
            inexactIf(U)
        }
        w.i32const(0); w.get(R); w.op(0xBD); storeF(Int(d.rd))
        w.op(W.br); w.u32(1)                   // $done
        w.op(W.end)                            // $slow
        loopDepth += 1
        fpStep(d, index: index, off: off)
        loopDepth -= 1
        w.op(W.end)                            // $done
    }

    /// Run a floating-point instruction through Hart.jitFP; integer
    /// registers it reads are stored first, an integer destination is
    /// reloaded after.
    mutating func fpStep(_ d: DInst, index: Int, off: Int32) {
        let L = BlockTranslator.self
        let (r1, _, rd) = BlockTranslator.intOperands(d)
        if r1 > 0 && r1 < 32 {
            w.get(L.lX); w.get(regLocal(r1)); w.store(W.i64store, align: 3, offset: UInt32(8 * r1))
        }
        w.get(L.lPC); w.i64const(Int64(off)); w.op(W.i64add)
        w.i32const(Int32(bitPattern: d.raw)); w.i32const(0); w.i32const(0)
        w.op(0x10); w.u32(2)                   // call $jit_fp
        if rd > 0 && rd < 32 {
            w.get(L.lX); w.load(W.i64load, align: 3, offset: UInt32(8 * rd)); w.set(regLocal(rd))
        }
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        let pcField = ctxPC
        exitKind = 8
        exit(count: index + 1) { w in
            w.get(L.lCtx); w.load(W.i64load, align: 3, offset: pcField)
        }
        loopDepth -= 1
        w.op(W.end)
    }

    /// Signed division / remainder with RISC-V results for x/0 and MIN/-1.
    mutating func divop(_ d: DInst, rem: Bool, signed: Bool, word: Bool) {
        // a -> lA, b -> lB (sign- or zero-extended for word forms)
        readReg(Int(d.rs1))
        if word {
            w.op(W.i32wrap)
            w.op(signed ? W.i64extendS : W.i64extendU)
        }
        w.set(BlockTranslator.lA)
        readReg(Int(d.rs2))
        if word {
            w.op(W.i32wrap)
            w.op(signed ? W.i64extendS : W.i64extendU)
        }
        w.set(BlockTranslator.lB)
        // if b == 0
        w.get(BlockTranslator.lB); w.op(W.i64eqz)
        w.op(W.if_); w.byte(W.i64)
        if rem { w.get(BlockTranslator.lA) } else { w.i64const(-1) }
        w.op(W.else_)
        if signed {
            // overflow: a == MIN && b == -1 (MIN of the operand width)
            let minV: Int64 = word ? Int64(Int32.min) : Int64.min
            w.get(BlockTranslator.lA); w.i64const(minV); w.op(W.i64eq)
            w.get(BlockTranslator.lB); w.i64const(-1); w.op(W.i64eq)
            w.op(W.i32and)
            w.op(W.if_); w.byte(W.i64)
            if rem { w.i64const(0) } else { w.i64const(minV) }
            w.op(W.else_)
            w.get(BlockTranslator.lA); w.get(BlockTranslator.lB)
            w.op(rem ? W.i64remS : W.i64divS)
            w.op(W.end)
        } else {
            w.get(BlockTranslator.lA); w.get(BlockTranslator.lB)
            w.op(rem ? W.i64remU : W.i64divU)
        }
        w.op(W.end)
        if word { w.op(W.i32wrap); w.op(W.i64extendS) }
        writeReg(Int(d.rd))
    }

    mutating func emit(_ d: DInst, index: Int, off: Int32, count: Int? = nil) {
        let rd = Int(d.rd)
        // Instructions run before this one (for exits); `index` is the
        // instruction's position in the block (-1 in side paths).
        let cnt = count ?? index
        curOff = off
        curIndex = index
        if index >= 0, let g = splitGuard[index] {
            // The instruction's second half is in the next page.
            w.get(BlockTranslator.lPC); w.i64const(Int64(off) + 2); w.op(W.i64add); w.set(BlockTranslator.lA)
            crossGuard(g, count: index, exitOffset: off)
        }
        if d.op == .legacy && (loadReservedStoreConditional(d, index: cnt, off: off) || inlineCSR(d, index: cnt, off: off)) { return }
        if !BlockTranslator.supported(d.op) {
            let fp = fRegs != 0 ? BlockTranslator.fpKind(d) : 0
            if fp == 1 {
                emitFP(d, index: cnt, off: off)
            } else if fp == 2 {
                if usesF64 && BlockTranslator.inlineArith(d) {
                    emitArith(d, index: cnt, off: off)
                } else if nativeFP && fflagsAddr != 0 && BlockTranslator.inlineConvert(d) {
                    emitConvert(d, index: cnt, off: off)
                } else {
                    fpStep(d, index: cnt, off: off)
                }
            } else {
                helperStep(d, index: cnt, off: off)
            }
            return
        }
        switch d.op {
        case .lui, .luiC:
            w.i64const(Int64(d.imm)); writeReg(rd)
        case .auipc:
            w.get(BlockTranslator.lPC); w.i64const(Int64(off) + Int64(d.imm)); w.op(W.i64add); writeReg(rd)
        case .jal:
            w.get(BlockTranslator.lPC); w.i64const(Int64(off) + Int64(d.len)); w.op(W.i64add); writeReg(rd)
            if let k = saveLink[index] { w.get(regLocal(1)); w.set(lRetBase + k) }
            if followed.contains(index) {
                // The next instruction of the block is the jump target.
                if let g = crossings[index] {
                    w.get(BlockTranslator.lPC); w.i64const(Int64(off) + Int64(d.imm)); w.op(W.i64add)
                    w.set(BlockTranslator.lA)
                    crossGuard(g, count: index + 1)
                }
                if let rb = rebased[index] {
                    // Offsets of the following code count from the target
                    // (relative to the current pc: a translation also runs
                    // where the same code is mapped at another address).
                    w.get(BlockTranslator.lPC); w.i64const(Int64(off) + Int64(d.imm) - Int64(rb.base)); w.op(W.i64add)
                    w.set(BlockTranslator.lPC)
                }
            } else if let target = forward[index] {
                branchForward(from: index, to: target)
            } else if off + d.imm == 0 && baseSpace[index] {
                loopBack(index)
            } else if let i = innerBack[index] {
                innerLoopBack(from: index, to: i)
            } else {
                exitKind = 2
                exitAt(index + 1, pcOffset: off + d.imm)
            }
        case .jalr:
            readReg(Int(d.rs1)); w.i64const(Int64(d.imm)); w.op(W.i64add); w.i64const(-2); w.op(W.i64and)
            w.set(BlockTranslator.lA)
            w.get(BlockTranslator.lPC); w.i64const(Int64(off) + Int64(d.len)); w.op(W.i64add); writeReg(rd)
            if let k = saveLink[index] { w.get(regLocal(1)); w.set(lRetBase + k) }
            if let r = returns[index] {
                // Return to the call: leave if the return address changed.
                w.get(BlockTranslator.lA); w.get(lRetBase + r.local); w.op(W.i64ne)
                w.op(W.if_); w.byte(W.void)
                loopDepth += 1
                exitKind = 5
                exit(count: index + 1) { w in w.get(BlockTranslator.lA) }
                loopDepth -= 1
                w.op(W.end)
                // Offsets after the call count from the caller's base again.
                w.get(BlockTranslator.lA); w.i64const(Int64(r.offCont)); w.op(W.i64sub)
                w.set(BlockTranslator.lPC)
            } else if let sp = speculated[index] {
                // Continue at the usual target; leave for any other.
                w.get(BlockTranslator.lA); w.get(BlockTranslator.lPC); w.op(W.i64sub)
                w.i64const(sp.rel); w.op(W.i64ne)
                w.op(W.if_); w.byte(W.void)
                loopDepth += 1
                exitKind = 4
                exit(count: index + 1) { w in w.get(BlockTranslator.lA) }
                loopDepth -= 1
                w.op(W.end)
                if let g = crossings[index] { crossGuard(g, count: index + 1) }
                // Offsets of the following code count from the target.
                w.get(BlockTranslator.lA); w.i64const(Int64(sp.base)); w.op(W.i64sub)
                w.set(BlockTranslator.lPC)
            } else {
                exitKind = 3
                exit(count: index + 1) { w in w.get(BlockTranslator.lA) }
            }
        case .beq, .beqC: branch(d, index: index, off: off, W.i64eq)
        case .bne, .bneC: branch(d, index: index, off: off, W.i64ne)
        case .blt: branch(d, index: index, off: off, W.i64ltS)
        case .bge: branch(d, index: index, off: off, W.i64geS)
        case .bltu: branch(d, index: index, off: off, W.i64ltU)
        case .bgeu: branch(d, index: index, off: off, W.i64geU)
        case .lb: loadOp(d, index: cnt, off: off, size: 1, W.i64load8s, align: 0)
        case .lbu: loadOp(d, index: cnt, off: off, size: 1, W.i64load8u, align: 0)
        case .lh: loadOp(d, index: cnt, off: off, size: 2, W.i64load16s, align: 1)
        case .lhu: loadOp(d, index: cnt, off: off, size: 2, W.i64load16u, align: 1)
        case .lw, .lwC: loadOp(d, index: cnt, off: off, size: 4, W.i64load32s, align: 2)
        case .lwu: loadOp(d, index: cnt, off: off, size: 4, W.i64load32u, align: 2)
        case .ld, .ldC: loadOp(d, index: cnt, off: off, size: 8, W.i64load, align: 3)
        case .sb: storeOp(d, index: cnt, off: off, size: 1, W.i64store8, align: 0)
        case .sh: storeOp(d, index: cnt, off: off, size: 2, W.i64store16, align: 1)
        case .sw, .swC: storeOp(d, index: cnt, off: off, size: 4, W.i64store32, align: 2)
        case .sd, .sdC: storeOp(d, index: cnt, off: off, size: 8, W.i64store, align: 3)
        case .addi, .addiC: immop(d, W.i64add)
        case .xori: immop(d, W.i64xor)
        case .ori: immop(d, W.i64or)
        case .andi, .andiC: immop(d, W.i64and)
        case .slli, .slliC: immop(d, W.i64shl)
        case .srli, .srliC: immop(d, W.i64shrU)
        case .srai, .sraiC: immop(d, W.i64shrS)
        case .slti: setcc(d, W.i64ltS, imm: true)
        case .sltiu: setcc(d, W.i64ltU, imm: true)
        case .addiw, .addiwC: wop(d, W.i32add, imm: true)
        case .slliw: wop(d, W.i32shl, imm: true)
        case .srliw: wop(d, W.i32shrU, imm: true)
        case .sraiw: wop(d, W.i32shrS, imm: true)
        case .add, .addC: binop(d, W.i64add)
        case .sub, .subC: binop(d, W.i64sub)
        case .xor, .xorC: binop(d, W.i64xor)
        case .or, .orC: binop(d, W.i64or)
        case .and, .andC: binop(d, W.i64and)
        case .sll: binop(d, W.i64shl)
        case .srl: binop(d, W.i64shrU)
        case .sra: binop(d, W.i64shrS)
        case .slt: setcc(d, W.i64ltS, imm: false)
        case .sltu: setcc(d, W.i64ltU, imm: false)
        case .addw, .addwC: wop(d, W.i32add, imm: false)
        case .subw, .subwC: wop(d, W.i32sub, imm: false)
        case .sllw: wop(d, W.i32shl, imm: false)
        case .srlw: wop(d, W.i32shrU, imm: false)
        case .sraw: wop(d, W.i32shrS, imm: false)
        case .mul: binop(d, W.i64mul)
        case .mulw: wop(d, W.i32mul, imm: false)
        case .div: divop(d, rem: false, signed: true, word: false)
        case .divu: divop(d, rem: false, signed: false, word: false)
        case .rem: divop(d, rem: true, signed: true, word: false)
        case .remu: divop(d, rem: true, signed: false, word: false)
        case .divw: divop(d, rem: false, signed: true, word: true)
        case .divuw: divop(d, rem: false, signed: false, word: true)
        case .remw: divop(d, rem: true, signed: true, word: true)
        case .remuw: divop(d, rem: true, signed: false, word: true)
        case .sh1add, .sh2add, .sh3add:
            readReg(Int(d.rs1)); w.i64const(d.op == .sh1add ? 1 : (d.op == .sh2add ? 2 : 3)); w.op(W.i64shl)
            readReg(Int(d.rs2)); w.op(W.i64add); writeReg(rd)
        case .adduw:
            readReg(Int(d.rs1)); w.i64const(0xFFFF_FFFF); w.op(W.i64and); readReg(Int(d.rs2)); w.op(W.i64add); writeReg(rd)
        case .andn:
            readReg(Int(d.rs1)); readReg(Int(d.rs2)); w.i64const(-1); w.op(W.i64xor); w.op(W.i64and); writeReg(rd)
        case .orn:
            readReg(Int(d.rs1)); readReg(Int(d.rs2)); w.i64const(-1); w.op(W.i64xor); w.op(W.i64or); writeReg(rd)
        case .xnor:
            readReg(Int(d.rs1)); readReg(Int(d.rs2)); w.op(W.i64xor); w.i64const(-1); w.op(W.i64xor); writeReg(rd)
        case .min, .minu, .max, .maxu:
            readReg(Int(d.rs1)); readReg(Int(d.rs2))
            readReg(Int(d.rs1)); readReg(Int(d.rs2))
            switch d.op {
            case .min: w.op(W.i64ltS)
            case .minu: w.op(W.i64ltU)
            case .max: w.op(W.i64gtS)
            default: w.op(W.i64gtU)
            }
            w.op(W.select)
            writeReg(rd)
        case .clz: readReg(Int(d.rs1)); w.op(W.i64clz); writeReg(rd)
        case .ctz: readReg(Int(d.rs1)); w.op(W.i64ctz); writeReg(rd)
        case .cpop: readReg(Int(d.rs1)); w.op(W.i64popcnt); writeReg(rd)
        case .sextb: readReg(Int(d.rs1)); w.op(W.i64ext8s); writeReg(rd)
        case .sexth: readReg(Int(d.rs1)); w.op(W.i64ext16s); writeReg(rd)
        case .zexth: readReg(Int(d.rs1)); w.i64const(0xFFFF); w.op(W.i64and); writeReg(rd)
        case .czeroeqz, .czeronez:
            // rd = (rs2 == 0) ? 0 : rs1   /   (rs2 != 0) ? 0 : rs1
            readReg(Int(d.rs1)); w.i64const(0)
            readReg(Int(d.rs2)); w.op(W.i64eqz)
            if d.op == .czeronez { w.op(W.i32eqz) }
            w.op(W.i32eqz)
            w.op(W.select)
            writeReg(rd)
        case .rol, .ror:
            readReg(Int(d.rs1)); readReg(Int(d.rs2)); w.op(d.op == .rol ? W.i64rotl : W.i64rotr); writeReg(rd)
        case .rori:
            readReg(Int(d.rs1)); w.i64const(Int64(d.imm & 63)); w.op(W.i64rotr); writeReg(rd)
        case .rolw, .rorw, .roriw:
            readReg(Int(d.rs1)); w.op(W.i32wrap)
            if d.op == .roriw { w.i32const(d.imm & 31) } else { readReg(Int(d.rs2)); w.op(W.i32wrap) }
            w.op(d.op == .rolw ? W.i32rotl : W.i32rotr); w.op(W.i64extendS); writeReg(rd)
        case .bclr, .bset, .binv, .bclri, .bseti, .binvi:
            readReg(Int(d.rs1))
            w.i64const(1)
            switch d.op {
            case .bclr, .bset, .binv: readReg(Int(d.rs2))
            default: w.i64const(Int64(d.imm & 63))
            }
            w.op(W.i64shl)
            switch d.op {
            case .bclr, .bclri: w.i64const(-1); w.op(W.i64xor); w.op(W.i64and)
            case .bset, .bseti: w.op(W.i64or)
            default: w.op(W.i64xor)
            }
            writeReg(rd)
        case .bext, .bexti:
            readReg(Int(d.rs1))
            if d.op == .bext { readReg(Int(d.rs2)) } else { w.i64const(Int64(d.imm & 63)) }
            w.op(W.i64shrU); w.i64const(1); w.op(W.i64and); writeReg(rd)
        case .sh1adduw, .sh2adduw, .sh3adduw:
            readReg(Int(d.rs1)); w.i64const(0xFFFF_FFFF); w.op(W.i64and)
            w.i64const(d.op == .sh1adduw ? 1 : (d.op == .sh2adduw ? 2 : 3)); w.op(W.i64shl)
            readReg(Int(d.rs2)); w.op(W.i64add); writeReg(rd)
        case .slliuw:
            readReg(Int(d.rs1)); w.i64const(0xFFFF_FFFF); w.op(W.i64and)
            w.i64const(Int64(d.imm & 63)); w.op(W.i64shl); writeReg(rd)
        case .clzw, .ctzw, .cpopw:
            readReg(Int(d.rs1)); w.op(W.i32wrap)
            w.op(d.op == .clzw ? W.i32clz : (d.op == .ctzw ? W.i32ctz : W.i32popcnt))
            w.op(W.i64extendU); writeReg(rd)
        case .orcb:
            // Bit 7 of each byte = byte != 0 (no carries between bytes), then
            // spread it over the byte.
            readReg(Int(d.rs1)); w.i64const(0x7F7F_7F7F_7F7F_7F7F); w.op(W.i64and)
            w.i64const(0x7F7F_7F7F_7F7F_7F7F); w.op(W.i64add)
            readReg(Int(d.rs1)); w.op(W.i64or)
            w.i64const(Int64(bitPattern: 0x8080_8080_8080_8080)); w.op(W.i64and)
            w.i64const(7); w.op(W.i64shrU); w.i64const(0xFF); w.op(W.i64mul)
            writeReg(rd)
        case .rev8:
            let A = BlockTranslator.lA
            readReg(Int(d.rs1)); w.set(A)
            w.get(A); w.i64const(8); w.op(W.i64shrU); w.i64const(0x00FF_00FF_00FF_00FF); w.op(W.i64and)
            w.get(A); w.i64const(0x00FF_00FF_00FF_00FF); w.op(W.i64and); w.i64const(8); w.op(W.i64shl)
            w.op(W.i64or); w.set(A)
            w.get(A); w.i64const(16); w.op(W.i64shrU); w.i64const(0x0000_FFFF_0000_FFFF); w.op(W.i64and)
            w.get(A); w.i64const(0x0000_FFFF_0000_FFFF); w.op(W.i64and); w.i64const(16); w.op(W.i64shl)
            w.op(W.i64or)
            w.i64const(32); w.op(W.i64rotr)
            writeReg(rd)
        case .amow, .amod:
            atomicRMW(d, index: cnt, off: off)
        case .cbozero:
            cboZero(d, index: cnt, off: off)
        case .fence:
            // Other workers' harts share the memory: a host memory barrier.
            if WorkerSMP.sharedMemory { w.op(0xFE); w.u32(0x03); w.byte(0x00) }
        default:
            break
        }
    }

    // MARK: Atomics and cache blocks

    /// Address of a HartState field (see Source.state).
    func stateField(_ field: PartialKeyPath<HartState>) -> UInt32 {
        return stateAddr &+ UInt32(MemoryLayout<HartState>.offset(of: field)!)
    }

    /// The address of an atomic access (x[rs1]) into lAddr, its host address
    /// into lHost; leaves the block before the instruction when it is
    /// misaligned or the page is not mapped for it (the interpreter raises
    /// the exception).
    mutating func atomicAddress(rs1: Int, size: Int, write: Bool, index: Int, off: Int32) {
        let L = BlockTranslator.self
        readReg(rs1); w.set(L.lAddr)
        w.get(L.lAddr); w.op(W.i32wrap); w.i32const(Int32(size - 1)); w.op(W.i32and)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        exitKind = 7
        exitAt(index, pcOffset: off)
        loopDepth -= 1
        w.op(W.end)
        tlbLookup(write: write, size: size, index: index, off: off)
    }

    /// AMOSWAP / AMOADD / AMOXOR / AMOAND / AMOOR as WebAssembly atomics
    /// (sequentially consistent, so also for .aq / .rl); the others through jitStep.
    mutating func atomicRMW(_ d: DInst, index: Int, off: Int32) {
        let L = BlockTranslator.self
        let wide = d.op == .amod
        let op: UInt32
        switch d.aux {
        case 0x00: op = 0x1E          // i32.atomic.rmw.add (+1: i64)
        case 0x01: op = 0x41          // xchg
        case 0x04: op = 0x3A          // xor
        case 0x08: op = 0x33          // or
        case 0x0C: op = 0x2C          // and
        default:
            helperStep(d, index: index, off: off)
            return
        }
        atomicAddress(rs1: Int(d.rs1), size: wide ? 8 : 4, write: true, index: index, off: off)
        w.get(L.lHost)
        readReg(Int(d.rs2))
        if !wide { w.op(W.i32wrap) }
        w.op(0xFE); w.u32(wide ? op + 1 : op); w.u32(wide ? 3 : 2); w.u32(0)
        if !wide { w.op(W.i64extendS) }
        writeReg(Int(d.rd))
    }

    /// LR.W / LR.D / SC.W / SC.D (left to the interpreter as `legacy`): the
    /// reservation is the host address (as in Hart.executeAMO), SC a
    /// compare-and-swap with the value LR loaded. Returns false when the
    /// instruction is not one of them.
    mutating func loadReservedStoreConditional(_ d: DInst, index: Int, off: Int32) -> Bool {
        let L = BlockTranslator.self
        let raw = d.raw
        let f5 = raw >> 27, f3 = (raw >> 12) & 7
        guard stateAddr != 0, d.len == 4, raw & 0x7F == 0x2F, f5 == 2 || f5 == 3, f3 == 2 || f3 == 3,
              f5 == 3 || d.rs2 == 0 else { return false }
        let wide = f3 == 3
        let size = wide ? 8 : 4
        let resAddr = stateField(\HartState.reservation), valAddr = stateField(\HartState.resValue)
        if f5 == 2 {
            atomicAddress(rs1: Int(d.rs1), size: size, write: false, index: index, off: off)
            w.i32const(0); w.get(L.lHost); w.op(W.i64extendU)
            w.store(W.i64store, align: 3, offset: resAddr)
            w.get(L.lHost)
            w.op(0xFE); w.u32(wide ? 0x11 : 0x16); w.u32(wide ? 3 : 2); w.u32(0)   // i64.atomic.load / load32_u
            w.set(L.lB)
            w.i32const(0); w.get(L.lB); w.store(W.i64store, align: 3, offset: valAddr)
            w.get(L.lB)
            if !wide { w.op(W.i32wrap); w.op(W.i64extendS) }
            writeReg(Int(d.rd))
            return true
        }
        atomicAddress(rs1: Int(d.rs1), size: size, write: true, index: index, off: off)
        w.i32const(0); w.load(W.i64load, align: 3, offset: resAddr)
        w.get(L.lHost); w.op(W.i64extendU)
        w.op(W.i64eq)
        w.op(W.if_); w.byte(W.i64)
        w.get(L.lHost)
        w.i32const(0); w.load(W.i64load, align: 3, offset: valAddr)
        if !wide { w.op(W.i32wrap) }
        readReg(Int(d.rs2))
        if !wide { w.op(W.i32wrap) }
        w.op(0xFE); w.u32(wide ? 0x49 : 0x48); w.u32(wide ? 3 : 2); w.u32(0)       // cmpxchg -> old value
        w.i32const(0); w.load(W.i64load, align: 3, offset: valAddr)
        if wide { w.op(W.i64ne) } else { w.op(W.i32wrap); w.op(W.i32ne) }
        w.op(W.i64extendU)                                                        // 0 stored, 1 failed
        w.op(W.else_)
        w.i64const(1)
        w.op(W.end)
        writeReg(Int(d.rd))
        w.i32const(0); w.i64const(-1); w.store(W.i64store, align: 3, offset: resAddr)
        return true
    }

    /// cbo.zero: zero the 64-byte block (when the privilege level may).
    mutating func cboZero(_ d: DInst, index: Int, off: Int32) {
        let L = BlockTranslator.self
        guard stateAddr != 0 else { helperStep(d, index: index, off: off); return }
        let priv = stateField(\HartState.priv)
        // Not allowed (the interpreter raises the exception): below M with
        // menvcfg.CBZE clear, or in U with senvcfg.CBZE clear.
        w.i32const(0); w.load(W.i64load, align: 3, offset: priv); w.i64const(Int64(Priv.M)); w.op(W.i64ne)
        w.i32const(0); w.load(W.i64load, align: 3, offset: stateField(\HartState.menvcfg))
        w.i64const(0x80); w.op(W.i64and); w.op(W.i64eqz)
        w.i32const(0); w.load(W.i64load, align: 3, offset: priv); w.i64const(Int64(Priv.U)); w.op(W.i64eq)
        w.i32const(0); w.load(W.i64load, align: 3, offset: stateField(\HartState.senvcfg))
        w.i64const(0x80); w.op(W.i64and); w.op(W.i64eqz)
        w.op(W.i32and)
        w.op(W.i32or)
        w.op(W.i32and)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        exitKind = 8
        exitAt(index, pcOffset: off)
        loopDepth -= 1
        w.op(W.end)
        readReg(Int(d.rs1)); w.i64const(-64); w.op(W.i64and); w.set(L.lAddr)
        tlbLookup(write: true, size: 64, index: index, off: off)
        w.get(L.lHost); w.i32const(0); w.i32const(64)
        w.op(0xFC); w.u32(0x0B); w.byte(0x00)                                   // memory.fill
    }

    // MARK: CSRs

    /// CSR instructions the kernel runs all the time, translated inline
    /// (through jitStep each would end the batch): setting and clearing
    /// sstatus.SIE (local_irq_save / restore) and the trap CSRs sscratch,
    /// sepc, scause and stval. In U mode the block leaves before the
    /// instruction (the interpreter raises the exception); other changes of
    /// sstatus go through jitStep. Returns false for other instructions.
    mutating func inlineCSR(_ d: DInst, index: Int, off: Int32) -> Bool {
        let L = BlockTranslator.self
        let raw = d.raw
        guard stateAddr != 0, d.len == 4, raw & 0x7F == 0x73 else { return false }
        let f3 = (raw >> 12) & 7, csr = raw >> 20
        if csr == 0xC01 && f3 == 2 && (raw >> 15) & 31 == 0 {
            // rdtime: the dispatcher's time (the host's clock), without the
            // emulator. Not accessible at this privilege level (mcounteren,
            // scounteren): the interpreter raises the exception.
            let priv = stateField(\HartState.priv)
            w.i32const(0); w.load(W.i64load, align: 3, offset: priv); w.i64const(Int64(Priv.M)); w.op(W.i64ne)
            w.i32const(0); w.load(W.i64load, align: 3, offset: stateField(\HartState.mcounteren))
            w.i64const(2); w.op(0x83); w.op(W.i64eqz)                                   // i64.and
            w.i32const(0); w.load(W.i64load, align: 3, offset: priv); w.op(W.i64eqz)
            w.i32const(0); w.load(W.i64load, align: 3, offset: stateField(\HartState.scounteren))
            w.i64const(2); w.op(0x83); w.op(W.i64eqz)
            w.op(0x71); w.op(0x72); w.op(0x71)                                          // i32.and, i32.or, i32.and
            w.op(W.if_); w.byte(W.void)
            loopDepth += 1
            exitKind = 8
            exitAt(index, pcOffset: off)
            loopDepth -= 1
            w.op(W.end)
            w.op(0x10); w.u32(BlockTranslator.fnTime)
            writeReg(Int((raw >> 7) & 31))
            return true
        }
        guard f3 != 0 && f3 != 4, csr == 0x100 || (csr >= 0x140 && csr <= 0x143) else { return false }
        let rd = Int((raw >> 7) & 31), rs1 = Int((raw >> 15) & 31)
        let op = f3 & 3                        // 1 write, 2 set bits, 3 clear bits
        let imm = f3 >= 5
        let writes = op == 1 || rs1 != 0
        let status = csr == 0x100
        if status && writes && (op == 1 || (imm && rs1 != Int(MStatus.SIE))) { return false }
        // Privilege check (all of them are supervisor CSRs).
        w.i32const(0); w.load(W.i64load, align: 3, offset: stateField(\HartState.priv))
        w.i64const(Int64(Priv.S)); w.op(W.i64ltU)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        exitKind = 8
        exitAt(index, pcOffset: off)
        loopDepth -= 1
        w.op(W.end)
        let field = stateField(status ? \HartState.mstatus : csr == 0x140 ? \HartState.sscratch :
                                csr == 0x141 ? \HartState.sepc : csr == 0x142 ? \HartState.scause : \HartState.stval)
        if writes {
            if imm { w.i64const(Int64(rs1)) } else { readReg(rs1) }
            w.set(L.lB)
        }
        // A register with bits other than SIE: jitStep.
        let checked = status && writes && !imm
        if checked {
            w.get(L.lB); w.i64const(~Int64(MStatus.SIE)); w.op(W.i64and); w.op(W.i64eqz)
            w.op(W.if_); w.byte(W.void)
            loopDepth += 1
        }
        w.i32const(0); w.load(W.i64load, align: 3, offset: field); w.set(L.lA)
        if writes {
            w.i32const(0)
            switch op {
            case 1: w.get(L.lB)
            case 2: w.get(L.lA); w.get(L.lB); w.op(W.i64or)
            default: w.get(L.lA); w.get(L.lB); w.i64const(-1); w.op(W.i64xor); w.op(W.i64and)
            }
            if csr == 0x141 { w.i64const(-2); w.op(W.i64and) }
            w.store(W.i64store, align: 3, offset: field)
        }
        w.get(L.lA)
        if status { w.i64const(Int64(bitPattern: MStatus.sstatusMask)); w.op(W.i64and) }
        writeReg(rd)
        if status && writes && op == 2 {
            // Interrupts enabled: leave after the instruction, ending the
            // batch, when one is pending (Machine takes it).
            w.i32const(0); w.load(W.i64load, align: 3, offset: stateField(\HartState.mip))
            w.i32const(0); w.load(W.i64load, align: 3, offset: stateField(\HartState.hwip)); w.op(W.i64or)
            w.i32const(0); w.load(W.i64load, align: 3, offset: stateField(\HartState.hwipExt)); w.op(W.i64or)
            w.i32const(0); w.load(W.i64load, align: 3, offset: stateField(\HartState.mie)); w.op(W.i64and)
            w.op(W.i64eqz); w.op(W.i32eqz)
            w.op(W.if_); w.byte(W.void)
            loopDepth += 1
            w.i32const(0); w.i32const(1); w.store(0x3A, align: 0, offset: stateField(\HartState.breakBatch))   // i32.store8
            w.get(L.lCtx); w.i32const(1)
            w.store(W.i32store, align: 2, offset: UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.stop)!))
            exitKind = 8
            exitAt(index + 1, pcOffset: off + 4)
            loopDepth -= 1
            w.op(W.end)
        }
        if checked {
            loopDepth -= 1
            w.op(W.else_)
            loopDepth += 1
            helperStep(d, index: index, off: off)
            loopDepth -= 1
            w.op(W.end)
        }
        return true
    }
}
