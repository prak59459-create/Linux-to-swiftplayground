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

enum JITCache {
    static let bits = 12
    static let count = 1 << bits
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

/// Translates guest code starting at one decoded slot into a WebAssembly module.
struct BlockTranslator {
    static let maxInstructions = 160

    // Local variable layout.
    static let lCtx: UInt32 = 0        // param: JITContext*
    static let lX: UInt32 = 1          // i32: x register file
    static let lRT: UInt32 = 2         // i32: read TLB
    static let lWT: UInt32 = 3         // i32: write TLB
    static let lCnt: UInt32 = 4        // i32: instructions completed in earlier loop iterations
    static let lHost: UInt32 = 5       // i32: scratch address
    static let lBudget: UInt32 = 6     // i32
    static let lExitCnt: UInt32 = 7    // i32: instructions run when leaving (shared exit path)
    static let lPC: UInt32 = 8         // i64: pc of the first instruction
    static let lA: UInt32 = 9          // i64: scratch
    static let lB: UInt32 = 10         // i64: scratch
    static let lAddr: UInt32 = 11      // i64: memory address
    static let lExitPC: UInt32 = 12    // i64: next pc when leaving
    static let lReg0: UInt32 = 13      // i64 x1...x31 at lReg0 + (r - 1)
    static let maxCallDepth = 4
    static let numI32Locals: UInt32 = 7
    /// Locals after the fixed ones are allocated per block (only what it
    /// uses): guest registers, lSkip, return addresses of followed calls.
    var regMap = [UInt32](repeating: 0, count: 33)
    var lSkip: UInt32 = 0
    var lRetBase: UInt32 = 0
    var numI64Locals: UInt32 = 5

    let ctxX: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.x)!)
    let ctxR: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.rTLB)!)
    let ctxW: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.wTLB)!)
    let ctxBudget: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.budget)!)
    let ctxPC: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.pc)!)
    let ctxXT: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.xTLB)!)
    let tlbHost: UInt32 = UInt32(MemoryLayout<TLBEntry>.offset(of: \TLBEntry.host)!)
    let tlbShift: Int32 = Int32(MemoryLayout<TLBEntry>.stride.trailingZeroBitCount)

    var w = WasmWriter()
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
    /// Targets of `forward` branches whose blocks are open at the current
    /// position, innermost (smallest) first.
    var openTargets = [Int]()
    /// Short forward jumps (j) that the block steps over instead of following.
    static let maxForwardJump: Int32 = 512
    /// Jumps into another page: the code there is checked before continuing.
    var crossings = [Int: CrossGuard]()
    /// Indirect jumps followed to their usual target: index -> (target,
    /// offset of the target in the block's offset space).
    var speculated = [Int: (target: UInt64, base: Int32)]()
    /// Index of the first speculated jump (offsets restart after it).
    var firstRebase = Int.max
    /// Per instruction: offsets count from the block's first instruction
    /// (branches back to offset 0 are loops).
    var baseSpace = [Bool]()
    /// Calls followed by the block: index -> local that keeps the return address.
    var saveLink = [Int: UInt32]()
    /// Returns to a call followed by the block: index -> (local with the
    /// return address, offset of the instruction after the call).
    var returns = [Int: (local: UInt32, offCont: Int32)]()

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
    }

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
        numI64Locals = next - BlockTranslator.lPC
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
             .clz, .ctz, .cpop, .sextb, .sexth, .zexth, .czeroeqz, .czeronez, .fence:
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

    mutating func exit(count: Int, pushPC: (inout WasmWriter) -> Void) {
        #if JITPROFILE
        let ctxStats = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.exitStats)!)
        w.get(BlockTranslator.lCtx); w.load(W.i32load, align: 2, offset: ctxStats)
        w.get(BlockTranslator.lCtx); w.load(W.i32load, align: 2, offset: ctxStats)
        w.load(W.i64load, align: 3, offset: UInt32(8 * exitKind))
        w.i64const(1); w.op(W.i64add)
        w.store(W.i64store, align: 3, offset: UInt32(8 * exitKind))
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
        // The exit block encloses the main loop: depth = enclosing blocks + loop + 0
        w.op(W.br)
        w.u32(loopDepth + UInt32(openTargets.count) + 1)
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
        // br to the loop: depth = number of enclosing blocks inside the loop
        w.op(W.br)
        w.u32(loopDepth + UInt32(openTargets.count))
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
    mutating func crossGuard(_ g: CrossGuard, count: Int) {
        let L = BlockTranslator.self
        w.get(L.lCtx); w.load(W.i32load, align: 2, offset: ctxXT)
        w.get(L.lA); w.i64const(12); w.op(W.i64shrU)
        w.op(W.i32wrap); w.i32const(1023); w.op(W.i32and)
        w.i32const(tlbShift); w.op(W.i32shl)
        w.op(W.i32add)
        w.tee(L.lHost)
        w.load(W.i64load, align: 3, offset: 0)
        w.get(L.lA); w.i64const(12); w.op(W.i64shrU)
        w.op(W.i64ne)
        w.get(L.lHost); w.load(W.i32load, align: 2, offset: tlbHost)
        w.i32const(Int32(bitPattern: g.host)); w.op(W.i32ne)
        w.op(W.i32or)
        w.i32const(Int32(bitPattern: g.genAddress)); w.load(W.i32load, align: 2, offset: 0)
        w.i32const(Int32(bitPattern: g.gen)); w.op(W.i32ne)
        w.op(W.i32or)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        exitKind = 6
        exit(count: count) { w in w.get(L.lA) }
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
        let k = openTargets.firstIndex(of: target)!
        w.op(W.br)
        w.u32(loopDepth + UInt32(k))
    }

    /// Nesting depth of the current position relative to the main loop.
    var loopDepth: UInt32 = 0

    // MARK: Translation

    /// Translate a block into a function body (locals and code) for
    /// `batchModule`. Returns nil when the first instruction is not supported.
    static func translateBody(_ src: Source) -> (body: [UInt8], deps: [Int])? {
        var t = BlockTranslator()
        let startPage = src.startVA >> 12
        var off: Int32 = 0
        // Virtual address of offset 0 for the current part of the block.
        var base = src.startVA
        // Virtual page of the code being read (checked when entered).
        var segPage = startPage
        var visited = Set<UInt64>([src.startVA])
        var pages = [UInt64: (host: UnsafeMutableRawPointer, ppn: Int, gen: UInt32)]()
        var nextBase: Int32 = 1 << 24
        var inBase = true
        // Calls being followed: where to continue after the callee returns.
        var retStack = [(local: UInt32, base: UInt64, offCont: Int32, seg: UInt64, inBase: Bool, call: Int)]()
        // For side paths: position of each instruction by address, the context
        // of each conditional branch, and where the block continued after
        // each followed call returned.
        var vaPos = [UInt64: Int]()
        var branchCtx = [Int: (target: UInt64, base: UInt64, seg: UInt64, inBase: Bool,
                                call: (local: UInt32, offCont: Int32, call: Int)?)]()
        var continuation = [Int: Int]()
        // Value of `base` for each instruction: code after a merge must use
        // the same offsets (pc = lPC + offset) as the side path.
        var baseOf = [UInt64]()
        func codePage(_ vp: UInt64) -> (host: UnsafeMutableRawPointer, ppn: Int, gen: UInt32)? {
            if let p = pages[vp] { return p }
            guard let p = src.page(vp << 12) else { return nil }
            pages[vp] = p
            return p
        }
        func guardFor(_ p: (host: UnsafeMutableRawPointer, ppn: Int, gen: UInt32)) -> CrossGuard {
            return CrossGuard(host: UInt32(truncatingIfNeeded: UInt(bitPattern: p.host)),
                              genAddress: UInt32(truncatingIfNeeded: UInt(bitPattern: src.codeGen + p.ppn)),
                              gen: p.gen)
        }
        while t.insts.count < maxInstructions {
            let va = base &+ UInt64(bitPattern: Int64(off))
            let vp = va >> 12
            // Straight-line code that runs into another page is not followed.
            if vp != segPage { break }
            let d: DInst
            if vp == startPage {
                let i = Int(va & 0xFFF) >> 1
                if src.slots[i].op == .undecoded { src.decode(i) }
                d = src.slots[i]
            } else {
                guard let p = codePage(vp) else { break }
                d = Decoder.decodeInstruction(p.host, Int(va & 0xFFF))
            }
            if !supported(d.op) {
                // A 4-byte instruction that crosses into the next page is only
                // half decoded: the interpreter runs it.
                if (viaHelperClass(d) & src.helper) == 0 || (d.len == 4 && (va & 0xFFF) > 0xFFC) { break }
            }
            t.insts.append((d, off))
            t.baseSpace.append(inBase)
            baseOf.append(base)
            let index = t.insts.count - 1
            if vaPos[va] == nil { vaPos[va] = index }
            if isBranch(d.op) {
                let top = retStack.last.map { (local: $0.local, offCont: $0.offCont, call: $0.call) }
                branchCtx[index] = (va &+ UInt64(bitPattern: Int64(d.imm)), base, vp, inBase, top)
            }
            if d.op == .jalr && d.rd == 32 && d.rs1 == 1 && d.imm == 0, let call = retStack.last {
                // Return from a call the block followed: the target is the
                // saved return address; continue after the call.
                retStack.removeLast()
                t.returns[index] = (call.local, call.offCont)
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
                retStack.append((local, base, off + Int32(d.len), vp, inBase, index))
                t.saveLink[index] = local
            }
            if d.op == .jal {
                let target = va &+ UInt64(bitPattern: Int64(d.imm))
                let tp = target >> 12
                if d.rd == 32 && d.imm > 0 && d.imm <= maxForwardJump && tp == vp {
                    // A short jump forward (e.g. over an else part): keep
                    // translating in order; if the target is reached it becomes
                    // a branch inside the function.
                } else if off + d.imm != 0 && !visited.contains(target) && t.followed.count < maxFollowedJumps {
                    // Follow direct jumps and calls: the block goes on at the
                    // target. Another page is checked when the block gets there.
                    if tp != vp {
                        guard src.follow, let p = codePage(tp) else { break }
                        t.crossings[index] = guardFor(p)
                        if p.ppn >= 0 { t.deps.insert(p.ppn) }
                    }
                    t.followed.insert(index)
                    visited.insert(target)
                    off += d.imm
                    segPage = tp
                    continue
                } else {
                    break
                }
            } else if d.op == .jalr {
                // Follow an indirect jump (return, call through a pointer) to
                // the target it usually has; the block checks the target.
                guard src.follow, t.followed.count < maxFollowedJumps, let target = src.hint(va),
                      !visited.contains(target), target & 1 == 0 else { break }
                let tp = target >> 12
                if tp != vp {
                    guard let p = codePage(tp) else { break }
                    t.crossings[index] = guardFor(p)
                    if p.ppn >= 0 { t.deps.insert(p.ppn) }
                }
                let nb = nextBase
                nextBase += 1 << 20
                t.speculated[index] = (target, nb)
                t.firstRebase = min(t.firstRebase, index)
                t.followed.insert(index)
                visited.insert(target)
                base = target &- UInt64(bitPattern: Int64(nb))
                off = nb
                segPage = tp
                inBase = false
                continue
            } else if endsBlock(d.op) {
                break
            }
            off += Int32(d.len)
            visited.insert(base &+ UInt64(bitPattern: Int64(off)))
        }
        if t.insts.isEmpty { return nil }
        // Side paths for branches whose target is not in the block.
        var offsetPos = [Int32: Int]()
        for (k, item) in t.insts.enumerated() { offsetPos[item.1] = k }
        for (b, ctx) in branchCtx where src.sidePaths {
            let d0 = t.insts[b].0
            if let j = offsetPos[t.insts[b].1 + d0.imm], j > b { continue }      // forward branch inside the block
            if t.insts[b].1 + d0.imm == 0 && t.baseSpace[b] { continue }          // loop
            var sp = SidePath()
            var va = ctx.target
            var ok = false
            func offsetOf(_ a: UInt64) -> Int32 { return Int32(truncatingIfNeeded: Int64(bitPattern: a &- ctx.base)) }
            walk: while sp.insts.count < maxSidePath {
                if va >> 12 != ctx.seg { break }
                if let m = vaPos[va] {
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
                       let c = continuation[call.call], c > b, c < t.insts.count {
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
                sp.insts.append((d, offsetOf(va)))
                va = va &+ UInt64(d.len)
            }
            if ok { t.sidePaths[b] = sp }
        }
        // Registers used by the block.
        for (d, _) in t.insts + t.sidePaths.values.flatMap({ $0.insts }) {
            t.used[Int(d.rs1)] = true
            t.used[Int(d.rs2)] = true
            if d.rd != 32 { t.used[Int(d.rd)] = true; t.written[Int(d.rd)] = true }
        }
        for (k, item) in t.insts.enumerated() where t.baseSpace[k] {
            let (d, o) = item
            if (d.op == .beq || d.op == .bne || d.op == .blt || d.op == .bge || d.op == .bltu ||
                d.op == .bgeu || d.op == .beqC || d.op == .bneC || d.op == .jal) && o + d.imm == 0 {
                t.hasLoop = true
            }
        }
        // Branches to later instructions of the block.
        var position = [Int32: Int]()
        for (k, item) in t.insts.enumerated() { position[item.1] = k }
        for (k, item) in t.insts.enumerated() where !t.followed.contains(k) {
            let d = item.0
            switch d.op {
            case .beq, .bne, .blt, .bge, .bltu, .bgeu, .beqC, .bneC, .jal:
                if let j = position[item.1 + d.imm], j > k { t.forward[k] = j }
            default:
                break
            }
        }
        t.usesSkip = !t.forward.isEmpty || !t.sidePaths.isEmpty
        t.allocateLocals(retDepth: (t.saveLink.values.max().map { Int($0) + 1 }) ?? 0)
        t.emitBody()
        var body = WasmWriter()
        body.u32(2)
        body.u32(BlockTranslator.numI32Locals); body.byte(W.i32)
        body.u32(t.numI64Locals); body.byte(W.i64)
        body.bytes += t.w.bytes
        return (body.bytes, Array(t.deps))
    }

    /// A module with translated blocks as functions "f0", "f1"... of type
    /// (JITContext*) -> instructions executed, importing env.memory and
    /// env.jit_tlb (TLB fills, see `Hart.jitTLBFill`).
    static func batchModule(_ bodies: [[UInt8]]) -> [UInt8] {
        var m = WasmWriter()
        m.bytes = [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]
        // type 0: (JITContext*) -> count; type 1: jit_tlb (address, write) -> host.
        // Swift functions take two more i32s on WebAssembly (self and error).
        m.section(1, [0x02, 0x60, 0x01, W.i32, 0x01, W.i32, 0x60, 0x04, W.i64, W.i32, W.i32, W.i32, 0x01, W.i32])
        var imp = WasmWriter()
        imp.u32(3)
        imp.u32(3); imp.bytes += Array("env".utf8)
        imp.u32(6); imp.bytes += Array("memory".utf8)
        imp.byte(0x02); imp.byte(0x00); imp.u32(0)
        imp.u32(3); imp.bytes += Array("env".utf8)
        imp.u32(7); imp.bytes += Array("jit_tlb".utf8)
        imp.byte(0x00); imp.u32(1)
        imp.u32(3); imp.bytes += Array("env".utf8)
        imp.u32(8); imp.bytes += Array("jit_step".utf8)
        imp.byte(0x00); imp.u32(1)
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
            exp.byte(0x00); exp.u32(UInt32(i + 2))   // functions 0 and 1 are imports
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
        w.get(BlockTranslator.lCtx); w.load(W.i32load, align: 2, offset: ctxX); w.set(BlockTranslator.lX)
        w.get(BlockTranslator.lCtx); w.load(W.i32load, align: 2, offset: ctxR); w.set(BlockTranslator.lRT)
        w.get(BlockTranslator.lCtx); w.load(W.i32load, align: 2, offset: ctxW); w.set(BlockTranslator.lWT)
        w.get(BlockTranslator.lCtx); w.load(W.i32load, align: 2, offset: ctxBudget); w.set(BlockTranslator.lBudget)
        w.get(BlockTranslator.lCtx); w.load(W.i64load, align: 3, offset: ctxPC); w.set(BlockTranslator.lPC)
        for r in 1..<32 where used[r] {
            w.get(BlockTranslator.lX)
            w.load(W.i64load, align: 3, offset: UInt32(8 * r))
            w.set(regLocal(r))
        }
        if usesSkip { w.i64const(0); w.set(lSkip) }
        w.op(W.block); w.byte(W.void)    // $exit
        w.op(W.loop); w.byte(W.void)     // $top
        loopDepth = 0
        // One WebAssembly block per forward target, all opened here and each
        // ended right before its target instruction (so they nest).
        var targets = Set(forward.values)
        for sp in sidePaths.values {
            switch sp.end {
            case .merge(let m): targets.insert(m)
            case .ret(_, _, let m): targets.insert(m)
            case .loop: break
            }
        }
        openTargets = targets.sorted()
        for _ in openTargets { w.op(W.block); w.byte(W.void) }
        var lastEnds = false
        for (index, item) in insts.enumerated() {
            while let first = openTargets.first, first == index {
                w.op(W.end)
                openTargets.removeFirst()
            }
            emit(item.0, index: index, off: item.1)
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
        w.get(BlockTranslator.lCtx)
        w.get(BlockTranslator.lExitPC)
        w.store(W.i64store, align: 3, offset: ctxPC)
        w.get(BlockTranslator.lExitCnt)
        w.op(W.end)             // function
    }

    /// The dispatcher: runs translated blocks back to back while the jump cache
    /// knows the next pc. (JITContext*) -> instructions executed.
    static func dispatcherModule() -> [UInt8] {
        let ctxBudget = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.budget)!)
        let ctxPC = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.pc)!)
        let ctxPriv = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.priv)!)
        let ctxCache = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.cache)!)
        let eFn = UInt32(MemoryLayout<JITCacheEntry>.offset(of: \JITCacheEntry.fn)!)
        let ePriv = UInt32(MemoryLayout<JITCacheEntry>.offset(of: \JITCacheEntry.priv)!)
        let eShift = Int32(MemoryLayout<JITCacheEntry>.stride.trailingZeroBitCount)
        // locals: 0 ctx, 1 total(i32), 2 limit(i32), 3 entry(i32), 4 n(i32), 5 pc(i64)
        var w = WasmWriter()
        w.get(0); w.load(W.i32load, align: 2, offset: ctxBudget); w.set(2)
        w.op(W.block); w.byte(W.void)
        w.op(W.loop); w.byte(W.void)
        // pc = ctx.pc; entry = cache + ((pc >> 1) & mask) << shift
        w.get(0); w.load(W.i64load, align: 3, offset: ctxPC); w.set(5)
        w.get(0); w.load(W.i32load, align: 2, offset: ctxCache)
        w.get(5); w.i64const(1); w.op(W.i64shrU); w.op(W.i32wrap)
        w.i32const(Int32(JITCache.count - 1)); w.op(W.i32and)
        w.i32const(eShift); w.op(W.i32shl)
        w.op(W.i32add)
        w.tee(3)
        // miss unless entry.pc == pc && entry.priv == ctx.priv
        w.load(W.i64load, align: 3, offset: 0); w.get(5); w.op(W.i64ne)
        w.get(3); w.load(W.i32load, align: 2, offset: ePriv)
        w.get(0); w.load(W.i32load, align: 2, offset: ctxPriv)
        w.op(W.i32ne)
        w.op(W.i32or)
        w.op(W.brIf); w.u32(1)
        // ctx.budget = limit - total
        w.get(0); w.get(2); w.get(1); w.op(W.i32sub); w.store(W.i32store, align: 2, offset: ctxBudget)
        // n = call_indirect(entry.fn)(ctx)
        w.get(0)
        w.get(3); w.load(W.i32load, align: 2, offset: eFn)
        w.op(0x11); w.u32(0); w.u32(0)          // call_indirect type 0, table 0
        w.tee(4)
        #if JITPROFILE
        let ctxCalls = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.calls)!)
        let ctxSame = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.samePage)!)
        w.get(0); w.get(0); w.load(W.i64load, align: 3, offset: ctxCalls); w.i64const(1); w.op(W.i64add)
        w.store(W.i64store, align: 3, offset: ctxCalls)
        w.get(0); w.get(0); w.load(W.i64load, align: 3, offset: ctxSame)
        w.get(0); w.load(W.i64load, align: 3, offset: ctxPC); w.get(5); w.op(W.i64xor); w.i64const(12); w.op(W.i64shrU)
        w.op(W.i64eqz); w.op(W.i64extendU); w.op(W.i64add)
        w.store(W.i64store, align: 3, offset: ctxSame)
        #endif
        w.op(W.i32eqz); w.op(W.brIf); w.u32(1)  // no progress: back to the interpreter
        w.get(1); w.get(4); w.op(W.i32add); w.set(1)
        let ctxStop = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.stop)!)
        w.get(0); w.load(W.i32load, align: 2, offset: ctxStop)
        w.op(W.brIf); w.u32(1)                  // jitStep asked to stop
        w.get(1); w.get(2); w.op(W.i32ltS)
        w.op(W.brIf); w.u32(0)                  // budget left: next block
        w.op(W.end)                             // loop
        w.op(W.end)                             // block
        w.get(0); w.get(2); w.store(W.i32store, align: 2, offset: ctxBudget)
        w.get(1)
        w.op(W.end)

        var m = WasmWriter()
        m.bytes = [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]
        m.section(1, [0x01, 0x60, 0x01, W.i32, 0x01, W.i32])
        var imp = WasmWriter()
        imp.u32(2)
        imp.u32(3); imp.bytes += Array("env".utf8)
        imp.u32(6); imp.bytes += Array("memory".utf8)
        imp.byte(0x02); imp.byte(0x00); imp.u32(0)
        imp.u32(3); imp.bytes += Array("env".utf8)
        imp.u32(5); imp.bytes += Array("table".utf8)
        imp.byte(0x01); imp.byte(0x70); imp.byte(0x00); imp.u32(0)   // funcref table, min 0
        m.section(2, imp.bytes)
        m.section(3, [0x01, 0x00])
        m.section(7, [0x01, 0x02, 0x66, 0x30, 0x00, 0x00])    // export "f0"
        var body = WasmWriter()
        body.u32(2)
        body.u32(4); body.byte(W.i32)
        body.u32(1); body.byte(W.i64)
        body.bytes += w.bytes
        var code = WasmWriter()
        code.u32(1)
        code.u32(UInt32(body.bytes.count))
        code.bytes += body.bytes
        m.section(10, code.bytes)
        return m.bytes
    }

    // MARK: Instructions

    mutating func binop(_ d: DInst, _ op: UInt8) {
        readReg(Int(d.rs1)); readReg(Int(d.rs2)); w.op(op); writeReg(Int(d.rd))
    }

    mutating func immop(_ d: DInst, _ op: UInt8) {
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
                exitKind = 1
                exitAt(cnt + 1, pcOffset: off + d.imm)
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
            w.op(W.br); w.u32(loopDepth + UInt32(openTargets.firstIndex(of: m)!))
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
            w.op(W.br); w.u32(loopDepth + UInt32(openTargets.firstIndex(of: m)!))
        }
    }

    mutating func addSkip(_ n: Int) {
        if n == 0 { return }
        w.get(lSkip); w.i64const(Int64(n)); w.op(W.i64add); w.set(lSkip)
    }

    /// Software TLB lookup for `addr` (in lAddr). Leaves the block before this
    /// instruction on a miss or a misaligned access; afterwards lHost holds the
    /// host address.
    mutating func tlb(write: Bool, size: Int, index: Int, off: Int32) {
        let L = BlockTranslator.self
        if size > 1 {
            // Misaligned: the interpreter assembles it.
            w.get(L.lAddr); w.i64const(Int64(size - 1)); w.op(W.i64and); w.op(W.i64eqz); w.op(W.i32eqz)
            w.op(W.if_); w.byte(W.void)
            loopDepth += 1
            exitKind = 7
            exitAt(index, pcOffset: off)
            loopDepth -= 1
            w.op(W.end)
        }
        // entry = tlb + ((addr >> 12) & 1023) << shift
        w.get(write ? L.lWT : L.lRT)
        w.get(L.lAddr); w.i64const(12); w.op(W.i64shrU)
        w.op(W.i32wrap); w.i32const(1023); w.op(W.i32and)
        w.i32const(tlbShift); w.op(W.i32shl)
        w.op(W.i32add)
        w.tee(L.lHost)
        w.load(W.i64load, align: 3, offset: 0)
        w.get(L.lAddr); w.i64const(12); w.op(W.i64shrU)
        w.op(W.i64ne)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        // Miss: let the emulator fill the entry; leave if it cannot.
        w.get(L.lAddr); w.i32const(write ? 1 : 0); w.i32const(0); w.i32const(0)
        w.op(0x10); w.u32(0)                   // call $jit_tlb
        w.tee(L.lHost)
        w.op(W.i32eqz)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        exitKind = 7
        exitAt(index, pcOffset: off)
        loopDepth -= 1
        w.op(W.end)
        loopDepth -= 1
        w.op(W.else_)
        // host = entry.host + (addr & 0xFFF)
        w.get(L.lHost); w.load(W.i32load, align: 2, offset: tlbHost)
        w.get(L.lAddr); w.op(W.i32wrap); w.i32const(0xFFF); w.op(W.i32and)
        w.op(W.i32add)
        w.set(L.lHost)
        w.op(W.end)
    }

    mutating func address(_ d: DInst) {
        readReg(Int(d.rs1)); w.i64const(Int64(d.imm)); w.op(W.i64add); w.set(BlockTranslator.lAddr)
    }

    mutating func loadOp(_ d: DInst, index: Int, off: Int32, size: Int, _ opcode: UInt8, align: UInt32) {
        address(d)
        tlb(write: false, size: size, index: index, off: off)
        w.get(BlockTranslator.lHost)
        w.load(opcode, align: align, offset: 0)
        writeReg(Int(d.rd))
    }

    mutating func storeOp(_ d: DInst, index: Int, off: Int32, size: Int, _ opcode: UInt8, align: UInt32) {
        address(d)
        tlb(write: true, size: size, index: index, off: off)
        w.get(BlockTranslator.lHost)
        readReg(Int(d.rs2))
        w.store(opcode, align: align, offset: 0)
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
        if !BlockTranslator.supported(d.op) {
            helperStep(d, index: cnt, off: off)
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
            } else if let target = forward[index] {
                branchForward(from: index, to: target)
            } else if off + d.imm == 0 && baseSpace[index] {
                loopBack(index)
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
                w.get(BlockTranslator.lA); w.i64const(Int64(bitPattern: sp.target)); w.op(W.i64ne)
                w.op(W.if_); w.byte(W.void)
                loopDepth += 1
                exitKind = 4
                exit(count: index + 1) { w in w.get(BlockTranslator.lA) }
                loopDepth -= 1
                w.op(W.end)
                if let g = crossings[index] { crossGuard(g, count: index + 1) }
                // Offsets of the following code count from the target.
                w.i64const(Int64(bitPattern: sp.target &- UInt64(bitPattern: Int64(sp.base))))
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
        case .fence:
            break
        default:
            break
        }
    }
}
