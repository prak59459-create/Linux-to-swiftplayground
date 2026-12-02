// HartFPU.swift
// F and D extensions with IEEE-754 rounding modes and exception flags.
// The host FPU computes round-to-nearest-even results; exactness is
// recovered with error-free transformations, which gives correct flags and
// directed rounding for the basic operations.

import Foundation

enum FFlag {
    static let NX: UInt64 = 1
    static let UF: UInt64 = 2
    static let OF: UInt64 = 4
    static let DZ: UInt64 = 8
    static let NV: UInt64 = 16
}

let canonicalNaNS: UInt32 = 0x7FC0_0000
let canonicalNaND: UInt64 = 0x7FF8_0000_0000_0000

// MARK: - Rounding helpers (Double)

@inline(__always) func roundingRule(_ rm: UInt64) -> FloatingPointRoundingRule {
    switch rm {
    case 1: return .towardZero
    case 2: return .down
    case 3: return .up
    case 4: return .toNearestOrAwayFromZero
    default: return .toNearestOrEven
    }
}

/// Adjust a round-to-nearest-even result `r` whose exact value is r + err.
func adjustD(_ r: Double, _ err: Double, _ rm: UInt64) -> Double {
    if err == 0 || rm == 0 { return r }
    switch rm {
    case 1: // RTZ
        if r > 0 && err < 0 { return r.nextDown }
        if r < 0 && err > 0 { return r.nextUp }
        return r
    case 2: // RDN
        return err < 0 ? r.nextDown : r
    case 3: // RUP
        return err > 0 ? r.nextUp : r
    case 4: // RMM: only differs from RNE on exact ties
        let half = r.ulp / 2
        if abs(err) == half && ((r > 0) == (err > 0)) {
            return r > 0 ? r.nextUp : r.nextDown
        }
        return r
    default:
        return r
    }
}

func adjustS(_ r: Float, _ err: Double, _ rm: UInt64) -> Float {
    if err == 0 || rm == 0 { return r }
    switch rm {
    case 1:
        if r > 0 && err < 0 { return r.nextDown }
        if r < 0 && err > 0 { return r.nextUp }
        return r
    case 2: return err < 0 ? r.nextDown : r
    case 3: return err > 0 ? r.nextUp : r
    case 4:
        let half = Double(r.ulp) / 2
        if abs(err) == half && ((r > 0) == (err > 0)) {
            return r > 0 ? r.nextUp : r.nextDown
        }
        return r
    default: return r
    }
}

func overflowD(_ negative: Bool, _ rm: UInt64) -> Double {
    switch rm {
    case 1: return negative ? -Double.greatestFiniteMagnitude : Double.greatestFiniteMagnitude
    case 2: return negative ? -Double.infinity : Double.greatestFiniteMagnitude
    case 3: return negative ? -Double.greatestFiniteMagnitude : Double.infinity
    default: return negative ? -Double.infinity : Double.infinity
    }
}

func overflowS(_ negative: Bool, _ rm: UInt64) -> Float {
    switch rm {
    case 1: return negative ? -Float.greatestFiniteMagnitude : Float.greatestFiniteMagnitude
    case 2: return negative ? -Float.infinity : Float.greatestFiniteMagnitude
    case 3: return negative ? -Float.greatestFiniteMagnitude : Float.infinity
    default: return negative ? -Float.infinity : Float.infinity
    }
}

/// Exact product a * b = hi + lo (Dekker), for |a|, |b| in [2^-450, 2^450):
/// no overflow, and no underflow of lo. Much faster than `fma` on hosts
/// without a fused multiply-add instruction (WebAssembly).
@inline(__always) func exactProduct(_ a: Double, _ b: Double) -> (Double, Double) {
    let p = a * b
    let ta = 134217729.0 * a, tb = 134217729.0 * b
    let ah = ta - (ta - a), bh = tb - (tb - b)
    let al = a - ah, bl = b - bh
    return (p, ((ah * bh - p) + ah * bl + al * bh) + al * bl)
}

/// Whether exactProduct is exact for these operands (both finite and nonzero).
@inline(__always) func exactProductSafe(_ a: Double, _ b: Double) -> Bool {
    let ea = Int((a.bitPattern >> 52) & 0x7FF), eb = Int((b.bitPattern >> 52) & 0x7FF)
    return ea > 1023 - 450 && ea < 1023 + 450 && eb > 1023 - 450 && eb < 1023 + 450
}

extension Hart {

    // MARK: - Register access

    @inline(__always) func readS(_ i: Int) -> Float {
        let b = f[i]
        if (b >> 32) != 0xFFFF_FFFF { return Float(bitPattern: canonicalNaNS) }
        return Float(bitPattern: UInt32(truncatingIfNeeded: b))
    }

    @inline(__always) func readSBits(_ i: Int) -> UInt32 {
        let b = f[i]
        if (b >> 32) != 0xFFFF_FFFF { return canonicalNaNS }
        return UInt32(truncatingIfNeeded: b)
    }

    @inline(__always) func writeS(_ i: Int, _ v: Float) {
        var bits = v.bitPattern
        if v.isNaN { bits = canonicalNaNS }
        f[i] = 0xFFFF_FFFF_0000_0000 | UInt64(bits)
    }

    @inline(__always) func writeSBits(_ i: Int, _ bits: UInt32) {
        f[i] = 0xFFFF_FFFF_0000_0000 | UInt64(bits)
    }

    @inline(__always) func readD(_ i: Int) -> Double {
        return Double(bitPattern: f[i])
    }

    @inline(__always) func writeD(_ i: Int, _ v: Double) {
        f[i] = v.isNaN ? canonicalNaND : v.bitPattern
    }

    @inline(__always) func raiseFlags(_ fl: UInt64) {
        if fl != 0 { s.pointee.fflags |= fl }
    }

    // MARK: - Arithmetic (Double)

    func addD(_ a: Double, _ b: Double, _ rm: UInt64) -> (Double, UInt64) {
        var fl: UInt64 = 0
        if a.isSignalingNaN || b.isSignalingNaN { fl |= FFlag.NV }
        var r = a + b
        if r.isNaN {
            if !a.isNaN && !b.isNaN { fl |= FFlag.NV }
            return (Double(bitPattern: canonicalNaND), fl)
        }
        if r.isInfinite {
            if a.isFinite && b.isFinite { fl |= FFlag.OF | FFlag.NX; r = overflowD(r < 0, rm) }
            return (r, fl)
        }
        let bb = r - a
        let err = (a - (r - bb)) + (b - bb)
        if err != 0 {
            fl |= FFlag.NX
            r = adjustD(r, err, rm)
            if r.isSubnormal || r == 0 { fl |= FFlag.UF }
        }
        // Exact zero sum: sign is -0 only in RDN mode (x + -x)
        if r == 0 && err == 0 && a == -b && a != 0 {
            r = rm == 2 ? -0.0 : 0.0
        }
        return (r, fl)
    }

    func mulD(_ a: Double, _ b: Double, _ rm: UInt64) -> (Double, UInt64) {
        var fl: UInt64 = 0
        if a.isSignalingNaN || b.isSignalingNaN { fl |= FFlag.NV }
        var r = a * b
        if r.isNaN {
            if !a.isNaN && !b.isNaN { fl |= FFlag.NV }
            return (Double(bitPattern: canonicalNaND), fl)
        }
        if r.isInfinite {
            if a.isFinite && b.isFinite { fl |= FFlag.OF | FFlag.NX; r = overflowD(r.sign == .minus, rm) }
            return (r, fl)
        }
        let err = exactProductSafe(a, b) ? exactProduct(a, b).1 : (-r).addingProduct(a, b)
        if err != 0 || (r == 0 && a != 0 && b != 0) {
            fl |= FFlag.NX
            if r == 0 {
                fl |= FFlag.UF
                let neg = (a.sign == .minus) != (b.sign == .minus)
                if (rm == 3 && !neg) { r = Double.leastNonzeroMagnitude }
                else if (rm == 2 && neg) { r = -Double.leastNonzeroMagnitude }
            } else {
                r = adjustD(r, err, rm)
                if r.isSubnormal || abs(r) < Double.leastNormalMagnitude { fl |= FFlag.UF }
            }
        }
        return (r, fl)
    }

    func divD(_ a: Double, _ b: Double, _ rm: UInt64) -> (Double, UInt64) {
        var fl: UInt64 = 0
        if a.isSignalingNaN || b.isSignalingNaN { fl |= FFlag.NV }
        if b == 0 && a.isFinite && a != 0 { fl |= FFlag.DZ }
        var r = a / b
        if r.isNaN {
            if !a.isNaN && !b.isNaN { fl |= FFlag.NV }
            return (Double(bitPattern: canonicalNaND), fl)
        }
        if r.isInfinite {
            if a.isFinite && b != 0 { fl |= FFlag.OF | FFlag.NX; r = overflowD(r < 0, rm) }
            return (r, fl)
        }
        if b.isInfinite || a == 0 { return (r, fl) }
        let rem = a.addingProduct(-r, b)
        if rem != 0 || (r == 0 && a != 0) {
            fl |= FFlag.NX
            let errSign: Double = ((rem > 0) == (b > 0)) ? 1 : -1
            if r == 0 {
                fl |= FFlag.UF
                let neg = (a.sign == .minus) != (b.sign == .minus)
                if (rm == 3 && !neg) { r = Double.leastNonzeroMagnitude }
                else if (rm == 2 && neg) { r = -Double.leastNonzeroMagnitude }
            } else {
                r = adjustD(r, rem == 0 ? 0 : errSign, rm)
                if r.isSubnormal { fl |= FFlag.UF }
            }
        }
        return (r, fl)
    }

    func sqrtD(_ a: Double, _ rm: UInt64) -> (Double, UInt64) {
        var fl: UInt64 = 0
        if a.isSignalingNaN { fl |= FFlag.NV }
        if a.isNaN { return (Double(bitPattern: canonicalNaND), fl) }
        if a < 0 { return (Double(bitPattern: canonicalNaND), fl | FFlag.NV) }
        var r = a.squareRoot()
        if r.isFinite && r != 0 {
            let rem = a.addingProduct(-r, r)
            if rem != 0 {
                fl |= FFlag.NX
                r = adjustD(r, rem, rm)
            }
        }
        return (r, fl)
    }

    func fmaD(_ a: Double, _ b: Double, _ c: Double, _ rm: UInt64) -> (Double, UInt64) {
        let ec = Int((c.bitPattern >> 52) & 0x7FF)
        if exactProductSafe(a, b) && (c == 0 || (ec > 1023 - 900 && ec < 1023 + 1000)) {
            // Emulated FMA (Boldo & Melquiond): exact product, exact sum of its
            // high part and c, low parts rounded to odd, then one rounding.
            let (p, pe) = exactProduct(a, b)
            let th = c + p
            let bb = th - c
            let tl = (c - (th - bb)) + (p - bb)
            var v = tl + pe
            let vb = v - tl
            let ve = (tl - (v - vb)) + (pe - vb)
            if ve != 0 && (v.bitPattern & 1) == 0 {
                v = Double(bitPattern: (ve > 0) == (v > 0) ? v.bitPattern &+ 1 : v.bitPattern &- 1)
            }
            var r = th + v
            var fl: UInt64 = 0
            // Residual exact - r (as in the general case below).
            let resid = ((th - r) + tl) + pe
            if resid != 0 {
                fl |= FFlag.NX
                r = adjustD(r, resid, rm)
                if r.isSubnormal { fl |= FFlag.UF }
            }
            return (r, fl)
        }
        var fl: UInt64 = 0
        if a.isSignalingNaN || b.isSignalingNaN || c.isSignalingNaN { fl |= FFlag.NV }
        if (a.isInfinite && b == 0) || (a == 0 && b.isInfinite) { fl |= FFlag.NV }
        var r = c.addingProduct(a, b)
        if r.isNaN {
            if !a.isNaN && !b.isNaN && !c.isNaN { fl |= FFlag.NV }
            return (Double(bitPattern: canonicalNaND), fl)
        }
        if r.isInfinite {
            if a.isFinite && b.isFinite && c.isFinite { fl |= FFlag.OF | FFlag.NX; r = overflowD(r < 0, rm) }
            return (r, fl)
        }
        // Estimate the residual exact - r.
        let p = a * b
        if p.isFinite {
            let pe = (-p).addingProduct(a, b)
            let sum = p + c
            let bb = sum - p
            let se = (p - (sum - bb)) + (c - bb)
            let resid = ((sum - r) + se) + pe
            if resid != 0 {
                fl |= FFlag.NX
                r = adjustD(r, resid, rm)
                if r.isSubnormal { fl |= FFlag.UF }
            }
        }
        return (r, fl)
    }

    // MARK: - Arithmetic (Float, via Double where exact)

    func addS(_ a: Float, _ b: Float, _ rm: UInt64) -> (Float, UInt64) {
        var fl: UInt64 = 0
        if a.isSignalingNaN || b.isSignalingNaN { fl |= FFlag.NV }
        if a.isNaN || b.isNaN || (a.isInfinite && b.isInfinite && a != b) {
            if !a.isNaN && !b.isNaN { fl |= FFlag.NV }
            return (Float(bitPattern: canonicalNaNS), fl)
        }
        let da = Double(a), db = Double(b)
        let sum = da + db
        let bb = sum - da
        let e2 = (da - (sum - bb)) + (db - bb)
        return roundToS(sum, rm, fl, exactZeroSign: a == -b && a != 0, extraErr: e2)
    }

    func mulS(_ a: Float, _ b: Float, _ rm: UInt64) -> (Float, UInt64) {
        var fl: UInt64 = 0
        if a.isSignalingNaN || b.isSignalingNaN { fl |= FFlag.NV }
        if a.isNaN || b.isNaN || (a.isInfinite && b == 0) || (a == 0 && b.isInfinite) {
            if !a.isNaN && !b.isNaN { fl |= FFlag.NV }
            return (Float(bitPattern: canonicalNaNS), fl)
        }
        let exact = Double(a) * Double(b)   // exact: 24+24 bits
        return roundToS(exact, rm, fl, exactZeroSign: false)
    }

    func divS(_ a: Float, _ b: Float, _ rm: UInt64) -> (Float, UInt64) {
        var fl: UInt64 = 0
        if a.isSignalingNaN || b.isSignalingNaN { fl |= FFlag.NV }
        if a.isNaN || b.isNaN || (a == 0 && b == 0) || (a.isInfinite && b.isInfinite) {
            if !a.isNaN && !b.isNaN { fl |= FFlag.NV }
            return (Float(bitPattern: canonicalNaNS), fl)
        }
        if b == 0 {
            if a.isFinite { fl |= FFlag.DZ }
            let neg = (a.sign == .minus) != (b.sign == .minus)
            return (neg ? -Float.infinity : Float.infinity, fl)
        }
        let q = Double(a) / Double(b)
        // Double quotient is correctly rounded; detect exactness of the double result.
        let rem = Double(a).addingProduct(-q, Double(b))
        let errHint: Double = rem == 0 ? 0 : (((rem > 0) == (b > 0)) ? q.ulp / 4 : -q.ulp / 4)
        return roundToS(q, rm, fl, exactZeroSign: false, extraErr: errHint)
    }

    func sqrtS(_ a: Float, _ rm: UInt64) -> (Float, UInt64) {
        var fl: UInt64 = 0
        if a.isSignalingNaN { fl |= FFlag.NV }
        if a.isNaN { return (Float(bitPattern: canonicalNaNS), fl) }
        if a < 0 { return (Float(bitPattern: canonicalNaNS), fl | FFlag.NV) }
        let d = Double(a)
        let q = d.squareRoot()
        let rem = d.addingProduct(-q, q)
        let errHint: Double = rem == 0 ? 0 : (rem > 0 ? q.ulp / 4 : -q.ulp / 4)
        return roundToS(q, rm, fl, exactZeroSign: false, extraErr: errHint)
    }

    func fmaS(_ a: Float, _ b: Float, _ c: Float, _ rm: UInt64) -> (Float, UInt64) {
        var fl: UInt64 = 0
        if a.isSignalingNaN || b.isSignalingNaN || c.isSignalingNaN { fl |= FFlag.NV }
        if (a.isInfinite && b == 0) || (a == 0 && b.isInfinite) {
            return (Float(bitPattern: canonicalNaNS), fl | FFlag.NV)
        }
        if a.isNaN || b.isNaN || c.isNaN {
            return (Float(bitPattern: canonicalNaNS), fl)
        }
        let p = Double(a) * Double(b)  // exact
        if p.isInfinite || c.isInfinite {
            let r = Float(p + Double(c))
            if r.isNaN { return (Float(bitPattern: canonicalNaNS), fl | FFlag.NV) }
            return (r, fl)
        }
        let sum = p + Double(c)
        let bb = sum - p
        let se = (p - (sum - bb)) + (Double(c) - bb)
        return roundToS(sum, rm, fl, exactZeroSign: false, extraErr: se)
    }

    /// Round an (almost) exact double to single precision with rounding mode and flags.
    func roundToS(_ v: Double, _ rm: UInt64, _ flIn: UInt64, exactZeroSign: Bool, extraErr: Double = 0) -> (Float, UInt64) {
        var fl = flIn
        if v == 0 && extraErr == 0 {
            if exactZeroSign { return (rm == 2 ? -0.0 : 0.0, fl) }
            return (Float(v), fl)
        }
        var r = Float(v)
        if r.isInfinite && v.isFinite {
            fl |= FFlag.OF | FFlag.NX
            return (overflowS(v < 0, rm), fl)
        }
        let err = (v - Double(r)) + extraErr
        if err != 0 {
            fl |= FFlag.NX
            if r == 0 {
                let neg = (v < 0) || (v == 0 && extraErr < 0)
                fl |= FFlag.UF
                if rm == 3 && !neg { r = Float.leastNonzeroMagnitude }
                else if rm == 2 && neg { r = -Float.leastNonzeroMagnitude }
                else if neg { r = -0.0 }
            } else {
                r = adjustS(r, err, rm)
                if r.isInfinite { fl |= FFlag.OF }
                if r.isSubnormal || abs(r) < Float.leastNormalMagnitude { fl |= FFlag.UF }
            }
        }
        return (r, fl)
    }

    // MARK: - Conversions

    func toInt(_ v: Double, _ rm: UInt64, signed: Bool, bits: Int) -> (UInt64, UInt64) {
        if v.isNaN {
            if signed { return (bits == 32 ? 0x7FFF_FFFF : 0x7FFF_FFFF_FFFF_FFFF, FFlag.NV) }
            return (bits == 32 ? 0xFFFF_FFFF_FFFF_FFFF : UInt64.max, FFlag.NV)
        }
        let r = v.rounded(roundingRule(rm))
        let nx: UInt64 = r != v ? FFlag.NX : 0
        if signed {
            if bits == 32 {
                if r >= 2147483648.0 { return (0x7FFF_FFFF, FFlag.NV) }
                if r < -2147483648.0 { return (UInt64(bitPattern: Int64(Int32.min)), FFlag.NV) }
                return (UInt64(bitPattern: Int64(Int32(r))), nx)
            } else {
                if r >= 9223372036854775808.0 { return (0x7FFF_FFFF_FFFF_FFFF, FFlag.NV) }
                if r < -9223372036854775808.0 { return (0x8000_0000_0000_0000, FFlag.NV) }
                return (UInt64(bitPattern: Int64(r)), nx)
            }
        } else {
            if bits == 32 {
                if r >= 4294967296.0 { return (0xFFFF_FFFF_FFFF_FFFF, FFlag.NV) }
                if r < 0 { return (0, FFlag.NV) }
                return (sext32(UInt64(UInt32(r))), nx)
            } else {
                if r >= 18446744073709551616.0 { return (UInt64.max, FFlag.NV) }
                if r < 0 { return (0, FFlag.NV) }
                return (UInt64(r), nx)
            }
        }
    }

    func intToD(_ v: UInt64, signed: Bool, bits: Int, _ rm: UInt64) -> (Double, UInt64) {
        if bits == 32 {
            // Always exact in double.
            if signed { return (Double(Int32(truncatingIfNeeded: v)), 0) }
            return (Double(UInt32(truncatingIfNeeded: v)), 0)
        }
        if signed {
            let i = Int64(bitPattern: v)
            var r = Double(i)
            if Double(exactly: i) != nil { return (r, 0) }
            // inexact: compare
            let back: Int64? = r >= 9223372036854775808.0 ? nil : Int64(r)
            let diff: Double
            if let bk = back { diff = Double(i &- bk) } else { diff = -1 }  // r > i
            r = adjustD(r, diff, rm)
            return (r, FFlag.NX)
        } else {
            var r = Double(v)
            if Double(exactly: v) != nil { return (r, 0) }
            let back: UInt64? = r >= 18446744073709551616.0 ? nil : UInt64(r)
            let diff: Double
            if let bk = back { diff = v >= bk ? Double(v - bk) : -Double(bk - v) } else { diff = -1 }
            r = adjustD(r, diff, rm)
            return (r, FFlag.NX)
        }
    }

    func intToS(_ v: UInt64, signed: Bool, bits: Int, _ rm: UInt64) -> (Float, UInt64) {
        if bits == 32 {
            let d = signed ? Double(Int32(truncatingIfNeeded: v)) : Double(UInt32(truncatingIfNeeded: v))
            return roundToS(d, rm, 0, exactZeroSign: false)
        }
        // 64-bit: double rounding avoided by using exact split
        let (d, fl) = intToD(v, signed: signed, bits: 64, 0)
        if fl == 0 { return roundToS(d, rm, 0, exactZeroSign: false) }
        // d inexact: compute error relative to d precisely
        let err: Double
        if signed {
            let i = Int64(bitPattern: v)
            if d >= 9223372036854775808.0 { err = -1 } else { err = Double(i &- Int64(d)) }
        } else {
            if d >= 18446744073709551616.0 { err = -1 } else {
                let bk = UInt64(d)
                err = v >= bk ? Double(v - bk) : -Double(bk - v)
            }
        }
        return roundToS(d, rm, 0, exactZeroSign: false, extraErr: err)
    }

    func classify(_ isNeg: Bool, _ isInf: Bool, _ isNormal: Bool, _ isSub: Bool, _ isZero: Bool, _ isSNaN: Bool, _ isQNaN: Bool) -> UInt64 {
        if isQNaN { return 1 << 9 }
        if isSNaN { return 1 << 8 }
        if isInf { return isNeg ? 1 << 0 : 1 << 7 }
        if isZero { return isNeg ? 1 << 3 : 1 << 4 }
        if isSub { return isNeg ? 1 << 2 : 1 << 5 }
        return isNeg ? 1 << 1 : 1 << 6
    }

    // MARK: - Instruction dispatch

    func executeFP(_ inst: UInt32, _ raw: UInt32, _ ilen: UInt64) {
        if fsOff { illegal(raw); return }
        let opcode = inst & 0x7F
        let rd = Int((inst >> 7) & 31)
        let rs1 = Int((inst >> 15) & 31)
        let rs2 = Int((inst >> 20) & 31)
        let f3 = (inst >> 12) & 7
        switch opcode {
        case 0x07: // FLW / FLD
            let addr = x[rs1] &+ immI(inst)
            if f3 == 2 {
                guard let v = load32(addr) else { return }
                f[rd] = 0xFFFF_FFFF_0000_0000 | v
            } else if f3 == 3 {
                guard let v = load64(addr) else { return }
                f[rd] = v
            } else { illegal(raw); return }
            setFSDirty()
            s.pointee.pc = s.pointee.pc &+ ilen
            return
        case 0x27: // FSW / FSD
            let addr = x[rs1] &+ immS(inst)
            if f3 == 2 {
                if !store32(addr, f[rs2]) { return }
            } else if f3 == 3 {
                if !store64(addr, f[rs2]) { return }
            } else { illegal(raw); return }
            s.pointee.pc = s.pointee.pc &+ ilen
            return
        default:
            break
        }

        var rm = UInt64(f3)
        if rm == 7 { rm = s.pointee.frm }
        let fmt = (inst >> 25) & 3

        if opcode != 0x53 {
            // Fused multiply-add family
            if rm > 4 { illegal(raw); return }
            let rs3 = Int(inst >> 27)
            if fmt == 0 {
                var a = readS(rs1), b = readS(rs2), c = readS(rs3)
                switch opcode {
                case 0x47: c = -c            // FMSUB
                case 0x4B: a = -a            // FNMSUB
                case 0x4F: a = -a; c = -c    // FNMADD
                default: break
                }
                let (r, fl) = fmaS(a, b, c, rm)
                writeS(rd, r); raiseFlags(fl)
            } else if fmt == 1 {
                var a = readD(rs1), b = readD(rs2), c = readD(rs3)
                switch opcode {
                case 0x47: c = -c
                case 0x4B: a = -a
                case 0x4F: a = -a; c = -c
                default: break
                }
                let (r, fl) = fmaD(a, b, c, rm)
                writeD(rd, r); raiseFlags(fl)
            } else { illegal(raw); return }
            setFSDirty()
            s.pointee.pc = s.pointee.pc &+ ilen
            return
        }

        let f7 = inst >> 25
        switch f7 {
        // ---- single precision arithmetic
        case 0x00, 0x04, 0x08, 0x0C:
            if rm > 4 { illegal(raw); return }
            let a = readS(rs1), b = readS(rs2)
            let res: (Float, UInt64)
            switch f7 {
            case 0x00: res = addS(a, b, rm)
            case 0x04: res = addS(a, -b, rm)
            case 0x08: res = mulS(a, b, rm)
            default: res = divS(a, b, rm)
            }
            writeS(rd, res.0); raiseFlags(res.1)
        case 0x01, 0x05, 0x09, 0x0D:
            if rm > 4 { illegal(raw); return }
            let a = readD(rs1), b = readD(rs2)
            let res: (Double, UInt64)
            switch f7 {
            case 0x01: res = addD(a, b, rm)
            case 0x05: res = addD(a, -b, rm)
            case 0x09: res = mulD(a, b, rm)
            default: res = divD(a, b, rm)
            }
            writeD(rd, res.0); raiseFlags(res.1)
        case 0x2C:
            if rm > 4 || rs2 != 0 { illegal(raw); return }
            let (r, fl) = sqrtS(readS(rs1), rm)
            writeS(rd, r); raiseFlags(fl)
        case 0x2D:
            if rm > 4 || rs2 != 0 { illegal(raw); return }
            let (r, fl) = sqrtD(readD(rs1), rm)
            writeD(rd, r); raiseFlags(fl)
        // ---- sign injection
        case 0x10:
            let a = readSBits(rs1), b = readSBits(rs2)
            var r: UInt32
            switch f3 {
            case 0: r = (a & 0x7FFF_FFFF) | (b & 0x8000_0000)
            case 1: r = (a & 0x7FFF_FFFF) | (~b & 0x8000_0000)
            case 2: r = a ^ (b & 0x8000_0000)
            default: illegal(raw); return
            }
            writeSBits(rd, r)
        case 0x11:
            let a = f[rs1], b = f[rs2]
            let sign: UInt64 = 1 << 63
            switch f3 {
            case 0: f[rd] = (a & ~sign) | (b & sign)
            case 1: f[rd] = (a & ~sign) | (~b & sign)
            case 2: f[rd] = a ^ (b & sign)
            default: illegal(raw); return
            }
        // ---- min / max
        case 0x14:
            let a = readS(rs1), b = readS(rs2)
            var fl: UInt64 = 0
            if a.isSignalingNaN || b.isSignalingNaN { fl = FFlag.NV }
            var r: Float
            if a.isNaN && b.isNaN { r = Float(bitPattern: canonicalNaNS) }
            else if a.isNaN { r = b }
            else if b.isNaN { r = a }
            else if a == b { r = (f3 == 0) == (a.sign == .minus) ? a : b }
            else if f3 == 0 { r = a < b ? a : b }
            else if f3 == 1 { r = a > b ? a : b }
            else { illegal(raw); return }
            writeS(rd, r); raiseFlags(fl)
        case 0x15:
            let a = readD(rs1), b = readD(rs2)
            var fl: UInt64 = 0
            if a.isSignalingNaN || b.isSignalingNaN { fl = FFlag.NV }
            var r: Double
            if a.isNaN && b.isNaN { r = Double(bitPattern: canonicalNaND) }
            else if a.isNaN { r = b }
            else if b.isNaN { r = a }
            else if a == b { r = (f3 == 0) == (a.sign == .minus) ? a : b }
            else if f3 == 0 { r = a < b ? a : b }
            else if f3 == 1 { r = a > b ? a : b }
            else { illegal(raw); return }
            writeD(rd, r); raiseFlags(fl)
        // ---- precision conversion
        case 0x20: // FCVT.S.D
            if rs2 != 1 || rm > 4 { illegal(raw); return }
            let a = readD(rs1)
            if a.isNaN {
                writeSBits(rd, canonicalNaNS)
                if a.isSignalingNaN { raiseFlags(FFlag.NV) }
            } else if a.isInfinite {
                writeS(rd, a < 0 ? -Float.infinity : Float.infinity)
            } else {
                let (r, fl) = roundToS(a, rm, 0, exactZeroSign: false)
                writeS(rd, r); raiseFlags(fl)
            }
        case 0x21: // FCVT.D.S
            if rs2 != 0 { illegal(raw); return }
            let a = readS(rs1)
            if a.isNaN {
                f[rd] = canonicalNaND
                if a.isSignalingNaN { raiseFlags(FFlag.NV) }
            } else {
                writeD(rd, Double(a))
            }
        // ---- comparisons
        case 0x50, 0x51:
            var lt = false, eq = false, unordered = false, snan = false
            if f7 == 0x50 {
                let a = readS(rs1), b = readS(rs2)
                unordered = a.isNaN || b.isNaN
                snan = a.isSignalingNaN || b.isSignalingNaN
                lt = a < b; eq = a == b
            } else {
                let a = readD(rs1), b = readD(rs2)
                unordered = a.isNaN || b.isNaN
                snan = a.isSignalingNaN || b.isSignalingNaN
                lt = a < b; eq = a == b
            }
            switch f3 {
            case 2: // FEQ
                if snan { raiseFlags(FFlag.NV) }
                x[rd] = (!unordered && eq) ? 1 : 0
            case 1: // FLT
                if unordered { raiseFlags(FFlag.NV) }
                x[rd] = (!unordered && lt) ? 1 : 0
            case 0: // FLE
                if unordered { raiseFlags(FFlag.NV) }
                x[rd] = (!unordered && (lt || eq)) ? 1 : 0
            default: illegal(raw); return
            }
            s.pointee.pc = s.pointee.pc &+ ilen
            if s.pointee.fflags != 0 { setFSDirty() }
            return
        // ---- float -> int
        case 0x60, 0x61:
            if rm > 4 || rs2 > 3 { illegal(raw); return }
            let v: Double = f7 == 0x60 ? Double(readS(rs1)) : readD(rs1)
            let (r, fl) = toInt(v, rm, signed: rs2 == 0 || rs2 == 2, bits: rs2 < 2 ? 32 : 64)
            x[rd] = r
            raiseFlags(fl)
            s.pointee.pc = s.pointee.pc &+ ilen
            if fl != 0 { setFSDirty() }
            return
        // ---- int -> float
        case 0x68:
            if rm > 4 || rs2 > 3 { illegal(raw); return }
            let (r, fl) = intToS(x[rs1], signed: rs2 == 0 || rs2 == 2, bits: rs2 < 2 ? 32 : 64, rm)
            writeS(rd, r); raiseFlags(fl)
        case 0x69:
            if rm > 4 || rs2 > 3 { illegal(raw); return }
            let (r, fl) = intToD(x[rs1], signed: rs2 == 0 || rs2 == 2, bits: rs2 < 2 ? 32 : 64, rm)
            writeD(rd, r); raiseFlags(fl)
        // ---- moves / classify
        case 0x70:
            if rs2 != 0 { illegal(raw); return }
            if f3 == 0 {
                x[rd] = sext32(f[rs1] & 0xFFFF_FFFF)
            } else if f3 == 1 {
                let bits = readSBits(rs1)
                let v = Float(bitPattern: bits)
                x[rd] = classify(v.sign == .minus, v.isInfinite, v.isNormal, v.isSubnormal, v.isZero, v.isSignalingNaN, v.isNaN && !v.isSignalingNaN)
            } else { illegal(raw); return }
            s.pointee.pc = s.pointee.pc &+ ilen
            return
        case 0x71:
            if rs2 != 0 { illegal(raw); return }
            if f3 == 0 {
                x[rd] = f[rs1]
            } else if f3 == 1 {
                let v = readD(rs1)
                x[rd] = classify(v.sign == .minus, v.isInfinite, v.isNormal, v.isSubnormal, v.isZero, v.isSignalingNaN, v.isNaN && !v.isSignalingNaN)
            } else { illegal(raw); return }
            s.pointee.pc = s.pointee.pc &+ ilen
            return
        case 0x78:
            if rs2 != 0 || f3 != 0 { illegal(raw); return }
            writeSBits(rd, UInt32(truncatingIfNeeded: x[rs1]))
        case 0x79:
            if rs2 != 0 || f3 != 0 { illegal(raw); return }
            f[rd] = x[rs1]
        default:
            illegal(raw); return
        }
        setFSDirty()
        s.pointee.pc = s.pointee.pc &+ ilen
    }
}
