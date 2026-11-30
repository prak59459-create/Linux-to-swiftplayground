// Bytes.swift
// Little/big endian helpers. Kept as small separate steps so that the Swift
// type checker never has to solve long operator chains.

import Foundation

enum LE {
    static func u16(_ b: [UInt8], _ o: Int) -> UInt16 {
        let lo: UInt16 = UInt16(b[o])
        let hi: UInt16 = UInt16(b[o + 1])
        return lo | (hi << 8)
    }

    static func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
        let lo: UInt32 = UInt32(u16(b, o))
        let hi: UInt32 = UInt32(u16(b, o + 2))
        return lo | (hi << 16)
    }

    static func u64(_ b: [UInt8], _ o: Int) -> UInt64 {
        let lo: UInt64 = UInt64(u32(b, o))
        let hi: UInt64 = UInt64(u32(b, o + 4))
        return lo | (hi << 32)
    }
}

enum BE {
    static func u16(_ b: [UInt8], _ o: Int) -> UInt16 {
        let hi: UInt16 = UInt16(b[o])
        let lo: UInt16 = UInt16(b[o + 1])
        return (hi << 8) | lo
    }

    static func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
        let hi: UInt32 = UInt32(u16(b, o))
        let lo: UInt32 = UInt32(u16(b, o + 2))
        return (hi << 16) | lo
    }
}
