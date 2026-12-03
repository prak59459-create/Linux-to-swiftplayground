// Compressed.swift
// RVC: every 16-bit instruction is expanded once into its 32-bit equivalent
// and stored in a 64 Ki-entry table, so the interpreter only needs to know
// the 32-bit encodings. A table value of 0 means "illegal".
//
// The code below deliberately uses one operation per statement: long chains
// of shifts and ORs on integer literals are slow to type-check on some
// versions of the Swift compiler (including Swift Playgrounds).

import Foundation

enum RVC {
    /// Shared expansion table (65536 entries).
    static let table: UnsafeMutablePointer<UInt32> = {
        let t = UnsafeMutablePointer<UInt32>.allocate(capacity: 65536)
        var i = 0
        while i < 65536 {
            t[i] = expand(UInt32(i))
            i += 1
        }
        return t
    }()

    /// Bits hi...lo of v.
    static func bits(_ v: UInt32, _ hi: UInt32, _ lo: UInt32) -> UInt32 {
        let width: UInt32 = hi - lo + 1
        let one: UInt32 = 1
        let mask: UInt32 = (one << width) - one
        let shifted: UInt32 = v >> lo
        return shifted & mask
    }

    /// A bit field of the compressed instruction and where it goes in the immediate.
    struct Field {
        let hi: UInt32
        let lo: UInt32
        let dest: UInt32
    }

    /// Assemble an immediate from bit fields of `c`.
    static func gather(_ c: UInt32, _ fields: [Field]) -> UInt32 {
        var v: UInt32 = 0
        for f in fields {
            let part: UInt32 = bits(c, f.hi, f.lo)
            v |= part << f.dest
        }
        return v
    }

    static func rType(_ f7: UInt32, _ rs2: UInt32, _ rs1: UInt32, _ f3: UInt32, _ rd: UInt32, _ op: UInt32) -> UInt32 {
        var v: UInt32 = op
        v |= rd << 7
        v |= f3 << 12
        v |= rs1 << 15
        v |= rs2 << 20
        v |= f7 << 25
        return v
    }

    static func iType(_ imm: Int32, _ rs1: UInt32, _ f3: UInt32, _ rd: UInt32, _ op: UInt32) -> UInt32 {
        let immBits: UInt32 = UInt32(bitPattern: imm) & 0xFFF
        var v: UInt32 = op
        v |= rd << 7
        v |= f3 << 12
        v |= rs1 << 15
        v |= immBits << 20
        return v
    }

    static func sType(_ imm: Int32, _ rs2: UInt32, _ rs1: UInt32, _ f3: UInt32, _ op: UInt32) -> UInt32 {
        let u: UInt32 = UInt32(bitPattern: imm)
        let lo: UInt32 = u & 0x1F
        let hi: UInt32 = (u >> 5) & 0x7F
        var v: UInt32 = op
        v |= lo << 7
        v |= f3 << 12
        v |= rs1 << 15
        v |= rs2 << 20
        v |= hi << 25
        return v
    }

    static func bType(_ imm: Int32, _ rs2: UInt32, _ rs1: UInt32, _ f3: UInt32) -> UInt32 {
        let u: UInt32 = UInt32(bitPattern: imm)
        let b11: UInt32 = (u >> 11) & 1
        let b4to1: UInt32 = (u >> 1) & 0xF
        let b10to5: UInt32 = (u >> 5) & 0x3F
        let b12: UInt32 = (u >> 12) & 1
        var v: UInt32 = 0x63
        v |= b11 << 7
        v |= b4to1 << 8
        v |= f3 << 12
        v |= rs1 << 15
        v |= rs2 << 20
        v |= b10to5 << 25
        v |= b12 << 31
        return v
    }

    static func jType(_ imm: Int32, _ rd: UInt32) -> UInt32 {
        let u: UInt32 = UInt32(bitPattern: imm)
        let b19to12: UInt32 = (u >> 12) & 0xFF
        let b11: UInt32 = (u >> 11) & 1
        let b10to1: UInt32 = (u >> 1) & 0x3FF
        let b20: UInt32 = (u >> 20) & 1
        var v: UInt32 = 0x6F
        v |= rd << 7
        v |= b19to12 << 12
        v |= b11 << 20
        v |= b10to1 << 21
        v |= b20 << 31
        return v
    }

    /// Sign-extend the low `bitsCount` bits of v.
    static func sext(_ v: UInt32, _ bitsCount: UInt32) -> Int32 {
        let shift: UInt32 = 32 - bitsCount
        let up: UInt32 = v << shift
        let signed: Int32 = Int32(bitPattern: up)
        return signed >> Int32(shift)
    }

    // Immediate layouts of the compressed formats.
    static let addi4spnImm = [Field(hi: 12, lo: 11, dest: 4), Field(hi: 10, lo: 7, dest: 6),
                              Field(hi: 6, lo: 6, dest: 2), Field(hi: 5, lo: 5, dest: 3)]
    static let wordImm = [Field(hi: 12, lo: 10, dest: 3), Field(hi: 6, lo: 6, dest: 2), Field(hi: 5, lo: 5, dest: 6)]
    static let doubleImm = [Field(hi: 12, lo: 10, dest: 3), Field(hi: 6, lo: 5, dest: 6)]
    static let imm6 = [Field(hi: 12, lo: 12, dest: 5), Field(hi: 6, lo: 2, dest: 0)]
    static let addi16spImm = [Field(hi: 12, lo: 12, dest: 9), Field(hi: 6, lo: 6, dest: 4), Field(hi: 5, lo: 5, dest: 6),
                              Field(hi: 4, lo: 3, dest: 7), Field(hi: 2, lo: 2, dest: 5)]
    static let luiImm = [Field(hi: 12, lo: 12, dest: 17), Field(hi: 6, lo: 2, dest: 12)]
    static let jumpImm = [Field(hi: 12, lo: 12, dest: 11), Field(hi: 11, lo: 11, dest: 4), Field(hi: 10, lo: 9, dest: 8),
                          Field(hi: 8, lo: 8, dest: 10), Field(hi: 7, lo: 7, dest: 6), Field(hi: 6, lo: 6, dest: 7),
                          Field(hi: 5, lo: 3, dest: 1), Field(hi: 2, lo: 2, dest: 5)]
    static let branchImm = [Field(hi: 12, lo: 12, dest: 8), Field(hi: 11, lo: 10, dest: 3), Field(hi: 6, lo: 5, dest: 6),
                            Field(hi: 4, lo: 3, dest: 1), Field(hi: 2, lo: 2, dest: 5)]
    static let ldspImm = [Field(hi: 12, lo: 12, dest: 5), Field(hi: 6, lo: 5, dest: 3), Field(hi: 4, lo: 2, dest: 6)]
    static let lwspImm = [Field(hi: 12, lo: 12, dest: 5), Field(hi: 6, lo: 4, dest: 2), Field(hi: 3, lo: 2, dest: 6)]
    static let sdspImm = [Field(hi: 12, lo: 10, dest: 3), Field(hi: 9, lo: 7, dest: 6)]
    static let swspImm = [Field(hi: 12, lo: 9, dest: 2), Field(hi: 8, lo: 7, dest: 6)]

    /// Expand a 16-bit instruction. Returns 0 if illegal / reserved.
    static func expand(_ c: UInt32) -> UInt32 {
        if (c & 3) == 3 { return 0 }
        if c == 0 { return 0 }
        let op: UInt32 = c & 3
        let f3: UInt32 = bits(c, 15, 13)
        let rdp: UInt32 = bits(c, 4, 2) + 8      // rd' / rs2'
        let rs1p: UInt32 = bits(c, 9, 7) + 8     // rs1' / rd'
        let rd: UInt32 = bits(c, 11, 7)
        let rs2: UInt32 = bits(c, 6, 2)
        switch op {
        case 0:
            switch f3 {
            case 0: // C.ADDI4SPN
                let imm = gather(c, addi4spnImm)
                if imm == 0 { return 0 }
                return iType(Int32(imm), 2, 0, rdp, 0x13)
            case 1: // C.FLD
                return iType(Int32(gather(c, doubleImm)), rs1p, 3, rdp, 0x07)
            case 2: // C.LW
                return iType(Int32(gather(c, wordImm)), rs1p, 2, rdp, 0x03)
            case 3: // C.LD
                return iType(Int32(gather(c, doubleImm)), rs1p, 3, rdp, 0x03)
            case 4: // Zcb loads and stores
                let b6: UInt32 = bits(c, 6, 6)
                let b5: UInt32 = bits(c, 5, 5)
                let byteOff: UInt32 = (b5 << 1) | b6
                let halfOff: UInt32 = b5 << 1
                switch bits(c, 12, 10) {
                case 0: // C.LBU
                    return iType(Int32(byteOff), rs1p, 4, rdp, 0x03)
                case 1: // C.LHU / C.LH
                    return iType(Int32(halfOff), rs1p, b6 == 0 ? 5 : 1, rdp, 0x03)
                case 2: // C.SB
                    return sType(Int32(byteOff), rdp, rs1p, 0, 0x23)
                case 3: // C.SH
                    if b6 != 0 { return 0 }
                    return sType(Int32(halfOff), rdp, rs1p, 1, 0x23)
                default:
                    return 0
                }
            case 5: // C.FSD
                return sType(Int32(gather(c, doubleImm)), rdp, rs1p, 3, 0x27)
            case 6: // C.SW
                return sType(Int32(gather(c, wordImm)), rdp, rs1p, 2, 0x23)
            case 7: // C.SD
                return sType(Int32(gather(c, doubleImm)), rdp, rs1p, 3, 0x23)
            default:
                return 0
            }
        case 1:
            let simm6: Int32 = sext(gather(c, imm6), 6)
            switch f3 {
            case 0: // C.ADDI / C.NOP
                return iType(simm6, rd, 0, rd, 0x13)
            case 1: // C.ADDIW
                if rd == 0 { return 0 }
                return iType(simm6, rd, 0, rd, 0x1B)
            case 2: // C.LI
                return iType(simm6, 0, 0, rd, 0x13)
            case 3:
                if rd == 2 { // C.ADDI16SP
                    let raw = gather(c, addi16spImm)
                    if raw == 0 { return 0 }
                    return iType(sext(raw, 10), 2, 0, 2, 0x13)
                } else { // C.LUI
                    let raw = gather(c, luiImm)
                    if raw == 0 {
                        // C.MOP.n (Zcmop): no operation.
                        if (rd & 1) == 1 && rd < 16 { return 0x13 }
                        return 0
                    }
                    let imm: UInt32 = UInt32(bitPattern: sext(raw, 18))
                    var v: UInt32 = imm & 0xFFFF_F000
                    v |= rd << 7
                    v |= 0x37
                    return v
                }
            case 4:
                let f2: UInt32 = bits(c, 11, 10)
                switch f2 {
                case 0: // C.SRLI
                    let sh = gather(c, imm6)
                    return iType(Int32(sh), rs1p, 5, rs1p, 0x13)
                case 1: // C.SRAI
                    let sh = gather(c, imm6)
                    return iType(Int32(sh | 0x400), rs1p, 5, rs1p, 0x13)
                case 2: // C.ANDI
                    return iType(simm6, rs1p, 7, rs1p, 0x13)
                default:
                    let f: UInt32 = bits(c, 6, 5)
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
                        case 2: return rType(0x01, rdp, rs1p, 0, rs1p, 0x33) // C.MUL (Zcb)
                        default:
                            switch bits(c, 4, 2) { // Zcb unary operations
                            case 0: return iType(255, rs1p, 7, rs1p, 0x13)          // C.ZEXT.B
                            case 1: return iType(0x604, rs1p, 1, rs1p, 0x13)        // C.SEXT.B
                            case 2: return rType(0x04, 0, rs1p, 4, rs1p, 0x3B)      // C.ZEXT.H
                            case 3: return iType(0x605, rs1p, 1, rs1p, 0x13)        // C.SEXT.H
                            case 4: return rType(0x04, 0, rs1p, 0, rs1p, 0x3B)      // C.ZEXT.W
                            case 5: return iType(-1, rs1p, 4, rs1p, 0x13)           // C.NOT
                            default: return 0
                            }
                        }
                    }
                }
            case 5: // C.J
                return jType(sext(gather(c, jumpImm), 12), 0)
            default: // C.BEQZ / C.BNEZ
                let branchF3: UInt32 = f3 == 6 ? 0 : 1
                return bType(sext(gather(c, branchImm), 9), 0, rs1p, branchF3)
            }
        default: // op == 2
            switch f3 {
            case 0: // C.SLLI
                let sh = gather(c, imm6)
                return iType(Int32(sh), rd, 1, rd, 0x13)
            case 1: // C.FLDSP
                return iType(Int32(gather(c, ldspImm)), 2, 3, rd, 0x07)
            case 2: // C.LWSP
                if rd == 0 { return 0 }
                return iType(Int32(gather(c, lwspImm)), 2, 2, rd, 0x03)
            case 3: // C.LDSP
                if rd == 0 { return 0 }
                return iType(Int32(gather(c, ldspImm)), 2, 3, rd, 0x03)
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
                return sType(Int32(gather(c, sdspImm)), rs2, 2, 3, 0x27)
            case 6: // C.SWSP
                return sType(Int32(gather(c, swspImm)), rs2, 2, 2, 0x23)
            default: // C.SDSP
                return sType(Int32(gather(c, sdspImm)), rs2, 2, 3, 0x23)
            }
        }
    }
}
