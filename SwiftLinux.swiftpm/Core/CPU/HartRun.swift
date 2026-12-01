// HartRun.swift
// The main interpreter loop. Instructions come from the decoded-instruction
// cache (see Decoded.swift); common integer, load/store and branch instructions
// run here directly, everything else is handed to the full interpreter in
// HartExec.swift one instruction at a time.

import Foundation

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

        run: while n < count {
            let off = pc &- decBase
            if off > 0xFFF {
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
                }
                continue
            }
            let slot = page + Int(truncatingIfNeeded: off &>> 1)
            let d = slot.pointee
            let rd = Int(truncatingIfNeeded: d.rd)
            let rs1 = Int(truncatingIfNeeded: d.rs1)
            let rs2 = Int(truncatingIfNeeded: d.rs2)
            let imm = UInt64(bitPattern: Int64(d.imm))
            let len = UInt64(truncatingIfNeeded: d.len)
            n &+= 1

            switch d.op {
            case .undecoded:
                n &-= 1
                decodeSlot(slot, off)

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

            // MARK: Upper immediates and jumps
            case .lui:
                x[rd] = imm
                pc &+= len
            case .auipc:
                x[rd] = pc &+ imm
                pc &+= len
            case .jal:
                x[rd] = pc &+ len
                pc = pc &+ imm
            case .jalr:
                let target = (x[rs1] &+ imm) & ~1
                x[rd] = pc &+ len
                pc = target

            // MARK: Branches
            case .beq:
                pc = x[rs1] == x[rs2] ? pc &+ imm : pc &+ len
            case .bne:
                pc = x[rs1] != x[rs2] ? pc &+ imm : pc &+ len
            case .blt:
                pc = Int64(bitPattern: x[rs1]) < Int64(bitPattern: x[rs2]) ? pc &+ imm : pc &+ len
            case .bge:
                pc = Int64(bitPattern: x[rs1]) >= Int64(bitPattern: x[rs2]) ? pc &+ imm : pc &+ len
            case .bltu:
                pc = x[rs1] < x[rs2] ? pc &+ imm : pc &+ len
            case .bgeu:
                pc = x[rs1] >= x[rs2] ? pc &+ imm : pc &+ len

            // MARK: Loads
            case .ld:
                let addr = x[rs1] &+ imm
                let vpn = addr &>> 12
                let e = rTLB + Int(truncatingIfNeeded: vpn & 1023)
                if e.pointee.tag == vpn && (addr & 7) == 0 {
                    x[rd] = (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt64.self).pointee
                    pc &+= len
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 8) {
                        x[rd] = v
                        pc &+= len
                        if s.pointee.breakBatch { break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                    }
                }
            case .lw:
                let addr = x[rs1] &+ imm
                let vpn = addr &>> 12
                let e = rTLB + Int(truncatingIfNeeded: vpn & 1023)
                if e.pointee.tag == vpn && (addr & 3) == 0 {
                    x[rd] = sext32(UInt64((e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee))
                    pc &+= len
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 4) {
                        x[rd] = sext32(v)
                        pc &+= len
                        if s.pointee.breakBatch { break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                    }
                }
            case .lwu:
                let addr = x[rs1] &+ imm
                let vpn = addr &>> 12
                let e = rTLB + Int(truncatingIfNeeded: vpn & 1023)
                if e.pointee.tag == vpn && (addr & 3) == 0 {
                    x[rd] = UInt64((e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee)
                    pc &+= len
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 4) {
                        x[rd] = v
                        pc &+= len
                        if s.pointee.breakBatch { break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                    }
                }
            case .lh:
                let addr = x[rs1] &+ imm
                let vpn = addr &>> 12
                let e = rTLB + Int(truncatingIfNeeded: vpn & 1023)
                if e.pointee.tag == vpn && (addr & 1) == 0 {
                    x[rd] = UInt64(bitPattern: Int64((e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: Int16.self).pointee))
                    pc &+= len
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 2) {
                        x[rd] = UInt64(bitPattern: Int64(Int16(truncatingIfNeeded: v)))
                        pc &+= len
                        if s.pointee.breakBatch { break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                    }
                }
            case .lhu:
                let addr = x[rs1] &+ imm
                let vpn = addr &>> 12
                let e = rTLB + Int(truncatingIfNeeded: vpn & 1023)
                if e.pointee.tag == vpn && (addr & 1) == 0 {
                    x[rd] = UInt64((e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt16.self).pointee)
                    pc &+= len
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 2) {
                        x[rd] = v
                        pc &+= len
                        if s.pointee.breakBatch { break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                    }
                }
            case .lb:
                let addr = x[rs1] &+ imm
                let vpn = addr &>> 12
                let e = rTLB + Int(truncatingIfNeeded: vpn & 1023)
                if e.pointee.tag == vpn {
                    x[rd] = UInt64(bitPattern: Int64(e.pointee.host!.load(fromByteOffset: Int(truncatingIfNeeded: addr & 0xFFF), as: Int8.self)))
                    pc &+= len
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 1) {
                        x[rd] = UInt64(bitPattern: Int64(Int8(truncatingIfNeeded: v)))
                        pc &+= len
                        if s.pointee.breakBatch { break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                    }
                }
            case .lbu:
                let addr = x[rs1] &+ imm
                let vpn = addr &>> 12
                let e = rTLB + Int(truncatingIfNeeded: vpn & 1023)
                if e.pointee.tag == vpn {
                    x[rd] = UInt64(e.pointee.host!.load(fromByteOffset: Int(truncatingIfNeeded: addr & 0xFFF), as: UInt8.self))
                    pc &+= len
                } else {
                    s.pointee.pc = pc
                    if let v = loadSlow(addr, 1) {
                        x[rd] = v
                        pc &+= len
                        if s.pointee.breakBatch { break run }
                    } else {
                        pc = s.pointee.pc
                        decBase = s.pointee.decBase
                        if decBase != UInt64.max { page = s.pointee.decPage! }
                        rTLB = s.pointee.rTLB!
                        wTLB = s.pointee.wTLB!
                        if s.pointee.breakBatch { break run }
                    }
                }

            // MARK: Stores
            case .sd:
                let addr = x[rs1] &+ imm
                let vpn = addr &>> 12
                let e = wTLB + Int(truncatingIfNeeded: vpn & 1023)
                if e.pointee.tag == vpn && (addr & 7) == 0 {
                    (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt64.self).pointee = x[rs2]
                    pc &+= len
                } else {
                    s.pointee.pc = pc
                    if storeSlow(addr, 8, x[rs2]) { pc &+= len; s.pointee.pc = pc } else { pc = s.pointee.pc }
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                }
            case .sw:
                let addr = x[rs1] &+ imm
                let vpn = addr &>> 12
                let e = wTLB + Int(truncatingIfNeeded: vpn & 1023)
                if e.pointee.tag == vpn && (addr & 3) == 0 {
                    (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee = UInt32(truncatingIfNeeded: x[rs2])
                    pc &+= len
                } else {
                    s.pointee.pc = pc
                    if storeSlow(addr, 4, x[rs2]) { pc &+= len; s.pointee.pc = pc } else { pc = s.pointee.pc }
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                }
            case .sh:
                let addr = x[rs1] &+ imm
                let vpn = addr &>> 12
                let e = wTLB + Int(truncatingIfNeeded: vpn & 1023)
                if e.pointee.tag == vpn && (addr & 1) == 0 {
                    (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt16.self).pointee = UInt16(truncatingIfNeeded: x[rs2])
                    pc &+= len
                } else {
                    s.pointee.pc = pc
                    if storeSlow(addr, 2, x[rs2]) { pc &+= len; s.pointee.pc = pc } else { pc = s.pointee.pc }
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                }
            case .sb:
                let addr = x[rs1] &+ imm
                let vpn = addr &>> 12
                let e = wTLB + Int(truncatingIfNeeded: vpn & 1023)
                if e.pointee.tag == vpn {
                    e.pointee.host!.storeBytes(of: UInt8(truncatingIfNeeded: x[rs2]), toByteOffset: Int(truncatingIfNeeded: addr & 0xFFF), as: UInt8.self)
                    pc &+= len
                } else {
                    s.pointee.pc = pc
                    if storeSlow(addr, 1, x[rs2]) { pc &+= len; s.pointee.pc = pc } else { pc = s.pointee.pc }
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                }

            // MARK: Floating-point loads and stores
            case .fld, .flw, .fsd, .fsw:
                if (s.pointee.mstatus & MStatus.FS) == 0 {
                    s.pointee.pc = pc
                    illegal(d.raw)
                    pc = s.pointee.pc
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
                let addr = x[rs1] &+ imm
                let vpn = addr &>> 12
                var done = false
                switch d.op {
                case .fld:
                    let e = rTLB + Int(truncatingIfNeeded: vpn & 1023)
                    if e.pointee.tag == vpn && (addr & 7) == 0 {
                        f[rd] = (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt64.self).pointee
                        setFSDirty()
                        done = true
                    }
                case .flw:
                    let e = rTLB + Int(truncatingIfNeeded: vpn & 1023)
                    if e.pointee.tag == vpn && (addr & 3) == 0 {
                        let v = UInt64((e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee)
                        f[rd] = 0xFFFF_FFFF_0000_0000 | v
                        setFSDirty()
                        done = true
                    }
                case .fsd:
                    let e = wTLB + Int(truncatingIfNeeded: vpn & 1023)
                    if e.pointee.tag == vpn && (addr & 7) == 0 {
                        (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt64.self).pointee = f[rs2]
                        done = true
                    }
                default: // .fsw
                    let e = wTLB + Int(truncatingIfNeeded: vpn & 1023)
                    if e.pointee.tag == vpn && (addr & 3) == 0 {
                        (e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)).assumingMemoryBound(to: UInt32.self).pointee = UInt32(truncatingIfNeeded: f[rs2])
                        done = true
                    }
                }
                if done {
                    pc &+= len
                } else {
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
                }

            // MARK: Integer register-immediate
            case .addi:
                x[rd] = x[rs1] &+ imm
                pc &+= len
            case .slti:
                x[rd] = Int64(bitPattern: x[rs1]) < Int64(bitPattern: imm) ? 1 : 0
                pc &+= len
            case .sltiu:
                x[rd] = x[rs1] < imm ? 1 : 0
                pc &+= len
            case .xori:
                x[rd] = x[rs1] ^ imm
                pc &+= len
            case .ori:
                x[rd] = x[rs1] | imm
                pc &+= len
            case .andi:
                x[rd] = x[rs1] & imm
                pc &+= len
            case .slli:
                x[rd] = x[rs1] &<< imm
                pc &+= len
            case .srli:
                x[rd] = x[rs1] &>> imm
                pc &+= len
            case .srai:
                x[rd] = UInt64(bitPattern: Int64(bitPattern: x[rs1]) &>> Int64(bitPattern: imm))
                pc &+= len
            case .addiw:
                x[rd] = sext32(x[rs1] &+ imm)
                pc &+= len
            case .slliw:
                x[rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[rs1]) &<< UInt32(truncatingIfNeeded: imm)))
                pc &+= len
            case .srliw:
                x[rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[rs1]) &>> UInt32(truncatingIfNeeded: imm)))
                pc &+= len
            case .sraiw:
                x[rd] = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: x[rs1]) &>> Int32(truncatingIfNeeded: imm)))
                pc &+= len

            // MARK: Integer register-register
            case .add:
                x[rd] = x[rs1] &+ x[rs2]
                pc &+= len
            case .sub:
                x[rd] = x[rs1] &- x[rs2]
                pc &+= len
            case .sll:
                x[rd] = x[rs1] &<< x[rs2]
                pc &+= len
            case .slt:
                x[rd] = Int64(bitPattern: x[rs1]) < Int64(bitPattern: x[rs2]) ? 1 : 0
                pc &+= len
            case .sltu:
                x[rd] = x[rs1] < x[rs2] ? 1 : 0
                pc &+= len
            case .xor:
                x[rd] = x[rs1] ^ x[rs2]
                pc &+= len
            case .srl:
                x[rd] = x[rs1] &>> x[rs2]
                pc &+= len
            case .sra:
                x[rd] = UInt64(bitPattern: Int64(bitPattern: x[rs1]) &>> Int64(bitPattern: x[rs2] & 63))
                pc &+= len
            case .or:
                x[rd] = x[rs1] | x[rs2]
                pc &+= len
            case .and:
                x[rd] = x[rs1] & x[rs2]
                pc &+= len
            case .addw:
                x[rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[rs1]) &+ UInt32(truncatingIfNeeded: x[rs2])))
                pc &+= len
            case .subw:
                x[rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[rs1]) &- UInt32(truncatingIfNeeded: x[rs2])))
                pc &+= len
            case .sllw:
                x[rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[rs1]) &<< (UInt32(truncatingIfNeeded: x[rs2]) & 31)))
                pc &+= len
            case .srlw:
                x[rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[rs1]) &>> (UInt32(truncatingIfNeeded: x[rs2]) & 31)))
                pc &+= len
            case .sraw:
                x[rd] = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: x[rs1]) &>> Int32(truncatingIfNeeded: x[rs2] & 31)))
                pc &+= len

            // MARK: Multiply / divide
            case .mul:
                x[rd] = x[rs1] &* x[rs2]
                pc &+= len
            case .mulh:
                x[rd] = UInt64(bitPattern: Int64(bitPattern: x[rs1]).multipliedFullWidth(by: Int64(bitPattern: x[rs2])).high)
                pc &+= len
            case .mulhsu:
                let a = x[rs1], b = x[rs2]
                var hi = a.multipliedFullWidth(by: b).high
                if Int64(bitPattern: a) < 0 { hi = hi &- b }
                x[rd] = hi
                pc &+= len
            case .mulhu:
                x[rd] = x[rs1].multipliedFullWidth(by: x[rs2]).high
                pc &+= len
            case .div:
                let sa = Int64(bitPattern: x[rs1]), sb = Int64(bitPattern: x[rs2])
                if sb == 0 { x[rd] = UInt64.max }
                else if sa == Int64.min && sb == -1 { x[rd] = UInt64(bitPattern: sa) }
                else { x[rd] = UInt64(bitPattern: sa / sb) }
                pc &+= len
            case .divu:
                let a = x[rs1], b = x[rs2]
                x[rd] = b == 0 ? UInt64.max : a / b
                pc &+= len
            case .rem:
                let sa = Int64(bitPattern: x[rs1]), sb = Int64(bitPattern: x[rs2])
                if sb == 0 { x[rd] = UInt64(bitPattern: sa) }
                else if sa == Int64.min && sb == -1 { x[rd] = 0 }
                else { x[rd] = UInt64(bitPattern: sa % sb) }
                pc &+= len
            case .remu:
                let a = x[rs1], b = x[rs2]
                x[rd] = b == 0 ? a : a % b
                pc &+= len
            case .mulw:
                x[rd] = sext32(UInt64(UInt32(truncatingIfNeeded: x[rs1]) &* UInt32(truncatingIfNeeded: x[rs2])))
                pc &+= len
            case .divw:
                let sa = Int32(truncatingIfNeeded: x[rs1]), sb = Int32(truncatingIfNeeded: x[rs2])
                if sb == 0 { x[rd] = UInt64.max }
                else if sa == Int32.min && sb == -1 { x[rd] = UInt64(bitPattern: Int64(sa)) }
                else { x[rd] = UInt64(bitPattern: Int64(sa / sb)) }
                pc &+= len
            case .divuw:
                let a = UInt32(truncatingIfNeeded: x[rs1]), b = UInt32(truncatingIfNeeded: x[rs2])
                x[rd] = b == 0 ? UInt64.max : sext32(UInt64(a / b))
                pc &+= len
            case .remw:
                let sa = Int32(truncatingIfNeeded: x[rs1]), sb = Int32(truncatingIfNeeded: x[rs2])
                if sb == 0 { x[rd] = UInt64(bitPattern: Int64(sa)) }
                else if sa == Int32.min && sb == -1 { x[rd] = 0 }
                else { x[rd] = UInt64(bitPattern: Int64(sa % sb)) }
                pc &+= len
            case .remuw:
                let a = UInt32(truncatingIfNeeded: x[rs1]), b = UInt32(truncatingIfNeeded: x[rs2])
                x[rd] = b == 0 ? sext32(UInt64(a)) : sext32(UInt64(a % b))
                pc &+= len

            // MARK: Zba
            case .sh1add:
                x[rd] = (x[rs1] &<< 1) &+ x[rs2]
                pc &+= len
            case .sh2add:
                x[rd] = (x[rs1] &<< 2) &+ x[rs2]
                pc &+= len
            case .sh3add:
                x[rd] = (x[rs1] &<< 3) &+ x[rs2]
                pc &+= len
            case .adduw:
                x[rd] = (x[rs1] & 0xFFFF_FFFF) &+ x[rs2]
                pc &+= len
            case .sh1adduw:
                x[rd] = ((x[rs1] & 0xFFFF_FFFF) &<< 1) &+ x[rs2]
                pc &+= len
            case .sh2adduw:
                x[rd] = ((x[rs1] & 0xFFFF_FFFF) &<< 2) &+ x[rs2]
                pc &+= len
            case .sh3adduw:
                x[rd] = ((x[rs1] & 0xFFFF_FFFF) &<< 3) &+ x[rs2]
                pc &+= len
            case .slliuw:
                x[rd] = (x[rs1] & 0xFFFF_FFFF) &<< imm
                pc &+= len

            // MARK: Zbb
            case .andn:
                x[rd] = x[rs1] & ~x[rs2]
                pc &+= len
            case .orn:
                x[rd] = x[rs1] | ~x[rs2]
                pc &+= len
            case .xnor:
                x[rd] = ~(x[rs1] ^ x[rs2])
                pc &+= len
            case .min:
                let a = x[rs1], b = x[rs2]
                x[rd] = Int64(bitPattern: a) < Int64(bitPattern: b) ? a : b
                pc &+= len
            case .minu:
                let a = x[rs1], b = x[rs2]
                x[rd] = a < b ? a : b
                pc &+= len
            case .max:
                let a = x[rs1], b = x[rs2]
                x[rd] = Int64(bitPattern: a) > Int64(bitPattern: b) ? a : b
                pc &+= len
            case .maxu:
                let a = x[rs1], b = x[rs2]
                x[rd] = a > b ? a : b
                pc &+= len
            case .rol:
                let a = x[rs1], sh = x[rs2] & 63
                x[rd] = (a &<< sh) | (a &>> (64 &- sh))
                pc &+= len
            case .ror:
                let a = x[rs1], sh = x[rs2] & 63
                x[rd] = (a &>> sh) | (a &<< (64 &- sh))
                pc &+= len
            case .rori:
                let a = x[rs1]
                x[rd] = (a &>> imm) | (a &<< (64 &- imm))
                pc &+= len
            case .rolw:
                let a = UInt32(truncatingIfNeeded: x[rs1]), sh = UInt32(truncatingIfNeeded: x[rs2]) & 31
                x[rd] = sext32(UInt64((a &<< sh) | (a &>> (32 &- sh))))
                pc &+= len
            case .rorw:
                let a = UInt32(truncatingIfNeeded: x[rs1]), sh = UInt32(truncatingIfNeeded: x[rs2]) & 31
                x[rd] = sext32(UInt64((a &>> sh) | (a &<< (32 &- sh))))
                pc &+= len
            case .roriw:
                let a = UInt32(truncatingIfNeeded: x[rs1]), sh = UInt32(truncatingIfNeeded: imm)
                x[rd] = sext32(UInt64((a &>> sh) | (a &<< (32 &- sh))))
                pc &+= len
            case .clz:
                x[rd] = UInt64(x[rs1].leadingZeroBitCount)
                pc &+= len
            case .ctz:
                x[rd] = UInt64(x[rs1].trailingZeroBitCount)
                pc &+= len
            case .cpop:
                x[rd] = UInt64(x[rs1].nonzeroBitCount)
                pc &+= len
            case .clzw:
                x[rd] = UInt64(UInt32(truncatingIfNeeded: x[rs1]).leadingZeroBitCount)
                pc &+= len
            case .ctzw:
                x[rd] = UInt64(UInt32(truncatingIfNeeded: x[rs1]).trailingZeroBitCount)
                pc &+= len
            case .cpopw:
                x[rd] = UInt64(UInt32(truncatingIfNeeded: x[rs1]).nonzeroBitCount)
                pc &+= len
            case .sextb:
                x[rd] = UInt64(bitPattern: Int64(Int8(truncatingIfNeeded: x[rs1])))
                pc &+= len
            case .sexth:
                x[rd] = UInt64(bitPattern: Int64(Int16(truncatingIfNeeded: x[rs1])))
                pc &+= len
            case .zexth:
                x[rd] = x[rs1] & 0xFFFF
                pc &+= len
            case .rev8:
                x[rd] = x[rs1].byteSwapped
                pc &+= len
            case .orcb:
                let a = x[rs1]
                var r: UInt64 = 0
                var i: UInt64 = 0
                while i < 64 {
                    if (a &>> i) & 0xFF != 0 { r |= 0xFF &<< i }
                    i &+= 8
                }
                x[rd] = r
                pc &+= len

            // MARK: Zicond / Zbs
            case .czeroeqz:
                x[rd] = x[rs2] == 0 ? 0 : x[rs1]
                pc &+= len
            case .czeronez:
                x[rd] = x[rs2] != 0 ? 0 : x[rs1]
                pc &+= len
            case .bclr:
                x[rd] = x[rs1] & ~(1 &<< (x[rs2] & 63))
                pc &+= len
            case .bclri:
                x[rd] = x[rs1] & ~(1 &<< imm)
                pc &+= len
            case .bext:
                x[rd] = (x[rs1] &>> (x[rs2] & 63)) & 1
                pc &+= len
            case .bexti:
                x[rd] = (x[rs1] &>> imm) & 1
                pc &+= len
            case .binv:
                x[rd] = x[rs1] ^ (1 &<< (x[rs2] & 63))
                pc &+= len
            case .binvi:
                x[rd] = x[rs1] ^ (1 &<< imm)
                pc &+= len
            case .bset:
                x[rd] = x[rs1] | (1 &<< (x[rs2] & 63))
                pc &+= len
            case .bseti:
                x[rd] = x[rs1] | (1 &<< imm)
                pc &+= len

            // MARK: Floating point (fused multiply-add and arithmetic)
            case .fmaddd, .fmsubd, .fnmsubd, .fnmaddd, .faddd, .fsubd, .fmuld, .fdivd,
                 .fmadds, .fmsubs, .fnmsubs, .fnmadds, .fadds, .fsubs, .fmuls, .fdivs:
                var rm = UInt64(d.rm)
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
                executeFastFP(d, rm)
                pc &+= len
            case .fsgnjd, .fsgnjnd, .fsgnjxd, .fmvxd, .fmvdx:
                if (s.pointee.mstatus & MStatus.FS) == 0 {
                    s.pointee.pc = pc
                    illegal(d.raw)
                    pc = s.pointee.pc
                    decBase = s.pointee.decBase
                    if decBase != UInt64.max { page = s.pointee.decPage! }
                    rTLB = s.pointee.rTLB!
                    wTLB = s.pointee.wTLB!
                    if s.pointee.breakBatch { break run }
                    continue run
                }
                let sign: UInt64 = 0x8000_0000_0000_0000
                switch d.op {
                case .fsgnjd:
                    f[rd] = (f[rs1] & ~sign) | (f[rs2] & sign)
                    setFSDirty()
                case .fsgnjnd:
                    f[rd] = (f[rs1] & ~sign) | (~f[rs2] & sign)
                    setFSDirty()
                case .fsgnjxd:
                    f[rd] = f[rs1] ^ (f[rs2] & sign)
                    setFSDirty()
                case .fmvxd:
                    x[rd] = f[rs1]
                default: // .fmvdx
                    f[rd] = x[rs1]
                    setFSDirty()
                }
                pc &+= len

            // MARK: Atomic memory operations (fast path for cached pages)
            case .amow, .amod:
                let addr = x[rs1]
                let vpn = addr &>> 12
                let e = wTLB + Int(truncatingIfNeeded: vpn & 1023)
                let size: UInt64 = d.op == .amod ? 8 : 4
                if e.pointee.tag == vpn && (addr & (size &- 1)) == 0 && amoFast(d, e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)) {
                    pc &+= len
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
                }
            case .cbozero:
                let base = x[rs1] & ~UInt64(63)
                let vpn = base &>> 12
                let e = wTLB + Int(truncatingIfNeeded: vpn & 1023)
                if e.pointee.tag == vpn && cboZeroAllowed() {
                    memset(e.pointee.host! + Int(truncatingIfNeeded: base & 0xFFF), 0, 64)
                    pc &+= len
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
                }

            // MARK: Fences
            case .fence:
                pc &+= len
            case .fencei:
                flushDecodedCode()
                decBase = UInt64.max
                pc &+= len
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

    /// AMO on a host pointer. Returns false for an unknown operation.
    @inline(__always) func amoFast(_ d: DInst, _ p: UnsafeMutableRawPointer) -> Bool {
        let src = x[Int(truncatingIfNeeded: d.rs2)]
        let rd = Int(truncatingIfNeeded: d.rd)
        if d.op == .amod {
            let q = p.assumingMemoryBound(to: UInt64.self)
            let old = q.pointee
            var nv: UInt64
            switch d.aux {
            case 0x01: nv = src
            case 0x00: nv = old &+ src
            case 0x04: nv = old ^ src
            case 0x0C: nv = old & src
            case 0x08: nv = old | src
            case 0x10: nv = Int64(bitPattern: old) < Int64(bitPattern: src) ? old : src
            case 0x14: nv = Int64(bitPattern: old) > Int64(bitPattern: src) ? old : src
            case 0x18: nv = old < src ? old : src
            case 0x1C: nv = old > src ? old : src
            default: return false
            }
            q.pointee = nv
            x[rd] = old
            return true
        }
        let q = p.assumingMemoryBound(to: UInt32.self)
        let o32 = q.pointee
        let s32 = UInt32(truncatingIfNeeded: src)
        var r: UInt32
        switch d.aux {
        case 0x01: r = s32
        case 0x00: r = o32 &+ s32
        case 0x04: r = o32 ^ s32
        case 0x0C: r = o32 & s32
        case 0x08: r = o32 | s32
        case 0x10: r = Int32(bitPattern: o32) < Int32(bitPattern: s32) ? o32 : s32
        case 0x14: r = Int32(bitPattern: o32) > Int32(bitPattern: s32) ? o32 : s32
        case 0x18: r = o32 < s32 ? o32 : s32
        case 0x1C: r = o32 > s32 ? o32 : s32
        default: return false
        }
        q.pointee = r
        x[rd] = sext32(UInt64(o32))
        return true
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
