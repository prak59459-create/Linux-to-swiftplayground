// HartVector.swift
// The RISC-V "V" vector extension 1.0 (VLEN = 128, ELEN = 64) with Zvbb /
// Zvkb (vector bit manipulation) and Zvfhmin (half-precision conversions):
// what RVA23 userlands such as Ubuntu 25.10 and later are compiled for.
//
// Vector instructions are not pre-decoded or translated: they run here,
// through executeLegacy, one element at a time. Tail and inactive elements
// are always left undisturbed (allowed for both the agnostic and the
// undisturbed policies).

import Foundation

/// Selected element width and register grouping (from vtype).
struct VCfg {
    /// SEW in bytes (1, 2, 4, 8).
    var sew: Int
    /// log2 of LMUL (-3...3).
    var lmul: Int
    /// Elements per register group.
    var vlmax: Int
}

/// Sign-extend the low `eew` bytes of x.
@inline(__always) func vsx(_ x: UInt64, _ eew: Int) -> Int64 {
    let sh = UInt64(64 &- 8 &* eew)
    return Int64(bitPattern: x &<< sh) &>> Int64(sh)
}

/// All ones in the low `eew` bytes.
@inline(__always) func vOnes(_ eew: Int) -> UInt64 {
    return eew >= 8 ? UInt64.max : (UInt64(1) &<< UInt64(8 &* eew)) &- 1
}

/// Fixed-point rounding increment for v >> d (vxrm: rnu, rne, rdn, rod).
@inline(__always) func vRoundInc(_ v: UInt64, _ d: UInt64, _ rm: UInt64) -> UInt64 {
    if d == 0 { return 0 }
    let half = (v &>> (d &- 1)) & 1
    switch rm {
    case 0:
        return half
    case 1:
        let rest: UInt64 = d >= 2 ? v & ((UInt64(1) &<< (d &- 1)) &- 1) : 0
        let odd: UInt64 = d < 64 ? (v &>> d) & 1 : 0
        return (half != 0 && (rest != 0 || odd != 0)) ? 1 : 0
    case 2:
        return 0
    default:
        let odd: UInt64 = d < 64 ? (v &>> d) & 1 : 0
        let low: UInt64 = d < 64 ? v & ((UInt64(1) &<< d) &- 1) : v
        return (odd == 0 && low != 0) ? 1 : 0
    }
}

/// Reverse the bits of every byte.
@inline(__always) func vBrev8(_ x: UInt64) -> UInt64 {
    var v = x
    v = ((v &>> 1) & 0x5555_5555_5555_5555) | ((v & 0x5555_5555_5555_5555) &<< 1)
    v = ((v &>> 2) & 0x3333_3333_3333_3333) | ((v & 0x3333_3333_3333_3333) &<< 2)
    v = ((v &>> 4) & 0x0F0F_0F0F_0F0F_0F0F) | ((v & 0x0F0F_0F0F_0F0F_0F0F) &<< 4)
    return v
}

// MARK: - Floating-point helpers

/// The 7-bit reciprocal square-root estimate (vfrsqrt7) of a positive
/// normal or subnormal value with the given field sizes.
func vRsqrt7(_ f: UInt64, expBits: Int, fracBits: Int) -> UInt64 {
    let table: [UInt8] = [
        52, 51, 50, 48, 47, 46, 44, 43, 42, 41, 40, 39, 38, 36, 35, 34,
        33, 32, 31, 30, 30, 29, 28, 27, 26, 25, 24, 23, 23, 22, 21, 20,
        19, 19, 18, 17, 16, 16, 15, 14, 14, 13, 12, 12, 11, 10, 10, 9,
        9, 8, 7, 7, 6, 6, 5, 4, 4, 3, 3, 2, 2, 1, 1, 0,
        127, 125, 123, 121, 119, 118, 116, 114, 113, 111, 109, 108, 106, 105, 103, 102,
        100, 99, 97, 96, 95, 93, 92, 91, 90, 88, 87, 86, 85, 84, 83, 82,
        80, 79, 78, 77, 76, 75, 74, 73, 72, 71, 70, 70, 69, 68, 67, 66,
        65, 64, 63, 63, 62, 61, 60, 59, 59, 58, 57, 56, 56, 55, 54, 53,
    ]
    let fracMask = (UInt64(1) << UInt64(fracBits)) - 1
    let sign = (f >> UInt64(fracBits + expBits)) & 1
    var exp = Int64((f >> UInt64(fracBits)) & ((1 << UInt64(expBits)) - 1))
    var frac = f & fracMask
    if exp == 0 {
        while (frac >> UInt64(fracBits - 1)) & 1 == 0 { exp -= 1; frac <<= 1 }
        frac = (frac << 1) & fracMask
    }
    let idx = Int(((exp & 1) << 6) | Int64(frac >> UInt64(fracBits - 6)))
    let outFrac = UInt64(table[idx]) << UInt64(fracBits - 7)
    let bias = Int64((1 << (expBits - 1)) - 1)
    let outExp = UInt64((3 * bias - 1 - exp) / 2)
    return (sign << UInt64(fracBits + expBits)) | (outExp << UInt64(fracBits)) | outFrac
}

/// The 7-bit reciprocal estimate (vfrec7) of a normal or subnormal value.
func vRec7(_ f: UInt64, expBits: Int, fracBits: Int, rm: UInt64, flags: inout UInt64) -> UInt64 {
    let table: [UInt8] = [
        127, 125, 123, 121, 119, 117, 116, 114, 112, 110, 109, 107, 105, 104, 102, 100,
        99, 97, 96, 94, 93, 91, 90, 88, 87, 85, 84, 83, 81, 80, 79, 77,
        76, 75, 74, 72, 71, 70, 69, 68, 66, 65, 64, 63, 62, 61, 60, 59,
        58, 57, 56, 55, 54, 53, 52, 51, 50, 49, 48, 47, 46, 45, 44, 43,
        42, 41, 40, 40, 39, 38, 37, 36, 35, 35, 34, 33, 32, 31, 31, 30,
        29, 28, 28, 27, 26, 25, 25, 24, 23, 23, 22, 21, 21, 20, 19, 19,
        18, 17, 17, 16, 15, 15, 14, 14, 13, 12, 12, 11, 11, 10, 9, 9,
        8, 8, 7, 7, 6, 5, 5, 4, 4, 3, 3, 2, 2, 1, 1, 0,
    ]
    let fracMask = (UInt64(1) << UInt64(fracBits)) - 1
    let expMask = (UInt64(1) << UInt64(expBits)) - 1
    let sign = (f >> UInt64(fracBits + expBits)) & 1
    var exp = Int64((f >> UInt64(fracBits)) & expMask)
    var frac = f & fracMask
    if exp == 0 {
        while (frac >> UInt64(fracBits - 1)) & 1 == 0 { exp -= 1; frac <<= 1 }
        frac = (frac << 1) & fracMask
        if exp != 0 && exp != -1 {
            // The reciprocal overflows.
            flags |= FFlag.NX | FFlag.OF
            let toMax = rm == 1 || (rm == 2 && sign == 0) || (rm == 3 && sign == 1)
            let top = sign << UInt64(fracBits + expBits)
            return toMax ? top | ((expMask << UInt64(fracBits)) - 1) : top | (expMask << UInt64(fracBits))
        }
    }
    let idx = Int(frac >> UInt64(fracBits - 7))
    var outFrac = UInt64(table[idx]) << UInt64(fracBits - 7)
    let bias = Int64((1 << (expBits - 1)) - 1)
    var outExp = 2 * bias - 1 - exp
    if outExp == 0 || outExp == -1 {
        // Subnormal result (no underflow: no precision is lost).
        outFrac = (outFrac >> 1) | (UInt64(1) << UInt64(fracBits - 1))
        if outExp == -1 { outFrac >>= 1; outExp = 0 }
    }
    return (sign << UInt64(fracBits + expBits)) | (UInt64(outExp) << UInt64(fracBits)) | outFrac
}

extension Hart {
    /// VLEN in bytes.
    static let vlenb = 16
    static let vregBytes = 32 * 16

    // MARK: - Register access

    @inline(__always) func vGet(_ reg: Int, _ i: Int, _ eew: Int) -> UInt64 {
        let p = v + (reg &<< 4) + i &* eew
        switch eew {
        case 1: return UInt64(p.load(as: UInt8.self))
        case 2: return UInt64(p.load(as: UInt16.self))
        case 4: return UInt64(p.load(as: UInt32.self))
        default: return p.load(as: UInt64.self)
        }
    }

    @inline(__always) func vSet(_ reg: Int, _ i: Int, _ eew: Int, _ x: UInt64) {
        let p = v + (reg &<< 4) + i &* eew
        switch eew {
        case 1: p.storeBytes(of: UInt8(truncatingIfNeeded: x), as: UInt8.self)
        case 2: p.storeBytes(of: UInt16(truncatingIfNeeded: x), as: UInt16.self)
        case 4: p.storeBytes(of: UInt32(truncatingIfNeeded: x), as: UInt32.self)
        default: p.storeBytes(of: x, as: UInt64.self)
        }
    }

    /// Mask bit i of register reg.
    @inline(__always) func vBit(_ reg: Int, _ i: Int) -> Bool {
        let b = (v + (reg &<< 4) + (i &>> 3)).load(as: UInt8.self)
        return (b &>> UInt8(i & 7)) & 1 != 0
    }

    @inline(__always) func vSetBit(_ reg: Int, _ i: Int, _ on: Bool) {
        let p = v + (reg &<< 4) + (i &>> 3)
        let m = UInt8(1) &<< UInt8(i & 7)
        let old = p.load(as: UInt8.self)
        p.storeBytes(of: on ? old | m : old & ~m, as: UInt8.self)
    }

    /// The current vtype, or nil when vill is set.
    @inline(__always) func vConfig() -> VCfg? {
        let t = s.pointee.vtype
        if (t &>> 63) != 0 { return nil }
        let vsew = Int((t &>> 3) & 7)
        let vlmul = Int(t & 7)
        let lmul = vlmul >= 4 ? vlmul - 8 : vlmul
        return VCfg(sew: 1 << vsew, lmul: lmul, vlmax: 1 << (4 + lmul - vsew))
    }

    /// Register `reg` can start a group of 2^lmul registers.
    @inline(__always) func vAligned(_ reg: Int, _ lmul: Int) -> Bool {
        if lmul <= 0 { return true }
        return reg & ((1 << lmul) - 1) == 0
    }

    /// Registers in a group of 2^lmul (fractional groups use one).
    @inline(__always) func vRegs(_ lmul: Int) -> Int {
        return lmul <= 0 ? 1 : 1 << lmul
    }

    /// Groups [a, a+na) and [b, b+nb) share a register.
    @inline(__always) func vOverlap(_ a: Int, _ na: Int, _ b: Int, _ nb: Int) -> Bool {
        return a < b + nb && b < a + na
    }

    // MARK: - Dispatch

    /// OP-V (major opcode 0x57): arithmetic and vsetvl.
    func executeVector(_ inst: UInt32, _ raw: UInt32) {
        if vsOff { illegal(raw); return }
        let f3 = (inst &>> 12) & 7
        if f3 == 7 { vSetVL(inst, raw); return }
        let f6 = inst &>> 26
        if f3 == 3 && f6 == 0x27 { vMoveWhole(inst, raw); return }
        guard let c = vConfig() else { illegal(raw); return }
        let ok: Bool
        switch f3 {
        case 0, 3, 4: ok = vOPI(inst, c)
        case 2, 6: ok = vOPM(inst, c)
        default: ok = vOPF(inst, c)
        }
        if !ok { illegal(raw); return }
        setVSDirty()
        s.pointee.vstart = 0
        s.pointee.pc = s.pointee.pc &+ 4
    }

    func vSetVL(_ inst: UInt32, _ raw: UInt32) {
        let rd = Int((inst &>> 7) & 31), rs1 = Int((inst &>> 15) & 31), rs2 = Int((inst &>> 20) & 31)
        var newType: UInt64
        var avl: UInt64
        if (inst &>> 31) == 0 {                 // vsetvli
            newType = UInt64((inst &>> 20) & 0x7FF)
            avl = rs1 != 0 ? x[rs1] : (rd != 0 ? UInt64.max : s.pointee.vl)
        } else if (inst &>> 30) == 3 {          // vsetivli
            newType = UInt64((inst &>> 20) & 0x3FF)
            avl = UInt64(rs1)
        } else if (inst &>> 25) == 0x40 {       // vsetvl
            newType = x[rs2]
            avl = rs1 != 0 ? x[rs1] : (rd != 0 ? UInt64.max : s.pointee.vl)
        } else {
            illegal(raw); return
        }
        let vsew = Int((newType &>> 3) & 7), vlmul = Int(newType & 7)
        let lmul = vlmul >= 4 ? vlmul - 8 : vlmul
        // Unsupported: reserved bits, SEW > 64, LMUL = 4 (reserved) or VLEN * LMUL < SEW.
        if (newType &>> 8) != 0 || vsew > 3 || vlmul == 4 || 4 + lmul - vsew < 0 {
            s.pointee.vtype = 1 << 63
            s.pointee.vl = 0
            x[rd] = 0
        } else {
            let vlmax = UInt64(1 << (4 + lmul - vsew))
            let vl = avl < vlmax ? avl : vlmax
            s.pointee.vtype = newType
            s.pointee.vl = vl
            x[rd] = vl
        }
        s.pointee.vstart = 0
        setVSDirty()
        s.pointee.pc = s.pointee.pc &+ 4
    }

    /// vmv<nr>r.v: copy whole registers (does not depend on vtype).
    func vMoveWhole(_ inst: UInt32, _ raw: UInt32) {
        let vd = Int((inst &>> 7) & 31), vs2 = Int((inst &>> 20) & 31)
        let nr = Int((inst &>> 15) & 31) + 1
        let vm = (inst &>> 25) & 1 != 0
        guard vm, nr == 1 || nr == 2 || nr == 4 || nr == 8, vd % nr == 0, vs2 % nr == 0 else { illegal(raw); return }
        let t = s.pointee.vtype
        let eew = (t &>> 63) != 0 ? 1 : 1 << Int((t &>> 3) & 7)
        let start = Int(s.pointee.vstart) * eew
        let total = nr * Hart.vlenb
        if start < total && vd != vs2 {
            memmove(v + (vd << 4) + start, v + (vs2 << 4) + start, total - start)
        }
        setVSDirty()
        s.pointee.vstart = 0
        s.pointee.pc = s.pointee.pc &+ 4
    }

    // MARK: - Integer (OPIVV / OPIVX / OPIVI)

    func vOPI(_ inst: UInt32, _ c: VCfg) -> Bool {
        let f3 = (inst &>> 12) & 7
        let f6 = Int(inst &>> 26)
        let vd = Int((inst &>> 7) & 31)
        let r1 = Int((inst &>> 15) & 31)
        let vs2 = Int((inst &>> 20) & 31)
        let vm = (inst &>> 25) & 1 != 0
        let sew = c.sew, lmul = c.lmul
        let ones = vOnes(sew)
        let bits = UInt64(8 * sew)
        let isVec = f3 == 0, isImm = f3 == 3
        let simm = UInt64(bitPattern: Int64((Int32(r1) << 27) >> 27))
        let uimm = UInt64(r1)
        // Scalar operand: x[rs1] or the immediate, truncated to SEW.
        var sc: UInt64 = isVec ? 0 : (isImm ? simm : x[r1]) & ones
        if isImm {
            switch f6 {
            case 0x25, 0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x2D, 0x2E, 0x2F, 0x35: sc = uimm
            case 0x14, 0x15: sc = uimm | UInt64(f6 & 1) << 5
            default: break
            }
        }
        // Index / offset operand of gathers and slides: the full register.
        let xs: UInt64 = isImm ? uimm : (isVec ? 0 : x[r1])
        let n = Int(s.pointee.vl)
        let start = Int(s.pointee.vstart)
        let rm = s.pointee.vxrm
        let maxS = Int64.max &>> Int64(64 - bits)
        let minS = ~maxS

        // Single-width element-wise operations.
        var sat = false
        var op: ((UInt64, UInt64) -> UInt64)? = nil
        switch f6 {
        case 0x00: op = { a, b in a &+ b }
        case 0x01 where !isImm: op = { a, b in a & ~b }
        case 0x02 where !isImm: op = { a, b in a &- b }
        case 0x03 where !isVec: op = { a, b in b &- a }
        case 0x04 where !isImm: op = { a, b in a < b ? a : b }
        case 0x05 where !isImm: op = { a, b in vsx(a, sew) < vsx(b, sew) ? a : b }
        case 0x06 where !isImm: op = { a, b in a > b ? a : b }
        case 0x07 where !isImm: op = { a, b in vsx(a, sew) > vsx(b, sew) ? a : b }
        case 0x09: op = { a, b in a & b }
        case 0x0A: op = { a, b in a | b }
        case 0x0B: op = { a, b in a ^ b }
        case 0x14, 0x15:
            let right = f6 == 0x14 || isImm
            op = { a, b in
                let sh = b & (bits - 1)
                if sh == 0 { return a }
                return right ? (a &>> sh) | (a &<< (bits - sh)) : (a &<< sh) | (a &>> (bits - sh))
            }
        case 0x20:
            op = { a, b in
                let (r, o) = a.addingReportingOverflow(b)
                if o || r > ones { sat = true; return ones }
                return r
            }
        case 0x21:
            op = { a, b in
                let (r, o) = vsx(a, sew).addingReportingOverflow(vsx(b, sew))
                if o { sat = true; return UInt64(bitPattern: r < 0 ? maxS : minS) }
                if r > maxS { sat = true; return UInt64(bitPattern: maxS) }
                if r < minS { sat = true; return UInt64(bitPattern: minS) }
                return UInt64(bitPattern: r)
            }
        case 0x22 where !isImm:
            op = { a, b in
                if b > a { sat = true; return 0 }
                return a &- b
            }
        case 0x23 where !isImm:
            op = { a, b in
                let (r, o) = vsx(a, sew).subtractingReportingOverflow(vsx(b, sew))
                if o { sat = true; return UInt64(bitPattern: r < 0 ? maxS : minS) }
                if r > maxS { sat = true; return UInt64(bitPattern: maxS) }
                if r < minS { sat = true; return UInt64(bitPattern: minS) }
                return UInt64(bitPattern: r)
            }
        case 0x25: op = { a, b in a &<< (b & (bits - 1)) }
        case 0x27 where !isImm:
            // vsmul: signed fractional multiply with rounding and saturation.
            op = { a, b in
                let sa = vsx(a, sew), sb = vsx(b, sew)
                if sa == minS && sb == minS { sat = true; return UInt64(bitPattern: maxS) }
                if sew < 8 {
                    let p = sa &* sb
                    let d = bits - 1
                    let r = (p &>> Int64(d)) &+ Int64(vRoundInc(UInt64(bitPattern: p), d, rm))
                    if r > maxS { sat = true; return UInt64(bitPattern: maxS) }
                    return UInt64(bitPattern: r)
                }
                let (hi, lo) = sa.multipliedFullWidth(by: sb)
                let shifted = (UInt64(bitPattern: hi) &<< 1) | (lo &>> 63)
                let (r, o) = Int64(bitPattern: shifted).addingReportingOverflow(Int64(vRoundInc(lo, 63, rm)))
                if o { sat = true; return UInt64(bitPattern: maxS) }
                return UInt64(bitPattern: r)
            }
        case 0x28: op = { a, b in a &>> (b & (bits - 1)) }
        case 0x29: op = { a, b in UInt64(bitPattern: vsx(a, sew) &>> Int64(b & (bits - 1))) }
        case 0x2A:
            op = { a, b in
                let sh = b & (bits - 1)
                return (a &>> sh) &+ vRoundInc(a, sh, rm)
            }
        case 0x2B:
            op = { a, b in
                let sh = b & (bits - 1)
                return UInt64(bitPattern: (vsx(a, sew) &>> Int64(sh)) &+ Int64(vRoundInc(a, sh, rm)))
            }
        default:
            break
        }
        if let op = op {
            guard vAligned(vd, lmul), vAligned(vs2, lmul), !isVec || vAligned(r1, lmul), vm || vd != 0 else { return false }
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let a = vGet(vs2, i, sew)
                    let b = isVec ? vGet(r1, i, sew) : sc
                    vSet(vd, i, sew, op(a, b))
                }
                i += 1
            }
            if sat { s.pointee.vxsat = 1 }
            return true
        }

        switch f6 {
        case 0x0C: // vrgather
            let groupRegs = vRegs(lmul)
            guard vAligned(vd, lmul), vAligned(vs2, lmul), !isVec || vAligned(r1, lmul), vm || vd != 0,
                  !vOverlap(vd, groupRegs, vs2, groupRegs), !isVec || !vOverlap(vd, groupRegs, r1, groupRegs) else { return false }
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let idx = isVec ? vGet(r1, i, sew) : xs
                    vSet(vd, i, sew, idx < UInt64(c.vlmax) ? vGet(vs2, Int(idx), sew) : 0)
                }
                i += 1
            }
        case 0x0E where isVec: // vrgatherei16.vv
            let idxLmul = 1 - sew.trailingZeroBitCount + lmul
            guard idxLmul >= -3 && idxLmul <= 3, vAligned(vd, lmul), vAligned(vs2, lmul), vAligned(r1, idxLmul), vm || vd != 0,
                  !vOverlap(vd, vRegs(lmul), vs2, vRegs(lmul)), !vOverlap(vd, vRegs(lmul), r1, vRegs(idxLmul)) else { return false }
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let idx = vGet(r1, i, 2)
                    vSet(vd, i, sew, idx < UInt64(c.vlmax) ? vGet(vs2, Int(idx), sew) : 0)
                }
                i += 1
            }
        case 0x0E: // vslideup
            let groupRegs = vRegs(lmul)
            guard vAligned(vd, lmul), vAligned(vs2, lmul), vm || vd != 0, !vOverlap(vd, groupRegs, vs2, groupRegs) else { return false }
            if xs < UInt64(n) {
                var i = max(start, Int(xs))
                while i < n {
                    if vm || vBit(0, i) { vSet(vd, i, sew, vGet(vs2, i - Int(xs), sew)) }
                    i += 1
                }
            }
        case 0x0F where !isVec: // vslidedown
            guard vAligned(vd, lmul), vAligned(vs2, lmul), vm || vd != 0 else { return false }
            let vlmax = UInt64(c.vlmax)
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let ok = xs < vlmax && UInt64(i) < vlmax - xs
                    vSet(vd, i, sew, ok ? vGet(vs2, i + Int(xs), sew) : 0)
                }
                i += 1
            }
        case 0x10, 0x12: // vadc, vsbc (vm = 0: carry / borrow in v0)
            if f6 == 0x12 && isImm { return false }
            guard !vm, vd != 0, vAligned(vd, lmul), vAligned(vs2, lmul), !isVec || vAligned(r1, lmul) else { return false }
            var i = start
            while i < n {
                let a = vGet(vs2, i, sew)
                let b = isVec ? vGet(r1, i, sew) : sc
                let cin: UInt64 = vBit(0, i) ? 1 : 0
                vSet(vd, i, sew, f6 == 0x10 ? a &+ b &+ cin : a &- b &- cin)
                i += 1
            }
        case 0x11, 0x13: // vmadc, vmsbc: carry / borrow out to a mask
            if f6 == 0x13 && isImm { return false }
            guard vAligned(vs2, lmul), !isVec || vAligned(r1, lmul) else { return false }
            var i = start
            while i < n {
                let a = vGet(vs2, i, sew)
                let b = isVec ? vGet(r1, i, sew) : sc
                let cin: UInt64 = (!vm && vBit(0, i)) ? 1 : 0
                let out: Bool
                if f6 == 0x11 {
                    if sew < 8 {
                        out = (a &+ b &+ cin) > ones
                    } else {
                        let (s1, o1) = a.addingReportingOverflow(b)
                        out = o1 || s1.addingReportingOverflow(cin).overflow
                    }
                } else {
                    if sew < 8 {
                        out = a < b &+ cin
                    } else {
                        let (d1, o1) = a.subtractingReportingOverflow(b)
                        out = o1 || d1.subtractingReportingOverflow(cin).overflow
                    }
                }
                vSetBit(vd, i, out)
                i += 1
            }
        case 0x17: // vmerge / vmv.v
            if vm && vs2 != 0 { return false }
            guard vAligned(vd, lmul), vm || vAligned(vs2, lmul), !isVec || vAligned(r1, lmul), vm || vd != 0 else { return false }
            var i = start
            while i < n {
                let val: UInt64
                if vm || vBit(0, i) { val = isVec ? vGet(r1, i, sew) : sc } else { val = vGet(vs2, i, sew) }
                vSet(vd, i, sew, val)
                i += 1
            }
        case 0x18...0x1F: // integer compares
            if (f6 == 0x1A || f6 == 0x1B) && isImm { return false }
            if (f6 == 0x1E || f6 == 0x1F) && isVec { return false }
            guard vAligned(vs2, lmul), !isVec || vAligned(r1, lmul) else { return false }
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let a = vGet(vs2, i, sew)
                    let b = isVec ? vGet(r1, i, sew) : sc
                    let r: Bool
                    switch f6 {
                    case 0x18: r = a == b
                    case 0x19: r = a != b
                    case 0x1A: r = a < b
                    case 0x1B: r = vsx(a, sew) < vsx(b, sew)
                    case 0x1C: r = a <= b
                    case 0x1D: r = vsx(a, sew) <= vsx(b, sew)
                    case 0x1E: r = a > b
                    default: r = vsx(a, sew) > vsx(b, sew)
                    }
                    vSetBit(vd, i, r)
                }
                i += 1
            }
        case 0x2C...0x2F: // narrowing shifts and clips
            guard sew <= 4, lmul <= 2, vAligned(vd, lmul), vAligned(vs2, lmul + 1), !isVec || vAligned(r1, lmul), vm || vd != 0 else { return false }
            let w = 2 * sew
            let wbits = UInt64(16 * sew)
            let maxU = ones
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let a = vGet(vs2, i, w)
                    let sh = (isVec ? vGet(r1, i, sew) : sc) & (wbits - 1)
                    var r: UInt64
                    switch f6 {
                    case 0x2C:
                        r = a &>> sh
                    case 0x2D:
                        r = UInt64(bitPattern: vsx(a, w) &>> Int64(sh))
                    case 0x2E:
                        r = (a &>> sh) &+ vRoundInc(a, sh, rm)
                        if r > maxU { r = maxU; sat = true }
                    default:
                        let sa = vsx(a, w)
                        var t = (sa &>> Int64(sh)) &+ Int64(vRoundInc(a, sh, rm))
                        if t > maxS { t = maxS; sat = true } else if t < minS { t = minS; sat = true }
                        r = UInt64(bitPattern: t)
                    }
                    vSet(vd, i, sew, r)
                }
                i += 1
            }
            if sat { s.pointee.vxsat = 1 }
        case 0x30, 0x31: // vwredsumu, vwredsum
            guard isVec, sew <= 4, start == 0, vAligned(vs2, lmul) else { return false }
            if n > 0 {
                var acc = vGet(r1, 0, 2 * sew)
                var i = 0
                while i < n {
                    if vm || vBit(0, i) {
                        let e = vGet(vs2, i, sew)
                        acc = acc &+ (f6 == 0x30 ? e : UInt64(bitPattern: vsx(e, sew)))
                    }
                    i += 1
                }
                vSet(vd, 0, 2 * sew, acc)
            }
        case 0x35: // vwsll (Zvbb)
            guard sew <= 4, lmul <= 2, vAligned(vd, lmul + 1), vAligned(vs2, lmul), !isVec || vAligned(r1, lmul), vm || vd != 0 else { return false }
            let wbits = UInt64(16 * sew)
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let a = vGet(vs2, i, sew)
                    let sh = (isVec ? vGet(r1, i, sew) : sc) & (wbits - 1)
                    vSet(vd, i, 2 * sew, a &<< sh)
                }
                i += 1
            }
        default:
            return false
        }
        return true
    }

    // MARK: - Integer (OPMVV / OPMVX)

    func vOPM(_ inst: UInt32, _ c: VCfg) -> Bool {
        let f3 = (inst &>> 12) & 7
        let f6 = Int(inst &>> 26)
        let vd = Int((inst &>> 7) & 31)
        let r1 = Int((inst &>> 15) & 31)
        let vs2 = Int((inst &>> 20) & 31)
        let vm = (inst &>> 25) & 1 != 0
        let sew = c.sew, lmul = c.lmul
        let ones = vOnes(sew)
        let bits = UInt64(8 * sew)
        let isVec = f3 == 2
        let sc: UInt64 = isVec ? 0 : x[r1] & ones
        let n = Int(s.pointee.vl)
        let start = Int(s.pointee.vstart)
        let rm = s.pointee.vxrm

        // Single-width element-wise operations: op(vs2[i], vs1[i] or x[rs1], vd[i]).
        var op: ((UInt64, UInt64, UInt64) -> UInt64)? = nil
        switch f6 {
        case 0x08, 0x09, 0x0A, 0x0B: // vaaddu, vaadd, vasubu, vasub
            op = { a, b, _ in
                var low: UInt64
                var top: UInt64
                if sew < 8 {
                    let t: Int64
                    switch f6 {
                    case 0x08: t = Int64(bitPattern: a) &+ Int64(bitPattern: b)
                    case 0x09: t = vsx(a, sew) &+ vsx(b, sew)
                    case 0x0A: t = Int64(bitPattern: a) &- Int64(bitPattern: b)
                    default: t = vsx(a, sew) &- vsx(b, sew)
                    }
                    return UInt64(bitPattern: (t &>> 1) &+ Int64(vRoundInc(UInt64(bitPattern: t), 1, rm)))
                }
                switch f6 {
                case 0x08:
                    let (r, o) = a.addingReportingOverflow(b)
                    low = r; top = o ? 1 : 0
                case 0x09:
                    let (r, o) = Int64(bitPattern: a).addingReportingOverflow(Int64(bitPattern: b))
                    low = UInt64(bitPattern: r); top = (low &>> 63) ^ (o ? 1 : 0)
                case 0x0A:
                    let (r, o) = a.subtractingReportingOverflow(b)
                    low = r; top = o ? 1 : 0
                default:
                    let (r, o) = Int64(bitPattern: a).subtractingReportingOverflow(Int64(bitPattern: b))
                    low = UInt64(bitPattern: r); top = (low &>> 63) ^ (o ? 1 : 0)
                }
                return ((low &>> 1) | (top &<< 63)) &+ vRoundInc(low, 1, rm)
            }
        case 0x20: op = { a, b, _ in b == 0 ? ones : a / b }
        case 0x21:
            op = { a, b, _ in
                let sa = vsx(a, sew), sb = vsx(b, sew)
                if sb == 0 { return ones }
                if sa == Int64.min && sb == -1 { return a }
                return UInt64(bitPattern: sa / sb)
            }
        case 0x22: op = { a, b, _ in b == 0 ? a : a % b }
        case 0x23:
            op = { a, b, _ in
                let sa = vsx(a, sew), sb = vsx(b, sew)
                if sb == 0 { return a }
                if sa == Int64.min && sb == -1 { return 0 }
                return UInt64(bitPattern: sa % sb)
            }
        case 0x24: // vmulhu
            op = { a, b, _ in sew == 8 ? a.multipliedFullWidth(by: b).high : (a &* b) &>> bits }
        case 0x25: op = { a, b, _ in a &* b }
        case 0x26: // vmulhsu: signed vs2 * unsigned vs1
            op = { a, b, _ in
                if sew == 8 {
                    var hi = a.multipliedFullWidth(by: b).high
                    if Int64(bitPattern: a) < 0 { hi = hi &- b }
                    return hi
                }
                return UInt64(bitPattern: (vsx(a, sew) &* Int64(bitPattern: b)) &>> Int64(bits))
            }
        case 0x27: // vmulh
            op = { a, b, _ in
                if sew == 8 { return UInt64(bitPattern: Int64(bitPattern: a).multipliedFullWidth(by: Int64(bitPattern: b)).high) }
                return UInt64(bitPattern: (vsx(a, sew) &* vsx(b, sew)) &>> Int64(bits))
            }
        case 0x29: op = { a, b, d in (b &* d) &+ a }       // vmadd
        case 0x2B: op = { a, b, d in a &- (b &* d) }       // vnmsub
        case 0x2D: op = { a, b, d in (b &* a) &+ d }       // vmacc
        case 0x2F: op = { a, b, d in d &- (b &* a) }       // vnmsac
        default: break
        }
        if let op = op {
            guard vAligned(vd, lmul), vAligned(vs2, lmul), !isVec || vAligned(r1, lmul), vm || vd != 0 else { return false }
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let a = vGet(vs2, i, sew)
                    let b = isVec ? vGet(r1, i, sew) : sc
                    vSet(vd, i, sew, op(a, b, vGet(vd, i, sew)))
                }
                i += 1
            }
            return true
        }

        switch f6 {
        case 0x00...0x07: // single-width reductions
            guard isVec, start == 0, vAligned(vs2, lmul) else { return false }
            if n == 0 { return true }
            var acc = vGet(r1, 0, sew)
            var i = 0
            while i < n {
                if vm || vBit(0, i) {
                    let e = vGet(vs2, i, sew)
                    switch f6 {
                    case 0x00: acc = acc &+ e
                    case 0x01: acc &= e
                    case 0x02: acc |= e
                    case 0x03: acc ^= e
                    case 0x04: if e < acc { acc = e }
                    case 0x05: if vsx(e, sew) < vsx(acc, sew) { acc = e }
                    case 0x06: if e > acc { acc = e }
                    default: if vsx(e, sew) > vsx(acc, sew) { acc = e }
                    }
                }
                i += 1
            }
            vSet(vd, 0, sew, acc)
        case 0x0E where !isVec, 0x0F where !isVec: // vslide1up, vslide1down
            guard vAligned(vd, lmul), vAligned(vs2, lmul), vm || vd != 0 else { return false }
            if f6 == 0x0E && vOverlap(vd, vRegs(lmul), vs2, vRegs(lmul)) { return false }
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let val: UInt64
                    if f6 == 0x0E { val = i == 0 ? sc : vGet(vs2, i - 1, sew) } else { val = i == n - 1 ? sc : vGet(vs2, i + 1, sew) }
                    vSet(vd, i, sew, val)
                }
                i += 1
            }
        case 0x10:
            if isVec {
                guard vm || r1 != 0x00 else { return false }
                switch r1 {
                case 0x00: // vmv.x.s
                    guard vm else { return false }
                    x[vd] = UInt64(bitPattern: vsx(vGet(vs2, 0, sew), sew))
                case 0x10, 0x11: // vcpop.m, vfirst.m
                    guard start == 0 else { return false }
                    var count: UInt64 = 0
                    var first: Int64 = -1
                    var i = 0
                    while i < n {
                        if (vm || vBit(0, i)) && vBit(vs2, i) {
                            count += 1
                            if first < 0 { first = Int64(i); if r1 == 0x11 { break } }
                        }
                        i += 1
                    }
                    x[vd] = r1 == 0x10 ? count : UInt64(bitPattern: first)
                default:
                    return false
                }
            } else { // vmv.s.x
                guard vm, vs2 == 0 else { return false }
                if start < n { vSet(vd, 0, sew, x[r1]) }
            }
        case 0x12: // vzext / vsext and Zvbb unary operations
            guard isVec else { return false }
            switch r1 {
            case 2...7:
                let factor = r1 <= 3 ? 8 : (r1 <= 5 ? 4 : 2)
                let srcEEW = sew / factor
                let srcLmul = lmul - factor.trailingZeroBitCount
                guard srcEEW >= 1, srcLmul >= -3, vAligned(vd, lmul), vAligned(vs2, srcLmul), vm || vd != 0 else { return false }
                if vOverlap(vd, vRegs(lmul), vs2, vRegs(srcLmul)) && !(srcLmul >= 0 && vs2 == vd + vRegs(lmul) - vRegs(srcLmul)) {
                    return false
                }
                let signed = r1 & 1 == 1
                var i = start
                while i < n {
                    if vm || vBit(0, i) {
                        let e = vGet(vs2, i, srcEEW)
                        vSet(vd, i, sew, signed ? UInt64(bitPattern: vsx(e, srcEEW)) : e)
                    }
                    i += 1
                }
            case 8, 9, 10, 12, 13, 14:
                guard vAligned(vd, lmul), vAligned(vs2, lmul), vm || vd != 0 else { return false }
                var i = start
                while i < n {
                    if vm || vBit(0, i) {
                        let a = vGet(vs2, i, sew)
                        let r: UInt64
                        switch r1 {
                        case 8: r = vBrev8(a)
                        case 9: r = a.byteSwapped &>> (64 - bits)
                        case 10: r = vBrev8(a).byteSwapped &>> (64 - bits)
                        case 12: r = a == 0 ? bits : UInt64(a.leadingZeroBitCount) - (64 - bits)
                        case 13: r = a == 0 ? bits : UInt64(a.trailingZeroBitCount)
                        default: r = UInt64(a.nonzeroBitCount)
                        }
                        vSet(vd, i, sew, r)
                    }
                    i += 1
                }
            default:
                return false
            }
        case 0x14 where isVec:
            switch r1 {
            case 1, 2, 3: // vmsbf, vmsof, vmsif
                guard start == 0, vd != vs2, vm || vd != 0 else { return false }
                var found = false
                var i = 0
                while i < n {
                    if vm || vBit(0, i) {
                        let bit = vBit(vs2, i)
                        let r: Bool
                        switch r1 {
                        case 1: r = !found && !bit
                        case 2: r = !found && bit
                        default: r = !found
                        }
                        if bit { found = true }
                        vSetBit(vd, i, r)
                    }
                    i += 1
                }
            case 0x10: // viota
                guard start == 0, vAligned(vd, lmul), !vOverlap(vd, vRegs(lmul), vs2, 1), vm || vd != 0 else { return false }
                var sum: UInt64 = 0
                var i = 0
                while i < n {
                    if vm || vBit(0, i) {
                        let bit = vBit(vs2, i)
                        vSet(vd, i, sew, sum)
                        if bit { sum += 1 }
                    }
                    i += 1
                }
            case 0x11: // vid
                guard vs2 == 0, vAligned(vd, lmul), vm || vd != 0 else { return false }
                var i = start
                while i < n {
                    if vm || vBit(0, i) { vSet(vd, i, sew, UInt64(i)) }
                    i += 1
                }
            default:
                return false
            }
        case 0x17 where isVec: // vcompress
            let g = vRegs(lmul)
            guard vm, start == 0, vAligned(vd, lmul), vAligned(vs2, lmul), !vOverlap(vd, g, vs2, g), !vOverlap(vd, g, r1, 1) else { return false }
            var j = 0
            var i = 0
            while i < n {
                if vBit(r1, i) {
                    vSet(vd, j, sew, vGet(vs2, i, sew))
                    j += 1
                }
                i += 1
            }
        case 0x18...0x1F where isVec: // mask logical
            var i = start
            while i < n {
                let a = vBit(vs2, i), b = vBit(r1, i)
                let r: Bool
                switch f6 {
                case 0x18: r = a && !b
                case 0x19: r = a && b
                case 0x1A: r = a || b
                case 0x1B: r = a != b
                case 0x1C: r = a || !b
                case 0x1D: r = !(a && b)
                case 0x1E: r = !(a || b)
                default: r = a == b
                }
                vSetBit(vd, i, r)
                i += 1
            }
        case 0x30...0x3F: // widening add, subtract, multiply, multiply-add
            if f6 == 0x39 || f6 == 0x3E && isVec { return false }
            let wideSrc = f6 >= 0x34 && f6 <= 0x37
            guard sew <= 4, lmul <= 2, vAligned(vd, lmul + 1), vAligned(vs2, wideSrc ? lmul + 1 : lmul),
                  !isVec || vAligned(r1, lmul), vm || vd != 0 else { return false }
            let w = 2 * sew
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let b = isVec ? vGet(r1, i, sew) : sc
                    let sb = UInt64(bitPattern: vsx(b, sew))
                    let a = vGet(vs2, i, wideSrc ? w : sew)
                    let sa = UInt64(bitPattern: vsx(a, sew))
                    let r: UInt64
                    switch f6 {
                    case 0x30: r = a &+ b
                    case 0x31: r = sa &+ sb
                    case 0x32: r = a &- b
                    case 0x33: r = sa &- sb
                    case 0x34: r = a &+ b
                    case 0x35: r = a &+ sb
                    case 0x36: r = a &- b
                    case 0x37: r = a &- sb
                    case 0x38: r = a &* b
                    case 0x3A: r = sa &* b
                    case 0x3B: r = sa &* sb
                    case 0x3C: r = vGet(vd, i, w) &+ b &* a
                    case 0x3D: r = vGet(vd, i, w) &+ sb &* sa
                    case 0x3E: r = vGet(vd, i, w) &+ b &* sa
                    default: r = vGet(vd, i, w) &+ sb &* a
                    }
                    vSet(vd, i, w, r)
                }
                i += 1
            }
        default:
            return false
        }
        return true
    }

    // MARK: - Floating point (OPFVV / OPFVF)

    /// Float value of a SEW-wide element (4 or 8 bytes) as a Double, with
    /// the invalid flag for signaling NaNs when it is widened.
    @inline(__always) func vWiden(_ bits: UInt64, _ fl: inout UInt64) -> Double {
        let f = Float(bitPattern: UInt32(truncatingIfNeeded: bits))
        if f.isNaN {
            if f.isSignalingNaN { fl |= FFlag.NV }
            return Double.nan
        }
        return Double(f)
    }

    func vfBinary(_ k: Int, _ a: UInt64, _ b: UInt64, _ dbl: Bool, _ rm: UInt64, _ fl: inout UInt64) -> UInt64 {
        if dbl {
            let x = Double(bitPattern: a), y = Double(bitPattern: b)
            let r: (Double, UInt64)
            switch k {
            case 0: r = addD(x, y, rm)
            case 1: r = addD(x, Double(bitPattern: b ^ (1 << 63)), rm)
            case 2: r = addD(y, Double(bitPattern: a ^ (1 << 63)), rm)
            case 3: r = mulD(x, y, rm)
            case 4: r = divD(x, y, rm)
            case 5: r = divD(y, x, rm)
            case 6, 7: return vfMinMax(a, b, k == 7, true, &fl)
            case 8: return (a & ~(1 << 63)) | (b & (1 << 63))
            case 9: return (a & ~(1 << 63)) | (~b & (1 << 63))
            default: return a ^ (b & (1 << 63))
            }
            fl |= r.1
            return r.0.isNaN ? canonicalNaND : r.0.bitPattern
        }
        let x = Float(bitPattern: UInt32(truncatingIfNeeded: a)), y = Float(bitPattern: UInt32(truncatingIfNeeded: b))
        let r: (Float, UInt64)
        switch k {
        case 0: r = addS(x, y, rm)
        case 1: r = addS(x, Float(bitPattern: UInt32(truncatingIfNeeded: b) ^ 0x8000_0000), rm)
        case 2: r = addS(y, Float(bitPattern: UInt32(truncatingIfNeeded: a) ^ 0x8000_0000), rm)
        case 3: r = mulS(x, y, rm)
        case 4: r = divS(x, y, rm)
        case 5: r = divS(y, x, rm)
        case 6, 7: return vfMinMax(a, b, k == 7, false, &fl)
        case 8: return (a & 0x7FFF_FFFF) | (b & 0x8000_0000)
        case 9: return (a & 0x7FFF_FFFF) | (~b & 0x8000_0000)
        default: return (a ^ (b & 0x8000_0000)) & 0xFFFF_FFFF
        }
        fl |= r.1
        return r.0.isNaN ? UInt64(canonicalNaNS) : UInt64(r.0.bitPattern)
    }

    func vfMinMax(_ a: UInt64, _ b: UInt64, _ isMax: Bool, _ dbl: Bool, _ fl: inout UInt64) -> UInt64 {
        if dbl {
            let x = Double(bitPattern: a), y = Double(bitPattern: b)
            if x.isSignalingNaN || y.isSignalingNaN { fl |= FFlag.NV }
            if x.isNaN && y.isNaN { return canonicalNaND }
            if x.isNaN { return b }
            if y.isNaN { return a }
            if x == y { return isMax == (x.sign == .minus) ? b : a }
            return (isMax ? x > y : x < y) ? a : b
        }
        let x = Float(bitPattern: UInt32(truncatingIfNeeded: a)), y = Float(bitPattern: UInt32(truncatingIfNeeded: b))
        if x.isSignalingNaN || y.isSignalingNaN { fl |= FFlag.NV }
        if x.isNaN && y.isNaN { return UInt64(canonicalNaNS) }
        if x.isNaN { return b }
        if y.isNaN { return a }
        if x == y { return isMax == (x.sign == .minus) ? b : a }
        return (isMax ? x > y : x < y) ? a : b
    }

    /// ±(x * y) ± z with a single rounding.
    func vfFMA(_ x: UInt64, _ y: UInt64, _ z: UInt64, negProd: Bool, negAdd: Bool, _ dbl: Bool, _ rm: UInt64, _ fl: inout UInt64) -> UInt64 {
        if dbl {
            let a = Double(bitPattern: negProd ? x ^ (1 << 63) : x)
            let c = Double(bitPattern: negAdd ? z ^ (1 << 63) : z)
            let (r, f) = fmaD(a, Double(bitPattern: y), c, rm)
            fl |= f
            return r.isNaN ? canonicalNaND : r.bitPattern
        }
        let x32 = UInt32(truncatingIfNeeded: x), z32 = UInt32(truncatingIfNeeded: z)
        let a = Float(bitPattern: negProd ? x32 ^ 0x8000_0000 : x32)
        let c = Float(bitPattern: negAdd ? z32 ^ 0x8000_0000 : z32)
        let (r, f) = fmaS(a, Float(bitPattern: UInt32(truncatingIfNeeded: y)), c, rm)
        fl |= f
        return r.isNaN ? UInt64(canonicalNaNS) : UInt64(r.bitPattern)
    }

    /// Float to integer of `bits` bits with saturation (result truncated to `bits`).
    func vfToInt(_ val: Double, _ rm: UInt64, signed: Bool, bits: Int, _ fl: inout UInt64) -> UInt64 {
        let mask: UInt64 = bits >= 64 ? UInt64.max : (UInt64(1) << UInt64(bits)) - 1
        let maxS = mask >> 1
        if val.isNaN { fl |= FFlag.NV; return signed ? maxS : mask }
        let r = val.rounded(roundingRule(rm))
        let limit = Double(sign: .plus, exponent: signed ? bits - 1 : bits, significand: 1)
        if signed {
            if r >= limit { fl |= FFlag.NV; return maxS }
            if r < -limit { fl |= FFlag.NV; return (maxS + 1) & mask }
            if r != val { fl |= FFlag.NX }
            return UInt64(bitPattern: Int64(r)) & mask
        }
        if r >= limit { fl |= FFlag.NV; return mask }
        if r < 0 { fl |= FFlag.NV; return 0 }
        if r != val { fl |= FFlag.NX }
        return UInt64(r)
    }

    func halfToSingle(_ h: UInt64, _ fl: inout UInt64) -> UInt64 {
        let sign = UInt32((h >> 15) & 1) << 31
        let exp = Int((h >> 10) & 0x1F), mant = UInt32(h & 0x3FF)
        if exp == 0x1F {
            if mant == 0 { return UInt64(sign | 0x7F80_0000) }
            if mant & 0x200 == 0 { fl |= FFlag.NV }
            return UInt64(canonicalNaNS)
        }
        if exp == 0 {
            if mant == 0 { return UInt64(sign) }
            let f = Float(mant) * Float(sign: .plus, exponent: -24, significand: 1)
            return UInt64(sign | f.bitPattern)
        }
        return UInt64(sign | (UInt32(exp - 15 + 127) << 23) | (mant << 13))
    }

    func singleToHalf(_ bits: UInt64, _ rm: UInt64, _ fl: inout UInt64) -> UInt64 {
        let x = Float(bitPattern: UInt32(truncatingIfNeeded: bits))
        if x.isNaN {
            if x.isSignalingNaN { fl |= FFlag.NV }
            return 0x7E00
        }
        return doubleToHalf(Double(x).bitPattern, rm, &fl)
    }

    /// f64 -> f16 with a single rounding.
    func doubleToHalf(_ bits: UInt64, _ rm: UInt64, _ fl: inout UInt64) -> UInt64 {
        let x = Double(bitPattern: bits)
        let sign: UInt64 = x.sign == .minus ? 0x8000 : 0
        if x.isNaN {
            if x.isSignalingNaN { fl |= FFlag.NV }
            return 0x7E00
        }
        if x.isInfinite { return sign | 0x7C00 }
        if x == 0 { return sign }
        let neg = sign != 0
        let m = x.magnitude
        func roundUp(_ frac: Double, _ n: Double) -> Bool {
            switch rm {
            case 1: return false
            case 2: return neg
            case 3: return !neg
            case 4: return frac >= 0.5
            default: return frac > 0.5 || (frac == 0.5 && n.truncatingRemainder(dividingBy: 2) == 1)
            }
        }
        let e = Int(m.exponent)
        let quantum = Double(sign: .plus, exponent: max(e, -14) - 10, significand: 1)
        let scaled = m / quantum
        var n = scaled.rounded(.towardZero)
        let frac = scaled - n
        if frac != 0 && roundUp(frac, n) { n += 1 }
        let r = n * quantum
        if r > 65504 {
            fl |= FFlag.OF | FFlag.NX
            let toMax = rm == 1 || (rm == 2 && !neg) || (rm == 3 && neg)
            return sign | (toMax ? 0x7BFF : 0x7C00)
        }
        if frac != 0 {
            fl |= FFlag.NX
            if e < -14 {
                // Tiny after rounding (to 11 bits with an unbounded exponent)?
                let q2 = Double(sign: .plus, exponent: e - 10, significand: 1)
                let s2 = m / q2
                var n2 = s2.rounded(.towardZero)
                let f2 = s2 - n2
                if f2 != 0 && roundUp(f2, n2) { n2 += 1 }
                if n2 * q2 < 0x1p-14 { fl |= FFlag.UF }
            }
        }
        if r == 0 { return sign }
        if r < 0x1p-14 { return sign | UInt64(r / 0x1p-24) }
        let re = Int(r.exponent)
        let mant = UInt64(r / Double(sign: .plus, exponent: re - 10, significand: 1)) - 1024
        return sign | (UInt64(re + 15) << 10) | mant
    }

    /// f64 -> f32 (rm 0...4, or 8 for round to odd).
    func doubleToSingle(_ bits: UInt64, _ rm: UInt64, _ fl: inout UInt64) -> UInt64 {
        let a = Double(bitPattern: bits)
        if a.isNaN {
            if a.isSignalingNaN { fl |= FFlag.NV }
            return UInt64(canonicalNaNS)
        }
        if a.isInfinite { return UInt64((a < 0 ? -Float.infinity : Float.infinity).bitPattern) }
        if rm == 8 {
            let (r, f) = roundToS(a, 1, 0, exactZeroSign: false)
            fl |= f
            return UInt64(f & FFlag.NX != 0 ? r.bitPattern | 1 : r.bitPattern)
        }
        let (r, f) = roundToS(a, rm, 0, exactZeroSign: false)
        fl |= f
        return UInt64(r.bitPattern)
    }

    func vfClass(_ a: UInt64, _ dbl: Bool) -> UInt64 {
        if dbl {
            let v = Double(bitPattern: a)
            return classify(v.sign == .minus, v.isInfinite, v.isNormal, v.isSubnormal, v.isZero, v.isSignalingNaN, v.isNaN && !v.isSignalingNaN)
        }
        let v = Float(bitPattern: UInt32(truncatingIfNeeded: a))
        return classify(v.sign == .minus, v.isInfinite, v.isNormal, v.isSubnormal, v.isZero, v.isSignalingNaN, v.isNaN && !v.isSignalingNaN)
    }

    func vfUnary1(_ k: Int, _ a: UInt64, _ dbl: Bool, _ rm: UInt64, _ fl: inout UInt64) -> UInt64 {
        let expBits = dbl ? 11 : 8, fracBits = dbl ? 52 : 23
        let signBit: UInt64 = dbl ? 1 << 63 : 0x8000_0000
        let nan: UInt64 = dbl ? canonicalNaND : UInt64(canonicalNaNS)
        let inf: UInt64 = dbl ? 0x7FF0_0000_0000_0000 : 0x7F80_0000
        let isNaN: Bool, isSNaN: Bool, isZero: Bool, isInf: Bool, neg: Bool
        if dbl {
            let d = Double(bitPattern: a)
            isNaN = d.isNaN; isSNaN = d.isSignalingNaN; isZero = d.isZero; isInf = d.isInfinite; neg = d.sign == .minus
        } else {
            let f = Float(bitPattern: UInt32(truncatingIfNeeded: a))
            isNaN = f.isNaN; isSNaN = f.isSignalingNaN; isZero = f.isZero; isInf = f.isInfinite; neg = f.sign == .minus
        }
        switch k {
        case 0: // vfsqrt
            if dbl {
                let (r, f) = sqrtD(Double(bitPattern: a), rm)
                fl |= f
                return r.isNaN ? nan : r.bitPattern
            }
            let (r, f) = sqrtS(Float(bitPattern: UInt32(truncatingIfNeeded: a)), rm)
            fl |= f
            return r.isNaN ? nan : UInt64(r.bitPattern)
        case 4: // vfrsqrt7
            if isNaN { if isSNaN { fl |= FFlag.NV }; return nan }
            if isZero { fl |= FFlag.DZ; return (a & signBit) | inf }
            if neg { fl |= FFlag.NV; return nan }
            if isInf { return 0 }
            return vRsqrt7(a, expBits: expBits, fracBits: fracBits)
        case 5: // vfrec7
            if isNaN { if isSNaN { fl |= FFlag.NV }; return nan }
            if isZero { fl |= FFlag.DZ; return (a & signBit) | inf }
            if isInf { return a & signBit }
            return vRec7(a, expBits: expBits, fracBits: fracBits, rm: rm, flags: &fl)
        default: // vfclass
            return vfClass(a, dbl)
        }
    }

    func vOPF(_ inst: UInt32, _ c: VCfg) -> Bool {
        if fsOff { return false }
        let f3 = (inst &>> 12) & 7
        let f6 = Int(inst &>> 26)
        let vd = Int((inst &>> 7) & 31)
        let r1 = Int((inst &>> 15) & 31)
        let vs2 = Int((inst &>> 20) & 31)
        let vm = (inst &>> 25) & 1 != 0
        let sew = c.sew, lmul = c.lmul
        let isVec = f3 == 1
        let n = Int(s.pointee.vl)
        let start = Int(s.pointee.vstart)
        let rm = s.pointee.frm
        let dbl = sew == 8
        let fp = sew == 4 || sew == 8
        var fl: UInt64 = 0
        // f[rs1] as a SEW-wide (or 4-byte) value.
        let scalar32 = UInt64(readSBits(r1))
        let sc: UInt64 = isVec ? 0 : (dbl ? f[r1] : scalar32)
        let moves = f6 == 0x0E || f6 == 0x0F || f6 == 0x10 || f6 == 0x17
        if !moves && rm > 4 { return false }

        switch f6 {
        case 0x00, 0x02, 0x04, 0x06, 0x08, 0x09, 0x0A, 0x20, 0x21, 0x24, 0x27:
            if (f6 == 0x21 || f6 == 0x27) && isVec { return false }
            guard fp, vAligned(vd, lmul), vAligned(vs2, lmul), !isVec || vAligned(r1, lmul), vm || vd != 0 else { return false }
            let k: Int
            switch f6 {
            case 0x00: k = 0
            case 0x02: k = 1
            case 0x27: k = 2
            case 0x24: k = 3
            case 0x20: k = 4
            case 0x21: k = 5
            case 0x04: k = 6
            case 0x06: k = 7
            case 0x08: k = 8
            case 0x09: k = 9
            default: k = 10
            }
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let b = isVec ? vGet(r1, i, sew) : sc
                    vSet(vd, i, sew, vfBinary(k, vGet(vs2, i, sew), b, dbl, rm, &fl))
                }
                i += 1
            }
        case 0x01, 0x03, 0x05, 0x07: // reductions
            guard isVec, fp, start == 0, vAligned(vs2, lmul) else { return false }
            if n > 0 {
                var acc = vGet(r1, 0, sew)
                var i = 0
                while i < n {
                    if vm || vBit(0, i) {
                        let e = vGet(vs2, i, sew)
                        switch f6 {
                        case 0x05: acc = vfMinMax(acc, e, false, dbl, &fl)
                        case 0x07: acc = vfMinMax(acc, e, true, dbl, &fl)
                        default: acc = vfBinary(0, acc, e, dbl, rm, &fl)
                        }
                    }
                    i += 1
                }
                vSet(vd, 0, sew, acc)
            }
        case 0x0E where !isVec, 0x0F where !isVec: // vfslide1up, vfslide1down
            guard fp, vAligned(vd, lmul), vAligned(vs2, lmul), vm || vd != 0 else { return false }
            if f6 == 0x0E && vOverlap(vd, vRegs(lmul), vs2, vRegs(lmul)) { return false }
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let val: UInt64
                    if f6 == 0x0E { val = i == 0 ? sc : vGet(vs2, i - 1, sew) } else { val = i == n - 1 ? sc : vGet(vs2, i + 1, sew) }
                    vSet(vd, i, sew, val)
                }
                i += 1
            }
        case 0x10:
            guard fp, vm else { return false }
            if isVec { // vfmv.f.s
                guard r1 == 0 else { return false }
                let e = vGet(vs2, 0, sew)
                f[vd] = dbl ? e : 0xFFFF_FFFF_0000_0000 | e
                setFSDirty()
            } else { // vfmv.s.f
                guard vs2 == 0 else { return false }
                if start < n { vSet(vd, 0, sew, sc) }
            }
        case 0x17 where !isVec: // vfmerge.vfm / vfmv.v.f
            if vm && vs2 != 0 { return false }
            guard fp, vAligned(vd, lmul), vm || vAligned(vs2, lmul), vm || vd != 0 else { return false }
            var i = start
            while i < n {
                vSet(vd, i, sew, (vm || vBit(0, i)) ? sc : vGet(vs2, i, sew))
                i += 1
            }
        case 0x18, 0x19, 0x1B, 0x1C, 0x1D, 0x1F: // compares
            if (f6 == 0x1D || f6 == 0x1F) && isVec { return false }
            guard fp, vAligned(vs2, lmul), !isVec || vAligned(r1, lmul) else { return false }
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let a = vGet(vs2, i, sew)
                    let b = isVec ? vGet(r1, i, sew) : sc
                    let x: Double, y: Double
                    let snan: Bool
                    if dbl {
                        x = Double(bitPattern: a); y = Double(bitPattern: b)
                        snan = x.isSignalingNaN || y.isSignalingNaN
                    } else {
                        let fa = Float(bitPattern: UInt32(truncatingIfNeeded: a)), fb = Float(bitPattern: UInt32(truncatingIfNeeded: b))
                        snan = fa.isSignalingNaN || fb.isSignalingNaN
                        x = fa.isNaN ? Double.nan : Double(fa); y = fb.isNaN ? Double.nan : Double(fb)
                    }
                    let unordered = x.isNaN || y.isNaN
                    let r: Bool
                    switch f6 {
                    case 0x18: r = x == y; if snan { fl |= FFlag.NV }
                    case 0x1C: r = !(x == y); if snan { fl |= FFlag.NV }
                    case 0x19: r = x <= y; if unordered { fl |= FFlag.NV }
                    case 0x1B: r = x < y; if unordered { fl |= FFlag.NV }
                    case 0x1D: r = x > y; if unordered { fl |= FFlag.NV }
                    default: r = x >= y; if unordered { fl |= FFlag.NV }
                    }
                    vSetBit(vd, i, r)
                }
                i += 1
            }
        case 0x28...0x2F: // fused multiply-add
            guard fp, vAligned(vd, lmul), vAligned(vs2, lmul), !isVec || vAligned(r1, lmul), vm || vd != 0 else { return false }
            let accVd = f6 >= 0x2C
            let negProd = f6 & 1 == 1
            let negAdd = (f6 & 3) == 1 || (f6 & 3) == 2
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let b = isVec ? vGet(r1, i, sew) : sc
                    let a = vGet(vs2, i, sew), d = vGet(vd, i, sew)
                    let r = accVd ? vfFMA(b, a, d, negProd: negProd, negAdd: negAdd, dbl, rm, &fl)
                                  : vfFMA(b, d, a, negProd: negProd, negAdd: negAdd, dbl, rm, &fl)
                    vSet(vd, i, sew, r)
                }
                i += 1
            }
        case 0x12: // conversions
            guard isVec else { return false }
            switch r1 {
            case 0, 1, 2, 3, 6, 7: // single width
                guard fp, vAligned(vd, lmul), vAligned(vs2, lmul), vm || vd != 0 else { return false }
                let bits = sew * 8
                var i = start
                while i < n {
                    if vm || vBit(0, i) {
                        let a = vGet(vs2, i, sew)
                        let r: UInt64
                        switch r1 {
                        case 0, 1, 6, 7:
                            let val = dbl ? Double(bitPattern: a) : vWiden(a, &fl)
                            let fa = Float(bitPattern: UInt32(truncatingIfNeeded: a))
                            if !dbl && fa.isSignalingNaN { fl &= ~FFlag.NV }   // only NV for the NaN input below
                            r = vfToInt(val, r1 >= 6 ? 1 : rm, signed: r1 & 1 == 1, bits: bits, &fl)
                        default:
                            if dbl {
                                let (d, f) = intToD(a, signed: r1 == 3, bits: 64, rm)
                                fl |= f
                                r = d.bitPattern
                            } else {
                                let (s, f) = intToS(a, signed: r1 == 3, bits: 32, rm)
                                fl |= f
                                r = UInt64(s.bitPattern)
                            }
                        }
                        vSet(vd, i, sew, r)
                    }
                    i += 1
                }
            case 8, 9, 10, 11, 12, 14, 15: // widening
                let fromFloat = r1 != 10 && r1 != 11
                if r1 == 12 {
                    guard sew == 2 || sew == 4 else { return false }
                } else if fromFloat {
                    guard sew == 4 else { return false }
                } else {
                    guard sew == 2 || sew == 4 else { return false }
                }
                guard lmul <= 2, vAligned(vd, lmul + 1), vAligned(vs2, lmul), vm || vd != 0 else { return false }
                let w = 2 * sew
                var i = start
                while i < n {
                    if vm || vBit(0, i) {
                        let a = vGet(vs2, i, sew)
                        let r: UInt64
                        switch r1 {
                        case 10, 11:
                            if sew == 2 {
                                let v = r1 == 11 ? Float(Int16(truncatingIfNeeded: a)) : Float(UInt16(truncatingIfNeeded: a))
                                r = UInt64(v.bitPattern)
                            } else {
                                let v = r1 == 11 ? Double(Int32(truncatingIfNeeded: a)) : Double(UInt32(truncatingIfNeeded: a))
                                r = v.bitPattern
                            }
                        case 12:
                            if sew == 2 {
                                r = halfToSingle(a, &fl)
                            } else {
                                let v = vWiden(a, &fl)
                                r = v.isNaN ? canonicalNaND : v.bitPattern
                            }
                        default:
                            let fa = Float(bitPattern: UInt32(truncatingIfNeeded: a))
                            let val = fa.isNaN ? Double.nan : Double(fa)
                            r = vfToInt(val, r1 >= 14 ? 1 : rm, signed: r1 & 1 == 1, bits: 64, &fl)
                        }
                        vSet(vd, i, w, r)
                    }
                    i += 1
                }
            case 16...23: // narrowing
                switch r1 {
                case 18, 19: guard sew == 4 else { return false }
                default: guard sew == 2 || sew == 4 else { return false }
                }
                guard lmul <= 2, vAligned(vd, lmul), vAligned(vs2, lmul + 1), vm || vd != 0 else { return false }
                let w = 2 * sew
                var i = start
                while i < n {
                    if vm || vBit(0, i) {
                        let a = vGet(vs2, i, w)
                        let r: UInt64
                        switch r1 {
                        case 16, 17, 22, 23:
                            let val: Double
                            if sew == 4 {
                                val = Double(bitPattern: a)
                            } else {
                                let fa = Float(bitPattern: UInt32(truncatingIfNeeded: a))
                                val = fa.isNaN ? Double.nan : Double(fa)
                            }
                            r = vfToInt(val, r1 >= 22 ? 1 : rm, signed: r1 & 1 == 1, bits: sew * 8, &fl)
                        case 18, 19:
                            let (s, f) = intToS(a, signed: r1 == 19, bits: 64, rm)
                            fl |= f
                            r = UInt64(s.bitPattern)
                        case 20:
                            r = sew == 4 ? doubleToSingle(a, rm, &fl) : singleToHalf(a, rm, &fl)
                        default: // 21: round to odd
                            if sew == 4 {
                                r = doubleToSingle(a, 8, &fl)
                            } else {
                                var f2: UInt64 = 0
                                let h = singleToHalf(a, 1, &f2)
                                let nan = Float(bitPattern: UInt32(truncatingIfNeeded: a)).isNaN
                                r = (f2 & FFlag.NX != 0 && !nan) ? h | 1 : h
                                fl |= f2
                            }
                        }
                        vSet(vd, i, sew, r)
                    }
                    i += 1
                }
            default:
                return false
            }
        case 0x13: // vfsqrt, vfrsqrt7, vfrec7, vfclass
            guard isVec, fp, r1 == 0 || r1 == 4 || r1 == 5 || r1 == 16,
                  vAligned(vd, lmul), vAligned(vs2, lmul), vm || vd != 0 else { return false }
            var i = start
            while i < n {
                if vm || vBit(0, i) { vSet(vd, i, sew, vfUnary1(r1, vGet(vs2, i, sew), dbl, rm, &fl)) }
                i += 1
            }
        case 0x30, 0x32, 0x34, 0x36, 0x38, 0x3C, 0x3D, 0x3E, 0x3F: // widening arithmetic (f32 -> f64)
            let wideSrc = f6 == 0x34 || f6 == 0x36
            guard sew == 4, lmul <= 2, vAligned(vd, lmul + 1), vAligned(vs2, wideSrc ? lmul + 1 : lmul),
                  !isVec || vAligned(r1, lmul), vm || vd != 0 else { return false }
            var i = start
            while i < n {
                if vm || vBit(0, i) {
                    let b = vWiden(isVec ? vGet(r1, i, 4) : scalar32, &fl)
                    let r: (Double, UInt64)
                    switch f6 {
                    case 0x30, 0x32, 0x38:
                        let a = vWiden(vGet(vs2, i, 4), &fl)
                        r = f6 == 0x38 ? mulD(a, b, rm) : addD(a, f6 == 0x30 ? b : -b, rm)
                    case 0x34, 0x36:
                        let a = Double(bitPattern: vGet(vs2, i, 8))
                        r = addD(a, f6 == 0x34 ? b : -b, rm)
                    default:
                        let a = vWiden(vGet(vs2, i, 4), &fl)
                        let d = Double(bitPattern: vGet(vd, i, 8))
                        let negProd = f6 & 1 == 1
                        let negAdd = (f6 & 3) == 1 || (f6 & 3) == 2
                        r = fmaD(negProd ? -b : b, a, negAdd ? -d : d, rm)
                    }
                    fl |= r.1
                    vSet(vd, i, 8, r.0.isNaN ? canonicalNaND : r.0.bitPattern)
                }
                i += 1
            }
        case 0x31, 0x33: // vfwredusum, vfwredosum
            guard isVec, sew == 4, start == 0, vAligned(vs2, lmul) else { return false }
            if n > 0 {
                var acc = Double(bitPattern: vGet(r1, 0, 8))
                var i = 0
                while i < n {
                    if vm || vBit(0, i) {
                        let (r, f) = addD(acc, vWiden(vGet(vs2, i, 4), &fl), rm)
                        fl |= f
                        acc = r.isNaN ? Double(bitPattern: canonicalNaND) : r
                    }
                    i += 1
                }
                vSet(vd, 0, 8, acc.bitPattern)
            }
        default:
            return false
        }
        if fl != 0 {
            s.pointee.fflags |= fl
            setFSDirty()
        }
        return true
    }

    // MARK: - Loads and stores

    @inline(__always) func vLoadElem(_ addr: UInt64, _ eew: Int) -> UInt64? {
        switch eew {
        case 1: return load8(addr)
        case 2: return load16(addr)
        case 4: return load32(addr)
        default: return load64(addr)
        }
    }

    @inline(__always) func vStoreElem(_ addr: UInt64, _ eew: Int, _ val: UInt64) -> Bool {
        switch eew {
        case 1: return store8(addr, val)
        case 2: return store16(addr, val)
        case 4: return store32(addr, val)
        default: return store64(addr, val)
        }
    }

    /// Vector loads and stores (LOAD-FP / STORE-FP with a vector width).
    func executeVectorMem(_ inst: UInt32, _ raw: UInt32, store: Bool) {
        if vsOff { illegal(raw); return }
        let eew: Int
        switch (inst &>> 12) & 7 {
        case 0: eew = 1
        case 5: eew = 2
        case 6: eew = 4
        default: eew = 8
        }
        let nf = Int(inst &>> 29) + 1
        let mew = (inst &>> 28) & 1
        let mop = Int((inst &>> 26) & 3)
        let vm = (inst &>> 25) & 1 != 0
        let umop = Int((inst &>> 20) & 31)
        let rs1 = Int((inst &>> 15) & 31)
        let vd = Int((inst &>> 7) & 31)
        if mew != 0 { illegal(raw); return }
        let base = x[rs1]

        if mop == 0 && (umop == 8 || umop == 11) {
            let evl: Int
            if umop == 8 { // whole registers: vl<nf>re<eew>.v / vs<nf>r.v
                guard vm, nf == 1 || nf == 2 || nf == 4 || nf == 8, vd % nf == 0, !store || eew == 1 else { illegal(raw); return }
                evl = nf * Hart.vlenb / eew
            } else { // vlm.v / vsm.v
                guard eew == 1, nf == 1, vm, vConfig() != nil else { illegal(raw); return }
                evl = (Int(s.pointee.vl) + 7) / 8
            }
            setVSDirty()
            if !vContiguous(base, vd, eew, evl, true, store: store, ff: false) { return }
            s.pointee.vstart = 0
            s.pointee.pc = s.pointee.pc &+ 4
            return
        }
        guard let c = vConfig() else { illegal(raw); return }
        let indexed = mop == 1 || mop == 3
        if mop == 0 && umop != 0 && !(umop == 16 && !store) { illegal(raw); return }
        let ff = mop == 0 && umop == 16
        let sewLog = c.sew.trailingZeroBitCount, eewLog = eew.trailingZeroBitCount
        let dataLmul = indexed ? c.lmul : eewLog - sewLog + c.lmul
        let dataEEW = indexed ? c.sew : eew
        guard dataLmul >= -3 && dataLmul <= 3 else { illegal(raw); return }
        let regs = vRegs(dataLmul)
        guard nf * regs <= 8, vd + nf * regs <= 32, vd % regs == 0, store || vm || vd != 0 else { illegal(raw); return }
        if indexed {
            let idxLmul = eewLog - sewLog + c.lmul
            guard idxLmul >= -3 && idxLmul <= 3, vAligned(umop, idxLmul) else { illegal(raw); return }
            let idxRegs = vRegs(idxLmul)
            if !store && vOverlap(vd, nf * regs, umop, idxRegs) {
                // The spec's overlap rules (as QEMU applies them): equal widths;
                // a narrower destination at the bottom of the index group; or a
                // wider destination whose top holds an index group of EMUL >= 1.
                // Segment loads may not overlap their index at all.
                let ok: Bool
                if nf > 1 { ok = false }
                else if eew > dataEEW { ok = vd == umop }
                else if eew < dataEEW { ok = idxLmul >= 0 && vd < umop && umop + idxRegs == vd + regs }
                else { ok = true }
                if !ok { illegal(raw); return }
            }
        }
        setVSDirty()
        let n = Int(s.pointee.vl)
        if mop == 0 && nf == 1 {
            if !vContiguous(base, vd, eew, n, vm, store: store, ff: ff) { return }
            s.pointee.vstart = 0
            s.pointee.pc = s.pointee.pc &+ 4
            return
        }
        let stride: UInt64 = mop == 2 ? x[umop] : 0
        var i = Int(s.pointee.vstart)
        while i < n {
            if vm || vBit(0, i) {
                var fld = 0
                while fld < nf {
                    let addr: UInt64
                    switch mop {
                    case 0: addr = base &+ UInt64((i * nf + fld) * eew)
                    case 2: addr = base &+ UInt64(i) &* stride &+ UInt64(fld * eew)
                    default: addr = base &+ vGet(umop, i, eew) &+ UInt64(fld * dataEEW)
                    }
                    let reg = vd + fld * regs
                    if store {
                        if !vStoreElem(addr, dataEEW, vGet(reg, i, dataEEW)) { s.pointee.vstart = UInt64(i); return }
                    } else {
                        guard let val = vLoadElem(addr, dataEEW) else { s.pointee.vstart = UInt64(i); return }
                        vSet(reg, i, dataEEW, val)
                    }
                    fld += 1
                }
            }
            i += 1
        }
        s.pointee.vstart = 0
        s.pointee.pc = s.pointee.pc &+ 4
    }

    /// Unit-stride access to elements vstart..<evl between memory at `base`
    /// and the register group starting at `vd`. Pages already in the TLB are
    /// copied directly. Returns false after a fault was raised (vstart then
    /// holds the faulting element). `ff`: fault-only-first load (a fault
    /// after the first element shortens vl instead).
    func vContiguous(_ base: UInt64, _ vd: Int, _ eew: Int, _ evl: Int, _ vm: Bool, store: Bool, ff: Bool) -> Bool {
        var i = Int(s.pointee.vstart)
        let group = v + (vd << 4)
        while i < evl {
            let addr = base &+ UInt64(i * eew)
            let fit = min(evl - i, (4096 - Int(addr & 0xFFF)) / eew)
            if fit > 0 {
                let vpn = addr &>> 12
                let e = store ? wEntry(addr) : rEntry(addr)
                if e.pointee.tag == vpn || tlbPromote(e, vpn) {
                    let host = e.pointee.host! + Int(addr & 0xFFF)
                    let reg = group + i * eew
                    if vm {
                        if store { memcpy(host, reg, fit * eew) } else { memcpy(reg, host, fit * eew) }
                    } else {
                        var k = 0
                        while k < fit {
                            if vBit(0, i + k) {
                                if store { memcpy(host + k * eew, reg + k * eew, eew) } else { memcpy(reg + k * eew, host + k * eew, eew) }
                            }
                            k += 1
                        }
                    }
                    i += fit
                    continue
                }
            }
            // One element the slow way: TLB fill, faults, devices, page crossings.
            if vm || vBit(0, i) {
                if store {
                    if !vStoreElem(addr, eew, vGet(vd, i, eew)) { s.pointee.vstart = UInt64(i); return false }
                } else if ff && i > 0 {
                    suppressFaults = true
                    let val = vLoadElem(addr, eew)
                    suppressFaults = false
                    guard let got = val else {
                        s.pointee.vl = UInt64(i)
                        return true
                    }
                    vSet(vd, i, eew, got)
                } else {
                    guard let val = vLoadElem(addr, eew) else { s.pointee.vstart = UInt64(i); return false }
                    vSet(vd, i, eew, val)
                }
            }
            i += 1
        }
        return true
    }
}
