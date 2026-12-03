// HartCSR.swift
// Traps, interrupts, CSRs and privileged instructions.

import Foundation

public enum ECallResult {
    case notHandled
    /// Handled; advance pc past the ecall.
    case handled
    /// Handled and pc already set by the handler.
    case redirected
}

extension Hart {

    // MARK: - Traps

    /// Raise a synchronous exception for the instruction at `s.pc`.
    public func raiseException(_ cause: UInt64, _ tval: UInt64) {
        takeTrap(cause, tval)
    }

    func takeTrap(_ cause: UInt64, _ tval: UInt64) {
        let priv = s.pointee.priv
        let isInterrupt = (cause & Cause.interruptBit) != 0
        let code = cause & ~Cause.interruptBit
        let deleg = isInterrupt ? s.pointee.mideleg : s.pointee.medeleg
        let pc = s.pointee.pc
        if priv <= Priv.S && ((deleg >> code) & 1) != 0 {
            s.pointee.scause = cause
            s.pointee.sepc = pc
            s.pointee.stval = tval
            var ms = s.pointee.mstatus
            if (ms & MStatus.SIE) != 0 { ms |= MStatus.SPIE } else { ms &= ~MStatus.SPIE }
            ms &= ~MStatus.SIE
            if priv == Priv.S { ms |= MStatus.SPP } else { ms &= ~MStatus.SPP }
            s.pointee.mstatus = ms
            s.pointee.priv = Priv.S
            let tv = s.pointee.stvec
            if (tv & 1) != 0 && isInterrupt {
                s.pointee.pc = (tv & ~UInt64(3)) &+ 4 &* code
            } else {
                s.pointee.pc = tv & ~UInt64(3)
            }
        } else {
            s.pointee.mcause = cause
            s.pointee.mepc = pc
            s.pointee.mtval = tval
            var ms = s.pointee.mstatus
            if (ms & MStatus.MIE) != 0 { ms |= MStatus.MPIE } else { ms &= ~MStatus.MPIE }
            ms &= ~MStatus.MIE
            ms = (ms & ~MStatus.MPP) | (priv << MStatus.mppShift)
            s.pointee.mstatus = ms
            s.pointee.priv = Priv.M
            let tv = s.pointee.mtvec
            if (tv & 1) != 0 && isInterrupt {
                s.pointee.pc = (tv & ~UInt64(3)) &+ 4 &* code
            } else {
                s.pointee.pc = tv & ~UInt64(3)
            }
            if hleSBI, let h = machineTrapHook { h(self, cause, tval, pc) }
        }
        s.pointee.reservation = UInt64.max
        s.pointee.wfi = false
        s.pointee.breakBatch = true
        updateContext()
    }

    /// Effective pending interrupts (software + hardware).
    @inline(__always) public var pendingBits: UInt64 {
        return (s.pointee.mip | s.pointee.hwip | s.pointee.hwipExt) & s.pointee.mie
    }

    /// Take a pending interrupt if one is enabled. Returns true if a trap was taken.
    @discardableResult
    public func checkInterrupts() -> Bool {
        let pending = pendingBits
        if pending == 0 { return false }
        let priv = s.pointee.priv
        let ms = s.pointee.mstatus
        let mPending = pending & ~s.pointee.mideleg
        if mPending != 0 && (priv < Priv.M || (ms & MStatus.MIE) != 0) {
            takeTrap(Cause.interruptBit | highestInterrupt(mPending), 0)
            return true
        }
        let sPending = pending & s.pointee.mideleg
        if sPending != 0 && (priv < Priv.S || (priv == Priv.S && (ms & MStatus.SIE) != 0)) {
            takeTrap(Cause.interruptBit | highestInterrupt(sPending), 0)
            return true
        }
        return false
    }

    func highestInterrupt(_ p: UInt64) -> UInt64 {
        if p & IRQ.MEIP != 0 { return 11 }
        if p & IRQ.MSIP != 0 { return 3 }
        if p & IRQ.MTIP != 0 { return 7 }
        if p & IRQ.SEIP != 0 { return 9 }
        if p & IRQ.SSIP != 0 { return 1 }
        if p & IRQ.STIP != 0 { return 5 }
        if p & IRQ.LCOFIP != 0 { return 13 }
        return UInt64(p.trailingZeroBitCount)
    }

    /// Set or clear device-driven interrupt-pending bits.
    public func setHardwareIRQ(_ mask: UInt64, _ level: Bool) {
        let old = s.pointee.hwip
        let nv = level ? (old | mask) : (old & ~mask)
        if nv != old {
            s.pointee.hwip = nv
            s.pointee.breakBatch = true
        }
    }

    // MARK: - System instructions

    func executeSystem(_ inst: UInt32, _ raw: UInt32, _ ilen: UInt64) {
        let f3 = (inst >> 12) & 7
        if f3 == 4 {
            // Zimop: mop.r.N / mop.rr.N write zero to rd.
            if (inst >> 31) == 1 && (inst >> 28) & 3 == 0 && ((inst >> 22) & 0xF == 7 || (inst >> 25) & 1 == 1) {
                x[Int((inst >> 7) & 31)] = 0
                x[0] = 0
                s.pointee.pc = s.pointee.pc &+ ilen
                return
            }
            illegal(raw); return
        }
        if f3 != 0 { illegal(raw); return }
        if inst == 0x00D0_0073 || inst == 0x01D0_0073 { // Zawrs: WRS.NTO / WRS.STO
            s.pointee.pc = s.pointee.pc &+ ilen
            return
        }
        let rd = (inst >> 7) & 31
        let rs1 = Int((inst >> 15) & 31)
        let f7 = inst >> 25
        let priv = s.pointee.priv
        if f7 == 0x09 { // SFENCE.VMA
            if rd != 0 || priv == Priv.U || (priv == Priv.S && (s.pointee.mstatus & MStatus.TVM) != 0) {
                illegal(raw); return
            }
            if rs1 == 0 { flushTLB() } else { flushTLBPage(x[rs1]) }
            s.pointee.pc = s.pointee.pc &+ ilen
            s.pointee.breakBatch = true
            return
        }
        switch inst {
        case 0x0000_0073: // ECALL
            if priv == Priv.S && hleSBI, let h = ecallHook {
                switch h(self) {
                case .handled:
                    s.pointee.pc = s.pointee.pc &+ ilen
                    s.pointee.breakBatch = true
                    return
                case .redirected:
                    s.pointee.breakBatch = true
                    return
                case .notHandled:
                    break
                }
            }
            let cause: UInt64 = priv == Priv.U ? Cause.ecallU : (priv == Priv.S ? Cause.ecallS : Cause.ecallM)
            raiseException(cause, 0)
        case 0x0010_0073: // EBREAK
            raiseException(Cause.breakpoint, s.pointee.pc)
        case 0x1020_0073: // SRET
            if priv == Priv.U || (priv == Priv.S && (s.pointee.mstatus & MStatus.TSR) != 0) {
                illegal(raw); return
            }
            var ms = s.pointee.mstatus
            let newPriv: UInt64 = (ms & MStatus.SPP) != 0 ? Priv.S : Priv.U
            if (ms & MStatus.SPIE) != 0 { ms |= MStatus.SIE } else { ms &= ~MStatus.SIE }
            ms |= MStatus.SPIE
            ms &= ~MStatus.SPP
            if newPriv != Priv.M { ms &= ~MStatus.MPRV }
            s.pointee.mstatus = ms
            s.pointee.priv = newPriv
            s.pointee.pc = s.pointee.sepc
            s.pointee.breakBatch = true
            updateContext()
        case 0x3020_0073: // MRET
            if priv != Priv.M { illegal(raw); return }
            var ms = s.pointee.mstatus
            var newPriv = (ms & MStatus.MPP) >> MStatus.mppShift
            if newPriv == 2 { newPriv = Priv.U }
            if (ms & MStatus.MPIE) != 0 { ms |= MStatus.MIE } else { ms &= ~MStatus.MIE }
            ms |= MStatus.MPIE
            ms &= ~MStatus.MPP
            if newPriv != Priv.M { ms &= ~MStatus.MPRV }
            s.pointee.mstatus = ms
            s.pointee.priv = newPriv
            s.pointee.pc = s.pointee.mepc
            s.pointee.breakBatch = true
            updateContext()
        case 0x1050_0073: // WFI
            if priv == Priv.U || (priv == Priv.S && (s.pointee.mstatus & MStatus.TW) != 0) {
                illegal(raw); return
            }
            s.pointee.pc = s.pointee.pc &+ ilen
            s.pointee.wfi = true
            s.pointee.breakBatch = true
        default:
            illegal(raw)
        }
    }

    // MARK: - CSR instructions

    func executeCSR(_ inst: UInt32, _ raw: UInt32, _ ilen: UInt64) {
        let rd = Int((inst >> 7) & 31)
        let rs1 = Int((inst >> 15) & 31)
        let f3 = (inst >> 12) & 7
        let csr = (inst >> 20) & 0xFFF
        let op = f3 & 3
        let src: UInt64 = f3 >= 5 ? UInt64(rs1) : x[rs1]
        let writes = op == 1 || rs1 != 0
        // Privilege check
        let required = UInt64((csr >> 8) & 3)
        if s.pointee.priv < required { illegal(raw); return }
        if writes && (csr >> 10) == 3 { illegal(raw); return }
        var old: UInt64 = 0
        if op != 1 || rd != 0 {
            guard let v = csrRead(csr) else { illegal(raw); return }
            old = v
        } else if !csrExists(csr) {
            illegal(raw); return
        }
        if writes {
            let nv: UInt64
            switch op {
            case 1: nv = src
            case 2: nv = old | src
            default: nv = old & ~src
            }
            if !csrWrite(csr, nv) { illegal(raw); return }
            s.pointee.breakBatch = true
        }
        x[rd] = old
        s.pointee.pc = s.pointee.pc &+ ilen
    }

    func csrExists(_ csr: UInt32) -> Bool {
        return csrRead(csr) != nil
    }

    /// Whether counter `idx` (0 = cycle, 1 = time, 2 = instret, ...) is readable in the current mode.
    func counterAllowed(_ idx: UInt32) -> Bool {
        let priv = s.pointee.priv
        if priv == Priv.M { return true }
        if (s.pointee.mcounteren >> UInt64(idx)) & 1 == 0 { return false }
        if priv == Priv.U && (s.pointee.scounteren >> UInt64(idx)) & 1 == 0 { return false }
        return true
    }

    var fsOff: Bool { return (s.pointee.mstatus & MStatus.FS) == 0 }
    var vsOff: Bool { return (s.pointee.mstatus & MStatus.VS) == 0 }

    func setFSDirty() {
        s.pointee.mstatus |= MStatus.FS | MStatus.SD
    }

    func setVSDirty() {
        s.pointee.mstatus |= MStatus.VS | MStatus.SD
    }

    public func csrRead(_ csr: UInt32) -> UInt64? {
        let st = s.pointee
        switch csr {
        // FP
        case 0x001: if fsOff { return nil }; return st.fflags
        case 0x002: if fsOff { return nil }; return st.frm
        case 0x003: if fsOff { return nil }; return (st.frm << 5) | st.fflags
        // Vector
        case 0x008: if vsOff { return nil }; return st.vstart
        case 0x009: if vsOff { return nil }; return st.vxsat
        case 0x00A: if vsOff { return nil }; return st.vxrm
        case 0x00F: if vsOff { return nil }; return (st.vxrm << 1) | st.vxsat
        case 0xC20: if vsOff { return nil }; return st.vl
        case 0xC21: if vsOff { return nil }; return st.vtype
        case 0xC22: if vsOff { return nil }; return UInt64(Hart.vlenb)
        // Counters
        case 0xC00, 0xC02:
            if !counterAllowed(csr & 0x1F) { return nil }
            return st.instret
        case 0xC01:
            if !counterAllowed(1) { return nil }
            return timeSource()
        case 0xC03...0xC1F:
            if !counterAllowed(csr & 0x1F) { return nil }
            return 0
        // Supervisor
        case 0x100: return st.mstatus & MStatus.sstatusMask
        case 0x104: return st.mie & st.mideleg
        case 0x105: return st.stvec
        case 0x106: return st.scounteren
        case 0x10A: return st.senvcfg
        case 0x140: return st.sscratch
        case 0x141: return st.sepc
        case 0x142: return st.scause
        case 0x143: return st.stval
        case 0x144: return (st.mip | st.hwip | st.hwipExt) & st.mideleg
        case 0x14D:
            if st.priv == Priv.S && ((st.menvcfg >> 63) == 0 || (st.mcounteren & 2) == 0) { return nil }
            return st.stimecmp
        case 0x180:
            if st.priv == Priv.S && (st.mstatus & MStatus.TVM) != 0 { return nil }
            return st.satp
        // Machine information
        case 0xF11, 0xF12, 0xF13, 0xF15: return 0
        case 0xF14: return st.mhartid
        // Machine trap setup
        case 0x300:
            return MStatus.withSD(st.mstatus)
        case 0x301: return st.misa
        case 0x302: return st.medeleg
        case 0x303: return st.mideleg
        case 0x304: return st.mie
        case 0x305: return st.mtvec
        case 0x306: return st.mcounteren
        case 0x30A: return st.menvcfg
        case 0x310: return nil // mstatush is RV32 only
        case 0x320: return st.mcountinhibit
        case 0x323...0x33F: return 0 // mhpmevent
        case 0x340: return st.mscratch
        case 0x341: return st.mepc
        case 0x342: return st.mcause
        case 0x343: return st.mtval
        case 0x344: return st.mip | st.hwip | st.hwipExt
        case 0x747: return st.mseccfg
        case 0x3A0...0x3AF:
            if csr & 1 != 0 { return nil }
            return pmpcfg[Int(csr - 0x3A0)]
        case 0x3B0...0x3EF: return pmpaddr[Int(csr - 0x3B0)]
        case 0xB00, 0xB02: return st.instret
        case 0xB03...0xB1F: return 0
        // Debug triggers: none implemented
        case 0x7A0: return 0
        case 0x7A1, 0x7A2, 0x7A3: return 0
        case 0x7A4: return 1  // tinfo: only type 0 (none)
        default: return nil
        }
    }

    public func csrWrite(_ csr: UInt32, _ v: UInt64) -> Bool {
        switch csr {
        case 0x001:
            if fsOff { return false }
            s.pointee.fflags = v & 0x1F; setFSDirty()
        case 0x002:
            if fsOff { return false }
            s.pointee.frm = v & 7; setFSDirty()
        case 0x003:
            if fsOff { return false }
            s.pointee.fflags = v & 0x1F; s.pointee.frm = (v >> 5) & 7; setFSDirty()
        case 0x008:
            if vsOff { return false }
            s.pointee.vstart = v & UInt64(Hart.vlenb * 8 - 1); setVSDirty()
        case 0x009:
            if vsOff { return false }
            s.pointee.vxsat = v & 1; setVSDirty()
        case 0x00A:
            if vsOff { return false }
            s.pointee.vxrm = v & 3; setVSDirty()
        case 0x00F:
            if vsOff { return false }
            s.pointee.vxsat = v & 1; s.pointee.vxrm = (v >> 1) & 3; setVSDirty()
        case 0xC00...0xC1F, 0xC20...0xC22:
            return false
        case 0x100:
            let mask = MStatus.sstatusWritable
            writeMStatus((s.pointee.mstatus & ~mask) | (v & mask))
        case 0x104:
            let mask = s.pointee.mideleg
            s.pointee.mie = (s.pointee.mie & ~mask) | (v & mask)
        case 0x105: s.pointee.stvec = v & ~UInt64(2)
        case 0x106: s.pointee.scounteren = v & 0xFFFF_FFFF
        case 0x10A: s.pointee.senvcfg = v & 0xF1
        case 0x140: s.pointee.sscratch = v
        case 0x141: s.pointee.sepc = v & ~UInt64(1)
        case 0x142: s.pointee.scause = v
        case 0x143: s.pointee.stval = v
        case 0x144:
            // Only SSIP is writable from S-mode (if delegated)
            let mask = IRQ.SSIP & s.pointee.mideleg
            s.pointee.mip = (s.pointee.mip & ~mask) | (v & mask)
        case 0x14D:
            if s.pointee.priv == Priv.S && ((s.pointee.menvcfg >> 63) == 0 || (s.pointee.mcounteren & 2) == 0) { return false }
            s.pointee.stimecmp = v
            updateSstc()
        case 0x180:
            if s.pointee.priv == Priv.S && (s.pointee.mstatus & MStatus.TVM) != 0 { return false }
            let mode = v >> 60
            if mode != 0 && mode != 8 && mode != 9 { return true } // unsupported mode: ignore write
            // No ASID bits implemented.
            s.pointee.satp = v & 0xF000_0FFF_FFFF_FFFF
            flushTLB()
        case 0xF11...0xF15:
            return false
        case 0x300:
            writeMStatus(v)
        case 0x301: break // misa is read-only here
        case 0x302: s.pointee.medeleg = v & 0xB3FF
        case 0x303: s.pointee.mideleg = v & (IRQ.SSIP | IRQ.STIP | IRQ.SEIP | IRQ.LCOFIP)
        case 0x304:
            let mieMask: UInt64 = 0x2AAA   // SSIP MSIP STIP MTIP SEIP MEIP LCOFIP
            s.pointee.mie = v & mieMask
        case 0x305: s.pointee.mtvec = v & ~UInt64(2)
        case 0x306: s.pointee.mcounteren = v & 0xFFFF_FFFF
        case 0x30A:
            let envcfgMask: UInt64 = 0x8000_0000_0000_00F1
            s.pointee.menvcfg = v & envcfgMask
            updateSstc()
        case 0x320: s.pointee.mcountinhibit = v & 0xFFFF_FFFD
        case 0x323...0x33F: break
        case 0x340: s.pointee.mscratch = v
        case 0x341: s.pointee.mepc = v & ~UInt64(1)
        case 0x342: s.pointee.mcause = v
        case 0x343: s.pointee.mtval = v
        case 0x344:
            var mask = IRQ.SSIP | IRQ.SEIP | IRQ.LCOFIP
            if (s.pointee.menvcfg >> 63) == 0 { mask |= IRQ.STIP }
            s.pointee.mip = (s.pointee.mip & ~mask) | (v & mask)
        case 0x747: s.pointee.mseccfg = v & 7
        case 0x3A0...0x3AF:
            if csr & 1 != 0 { return false }
            pmpcfg[Int(csr - 0x3A0)] = v
        case 0x3B0...0x3EF:
            pmpaddr[Int(csr - 0x3B0)] = v & 0x003F_FFFF_FFFF_FFFF
        case 0xB00, 0xB02: s.pointee.instret = v
        case 0xB03...0xB1F: break
        case 0x7A0...0x7A4: break
        default:
            return false
        }
        return true
    }

    func writeMStatus(_ v: UInt64) {
        let mask = MStatus.mstatusWritable
        var nv = (s.pointee.mstatus & ~mask) | (v & mask)
        // MPP: 2 is reserved -> keep U
        if ((nv & MStatus.MPP) >> MStatus.mppShift) == 2 { nv &= ~MStatus.MPP }
        nv = MStatus.withSD(nv)
        let xlMask: UInt64 = MStatus.UXL | MStatus.SXL
        let xl64: UInt64 = 0xA_0000_0000   // UXL = SXL = 2 (64-bit)
        nv = (nv & ~xlMask) | xl64
        s.pointee.mstatus = nv
        updateContext()
    }

    /// Re-evaluate STIP for the Sstc extension.
    public func updateSstc() {
        if (s.pointee.menvcfg >> 63) != 0 {
            setHardwareIRQ(IRQ.STIP, timeSource() >= s.pointee.stimecmp)
        } else {
            setHardwareIRQ(IRQ.STIP, false)
        }
    }
}
