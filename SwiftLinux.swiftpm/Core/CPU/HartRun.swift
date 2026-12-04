// HartRun.swift
// The main interpreter loop. Instructions come from the decoded-instruction
// cache (see Decoded.swift); common integer, load/store and branch instructions
// run here directly, everything else is handed to the full interpreter in
// HartExec.swift one instruction at a time.

import Foundation

/// Signature of a translated block: JITContext* -> instructions executed.
public typealias JITBlockFn = @convention(c) (UnsafeMutableRawPointer) -> Int32

/// Operand accessors for the slot being executed.
extension UnsafeMutablePointer where Pointee == DInst {
    @inline(__always) var rd: Int { return Int(truncatingIfNeeded: pointee.rd) }
    @inline(__always) var rs1: Int { return Int(truncatingIfNeeded: pointee.rs1) }
    @inline(__always) var rs2: Int { return Int(truncatingIfNeeded: pointee.rs2) }
    @inline(__always) var imm: UInt64 { return UInt64(bitPattern: Int64(pointee.imm)) }
    @inline(__always) var len: UInt64 { return UInt64(truncatingIfNeeded: pointee.len) }
}

extension Hart {

    /// The decoded-instruction loop pays off in optimized builds. Unoptimized
    /// builds (the plain Swift Playgrounds package) keep the original loop,
    /// which is faster there.
    public static let useDecodedCache: Bool = !_isDebugAssertConfiguration()

    /// Execute up to `count` instructions. Stops early when `breakBatch` is set
    /// (interrupt state changed, MMIO access, WFI, ...). Returns the number of
    /// instructions run.
    public func execute(_ count: Int) -> Int {
        if Hart.useDecodedCache { return executeDecoded(count) }
        return executeLegacy(count)
    }

    func executeDecoded(_ count: Int) -> Int {
        let x = self.x
        let f = self.f
        let s = self.s
        var n = 0
        var extra = 0
        s.pointee.breakBatch = false
        var pc = s.pointee.pc
        // Re-check the current page at the start of every batch: devices may
        // have rewritten code in the meantime.
        s.pointee.decBase = UInt64.max
        var decBase = UInt64.max
        var page = Hart.noPage
        var rTLB = s.pointee.rTLB!
        var wTLB = s.pointee.wTLB!
        #if arch(wasm32)
        // After translated code returned at an instruction it does not handle,
        // the interpreter runs that one instruction and then goes back to
        // `run`, where a translation of the next one may take over.
        var fromJIT = false
        var bounceSlot: UnsafeMutablePointer<DInst>? = nil
        #endif

        run: while n < count {
            let off0 = pc &- decBase
            if off0 > 0xFFF {
                s.pointee.pc = pc
                if enterDecodedPage() {
                    decBase = s.pointee.decBase
                    page = s.pointee.decPage!
                } else {
                    // Exception on fetch, or a firmware gate ran.
                    n &+= 1
                    x[0] = 0
                    pc = s.pointee.pc
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
                continue
            }
            var slot = page + Int(truncatingIfNeeded: off0 &>> 1)
            #if arch(wasm32)
            bounceSlot = nil
            if let jt = s.pointee.decJit {
                let ji = Int(truncatingIfNeeded: off0 &>> 1)
                let v = jt[ji]
                if fromJIT {
                    fromJIT = false
                    if v < 0x8000_0000 { bounceSlot = slot }
                    #if JITPROFILE
                    Hart.profile[v >= 0x8000_0000 ? 498 : 499] &+= 1
                    if v < 0x8000_0000 {
                        Hart.missProfile[pc, default: 0] &+= 1
                        if slot.pointee.op == .undecoded { decodeSlot(slot, page) }
                        let k = v == Hart.jitQueued ? 1 : (v == Hart.jitNever ? 2 : 0)
                        var c = Hart.missKinds[pc] ?? [0, 0, 0]
                        c[k] += 1
                        Hart.missKinds[pc] = c
                        Hart.missInfo[pc] = String(format: "op %d raw %08x counting %d queued %d never %d (threshold %d)", Int(slot.pointee.op.rawValue), slot.pointee.raw, c[0], c[1], c[2], Int(jitThreshold))
                    }
                    #endif
                }
                if v >= 0x8000_0000, jitDispatcher != 0, let cache = jitCache {
                    // Translated code for this entry point: remember it in the
                    // jump cache and let the dispatcher chain blocks from here.
                    if bus.jitCodeDirty {
                        bus.jitCodeDirty = false
                        clearJITCache()
                    }
                    let ctx = jitCtx
                    // Privilege level and jump cache generation (see clearJITCache).
                    let priv = UInt32(truncatingIfNeeded: s.pointee.priv) | (jitCacheGen << 2)
                    // The first entry of its set; a current entry there for
                    // another pc moves to the second (whose entry goes).
                    let ce = cache + JITCache.set(pc)
                    if ce.pointee.pc != pc && ce.pointee.priv >> 2 == jitCacheGen { (ce + 1).pointee = ce.pointee }
                    ce.pointee.pc = pc
                    ce.pointee.fn = v & 0x7FFF_FFFF
                    ce.pointee.priv = priv
                    jitTouch(v & 0x7FFF_FFFF)
                    ctx.pointee.rTLB = rTLB
                    ctx.pointee.wTLB = wTLB
                    ctx.pointee.xTLB = s.pointee.xTLB
                    ctx.pointee.budget = Int32(truncatingIfNeeded: min(count &- n, 1 << 30))
                    ctx.pointee.pc = pc
                    ctx.pointee.priv = priv
                    ctx.pointee.cache = cache
                    ctx.pointee.stop = 0
                    // Another hart may have asked this one to stop (after the
                    // reset of `stop`, which it sets after breakBatch).
                    if smp && s.pointee.breakBatch { break run }
                    let fn = unsafeBitCast(UInt(jitDispatcher), to: JITBlockFn.self)
                    #if JITPROFILE
                    // Debugging: run a selected block alone and compare with the interpreter.
                    let verify = !jitVerifyBlocks.isEmpty && jitVerifyBlocks.contains(pc)
                    var saved = [UInt64]()
                    if verify {
                        saved = [UInt64](repeating: 0, count: 32)
                        clearJITCache()
                        ce.pointee.pc = pc
                        ce.pointee.fn = v & 0x7FFF_FFFF
                        ce.pointee.priv = priv
                        for i in 0..<32 { saved[i] = x[i] }
                    }
                    #endif
                    let done = Int(fn(UnsafeMutableRawPointer(ctx)))
                    #if JITPROFILE
                    if done > Int(ctx.pointee.budget) + 1000 || done < 0, let log = Hart.stepLog, jitVerifyCount < 20 {
                        jitVerifyCount += 1
                        log(String(format: "BAD COUNT %d (budget %d) entry %llx exit pc %llx", done, Int(ctx.pointee.budget), pc, ctx.pointee.pc))
                    }
                    if verify { clearJITCache() }
                    if verify && !jitResync && done > 0 {
                        let jitX = (0..<32).map { x[$0] }
                        let jitPC = ctx.pointee.pc
                        for i in 0..<32 { x[i] = saved[i] }
                        s.pointee.pc = pc
                        let ran = executeLegacy(done)
                        var diff = ""
                        for i in 1..<32 where x[i] != jitX[i] { diff += String(format: " x%d jit=%llx interp=%llx", i, jitX[i], x[i]) }
                        if s.pointee.pc != jitPC || ran != done { diff += String(format: " pc jit=%llx interp=%llx ran %d/%d", jitPC, s.pointee.pc, ran, done) }
                        if !diff.isEmpty, let log = Hart.stepLog {
                            var regs = ""
                            for i in 1..<32 { regs += String(format: " x%d=%llx", i, saved[i]) }
                            log(String(format: "VERIFY MISMATCH block %llx after %d:", pc, done) + diff + "\n  entry" + regs)
                        }
                        jitVerifyCount += 1
                        if jitVerifyCount % 1000 == 1, let log = Hart.stepLog { log("verified \(jitVerifyCount)") }
                        // Other blocks must not chain into it unchecked.
                        clearJITCache()
                        // Continue from the interpreter's state.
                        pc = s.pointee.pc
                        n &+= ran
                        decBase = UInt64.max
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                        continue run
                    }
                    #endif
                    jitEntries &+= 1
                    jitInstructions &+= UInt64(done)
                    if jitResync {
                        // An instruction run through jitStep changed state the
                        // loop caches (or trapped).
                        jitResync = false
                        n &+= done
                        pc = ctx.pointee.pc
                        decBase = UInt64.max
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                        continue run
                    }
                    if done > 0 {
                        n &+= done
                        pc = ctx.pointee.pc
                        fromJIT = true
                        // (Translated code also sets it: interrupts enabled
                        // with one pending.)
                        if s.pointee.breakBatch { break run }
                        continue run
                    }
                    // Left before its first instruction: interpret it.
                    #if JITPROFILE
                    if Hart.profile[505] < 30, let log = Hart.stepLog {
                        Hart.profile[505] &+= 1
                        log(String(format: "no progress at %llx priv %d raw %08x op %d", pc, Int(s.pointee.priv), slot.pointee.raw, Int(slot.pointee.op.rawValue)))
                    }
                    #endif
                    bounceSlot = slot
                } else if v < jitThreshold {
                    jt[ji] = v &+ 1
                } else if v < Hart.jitQueued {
                    // (At or beyond the threshold: it may have been lowered.)
                    queueBlock(page, ji, pc)
                    // (The translation cache may have been dropped: enter the page again.)
                    if s.pointee.decJit == nil { decBase = UInt64.max }
                    continue run
                }
            }
            #endif
            // Straight-line code: walk the slots without recomputing them from
            // pc. Control transfers, page ends and slow paths restart `run`.
            step: while true {
            #if arch(wasm32)
            if let b = bounceSlot, b != slot {
                bounceSlot = nil
                continue run
            }
            #endif
            // Fields are read where they are used: copying the whole slot into
            // locals up front costs more than it saves.
            let d = slot
            n &+= 1
            #if JITPROFILE
            Hart.profile[Int(d.pointee.op.rawValue)] &+= 1
            if d.pointee.op == .legacy { Hart.profile[256 + Int(d.pointee.raw & 0x7F)] &+= 1 }
            #endif

            switch d.pointee.op {
            case .undecoded:
                n &-= 1
                decodeSlot(slot, page)
                continue step

            case .pageEnd:
                // pc already points to the first byte of the next page.
                n &-= 1
                continue run

            case .legacy:
                n &-= 1
                s.pointee.pc = pc
                extra &+= executeLegacy(1)
                x[0] = 0
                pc = s.pointee.pc
                decBase = s.pointee.decBase
                if decBase != UInt64.max { page = s.pointee.decPage! }
                rTLB = s.pointee.rTLB!
                wTLB = s.pointee.wTLB!
                if s.pointee.breakBatch { break run }
                continue run

            // MARK: Upper immediates and jumps
            case .lui:
                x[d.rd] = d.imm
            case .luiC:
                x[d.rd] = d.imm
                pc &+= 2
                slot += 1
                continue step
            case .auipc:
                x[d.rd] = pc &+ d.imm
            case .jal:
                x[d.rd] = pc &+ d.len
                pc = pc &+ d.imm
                continue run
            case .jalr:
                let target = (x[d.rs1] &+ d.imm) & ~1
                x[d.rd] = pc &+ d.len
                #if arch(wasm32)
                if let h = jalrHints {
                    // Remembered for translations that follow this jump.
                    let i = Int(truncatingIfNeeded: (pc &>> 1) & UInt64(Hart.hintCount - 1)) &* 2
                    h[i] = pc
                    h[i &+ 1] = target
                }
                #endif
                pc = target
                continue run

            // MARK: Branches
            case .beq:
                if x[d.rs1] == x[d.rs2] { pc = pc &+ d.imm; continue run }
            case .beqC:
                if x[d.rs1] == x[d.rs2] { pc = pc &+ d.imm; continue run }
                pc &+= 2
                slot += 1
                continue step
            case .bne:
                if x[d.rs1] != x[d.rs2] { pc = pc &+ d.imm; continue run }
            case .bneC:
                if x[d.rs1] != x[d.rs2] { pc = pc &+ d.imm; continue run }
                pc &+= 2
                slot += 1
                continue step
            case .blt:
                if Int64(bitPattern: x[d.rs1]) < Int64(bitPattern: x[d.rs2]) { pc = pc &+ d.imm; continue run }
            case .bge:
                if Int64(bitPattern: x[d.rs1]) >= Int64(bitPattern: x[d.rs2]) { pc = pc &+ d.imm; continue run }
            case .bltu:
                if x[d.rs1] < x[d.rs2] { pc = pc &+ d.imm; continue run }
            case .bgeu:
                if x[d.rs1] >= x[d.rs2] { pc = pc &+ d.imm; continue run }

            // MARK: Loads
            case .ld:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = rTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && (addr & 7) == 0 {
                    x[d.rd] = (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt64.self).pointee
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 8) {
                        x[d.rd] = v
                        if s.pointee.breakBatch { pc &+= d.len; break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                        continue run
                    }
                }
            case .ldC:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = rTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && (addr & 7) == 0 {
                    x[d.rd] = (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt64.self).pointee
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 8) {
                        x[d.rd] = v
                        if s.pointee.breakBatch { pc &+= d.len; break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                        continue run
                    }
                }
                pc &+= 2
                slot += 1
                continue step
            case .lw:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = rTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && (addr & 3) == 0 {
                    x[d.rd] = sext32(UInt64((e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee))
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 4) {
                        x[d.rd] = sext32(v)
                        if s.pointee.breakBatch { pc &+= d.len; break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                        continue run
                    }
                }
            case .lwC:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = rTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && (addr & 3) == 0 {
                    x[d.rd] = sext32(UInt64((e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee))
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 4) {
                        x[d.rd] = sext32(v)
                        if s.pointee.breakBatch { pc &+= d.len; break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                        continue run
                    }
                }
                pc &+= 2
                slot += 1
                continue step
            case .lwu:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = rTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && (addr & 3) == 0 {
                    x[d.rd] = UInt64((e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee)
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 4) {
                        x[d.rd] = v
                        if s.pointee.breakBatch { pc &+= d.len; break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                        continue run
                    }
                }
            case .lh:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = rTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && (addr & 1) == 0 {
                    x[d.rd] = UInt64(bitPattern: Int64((e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: Int16.self).pointee))
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 2) {
                        x[d.rd] = UInt64(bitPattern: Int64(Int16(truncatingIfNeeded: v)))
                        if s.pointee.breakBatch { pc &+= d.len; break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                        continue run
                    }
                }
            case .lhu:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = rTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && (addr & 1) == 0 {
                    x[d.rd] = UInt64((e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt16.self).pointee)
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 2) {
                        x[d.rd] = v
                        if s.pointee.breakBatch { pc &+= d.len; break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                        continue run
                    }
                }
            case .lb:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = rTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn {
                    x[d.rd] = UInt64(bitPattern: Int64(e.pointee.host!.load(fromByteOffset: Int(truncatingIfNeeded: addr & 0xFFF), as: Int8.self)))
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 1) {
                        x[d.rd] = UInt64(bitPattern: Int64(Int8(truncatingIfNeeded: v)))
                        if s.pointee.breakBatch { pc &+= d.len; break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                        continue run
                    }
                }
            case .lbu:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = rTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn {
                    x[d.rd] = UInt64(e.pointee.host!.load(fromByteOffset: Int(truncatingIfNeeded: addr & 0xFFF), as: UInt8.self))
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 1) {
                        x[d.rd] = v
                        if s.pointee.breakBatch { pc &+= d.len; break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                        continue run
                    }
                }

            // MARK: Stores
            case .sd:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = wTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && (addr & 7) == 0 {
                    (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt64.self).pointee = x[d.rs2]
                } else {
                    s.pointee.pc = pc
                    if storeSlow(addr, 8, x[d.rs2]) { pc &+= d.len; s.pointee.pc = pc } else { pc = s.pointee.pc }
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
            case .sdC:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = wTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && (addr & 7) == 0 {
                    (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt64.self).pointee = x[d.rs2]
                } else {
                    s.pointee.pc = pc
                    if storeSlow(addr, 8, x[d.rs2]) { pc &+= d.len; s.pointee.pc = pc } else { pc = s.pointee.pc }
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
                pc &+= 2
                slot += 1
                continue step
            case .sw:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = wTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && (addr & 3) == 0 {
                    (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee = UInt32(truncatingIfNeeded: x[d.rs2])
                } else {
                    s.pointee.pc = pc
                    if storeSlow(addr, 4, x[d.rs2]) { pc &+= d.len; s.pointee.pc = pc } else { pc = s.pointee.pc }
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
            case .swC:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = wTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && (addr & 3) == 0 {
                    (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee = UInt32(truncatingIfNeeded: x[d.rs2])
                } else {
                    s.pointee.pc = pc
                    if storeSlow(addr, 4, x[d.rs2]) { pc &+= d.len; s.pointee.pc = pc } else { pc = s.pointee.pc }
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
                pc &+= 2
                slot += 1
                continue step
            case .sh:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = wTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && (addr & 1) == 0 {
                    (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt16.self).pointee = UInt16(truncatingIfNeeded: x[d.rs2])
                } else {
                    s.pointee.pc = pc
                    if storeSlow(addr, 2, x[d.rs2]) { pc &+= d.len; s.pointee.pc = pc } else { pc = s.pointee.pc }
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
            case .sb:
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                let e = wTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn {
                    e.pointee.host!.storeBytes(of: UInt8(truncatingIfNeeded: x[d.rs2]), toByteOffset: Int(truncatingIfNeeded: addr & 0xFFF), as: UInt8.self)
                } else {
                    s.pointee.pc = pc
                    if storeSlow(addr, 1, x[d.rs2]) { pc &+= d.len; s.pointee.pc = pc } else { pc = s.pointee.pc }
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }

            // MARK: Floating-point loads and stores
            case .fld, .flw, .fsd, .fsw, .fldC, .fsdC:
                if (s.pointee.mstatus & MStatus.FS) == 0 {
                    s.pointee.pc = pc
                    illegal(d.pointee.raw)
                    pc = s.pointee.pc
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
                let addr = x[d.rs1] &+ d.imm
                let vpn = addr &>> 12
                var done = false
                switch d.pointee.op {
                case .fld, .fldC:
                    let e = rTLB + Hart.tlbIndex(vpn)
                    if e.pointee.tag == vpn && (addr & 7) == 0 {
                        f[d.rd] = (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt64.self).pointee
                        setFSDirty()
                        done = true
                    }
                case .flw:
                    let e = rTLB + Hart.tlbIndex(vpn)
                    if e.pointee.tag == vpn && (addr & 3) == 0 {
                        let v = UInt64((e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee)
                        f[d.rd] = 0xFFFF_FFFF_0000_0000 | v
                        setFSDirty()
                        done = true
                    }
                case .fsd, .fsdC:
                    let e = wTLB + Hart.tlbIndex(vpn)
                    if e.pointee.tag == vpn && (addr & 7) == 0 {
                        (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt64.self).pointee = f[d.rs2]
                        done = true
                    }
                default: // .fsw
                    let e = wTLB + Hart.tlbIndex(vpn)
                    if e.pointee.tag == vpn && (addr & 3) == 0 {
                        (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee = UInt32(truncatingIfNeeded: f[d.rs2])
                        done = true
                    }
                }
                if !done {
                    // Slow path: the full interpreter handles faults and MMIO.
                    n &-= 1
                    s.pointee.pc = pc
                    extra &+= executeLegacy(1)
                    x[0] = 0
                    pc = s.pointee.pc
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
                // Both lengths occur here (C.FLD / C.FSD).
                pc &+= d.len
                slot += Int(truncatingIfNeeded: d.pointee.len &>> 1)
                continue step

            // MARK: Integer register-immediate
            case .addi:
                x[d.rd] = x[d.rs1] &+ d.imm
            case .addiC:
                x[d.rd] = x[d.rs1] &+ d.imm
                pc &+= 2
                slot += 1
                continue step
            case .slti:
                x[d.rd] = Int64(bitPattern: x[d.rs1]) < Int64(bitPattern: d.imm) ? 1 : 0
            case .sltiu:
                x[d.rd] = x[d.rs1] < d.imm ? 1 : 0
            case .xori:
                x[d.rd] = x[d.rs1] ^ d.imm
            case .ori:
                x[d.rd] = x[d.rs1] | d.imm
            case .andi:
                x[d.rd] = x[d.rs1] & d.imm
            case .andiC:
                x[d.rd] = x[d.rs1] & d.imm
                pc &+= 2
                slot += 1
                continue step
            case .slli:
                x[d.rd] = x[d.rs1] &<< d.imm
            case .slliC:
                x[d.rd] = x[d.rs1] &<< d.imm
                pc &+= 2
                slot += 1
                continue step
            case .srli:
                x[d.rd] = x[d.rs1] &>> d.imm
            case .srliC:
                x[d.rd] = x[d.rs1] &>> d.imm
                pc &+= 2
                slot += 1
                continue step
            case .srai:
                x[d.rd] = UInt64(bitPattern: Int64(bitPattern: x[d.rs1]) &>> Int64(bitPattern: d.imm))
            case .sraiC:
                x[d.rd] = UInt64(bitPattern: Int64(bitPattern: x[d.rs1]) &>> Int64(bitPattern: d.imm))
                pc &+= 2
                slot += 1
                continue step
            case .addiw:
                x[d.rd] = sext32(x[d.rs1] &+ d.imm)
            case .addiwC:
                x[d.rd] = sext32(x[d.rs1] &+ d.imm)
                pc &+= 2
                slot += 1
                continue step
            case .slliw:
                x[d.rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[d.rs1]) &<< UInt32(truncatingIfNeeded: d.imm)))
            case .srliw:
                x[d.rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[d.rs1]) &>> UInt32(truncatingIfNeeded: d.imm)))
            case .sraiw:
                x[d.rd] = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: x[d.rs1]) &>> Int32(truncatingIfNeeded: d.imm)))

            // MARK: Integer register-register
            case .add:
                x[d.rd] = x[d.rs1] &+ x[d.rs2]
            case .addC:
                x[d.rd] = x[d.rs1] &+ x[d.rs2]
                pc &+= 2
                slot += 1
                continue step
            case .sub:
                x[d.rd] = x[d.rs1] &- x[d.rs2]
            case .subC:
                x[d.rd] = x[d.rs1] &- x[d.rs2]
                pc &+= 2
                slot += 1
                continue step
            case .sll:
                x[d.rd] = x[d.rs1] &<< x[d.rs2]
            case .slt:
                x[d.rd] = Int64(bitPattern: x[d.rs1]) < Int64(bitPattern: x[d.rs2]) ? 1 : 0
            case .sltu:
                x[d.rd] = x[d.rs1] < x[d.rs2] ? 1 : 0
            case .xor:
                x[d.rd] = x[d.rs1] ^ x[d.rs2]
            case .xorC:
                x[d.rd] = x[d.rs1] ^ x[d.rs2]
                pc &+= 2
                slot += 1
                continue step
            case .srl:
                x[d.rd] = x[d.rs1] &>> x[d.rs2]
            case .sra:
                x[d.rd] = UInt64(bitPattern: Int64(bitPattern: x[d.rs1]) &>> Int64(bitPattern: x[d.rs2] & 63))
            case .or:
                x[d.rd] = x[d.rs1] | x[d.rs2]
            case .orC:
                x[d.rd] = x[d.rs1] | x[d.rs2]
                pc &+= 2
                slot += 1
                continue step
            case .and:
                x[d.rd] = x[d.rs1] & x[d.rs2]
            case .andC:
                x[d.rd] = x[d.rs1] & x[d.rs2]
                pc &+= 2
                slot += 1
                continue step
            case .addw:
                x[d.rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[d.rs1]) &+ UInt32(truncatingIfNeeded: x[d.rs2])))
            case .addwC:
                x[d.rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[d.rs1]) &+ UInt32(truncatingIfNeeded: x[d.rs2])))
                pc &+= 2
                slot += 1
                continue step
            case .subw:
                x[d.rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[d.rs1]) &- UInt32(truncatingIfNeeded: x[d.rs2])))
            case .subwC:
                x[d.rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[d.rs1]) &- UInt32(truncatingIfNeeded: x[d.rs2])))
                pc &+= 2
                slot += 1
                continue step
            case .sllw:
                x[d.rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[d.rs1]) &<< (UInt32(truncatingIfNeeded: x[d.rs2]) & 31)))
            case .srlw:
                x[d.rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[d.rs1]) &>> (UInt32(truncatingIfNeeded: x[d.rs2]) & 31)))
            case .sraw:
                x[d.rd] = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: x[d.rs1]) &>> Int32(truncatingIfNeeded: x[d.rs2] & 31)))

            // MARK: Multiply / divide
            case .mul:
                x[d.rd] = x[d.rs1] &* x[d.rs2]
            case .mulh:
                x[d.rd] = UInt64(bitPattern: Int64(bitPattern: x[d.rs1]).multipliedFullWidth(by: Int64(bitPattern: x[d.rs2])).high)
            case .mulhsu:
                let a = x[d.rs1], b = x[d.rs2]
                var hi = a.multipliedFullWidth(by: b).high
                if Int64(bitPattern: a) < 0 { hi = hi &- b }
                x[d.rd] = hi
            case .mulhu:
                x[d.rd] = x[d.rs1].multipliedFullWidth(by: x[d.rs2]).high
            case .div:
                let sa = Int64(bitPattern: x[d.rs1]), sb = Int64(bitPattern: x[d.rs2])
                if sb == 0 { x[d.rd] = UInt64.max }
                else if sa == Int64.min && sb == -1 { x[d.rd] = UInt64(bitPattern: sa) }
                else { x[d.rd] = UInt64(bitPattern: sa / sb) }
            case .divu:
                let a = x[d.rs1], b = x[d.rs2]
                x[d.rd] = b == 0 ? UInt64.max : a / b
            case .rem:
                let sa = Int64(bitPattern: x[d.rs1]), sb = Int64(bitPattern: x[d.rs2])
                if sb == 0 { x[d.rd] = UInt64(bitPattern: sa) }
                else if sa == Int64.min && sb == -1 { x[d.rd] = 0 }
                else { x[d.rd] = UInt64(bitPattern: sa % sb) }
            case .remu:
                let a = x[d.rs1], b = x[d.rs2]
                x[d.rd] = b == 0 ? a : a % b
            case .mulw:
                x[d.rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[d.rs1]) &* UInt32(truncatingIfNeeded: x[d.rs2])))
            case .divw:
                let sa = Int32(truncatingIfNeeded: x[d.rs1]), sb = Int32(truncatingIfNeeded: x[d.rs2])
                if sb == 0 { x[d.rd] = UInt64.max }
                else if sa == Int32.min && sb == -1 { x[d.rd] = UInt64(bitPattern: Int64(sa)) }
                else { x[d.rd] = UInt64(bitPattern: Int64(sa / sb)) }
            case .divuw:
                let a = UInt32(truncatingIfNeeded: x[d.rs1]), b = UInt32(truncatingIfNeeded: x[d.rs2])
                x[d.rd] = b == 0 ? UInt64.max : sext32(UInt64(a / b))
            case .remw:
                let sa = Int32(truncatingIfNeeded: x[d.rs1]), sb = Int32(truncatingIfNeeded: x[d.rs2])
                if sb == 0 { x[d.rd] = UInt64(bitPattern: Int64(sa)) }
                else if sa == Int32.min && sb == -1 { x[d.rd] = 0 }
                else { x[d.rd] = UInt64(bitPattern: Int64(sa % sb)) }
            case .remuw:
                let a = UInt32(truncatingIfNeeded: x[d.rs1]), b = UInt32(truncatingIfNeeded: x[d.rs2])
                x[d.rd] = b == 0 ? sext32(UInt64(a)) : sext32(UInt64(a % b))

            // MARK: Zba
            case .sh1add:
                x[d.rd] = (x[d.rs1] &<< 1) &+ x[d.rs2]
            case .sh2add:
                x[d.rd] = (x[d.rs1] &<< 2) &+ x[d.rs2]
            case .sh3add:
                x[d.rd] = (x[d.rs1] &<< 3) &+ x[d.rs2]
            case .adduw:
                x[d.rd] = (x[d.rs1] & 0xFFFF_FFFF) &+ x[d.rs2]
            case .sh1adduw:
                x[d.rd] = ((x[d.rs1] & 0xFFFF_FFFF) &<< 1) &+ x[d.rs2]
            case .sh2adduw:
                x[d.rd] = ((x[d.rs1] & 0xFFFF_FFFF) &<< 2) &+ x[d.rs2]
            case .sh3adduw:
                x[d.rd] = ((x[d.rs1] & 0xFFFF_FFFF) &<< 3) &+ x[d.rs2]
            case .slliuw:
                x[d.rd] = (x[d.rs1] & 0xFFFF_FFFF) &<< d.imm

            // MARK: Zbb
            case .andn:
                x[d.rd] = x[d.rs1] & ~x[d.rs2]
            case .orn:
                x[d.rd] = x[d.rs1] | ~x[d.rs2]
            case .xnor:
                x[d.rd] = ~(x[d.rs1] ^ x[d.rs2])
            case .min:
                let a = x[d.rs1], b = x[d.rs2]
                x[d.rd] = Int64(bitPattern: a) < Int64(bitPattern: b) ? a : b
            case .minu:
                let a = x[d.rs1], b = x[d.rs2]
                x[d.rd] = a < b ? a : b
            case .max:
                let a = x[d.rs1], b = x[d.rs2]
                x[d.rd] = Int64(bitPattern: a) > Int64(bitPattern: b) ? a : b
            case .maxu:
                let a = x[d.rs1], b = x[d.rs2]
                x[d.rd] = a > b ? a : b
            case .rol:
                let a = x[d.rs1], sh = x[d.rs2] & 63
                x[d.rd] = (a &<< sh) | (a &>> (64 &- sh))
            case .ror:
                let a = x[d.rs1], sh = x[d.rs2] & 63
                x[d.rd] = (a &>> sh) | (a &<< (64 &- sh))
            case .rori:
                let a = x[d.rs1]
                x[d.rd] = (a &>> d.imm) | (a &<< (64 &- d.imm))
            case .rolw:
                let a = UInt32(truncatingIfNeeded: x[d.rs1]), sh = UInt32(truncatingIfNeeded: x[d.rs2]) & 31
                x[d.rd] = sext32(UInt64((a &<< sh) | (a &>> (32 &- sh))))
            case .rorw:
                let a = UInt32(truncatingIfNeeded: x[d.rs1]), sh = UInt32(truncatingIfNeeded: x[d.rs2]) & 31
                x[d.rd] = sext32(UInt64((a &>> sh) | (a &<< (32 &- sh))))
            case .roriw:
                let a = UInt32(truncatingIfNeeded: x[d.rs1]), sh = UInt32(truncatingIfNeeded: d.imm)
                x[d.rd] = sext32(UInt64((a &>> sh) | (a &<< (32 &- sh))))
            case .clz:
                x[d.rd] = UInt64(x[d.rs1].leadingZeroBitCount)
            case .ctz:
                x[d.rd] = UInt64(x[d.rs1].trailingZeroBitCount)
            case .cpop:
                x[d.rd] = UInt64(x[d.rs1].nonzeroBitCount)
            case .clzw:
                x[d.rd] = UInt64(UInt32(truncatingIfNeeded: x[d.rs1]).leadingZeroBitCount)
            case .ctzw:
                x[d.rd] = UInt64(UInt32(truncatingIfNeeded: x[d.rs1]).trailingZeroBitCount)
            case .cpopw:
                x[d.rd] = UInt64(UInt32(truncatingIfNeeded: x[d.rs1]).nonzeroBitCount)
            case .sextb:
                x[d.rd] = UInt64(bitPattern: Int64(Int8(truncatingIfNeeded: x[d.rs1])))
            case .sexth:
                x[d.rd] = UInt64(bitPattern: Int64(Int16(truncatingIfNeeded: x[d.rs1])))
            case .zexth:
                x[d.rd] = x[d.rs1] & 0xFFFF
            case .rev8:
                x[d.rd] = x[d.rs1].byteSwapped
            case .orcb:
                let a = x[d.rs1]
                var r: UInt64 = 0
                var i: UInt64 = 0
                while i < 64 {
                    if (a &>> i) & 0xFF != 0 { r |= 0xFF &<< i }
                    i &+= 8
                }
                x[d.rd] = r

            // MARK: Zicond / Zbs
            case .czeroeqz:
                x[d.rd] = x[d.rs2] == 0 ? 0 : x[d.rs1]
            case .czeronez:
                x[d.rd] = x[d.rs2] != 0 ? 0 : x[d.rs1]
            case .bclr:
                x[d.rd] = x[d.rs1] & ~(1 &<< (x[d.rs2] & 63))
            case .bclri:
                x[d.rd] = x[d.rs1] & ~(1 &<< d.imm)
            case .bext:
                x[d.rd] = (x[d.rs1] &>> (x[d.rs2] & 63)) & 1
            case .bexti:
                x[d.rd] = (x[d.rs1] &>> d.imm) & 1
            case .binv:
                x[d.rd] = x[d.rs1] ^ (1 &<< (x[d.rs2] & 63))
            case .binvi:
                x[d.rd] = x[d.rs1] ^ (1 &<< d.imm)
            case .bset:
                x[d.rd] = x[d.rs1] | (1 &<< (x[d.rs2] & 63))
            case .bseti:
                x[d.rd] = x[d.rs1] | (1 &<< d.imm)

            // MARK: Floating point (fused multiply-add and arithmetic)
            case .fmaddd, .fmsubd, .fnmsubd, .fnmaddd, .faddd, .fsubd, .fmuld, .fdivd,
                 .fmadds, .fmsubs, .fnmsubs, .fnmadds, .fadds, .fsubs, .fmuls, .fdivs:
                var rm = UInt64(d.pointee.rm)
                if rm == 7 { rm = s.pointee.frm }
                if rm > 4 || (s.pointee.mstatus & MStatus.FS) == 0 {
                    // Illegal: let the full interpreter raise it.
                    n &-= 1
                    s.pointee.pc = pc
                    extra &+= executeLegacy(1)
                    x[0] = 0
                    pc = s.pointee.pc
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
                executeFastFP(d.pointee, rm)
            case .fsgnjd, .fsgnjnd, .fsgnjxd, .fmvxd, .fmvdx:
                if (s.pointee.mstatus & MStatus.FS) == 0 {
                    s.pointee.pc = pc
                    illegal(d.pointee.raw)
                    pc = s.pointee.pc
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
                let sign: UInt64 = 0x8000_0000_0000_0000
                switch d.pointee.op {
                case .fsgnjd:
                    f[d.rd] = (f[d.rs1] & ~sign) | (f[d.rs2] & sign)
                    setFSDirty()
                case .fsgnjnd:
                    f[d.rd] = (f[d.rs1] & ~sign) | (~f[d.rs2] & sign)
                    setFSDirty()
                case .fsgnjxd:
                    f[d.rd] = f[d.rs1] ^ (f[d.rs2] & sign)
                    setFSDirty()
                case .fmvxd:
                    x[d.rd] = f[d.rs1]
                default: // .fmvdx
                    f[d.rd] = x[d.rs1]
                    setFSDirty()
                }

            // MARK: Atomic memory operations (fast path for cached pages)
            case .amow, .amod:
                let addr = x[d.rs1]
                let vpn = addr &>> 12
                let e = wTLB + Hart.tlbIndex(vpn)
                let size: UInt64 = d.pointee.op == .amod ? 8 : 4
                if e.pointee.tag == vpn && (addr & (size &- 1)) == 0 && amoFast(d.pointee, e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)) {
                    // done
                } else {
                    n &-= 1
                    s.pointee.pc = pc
                    extra &+= executeLegacy(1)
                    x[0] = 0
                    pc = s.pointee.pc
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
            case .cbozero:
                let base = x[d.rs1] & ~UInt64(63)
                let vpn = base &>> 12
                let e = wTLB + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn && cboZeroAllowed() {
                    memset(e.pointee.host! + Int(truncatingIfNeeded: base & 0xFFF), 0, 64)
                } else {
                    n &-= 1
                    s.pointee.pc = pc
                    extra &+= executeLegacy(1)
                    x[0] = 0
                    pc = s.pointee.pc
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }

            // MARK: Fences
            case .fence:
                if smp { HostAtomic.fence() }
            case .fencei:
                fenceI()
                decBase = UInt64.max
                pc &+= d.len
                continue run
            }
            // Fall-through: the next instruction in sequence. Only 4-byte
            // instructions get here; compressed ones have their own cases
            // (a constant step keeps the next slot address independent of a load).
            pc &+= 4
            slot += 2
            }
        }
        s.pointee.pc = pc
        s.pointee.instret &+= UInt64(n)
        return n &+ extra
    }

    /// Floating-point arithmetic for decoded instructions (rounding mode checked).
    @inline(never) func executeFastFP(_ d: DInst, _ rm: UInt64) {
        let rd = Int(truncatingIfNeeded: d.rd)
        let rs1 = Int(truncatingIfNeeded: d.rs1)
        let rs2 = Int(truncatingIfNeeded: d.rs2)
        let rs3 = Int(truncatingIfNeeded: d.aux)
        switch d.op {
        case .fmaddd, .fmsubd, .fnmsubd, .fnmaddd:
            var a = readD(rs1), c = readD(rs3)
            let b = readD(rs2)
            if d.op == .fmsubd { c = -c }
            else if d.op == .fnmsubd { a = -a }
            else if d.op == .fnmaddd { a = -a; c = -c }
            let (r, fl) = fmaD(a, b, c, rm)
            writeD(rd, r); raiseFlags(fl)
        case .fmadds, .fmsubs, .fnmsubs, .fnmadds:
            var a = readS(rs1), c = readS(rs3)
            let b = readS(rs2)
            if d.op == .fmsubs { c = -c }
            else if d.op == .fnmsubs { a = -a }
            else if d.op == .fnmadds { a = -a; c = -c }
            let (r, fl) = fmaS(a, b, c, rm)
            writeS(rd, r); raiseFlags(fl)
        case .faddd:
            let (r, fl) = addD(readD(rs1), readD(rs2), rm)
            writeD(rd, r); raiseFlags(fl)
        case .fsubd:
            let (r, fl) = addD(readD(rs1), -readD(rs2), rm)
            writeD(rd, r); raiseFlags(fl)
        case .fmuld:
            let (r, fl) = mulD(readD(rs1), readD(rs2), rm)
            writeD(rd, r); raiseFlags(fl)
        case .fdivd:
            let (r, fl) = divD(readD(rs1), readD(rs2), rm)
            writeD(rd, r); raiseFlags(fl)
        case .fadds:
            let (r, fl) = addS(readS(rs1), readS(rs2), rm)
            writeS(rd, r); raiseFlags(fl)
        case .fsubs:
            let (r, fl) = addS(readS(rs1), -readS(rs2), rm)
            writeS(rd, r); raiseFlags(fl)
        case .fmuls:
            let (r, fl) = mulS(readS(rs1), readS(rs2), rm)
            writeS(rd, r); raiseFlags(fl)
        default: // .fdivs
            let (r, fl) = divS(readS(rs1), readS(rs2), rm)
            writeS(rd, r); raiseFlags(fl)
        }
        setFSDirty()
    }

    /// Default for `jitThreshold`. Compiling costs the host far more than
    /// running a block a few hundred times in the interpreter, so only really
    /// hot code is translated.
    public static let defaultJITThreshold: UInt32 = 1000
    #if JITPROFILE
    nonisolated(unsafe) public static var profile = [UInt64](repeating: 0, count: 512)
    nonisolated(unsafe) public static var stepLogCount = 0
    nonisolated(unsafe) public static var mismatchCount = 0
    nonisolated(unsafe) public static var stepLog: ((String) -> Void)? = nil
    /// Untranslated code that translated code jumped to: pc -> count.
    nonisolated(unsafe) public static var missProfile = [UInt64: Int]()
    nonisolated(unsafe) public static var missInfo = [UInt64: String]()
    nonisolated(unsafe) public static var missKinds = [UInt64: [Int]]()
    #endif
    /// Entries of the indirect jump target hints (`jalrHints`).
    static let hintCount = 1024
    /// Marker for entry points that cannot be translated.
    static let jitNever: UInt32 = 0x7FFF_FFFF
    /// Marker for entry points whose translation waits in `jitPending`.
    static let jitQueued: UInt32 = 0x7FFF_FFFE
    /// Translations compiled together: fewer, larger modules cost the host's
    /// compiler much less than one module per block.
    static let jitBatch = 32
    static let jitBatchBytes = 96 << 10

    /// Translate the code starting at `index` of the current decoded page and
    /// queue it for compilation.
    /// Debugging aid: whether a block gets the optional translations
    /// (jitDebug = [mask, match, privilege mask]).
    func jitDebugSelect(_ pc: UInt64) -> Bool {
        guard jitDebug.count == 3 else { return true }
        if (jitDebug[2] >> Int(s.pointee.priv)) & 1 == 0 { return false }
        let hit = Int(truncatingIfNeeded: (pc >> 1)) & jitDebug[0] == jitDebug[1]
        #if JITPROFILE
        if hit && jitDebug[0] != 0, let log = Hart.stepLog { log(String(format: "jitDebug block %llx priv %d", pc, Int(s.pointee.priv))) }
        #endif
        return hit
    }

    func queueBlock(_ page: UnsafeMutablePointer<DInst>, _ index: Int, _ pc: UInt64) {
        guard let jt = s.pointee.decJit else { return }
        // (The slot must leave the threshold, or the run loop would come back here.)
        guard jitInstall != nil, let host = s.pointee.decHost else { jt[index] = Hart.jitNever; return }
        if (jitPending.count >= Hart.jitBatch || jitPendingBytes >= Hart.jitBatchBytes) && jitGarbageHigh {
            // Too many freed modules wait for the host's garbage collector,
            // and a whole module waits to be compiled (flushJIT lets one go
            // a second meanwhile): count again and try later.
            jt[index] = jitThreshold / 2
            return
        }
        let ppn = ramPageNumber(host)
        let hints = jalrHints
        #if JITPROFILE
        if jitDebug.count == 3 && jitDebug[0] != 0 && jitDebugSelect(pc), let log = Hart.stepLog {
            var i = index, words = ""
            for _ in 0..<12 where i < 2048 {
                if page[i].op == .undecoded { decodeSlot(page + i, page) }
                words += String(format: " %x", page[i].raw)
                i += Int(page[i].len) / 2
                if page[i - 1].len == 0 { break }
            }
            log("jitDebug words" + words)
            jitVerifyBlocks.insert(pc)
        }
        #endif
        #if JITPROFILE
        let debugLog: ((String) -> Void)? = (jitDebug.count == 3 && jitDebug[0] != 0 && jitDebugSelect(pc)) ? Hart.stepLog : nil
        #else
        let debugLog: ((String) -> Void)? = nil
        #endif
        let src = BlockTranslator.Source(
            slots: page,
            decode: { i in self.decodeSlot(page + i, page) },
            startVA: pc,
            page: { va in self.jitCodePage(va) },
            hint: { va in
                guard let h = hints else { return nil }
                let i = Int(truncatingIfNeeded: (va &>> 1) & UInt64(Hart.hintCount - 1)) &* 2
                return h[i] == va ? h[i &+ 1] : nil
            },
            codeGen: bus.codeGen,
            helper: jitHelper,
            sidePaths: jitSidePaths && jitDebugSelect(pc),
            follow: jitFollow,
            fRegs: jitFloat ? UInt32(truncatingIfNeeded: UInt(bitPattern: f)) : 0,
            mstatus: jitFloat ? UInt32(truncatingIfNeeded: UInt(bitPattern: UnsafeMutableRawPointer(s) +
                MemoryLayout<HartState>.offset(of: \HartState.mstatus)!)) : 0,
            fflags: jitFloat ? UInt32(truncatingIfNeeded: UInt(bitPattern: UnsafeMutableRawPointer(s) +
                MemoryLayout<HartState>.offset(of: \HartState.fflags)!)) : 0,
            frm: jitFloat ? UInt32(truncatingIfNeeded: UInt(bitPattern: UnsafeMutableRawPointer(s) +
                MemoryLayout<HartState>.offset(of: \HartState.frm)!)) : 0,
            state: MemoryLayout<UInt>.size == 4 ? UInt32(truncatingIfNeeded: UInt(bitPattern: UnsafeMutableRawPointer(s))) : 0,
            innerLoops: jitInnerLoops & 1 != 0,
            reinline: jitInnerLoops & 2 != 0 && jitDebugSelect(pc),
            log: debugLog)
        #if JITPROFILE
        let t0 = ProcessInfo.processInfo.systemUptime
        let translated = ppn >= 0 ? BlockTranslator.translateBody(src) : nil
        Hart.profile[503] &+= UInt64((ProcessInfo.processInfo.systemUptime - t0) * 1e9)
        Hart.profile[504] &+= 1
        #else
        let translated = ppn >= 0 ? BlockTranslator.translateBody(src) : nil
        #endif
        guard let r = translated else {
            jt[index] = Hart.jitNever
            return
        }
        let (body, deps) = r
        jt[index] = Hart.jitQueued
        jitPending.append(PendingBlock(ppn: ppn, epoch: jitEpoch(ppn), index: index, body: body, deps: deps))
        jitPendingBytes += body.count
        if jitPending.count >= Hart.jitBatch || jitPendingBytes >= Hart.jitBatchBytes { flushJIT() }
    }

    /// Called between slices of execution: compile what has waited a while.
    public func jitTick() {
        if jitCacheFull {
            jitEvict()
        } else if jitClockBytes >= jitCodeBudget / 8 || jitClockTables >= jitTableBudget / 8 {
            jitAdvanceClock()
        }
        if jitPending.isEmpty { return }
        jitPendingAge += 1
        if jitPendingAge >= 3 { flushJIT() }
    }

    /// The JIT table slot of a queued translation, if it is still waiting for it.
    private func pendingSlot(_ p: PendingBlock) -> UnsafeMutablePointer<UInt32>? {
        guard let tables = jitTables, let t = tables[p.ppn], jitEpoch(p.ppn) == p.epoch,
              let gens = jitGens, gens[2 * p.ppn] == bus.codeGen[p.ppn],
              t[p.index] == Hart.jitQueued else { return nil }
        return t + p.index
    }

    /// Compile all queued translations in one module and enable them.
    func flushJIT() {
        if jitCompilePaused { return }      // (stays queued; jitTick tries again)
        if jitCacheFull { jitEvict() }
        let pending = jitPending
        jitPending.removeAll(keepingCapacity: true)
        jitPendingBytes = 0
        jitPendingAge = 0
        guard !pending.isEmpty, let install = jitInstall else { return }
        func give_up() {
            for p in pending { pendingSlot(p)?.pointee = Hart.jitNever }
        }
        if jitDispatcher == 0 {
            let d = BlockTranslator.dispatcherModule(hart: index)
            let fn = d.withUnsafeBytes { install($0.baseAddress!, $0.count, 1) }
            if fn == 0 || fn >= 0x8000_0000 {
                // No translations at all: the interpreter runs everything.
                give_up()
                jitInstall = nil
                s.pointee.decJit = nil
                s.pointee.decBase = UInt64.max
                return
            }
            jitDispatcher = fn
            let c = UnsafeMutablePointer<JITCacheEntry>.allocate(capacity: JITCache.count)
            c.initialize(repeating: JITCacheEntry(), count: JITCache.count)
            jitCache = c
            #if JITPROFILE
            let st = UnsafeMutablePointer<UInt64>.allocate(capacity: 16)
            st.initialize(repeating: 0, count: 16)
            jitCtx.pointee.exitStats = st
            #endif
        }
        let module = BlockTranslator.batchModule(pending.map { $0.body })
        if let async = jitInstallAsync {
            // Compiled in the background; installed by jitCompiled.
            jitNextToken &+= 1
            let token = jitNextToken
            jitInFlight[token] = pending
            if module.withUnsafeBytes({ async($0.baseAddress!, $0.count, pending.count, token) }) { return }
            jitInFlight[token] = nil
        }
        let base = module.withUnsafeBytes { install($0.baseAddress!, $0.count, pending.count) }
        installCompiled(pending, base: base, bytes: module.count)
    }

    /// A module compiled in the background is ready (base = function table
    /// index of its first function, 0 = failed).
    public func jitCompiled(token: UInt32, base: UInt32) {
        guard let pending = jitInFlight.removeValue(forKey: token) else { return }
        installCompiled(pending, base: base, bytes: pending.reduce(64) { $0 + $1.body.count + 16 })
    }

    private func installCompiled(_ pending: [PendingBlock], base: UInt32, bytes: Int) {
        if base == 0 || base >= 0x8000_0000 - UInt32(pending.count) {
            for p in pending { pendingSlot(p)?.pointee = Hart.jitNever }
            return
        }
        var blocks = [UInt64](repeating: UInt64.max, count: pending.count)
        var live = false
        defer {
            // The module stays while some of its blocks are reachable.
            if live { jitRegister(base: base, bytes: bytes, blocks: blocks) } else { jitFree?(base, UInt32(pending.count)) }
        }
        for (i, p) in pending.enumerated() {
            // The page may have been written (or its table dropped) meanwhile.
            guard let slot = pendingSlot(p) else { continue }
            slot.pointee = (base + UInt32(i)) | 0x8000_0000
            blocks[i] = UInt64(p.ppn) << 11 | UInt64(p.index)
            live = true
            // Stores to the page (and the pages it continues into) must now
            // drop translations.
            for q in [p.ppn] + p.deps where (bus.codeFlags[q] & Hart.jitBit) == 0 {
                if let ram = bus.ram {
                    bus.codeFlags[q] |= Hart.jitBit
                    purgeWriteTLB(ram.host + (q << 12))
                    // Other harts' stores to it must take the slow path too.
                    bus.peerPurge?(self, ram.host + (q << 12))
                }
            }
        }
    }

    /// AMO on a host pointer. Returns false for an unknown operation.
    @inline(__always) func amoFast(_ d: DInst, _ p: UnsafeMutableRawPointer) -> Bool {
        return amoHost(UInt32(d.aux), d.op == .amod, p, x[Int(truncatingIfNeeded: d.rs2)], Int(truncatingIfNeeded: d.rd))
    }

    /// Whether cbo.zero may run at the current privilege level.
    @inline(__always) func cboZeroAllowed() -> Bool {
        let priv = s.pointee.priv
        if priv == Priv.M { return true }
        if (s.pointee.menvcfg & 0x80) == 0 { return false }
        if priv == Priv.U && (s.pointee.senvcfg & 0x80) == 0 { return false }
        return true
    }
}
