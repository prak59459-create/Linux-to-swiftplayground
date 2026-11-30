// Compressed.swift
// RVC: every 16-bit instruction is expanded once into its 32-bit equivalent
// and stored in a 64 Ki-entry table, so the interpreter only needs to know
// the 32-bit encodings. A table value of 0 means "illegal".

import Foundation

enum RVC {
    /// Shared expansion table (65536 entries).
    static let table: UnsafeMutablePointer<UInt32> = {
        let t = UnsafeMutablePointer<UInt32>.allocate(capacity: 65536)
        for i in 0..<65536 {
            t[i] = expand(UInt32(i))
        }
        return t
    }()

    @inline(__always) static func bits(_ v: UInt32, _ hi: UInt32, _ lo: UInt32) -> UInt32 {
        return (v >> lo) & ((1 << (hi - lo + 1)) - 1)
    }

    static func rType(_ f7: UInt32, _ rs2: UInt32, _ rs1: UInt32, _ f3: UInt32, _ rd: UInt32, _ op: UInt32) -> UInt32 {
        return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op
    }

    static func iType(_ imm: Int32, _ rs1: UInt32, _ f3: UInt32, _ rd: UInt32, _ op: UInt32) -> UInt32 {
        return (UInt32(bitPattern: imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op
    }

    static func sType(_ imm: Int32, _ rs2: UInt32, _ rs1: UInt32, _ f3: UInt32, _ op: UInt32) -> UInt32 {
        let u = UInt32(bitPattern: imm)
        return (((u >> 5) & 0x7F) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1F) << 7) | op
    }

    static func bType(_ imm: Int32, _ rs2: UInt32, _ rs1: UInt32, _ f3: UInt32) -> UInt32 {
        let u = UInt32(bitPattern: imm)
        return (((u >> 12) & 1) << 31) | (((u >> 5) & 0x3F) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12)
            | (((u >> 1) & 0xF) << 8) | (((u >> 11) & 1) << 7) | 0x63
    }

    static func jType(_ imm: Int32, _ rd: UInt32) -> UInt32 {
        let u = UInt32(bitPattern: imm)
        return (((u >> 20) & 1) << 31) | (((u >> 1) & 0x3FF) << 21) | (((u >> 11) & 1) << 20)
            | (((u >> 12) & 0xFF) << 12) | (rd << 7) | 0x6F
    }

    static func sext(_ v: UInt32, _ bitsCount: UInt32) -> Int32 {
        let shift = 32 - bitsCount
        return Int32(bitPattern: v << shift) >> Int32(shift)
    }

    /// Expand a 16-bit instruction. Returns 0 if illegal / reserved.
    static func expand(_ c: UInt32) -> UInt32 {
        if (c & 3) == 3 { return 0 }
        if c == 0 { return 0 }
        let op = c & 3
        let f3 = bits(c, 15, 13)
        let rdp = bits(c, 4, 2) + 8      // rd' / rs2'
        let rs1p = bits(c, 9, 7) + 8     // rs1' / rd'
        let rd = bits(c, 11, 7)
        let rs2 = bits(c, 6, 2)
        switch op {
        case 0:
            switch f3 {
            case 0: // C.ADDI4SPN
                let imm = (bits(c, 12, 11) << 4) | (bits(c, 10, 7) << 6) | (bits(c, 6, 6) << 2) | (bits(c, 5, 5) << 3)
                if imm == 0 { return 0 }
                return iType(Int32(imm), 2, 0, rdp, 0x13)
            case 1: // C.FLD
                let imm = (bits(c, 12, 10) << 3) | (bits(c, 6, 5) << 6)
                return iType(Int32(imm), rs1p, 3, rdp, 0x07)
            case 2: // C.LW
                let imm = (bits(c, 12, 10) << 3) | (bits(c, 6, 6) << 2) | (bits(c, 5, 5) << 6)
                return iType(Int32(imm), rs1p, 2, rdp, 0x03)
            case 3: // C.LD
                let imm = (bits(c, 12, 10) << 3) | (bits(c, 6, 5) << 6)
                return iType(Int32(imm), rs1p, 3, rdp, 0x03)
            case 5: // C.FSD
                let imm = (bits(c, 12, 10) << 3) | (bits(c, 6, 5) << 6)
                return sType(Int32(imm), rdp, rs1p, 3, 0x27)
            case 6: // C.SW
                let imm = (bits(c, 12, 10) << 3) | (bits(c, 6, 6) << 2) | (bits(c, 5, 5) << 6)
                return sType(Int32(imm), rdp, rs1p, 2, 0x23)
            case 7: // C.SD
                let imm = (bits(c, 12, 10) << 3) | (bits(c, 6, 5) << 6)
                return sType(Int32(imm), rdp, rs1p, 3, 0x23)
            default:
                return 0
            }
        case 1:
            let imm6 = sext((bits(c, 12, 12) << 5) | bits(c, 6, 2), 6)
            switch f3 {
            case 0: // C.ADDI / C.NOP
                return iType(imm6, rd, 0, rd, 0x13)
            case 1: // C.ADDIW
                if rd == 0 { return 0 }
                return iType(imm6, rd, 0, rd, 0x1B)
            case 2: // C.LI
                return iType(imm6, 0, 0, rd, 0x13)
            case 3:
                if rd == 2 { // C.ADDI16SP
                    let raw = (bits(c, 12, 12) << 9) | (bits(c, 6, 6) << 4) | (bits(c, 5, 5) << 6)
                        | (bits(c, 4, 3) << 7) | (bits(c, 2, 2) << 5)
                    if raw == 0 { return 0 }
                    return iType(sext(raw, 10), 2, 0, 2, 0x13)
                } else { // C.LUI
                    let raw = (bits(c, 12, 12) << 17) | (bits(c, 6, 2) << 12)
                    if raw == 0 { return 0 }
                    let imm = sext(raw, 18)
                    return (UInt32(bitPattern: imm) & 0xFFFF_F000) | (rd << 7) | 0x37
                }
            case 4:
                let f2 = bits(c, 11, 10)
                switch f2 {
                case 0: // C.SRLI
                    let sh = (bits(c, 12, 12) << 5) | bits(c, 6, 2)
                    return iType(Int32(sh), rs1p, 5, rs1p, 0x13)
                case 1: // C.SRAI
                    let sh = (bits(c, 12, 12) << 5) | bits(c, 6, 2)
                    return iType(Int32(sh | 0x400), rs1p, 5, rs1p, 0x13)
                case 2: // C.ANDI
                    return iType(imm6, rs1p, 7, rs1p, 0x13)
                default:
                    let f = bits(c, 6, 5)
                    if bits(c, 12, 12) == 0 {
                        switch f {
                        case 0: return rType(0x20, rdp, rs1p, 0, rs1p, 0x33) // C.SUB
                        case 1: return rType(0x00, rdp, rs1p, 4, rs1p, 0x33) // C.XOR
                        case 2: return rType(0x00, rdp, rs1p, 6, rs1p, 0x33) // C.OR
                        default: return rType(0x00, rdp, rs1p, 7, rs1p, 0x33) // C.AND
                        }
                    } else {
                        switch f {
                        case 0: return rType(0x20, rdp, rs1p, 0, rs1p, 0x3B) // C.SUBW
                        case 1: return rType(0x00, rdp, rs1p, 0, rs1p, 0x3B) // C.ADDW
                        default: return 0
                        }
                    }
                }
            case 5: // C.J
                let raw = (bits(c, 12, 12) << 11) | (bits(c, 11, 11) << 4) | (bits(c, 10, 9) << 8)
                    | (bits(c, 8, 8) << 10) | (bits(c, 7, 7) << 6) | (bits(c, 6, 6) << 7)
                    | (bits(c, 5, 3) << 1) | (bits(c, 2, 2) << 5)
                return jType(sext(raw, 12), 0)
            default: // C.BEQZ / C.BNEZ
                let raw = (bits(c, 12, 12) << 8) | (bits(c, 11, 10) << 3) | (bits(c, 6, 5) << 6)
                    | (bits(c, 4, 3) << 1) | (bits(c, 2, 2) << 5)
                return bType(sext(raw, 9), 0, rs1p, f3 == 6 ? 0 : 1)
            }
        default: // op == 2
            switch f3 {
            case 0: // C.SLLI
                let sh = (bits(c, 12, 12) << 5) | bits(c, 6, 2)
                return iType(Int32(sh), rd, 1, rd, 0x13)
            case 1: // C.FLDSP
                let imm = (bits(c, 12, 12) << 5) | (bits(c, 6, 5) << 3) | (bits(c, 4, 2) << 6)
                return iType(Int32(imm), 2, 3, rd, 0x07)
            case 2: // C.LWSP
                if rd == 0 { return 0 }
                let imm = (bits(c, 12, 12) << 5) | (bits(c, 6, 4) << 2) | (bits(c, 3, 2) << 6)
                return iType(Int32(imm), 2, 2, rd, 0x03)
            case 3: // C.LDSP
                if rd == 0 { return 0 }
                let imm = (bits(c, 12, 12) << 5) | (bits(c, 6, 5) << 3) | (bits(c, 4, 2) << 6)
                return iType(Int32(imm), 2, 3, rd, 0x03)
            case 4:
                if bits(c, 12, 12) == 0 {
                    if rs2 == 0 { // C.JR
                        if rd == 0 { return 0 }
                        return iType(0, rd, 0, 0, 0x67)
                    }
                    return rType(0, rs2, 0, 0, rd, 0x33) // C.MV
                } else {
                    if rs2 == 0 {
                        if rd == 0 { return 0x00100073 } // C.EBREAK
                        return iType(0, rd, 0, 1, 0x67) // C.JALR
                    }
                    return rType(0, rs2, rd, 0, rd, 0x33) // C.ADD
                }
            case 5: // C.FSDSP
                let imm = (bits(c, 12, 10) << 3) | (bits(c, 9, 7) << 6)
                return sType(Int32(imm), rs2, 2, 3, 0x27)
            case 6: // C.SWSP
                let imm = (bits(c, 12, 9) << 2) | (bits(c, 8, 7) << 6)
                return sType(Int32(imm), rs2, 2, 2, 0x23)
            default: // C.SDSP
                let imm = (bits(c, 12, 10) << 3) | (bits(c, 9, 7) << 6)
                return sType(Int32(imm), rs2, 2, 3, 0x23)
            }
        }
    }
}
