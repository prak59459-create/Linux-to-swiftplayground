// HartExec.swift
// The interpreter loop for RV64IMAC + Zba/Zbb/Zbs/Zicond/Zicboz.
// Floating point, CSR and system instructions live in separate files.

import Foundation

@_transparent func sext32(_ v: UInt64) -> UInt64 {
    return UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: v)))
}

@_transparent func immI(_ inst: UInt32) -> UInt64 {
    let v: Int32 = Int32(bitPattern: inst) &>> 20
    return UInt64(bitPattern: Int64(v))
}

@_transparent func immS(_ inst: UInt32) -> UInt64 {
    let hi: Int32 = Int32(bitPattern: inst & 0xFE00_0000) &>> 20
    let lo: UInt32 = (inst &>> 7) & 0x1F
    let v: Int32 = hi | Int32(bitPattern: lo)
    return UInt64(bitPattern: Int64(v))
}

@_transparent func immB(_ inst: UInt32) -> UInt64 {
    let hi: Int32 = Int32(bitPattern: inst & 0x8000_0000) &>> 19
    var lo: UInt32 = (inst & 0x80) &<< 4
    lo |= (inst &>> 20) & 0x7E0
    lo |= (inst &>> 7) & 0x1E
    let v: Int32 = hi | Int32(bitPattern: lo)
    return UInt64(bitPattern: Int64(v))
}

@_transparent func immJ(_ inst: UInt32) -> UInt64 {
    let hi: Int32 = Int32(bitPattern: inst & 0x8000_0000) &>> 11
    var lo: UInt32 = inst & 0xFF000
    lo |= (inst &>> 9) & 0x800
    lo |= (inst &>> 20) & 0x7FE
    let v: Int32 = hi | Int32(bitPattern: lo)
    return UInt64(bitPattern: Int64(v))
}

extension Hart {

    @inline(never) func illegal(_ raw: UInt32) {
        if let h = illegalHook { h(self, raw) }
        raiseException(Cause.illegalInstruction, UInt64(raw))
    }

    /// The original fetch-decode-execute interpreter. The main loop in
    /// HartRun.swift uses it for instructions that are not pre-decoded
    /// (system, CSR, atomics, floating-point arithmetic, ...).
    /// Stops early when `breakBatch` is set. Returns the number of instructions run.
    public func executeLegacy(_ count: Int) -> Int {
        let x = self.x
        let s = self.s
        let ctab = RVC.table
        var n = 0
        s.pointee.breakBatch = false
        while n < count {
            if s.pointee.breakBatch { break }
            n &+= 1
            x[0] = 0
            let pc = s.pointee.pc
            var inst: UInt32
            let foff = pc &- s.pointee.fetchBase
            if foff <= 0xFFC {
                let p = s.pointee.fetchHost! + Int(truncatingIfNeeded: foff)
                inst = UInt32(p.assumingMemoryBound(to: UInt16.self).pointee)
                if (inst & 3) == 3 {
                    inst |= UInt32((p + 2).assumingMemoryBound(to: UInt16.self).pointee) &<< 16
                }
            } else {
                guard let i = fetchSlow() else { continue }
                inst = i
            }
            var ilen: UInt64 = 4
            let raw = inst
            if (inst & 3) != 3 {
                inst = ctab[Int(truncatingIfNeeded: inst & 0xFFFF)]
                ilen = 2
                if inst == 0 { illegal(raw); continue }
            }
            let rd = Int(truncatingIfNeeded: (inst &>> 7) & 31)
            let rs1 = Int(truncatingIfNeeded: (inst &>> 15) & 31)
            let rs2 = Int(truncatingIfNeeded: (inst &>> 20) & 31)
            let f3 = (inst &>> 12) & 7

            switch inst & 0x7F {
            case 0x03: // LOAD
                let addr = x[rs1] &+ immI(inst)
                let vpn = addr &>> 12
                let e = s.pointee.rTLB! + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn {
                    let hp = e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)
                    switch f3 {
                    case 3:
                        if (addr & 7) == 0 { x[rd] = hp.assumingMemoryBound(to: UInt64.self).pointee; s.pointee.pc = pc &+ ilen; continue }
                    case 2:
                        if (addr & 3) == 0 { x[rd] = sext32(UInt64(hp.assumingMemoryBound(to: UInt32.self).pointee)); s.pointee.pc = pc &+ ilen; continue }
                    case 6:
                        if (addr & 3) == 0 { x[rd] = UInt64(hp.assumingMemoryBound(to: UInt32.self).pointee); s.pointee.pc = pc &+ ilen; continue }
                    case 4:
                        x[rd] = UInt64(hp.load(as: UInt8.self)); s.pointee.pc = pc &+ ilen; continue
                    case 0:
                        x[rd] = UInt64(bitPattern: Int64(hp.load(as: Int8.self))); s.pointee.pc = pc &+ ilen; continue
                    case 1:
                        if (addr & 1) == 0 { x[rd] = UInt64(bitPattern: Int64(hp.assumingMemoryBound(to: Int16.self).pointee)); s.pointee.pc = pc &+ ilen; continue }
                    case 5:
                        if (addr & 1) == 0 { x[rd] = UInt64(hp.assumingMemoryBound(to: UInt16.self).pointee); s.pointee.pc = pc &+ ilen; continue }
                    default:
                        break
                    }
                }
                switch f3 {
                case 0:
                    guard let v = loadSlow(addr, 1) else { continue }
                    x[rd] = UInt64(bitPattern: Int64(Int8(truncatingIfNeeded: v)))
                case 1:
                    guard let v = loadSlow(addr, 2) else { continue }
                    x[rd] = UInt64(bitPattern: Int64(Int16(truncatingIfNeeded: v)))
                case 2:
                    guard let v = loadSlow(addr, 4) else { continue }
                    x[rd] = sext32(v)
                case 3:
                    guard let v = loadSlow(addr, 8) else { continue }
                    x[rd] = v
                case 4:
                    guard let v = loadSlow(addr, 1) else { continue }
                    x[rd] = v
                case 5:
                    guard let v = loadSlow(addr, 2) else { continue }
                    x[rd] = v
                case 6:
                    guard let v = loadSlow(addr, 4) else { continue }
                    x[rd] = v
                default:
                    illegal(raw); continue
                }
                s.pointee.pc = pc &+ ilen

            case 0x13: // OP-IMM
                let a = x[rs1]
                let imm = immI(inst)
                switch f3 {
                case 0: x[rd] = a &+ imm
                case 2: x[rd] = Int64(bitPattern: a) < Int64(bitPattern: imm) ? 1 : 0
                case 3: x[rd] = a < imm ? 1 : 0
                case 4: x[rd] = a ^ imm
                case 6: x[rd] = a | imm
                case 7: x[rd] = a & imm
                case 1:
                    let f6 = inst &>> 26
                    let sh = UInt64((inst &>> 20) & 63)
                    switch f6 {
                    case 0x00: x[rd] = a &<< sh
                    case 0x0A: x[rd] = a | (1 &<< sh)          // BSETI
                    case 0x12: x[rd] = a & ~(1 &<< sh)         // BCLRI
                    case 0x1A: x[rd] = a ^ (1 &<< sh)          // BINVI
                    case 0x18:
                        switch (inst &>> 20) & 0xFFF {
                        case 0x600: x[rd] = UInt64(a.leadingZeroBitCount)
                        case 0x601: x[rd] = UInt64(a.trailingZeroBitCount)
                        case 0x602: x[rd] = UInt64(a.nonzeroBitCount)
                        case 0x604: x[rd] = UInt64(bitPattern: Int64(Int8(truncatingIfNeeded: a)))
                        case 0x605: x[rd] = UInt64(bitPattern: Int64(Int16(truncatingIfNeeded: a)))
                        default: illegal(raw); continue
                        }
                    default: illegal(raw); continue
                    }
                default: // 5
                    let f6 = inst &>> 26
                    let sh = UInt64((inst &>> 20) & 63)
                    switch f6 {
                    case 0x00: x[rd] = a &>> sh
                    case 0x10: x[rd] = UInt64(bitPattern: Int64(bitPattern: a) &>> Int64(sh))
                    case 0x12: x[rd] = (a &>> sh) & 1                                   // BEXTI
                    case 0x18: x[rd] = (a &>> sh) | (a &<< (64 &- sh))                // RORI
                    case 0x0A:
                        if (inst &>> 20) & 0xFFF == 0x287 {                            // ORC.B
                            var r: UInt64 = 0
                            var i: UInt64 = 0
                            while i < 64 {
                                if (a >> i) & 0xFF != 0 { r |= 0xFF << i }
                                i += 8
                            }
                            x[rd] = r
                        } else { illegal(raw); continue }
                    case 0x1A:
                        if (inst &>> 20) & 0xFFF == 0x6B8 { x[rd] = a.byteSwapped }    // REV8
                        else { illegal(raw); continue }
                    default: illegal(raw); continue
                    }
                }
                s.pointee.pc = pc &+ ilen

            case 0x17: // AUIPC
                x[rd] = pc &+ UInt64(bitPattern: Int64(Int32(bitPattern: inst & 0xFFFF_F000)))
                s.pointee.pc = pc &+ ilen

            case 0x1B: // OP-IMM-32
                let a = x[rs1]
                switch f3 {
                case 0:
                    x[rd] = sext32(a &+ immI(inst))
                case 1:
                    let f7 = inst &>> 25
                    if f7 == 0 {
                        x[rd] = sext32(UInt64(UInt32(truncatingIfNeeded: a) &<< ((inst &>> 20) & 31)))
                    } else if (inst &>> 26) == 0x02 {                                   // SLLI.UW
                        x[rd] = (a & 0xFFFF_FFFF) &<< UInt64((inst &>> 20) & 63)
                    } else if f7 == 0x30 {
                        let a32 = UInt32(truncatingIfNeeded: a)
                        switch rs2 {
                        case 0: x[rd] = UInt64(a32.leadingZeroBitCount)
                        case 1: x[rd] = UInt64(a32.trailingZeroBitCount)
                        case 2: x[rd] = UInt64(a32.nonzeroBitCount)
                        default: illegal(raw); continue
                        }
                    } else { illegal(raw); continue }
                case 5:
                    let f7 = inst &>> 25
                    let sh = (inst &>> 20) & 31
                    let a32 = UInt32(truncatingIfNeeded: a)
                    if f7 == 0 {
                        x[rd] = sext32(UInt64(a32 &>> sh))
                    } else if f7 == 0x20 {
                        x[rd] = UInt64(bitPattern: Int64(Int32(bitPattern: a32) &>> Int32(sh)))
                    } else if f7 == 0x30 {
                        x[rd] = sext32(UInt64((a32 &>> sh) | (a32 &<< (32 &- sh))))
                    } else { illegal(raw); continue }
                default:
                    illegal(raw); continue
                }
                s.pointee.pc = pc &+ ilen

            case 0x23: // STORE
                let addr = x[rs1] &+ immS(inst)
                let v = x[rs2]
                let vpn = addr &>> 12
                let e = s.pointee.wTLB! + Hart.tlbIndex(vpn)
                if e.pointee.tag == vpn {
                    let hp = e.pointee.host! + Int(truncatingIfNeeded: addr & 0xFFF)
                    switch f3 {
                    case 3:
                        if (addr & 7) == 0 { hp.assumingMemoryBound(to: UInt64.self).pointee = v; s.pointee.pc = pc &+ ilen; continue }
                    case 2:
                        if (addr & 3) == 0 { hp.assumingMemoryBound(to: UInt32.self).pointee = UInt32(truncatingIfNeeded: v); s.pointee.pc = pc &+ ilen; continue }
                    case 0:
                        hp.storeBytes(of: UInt8(truncatingIfNeeded: v), as: UInt8.self); s.pointee.pc = pc &+ ilen; continue
                    case 1:
                        if (addr & 1) == 0 { hp.assumingMemoryBound(to: UInt16.self).pointee = UInt16(truncatingIfNeeded: v); s.pointee.pc = pc &+ ilen; continue }
                    default:
                        break
                    }
                }
                switch f3 {
                case 0: if !storeSlow(addr, 1, v) { continue }
                case 1: if !storeSlow(addr, 2, v) { continue }
                case 2: if !storeSlow(addr, 4, v) { continue }
                case 3: if !storeSlow(addr, 8, v) { continue }
                default: illegal(raw); continue
                }
                s.pointee.pc = pc &+ ilen

            case 0x33: // OP
                let a = x[rs1]
                let b = x[rs2]
                let f7 = inst &>> 25
                switch (f7 &<< 3) | f3 {
                case 0x000: x[rd] = a &+ b
                case 0x100: x[rd] = a &- b
                case 0x001: x[rd] = a &<< b
                case 0x002: x[rd] = Int64(bitPattern: a) < Int64(bitPattern: b) ? 1 : 0
                case 0x003: x[rd] = a < b ? 1 : 0
                case 0x004: x[rd] = a ^ b
                case 0x005: x[rd] = a &>> b
                case 0x105: x[rd] = UInt64(bitPattern: Int64(bitPattern: a) &>> Int64(b & 63))
                case 0x006: x[rd] = a | b
                case 0x007: x[rd] = a & b
                // M extension
                case 0x008: x[rd] = a &* b
                case 0x009:
                    x[rd] = UInt64(bitPattern: Int64(bitPattern: a).multipliedFullWidth(by: Int64(bitPattern: b)).high)
                case 0x00A:
                    var hi = a.multipliedFullWidth(by: b).high
                    if Int64(bitPattern: a) < 0 { hi = hi &- b }
                    x[rd] = hi
                case 0x00B: x[rd] = a.multipliedFullWidth(by: b).high
                case 0x00C:
                    let sa = Int64(bitPattern: a), sb = Int64(bitPattern: b)
                    if sb == 0 { x[rd] = UInt64.max }
                    else if sa == Int64.min && sb == -1 { x[rd] = a }
                    else { x[rd] = UInt64(bitPattern: sa / sb) }
                case 0x00D: x[rd] = b == 0 ? UInt64.max : a / b
                case 0x00E:
                    let sa = Int64(bitPattern: a), sb = Int64(bitPattern: b)
                    if sb == 0 { x[rd] = a }
                    else if sa == Int64.min && sb == -1 { x[rd] = 0 }
                    else { x[rd] = UInt64(bitPattern: sa % sb) }
                case 0x00F: x[rd] = b == 0 ? a : a % b
                // Zbb
                case 0x107: x[rd] = a & ~b
                case 0x106: x[rd] = a | ~b
                case 0x104: x[rd] = ~(a ^ b)
                case 0x02C: x[rd] = Int64(bitPattern: a) < Int64(bitPattern: b) ? a : b  // MIN
                case 0x02D: x[rd] = a < b ? a : b                                         // MINU
                case 0x02E: x[rd] = Int64(bitPattern: a) > Int64(bitPattern: b) ? a : b  // MAX
                case 0x02F: x[rd] = a > b ? a : b                                         // MAXU
                case 0x181: x[rd] = (a &<< b) | (a &>> (64 &- (b & 63)))                 // ROL
                case 0x185: x[rd] = (a &>> b) | (a &<< (64 &- (b & 63)))                 // ROR
                // Zba
                case 0x082: x[rd] = (a &<< 1) &+ b
                case 0x084: x[rd] = (a &<< 2) &+ b
                case 0x086: x[rd] = (a &<< 3) &+ b
                // Zbs
                case 0x121: x[rd] = a & ~(1 &<< b)       // BCLR
                case 0x125: x[rd] = (a &>> b) & 1        // BEXT
                case 0x1A1: x[rd] = a ^ (1 &<< b)        // BINV
                case 0x0A1: x[rd] = a | (1 &<< b)        // BSET
                // Zbc
                case 0x029: x[rd] = clmul(a, b)
                case 0x02B: x[rd] = clmulh(a, b)
                case 0x02A: x[rd] = clmulr(a, b)
                // Zicond
                case 0x03D: x[rd] = b == 0 ? 0 : a       // CZERO.EQZ
                case 0x03F: x[rd] = b != 0 ? 0 : a       // CZERO.NEZ
                default:
                    illegal(raw); continue
                }
                s.pointee.pc = pc &+ ilen

            case 0x37: // LUI
                x[rd] = UInt64(bitPattern: Int64(Int32(bitPattern: inst & 0xFFFF_F000)))
                s.pointee.pc = pc &+ ilen

            case 0x3B: // OP-32
                let a = x[rs1]
                let b = x[rs2]
                let a32 = UInt32(truncatingIfNeeded: a)
                let b32 = UInt32(truncatingIfNeeded: b)
                let f7 = inst &>> 25
                switch (f7 &<< 3) | f3 {
                case 0x000: x[rd] = sext32(UInt64(a32 &+ b32))
                case 0x100: x[rd] = sext32(UInt64(a32 &- b32))
                case 0x001: x[rd] = sext32(UInt64(a32 &<< (b32 & 31)))
                case 0x005: x[rd] = sext32(UInt64(a32 &>> (b32 & 31)))
                case 0x105: x[rd] = UInt64(bitPattern: Int64(Int32(bitPattern: a32) &>> Int32(b32 & 31)))
                case 0x008: x[rd] = sext32(UInt64(a32 &* b32))
                case 0x00C:
                    let sa = Int32(bitPattern: a32), sb = Int32(bitPattern: b32)
                    if sb == 0 { x[rd] = UInt64.max }
                    else if sa == Int32.min && sb == -1 { x[rd] = UInt64(bitPattern: Int64(sa)) }
                    else { x[rd] = UInt64(bitPattern: Int64(sa / sb)) }
                case 0x00D:
                    x[rd] = b32 == 0 ? UInt64.max : sext32(UInt64(a32 / b32))
                case 0x00E:
                    let sa = Int32(bitPattern: a32), sb = Int32(bitPattern: b32)
                    if sb == 0 { x[rd] = UInt64(bitPattern: Int64(sa)) }
                    else if sa == Int32.min && sb == -1 { x[rd] = 0 }
                    else { x[rd] = UInt64(bitPattern: Int64(sa % sb)) }
                case 0x00F:
                    x[rd] = b32 == 0 ? sext32(UInt64(a32)) : sext32(UInt64(a32 % b32))
                case 0x020: x[rd] = (a & 0xFFFF_FFFF) &+ b                         // ADD.UW
                case 0x024:
                    if rs2 == 0 { x[rd] = a & 0xFFFF } else { illegal(raw); continue } // ZEXT.H
                case 0x082: x[rd] = ((a & 0xFFFF_FFFF) &<< 1) &+ b
                case 0x084: x[rd] = ((a & 0xFFFF_FFFF) &<< 2) &+ b
                case 0x086: x[rd] = ((a & 0xFFFF_FFFF) &<< 3) &+ b
                case 0x181:
                    let sh = b32 & 31
                    x[rd] = sext32(UInt64((a32 &<< sh) | (a32 &>> (32 &- sh))))
                case 0x185:
                    let sh = b32 & 31
                    x[rd] = sext32(UInt64((a32 &>> sh) | (a32 &<< (32 &- sh))))
                default:
                    illegal(raw); continue
                }
                s.pointee.pc = pc &+ ilen

            case 0x63: // BRANCH
                let a = x[rs1]
                let b = x[rs2]
                var taken: Bool
                switch f3 {
                case 0: taken = a == b
                case 1: taken = a != b
                case 4: taken = Int64(bitPattern: a) < Int64(bitPattern: b)
                case 5: taken = Int64(bitPattern: a) >= Int64(bitPattern: b)
                case 6: taken = a < b
                case 7: taken = a >= b
                default: illegal(raw); continue
                }
                s.pointee.pc = taken ? pc &+ immB(inst) : pc &+ ilen

            case 0x67: // JALR
                if f3 != 0 { illegal(raw); continue }
                let target = (x[rs1] &+ immI(inst)) & ~1
                x[rd] = pc &+ ilen
                s.pointee.pc = target

            case 0x6F: // JAL
                x[rd] = pc &+ ilen
                s.pointee.pc = pc &+ immJ(inst)

            case 0x2F: // AMO
                executeAMO(inst, raw, ilen)

            case 0x0F: // MISC-MEM
                if f3 == 0 || f3 == 1 {
                    if smp { HostAtomic.fence() }
                    if f3 == 1 { fenceI() }
                    s.pointee.pc = pc &+ ilen        // FENCE / FENCE.I
                } else if f3 == 2 && rd == 0 {
                    executeCBO(inst, raw, ilen)
                } else {
                    illegal(raw); continue
                }

            case 0x73: // SYSTEM
                if f3 == 0 || f3 == 4 {
                    executeSystem(inst, raw, ilen)
                } else {
                    executeCSR(inst, raw, ilen)
                }

            case 0x07, 0x27:
                if f3 == 0 || f3 >= 5 {
                    executeVectorMem(inst, raw, store: (inst & 0x7F) == 0x27)
                } else {
                    executeFP(inst, raw, ilen)
                }

            case 0x43, 0x47, 0x4B, 0x4F, 0x53:
                executeFP(inst, raw, ilen)

            case 0x57: // OP-V
                executeVector(inst, raw)

            default:
                illegal(raw)
            }
        }
        s.pointee.instret &+= UInt64(n)
        return n
    }

    // MARK: - Atomics

    /// The LR/SC reservation of physical address pa: its host address in RAM
    /// (translated code reserves by host address too, see
    /// BlockTranslator.loadReservedStoreConditional), else pa with bit 63 set.
    @inline(__always) func reservationKey(_ pa: UInt64) -> UInt64 {
        if let p = bus.hostPointer(pa) { return UInt64(UInt(bitPattern: p)) }
        return pa | (1 << 63)
    }

    func executeAMO(_ inst: UInt32, _ raw: UInt32, _ ilen: UInt64) {
        let rd = Int((inst &>> 7) & 31)
        let rs1 = Int((inst &>> 15) & 31)
        let rs2 = Int((inst &>> 20) & 31)
        let f3 = (inst &>> 12) & 7
        let f5 = inst &>> 27
        let addr = x[rs1]
        let isD: Bool
        if f3 == 2 { isD = false } else if f3 == 3 { isD = true } else { illegal(raw); return }
        let size: UInt64 = isD ? 8 : 4
        if (addr & (size - 1)) != 0 {
            raiseException(f5 == 2 ? Cause.loadMisaligned : Cause.storeMisaligned, addr)
            return
        }
        if f5 == 2 { // LR
            if rs2 != 0 { illegal(raw); return }
            guard let pa = translate(addr, Hart.accLoad) else { return }
            guard let v = isD ? load64(addr) : load32(addr) else { return }
            x[rd] = isD ? v : sext32(v)
            s.pointee.reservation = reservationKey(pa)
            s.pointee.resValue = v
            if smp { HostAtomic.fence() }
            s.pointee.pc = s.pointee.pc &+ ilen
            return
        }
        if f5 == 3 { // SC
            guard let pa = translate(addr, Hart.accStore) else { return }
            if s.pointee.reservation == reservationKey(pa) {
                var stored = false
                if smp {
                    let (hp, ok) = atomicHostPointer(addr, Int(size))
                    if !ok { return }
                    if let p = hp {
                        if isD {
                            stored = HostAtomic.cas64(p, s.pointee.resValue, x[rs2])
                        } else {
                            stored = HostAtomic.cas32(p, UInt32(truncatingIfNeeded: s.pointee.resValue), UInt32(truncatingIfNeeded: x[rs2]))
                        }
                    } else {
                        if !(isD ? store64(addr, x[rs2]) : store32(addr, x[rs2])) { return }
                        stored = true
                    }
                } else {
                    if !(isD ? store64(addr, x[rs2]) : store32(addr, x[rs2])) { return }
                    stored = true
                }
                x[rd] = stored ? 0 : 1
            } else {
                x[rd] = 1
            }
            s.pointee.reservation = UInt64.max
            s.pointee.pc = s.pointee.pc &+ ilen
            return
        }
        // AMO read-modify-write: check store permission first (store/AMO fault)
        let (hp, ok) = atomicHostPointer(addr, Int(size))
        if !ok { return }
        if let p = hp {
            if !amoHost(f5, isD, p, x[rs2], rd) { illegal(raw); return }
            s.pointee.pc = s.pointee.pc &+ ilen
            return
        }
        // Not plain RAM (MMIO): ordinary load and store.
        guard let old = isD ? load64(addr) : load32(addr) else { return }
        let src = x[rs2]
        var nv: UInt64
        switch f5 {
        case 0x01: nv = src
        case 0x00: nv = old &+ src
        case 0x04: nv = old ^ src
        case 0x0C: nv = old & src
        case 0x08: nv = old | src
        default: illegal(raw); return
        }
        if !(isD ? store64(addr, nv) : store32(addr, nv)) { return }
        x[rd] = isD ? old : sext32(old)
        s.pointee.pc = s.pointee.pc &+ ilen
    }

    // MARK: - Cache block operations (Zicboz / Zicbom)

    func executeCBO(_ inst: UInt32, _ raw: UInt32, _ ilen: UInt64) {
        let rs1 = Int((inst &>> 15) & 31)
        let op = inst &>> 20
        let priv = s.pointee.priv
        switch op {
        case 0, 1, 2: // cbo.inval / clean / flush: caches are coherent, so these are no-ops.
            s.pointee.pc = s.pointee.pc &+ ilen
        case 4: // cbo.zero
            if priv != Priv.M {
                if (s.pointee.menvcfg & (1 &<< 7)) == 0 { illegal(raw); return }
                if priv == Priv.U && (s.pointee.senvcfg & (1 &<< 7)) == 0 { illegal(raw); return }
            }
            let base = x[rs1] & ~UInt64(63)
            if translate(base, Hart.accStore) == nil { return }
            var i: UInt64 = 0
            while i < 64 {
                if !store64(base &+ i, 0) { return }
                i += 8
            }
            s.pointee.pc = s.pointee.pc &+ ilen
        default:
            illegal(raw)
        }
    }
}

// MARK: - Carry-less multiply (Zbc)

func clmul(_ a: UInt64, _ b: UInt64) -> UInt64 {
    var r: UInt64 = 0
    var i: UInt64 = 0
    while i < 64 {
        if (b >> i) & 1 != 0 { r ^= a << i }
        i += 1
    }
    return r
}

func clmulh(_ a: UInt64, _ b: UInt64) -> UInt64 {
    var r: UInt64 = 0
    var i: UInt64 = 1
    while i < 64 {
        if (b >> i) & 1 != 0 { r ^= a >> (64 - i) }
        i += 1
    }
    return r
}

func clmulr(_ a: UInt64, _ b: UInt64) -> UInt64 {
    var r: UInt64 = 0
    var i: UInt64 = 0
    while i < 64 {
        if (b >> i) & 1 != 0 { r ^= a >> (63 - i) }
        i += 1
    }
    return r
}
