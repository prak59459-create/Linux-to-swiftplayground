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
}

/// State shared between the interpreter and translated blocks.
public struct JITContext {
    public var x: UnsafeMutablePointer<UInt64>
    public var rTLB: UnsafeMutablePointer<TLBEntry>?
    public var wTLB: UnsafeMutablePointer<TLBEntry>?
    /// Maximum number of instructions a block may run (loops check it).
    public var budget: Int32 = 0
    /// In: address of the block's first instruction. Out: next pc.
    public var pc: UInt64 = 0
    /// Current privilege level (part of the jump cache key).
    public var priv: UInt32 = 0
    /// Jump cache: virtual pc -> translated block (see `JITCacheEntry`).
    public var cache: UnsafeMutablePointer<JITCacheEntry>?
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
    static let lSkip: UInt32 = 44      // i64: instructions jumped over by forward branches in this iteration
    static let numI32Locals: UInt32 = 7
    static let numI64Locals: UInt32 = 5 + 31 + 1

    let ctxX: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.x)!)
    let ctxR: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.rTLB)!)
    let ctxW: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.wTLB)!)
    let ctxBudget: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.budget)!)
    let ctxPC: UInt32 = UInt32(MemoryLayout<JITContext>.offset(of: \JITContext.pc)!)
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

    static func regLocal(_ r: Int) -> UInt32 { return lReg0 + UInt32(r - 1) }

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

    static func endsBlock(_ op: DOp) -> Bool {
        return op == .jal || op == .jalr
    }

    // MARK: Register access

    mutating func readReg(_ r: Int) {
        if r == 0 || r == 32 { w.i64const(0) } else { w.get(BlockTranslator.regLocal(r)) }
    }

    /// Stores the value on the stack into rd (dropped for x0).
    mutating func writeReg(_ rd: Int) {
        if rd == 0 || rd == 32 { w.op(W.drop) } else { w.set(BlockTranslator.regLocal(rd)) }
    }

    // MARK: Exits

    /// Leave the block: record the next pc (pushed by `pushPC`) and the
    /// instruction count, then branch to the shared exit code, which writes
    /// the registers back.
    mutating func exit(count: Int, pushPC: (inout WasmWriter) -> Void) {
        pushPC(&w)
        w.set(BlockTranslator.lExitPC)
        w.get(BlockTranslator.lCnt)
        if count != 0 {
            w.i32const(Int32(count))
            w.op(W.i32add)
        }
        if !forward.isEmpty {
            w.get(BlockTranslator.lSkip); w.op(W.i32wrap); w.op(W.i32sub)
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
        w.get(BlockTranslator.lCnt)
        w.i32const(Int32(index + 1))
        w.op(W.i32add)
        if !forward.isEmpty {
            w.get(BlockTranslator.lSkip); w.op(W.i32wrap); w.op(W.i32sub)
            w.i64const(0); w.set(BlockTranslator.lSkip)
        }
        w.set(BlockTranslator.lCnt)
        w.get(BlockTranslator.lCnt)
        w.get(BlockTranslator.lBudget)
        w.op(W.i32geS)
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        exitAt(0, pcOffset: 0)
        loopDepth -= 1
        w.op(W.end)
        // br to the loop: depth = number of enclosing blocks inside the loop
        w.op(W.br)
        w.u32(loopDepth + UInt32(openTargets.count))
    }

    /// Branch to instruction `target` of the block (a later one): count the
    /// instructions jumped over and leave the WebAssembly block that ends there.
    mutating func branchForward(from index: Int, to target: Int) {
        let skipped = target - index - 1
        if skipped > 0 {
            w.get(BlockTranslator.lSkip); w.i64const(Int64(skipped)); w.op(W.i64add); w.set(BlockTranslator.lSkip)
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
    static func translateBody(slots: UnsafeMutablePointer<DInst>, start: Int, decode: (Int) -> Void) -> [UInt8]? {
        var t = BlockTranslator()
        var i = start
        var off: Int32 = 0
        var visited = Set<Int>([start])
        while i < Decoder.slotsPerPage && t.insts.count < maxInstructions {
            if slots[i].op == .undecoded { decode(i) }
            let d = slots[i]
            if !supported(d.op) { break }
            t.insts.append((d, off))
            if d.op == .jal {
                let target = off + d.imm
                let ti = start + Int(target / 2)
                if d.rd == 32 && d.imm > 0 && d.imm <= maxForwardJump {
                    // A short jump forward (e.g. over an else part): keep
                    // translating in order; if the target is reached it becomes
                    // a branch inside the function.
                } else if target != 0 && ti >= 0 && ti < Decoder.slotsPerPage && !visited.contains(ti)
                    && t.followed.count < maxFollowedJumps {
                    // Follow direct jumps (and calls) within the page: the block
                    // goes on at the target instead of ending here.
                    t.followed.insert(t.insts.count - 1)
                    visited.insert(ti)
                    off = target
                    i = ti
                    continue
                } else {
                    break
                }
            } else if endsBlock(d.op) {
                break
            }
            let len = Int32(d.len)
            off += len
            i += Int(len) / 2
            visited.insert(i)
        }
        if t.insts.isEmpty { return nil }
        // Registers used by the block.
        for (d, _) in t.insts {
            t.used[Int(d.rs1)] = true
            t.used[Int(d.rs2)] = true
            if d.rd != 32 { t.used[Int(d.rd)] = true; t.written[Int(d.rd)] = true }
        }
        for (d, o) in t.insts where (d.op == .beq || d.op == .bne || d.op == .blt || d.op == .bge || d.op == .bltu ||
                                    d.op == .bgeu || d.op == .beqC || d.op == .bneC || d.op == .jal) && o + d.imm == 0 {
            t.hasLoop = true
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
        t.emitBody()
        var body = WasmWriter()
        body.u32(2)
        body.u32(BlockTranslator.numI32Locals); body.byte(W.i32)
        body.u32(BlockTranslator.numI64Locals); body.byte(W.i64)
        body.bytes += t.w.bytes
        return body.bytes
    }

    /// A module with translated blocks as functions "f0", "f1"... of type
    /// (JITContext*) -> instructions executed, importing env.memory.
    static func batchModule(_ bodies: [[UInt8]]) -> [UInt8] {
        var m = WasmWriter()
        m.bytes = [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]
        m.section(1, [0x01, 0x60, 0x01, W.i32, 0x01, W.i32])
        var imp = WasmWriter()
        imp.u32(1)
        imp.u32(3); imp.bytes += Array("env".utf8)
        imp.u32(6); imp.bytes += Array("memory".utf8)
        imp.byte(0x02); imp.byte(0x00); imp.u32(0)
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
            exp.byte(0x00); exp.u32(UInt32(i))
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
            w.set(BlockTranslator.regLocal(r))
        }
        if !forward.isEmpty { w.i64const(0); w.set(BlockTranslator.lSkip) }
        w.op(W.block); w.byte(W.void)    // $exit
        w.op(W.loop); w.byte(W.void)     // $top
        loopDepth = 0
        // One WebAssembly block per forward target, all opened here and each
        // ended right before its target instruction (so they nest).
        openTargets = Array(Set(forward.values)).sorted()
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
            let next = followed.contains(lastIndex) ? last.1 + last.0.imm : last.1 + Int32(last.0.len)
            exitAt(insts.count, pcOffset: next)
        }
        w.op(W.end)             // loop
        w.op(W.end)             // $exit
        // Shared exit: write back registers, store pc, return the count.
        for r in 1..<32 where written[r] {
            w.get(BlockTranslator.lX)
            w.get(BlockTranslator.regLocal(r))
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
        w.op(W.i32eqz); w.op(W.brIf); w.u32(1)  // no progress: back to the interpreter
        w.get(1); w.get(4); w.op(W.i32add); w.tee(1)
        w.get(2); w.op(W.i32ltS)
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
        } else if off + d.imm == 0 {
            loopBack(index)
        } else {
            exitAt(index + 1, pcOffset: off + d.imm)
        }
        loopDepth -= 1
        w.op(W.end)
    }

    /// Software TLB lookup for `addr` (in lAddr). Leaves the block before this
    /// instruction on a miss or a misaligned access; afterwards lHost holds the
    /// host address.
    mutating func tlb(write: Bool, size: Int, index: Int, off: Int32) {
        // entry = tlb + ((addr >> 12) & 1023) << shift
        w.get(write ? BlockTranslator.lWT : BlockTranslator.lRT)
        w.get(BlockTranslator.lAddr); w.i64const(12); w.op(W.i64shrU)
        w.op(W.i32wrap); w.i32const(1023); w.op(W.i32and)
        w.i32const(tlbShift); w.op(W.i32shl)
        w.op(W.i32add)
        w.tee(BlockTranslator.lHost)
        w.load(W.i64load, align: 3, offset: 0)
        w.get(BlockTranslator.lAddr); w.i64const(12); w.op(W.i64shrU)
        w.op(W.i64ne)
        if size > 1 {
            w.get(BlockTranslator.lAddr); w.i64const(Int64(size - 1)); w.op(W.i64and)
            w.op(W.i32wrap)
            w.op(W.i32or)
        }
        w.op(W.if_); w.byte(W.void)
        loopDepth += 1
        exitAt(index, pcOffset: off)
        loopDepth -= 1
        w.op(W.end)
        // host = entry.host + (addr & 0xFFF)
        w.get(BlockTranslator.lHost); w.load(W.i32load, align: 2, offset: tlbHost)
        w.get(BlockTranslator.lAddr); w.op(W.i32wrap); w.i32const(0xFFF); w.op(W.i32and)
        w.op(W.i32add)
        w.set(BlockTranslator.lHost)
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

    mutating func emit(_ d: DInst, index: Int, off: Int32) {
        let rd = Int(d.rd)
        switch d.op {
        case .lui, .luiC:
            w.i64const(Int64(d.imm)); writeReg(rd)
        case .auipc:
            w.get(BlockTranslator.lPC); w.i64const(Int64(off) + Int64(d.imm)); w.op(W.i64add); writeReg(rd)
        case .jal:
            w.get(BlockTranslator.lPC); w.i64const(Int64(off) + Int64(d.len)); w.op(W.i64add); writeReg(rd)
            if followed.contains(index) {
                // The next instruction of the block is the jump target.
            } else if let target = forward[index] {
                branchForward(from: index, to: target)
            } else if off + d.imm == 0 {
                loopBack(index)
            } else {
                exitAt(index + 1, pcOffset: off + d.imm)
            }
        case .jalr:
            readReg(Int(d.rs1)); w.i64const(Int64(d.imm)); w.op(W.i64add); w.i64const(-2); w.op(W.i64and)
            w.set(BlockTranslator.lA)
            w.get(BlockTranslator.lPC); w.i64const(Int64(off) + Int64(d.len)); w.op(W.i64add); writeReg(rd)
            exit(count: index + 1) { w in w.get(BlockTranslator.lA) }
        case .beq, .beqC: branch(d, index: index, off: off, W.i64eq)
        case .bne, .bneC: branch(d, index: index, off: off, W.i64ne)
        case .blt: branch(d, index: index, off: off, W.i64ltS)
        case .bge: branch(d, index: index, off: off, W.i64geS)
        case .bltu: branch(d, index: index, off: off, W.i64ltU)
        case .bgeu: branch(d, index: index, off: off, W.i64geU)
        case .lb: loadOp(d, index: index, off: off, size: 1, W.i64load8s, align: 0)
        case .lbu: loadOp(d, index: index, off: off, size: 1, W.i64load8u, align: 0)
        case .lh: loadOp(d, index: index, off: off, size: 2, W.i64load16s, align: 1)
        case .lhu: loadOp(d, index: index, off: off, size: 2, W.i64load16u, align: 1)
        case .lw, .lwC: loadOp(d, index: index, off: off, size: 4, W.i64load32s, align: 2)
        case .lwu: loadOp(d, index: index, off: off, size: 4, W.i64load32u, align: 2)
        case .ld, .ldC: loadOp(d, index: index, off: off, size: 8, W.i64load, align: 3)
        case .sb: storeOp(d, index: index, off: off, size: 1, W.i64store8, align: 0)
        case .sh: storeOp(d, index: index, off: off, size: 2, W.i64store16, align: 1)
        case .sw, .swC: storeOp(d, index: index, off: off, size: 4, W.i64store32, align: 2)
        case .sd, .sdC: storeOp(d, index: index, off: off, size: 8, W.i64store, align: 3)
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
