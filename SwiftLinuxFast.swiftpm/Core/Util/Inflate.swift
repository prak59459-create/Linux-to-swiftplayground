// Inflate.swift
// Pure Swift DEFLATE (RFC 1951) decoder with table driven Huffman decoding,
// plus gzip (RFC 1952) container support.

import Foundation

public enum Inflate {
    static let lengthBase: [Int] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
                                    35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    static let lengthExtra: [Int] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
                                     3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    static let distBase: [Int] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
                                  257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
                                  8193, 12289, 16385, 24577]
    static let distExtra: [Int] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
                                   7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
    static let clOrder: [Int] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    /// Huffman lookup table: entry = (symbol << 4) | length, indexed by the next `bits` input bits.
    struct Table {
        var entries: [UInt32]
        var bits: Int
    }

    static func buildTable(_ lengths: [Int], _ count: Int) -> Table? {
        var maxLen = 0
        for i in 0..<count where lengths[i] > maxLen { maxLen = lengths[i] }
        if maxLen == 0 { return Table(entries: [0], bits: 0) }
        var blCount = [Int](repeating: 0, count: 16)
        for i in 0..<count { blCount[lengths[i]] += 1 }
        blCount[0] = 0
        var nextCode = [Int](repeating: 0, count: 16)
        var code = 0
        for b in 1...15 {
            code = (code + blCount[b - 1]) << 1
            nextCode[b] = code
        }
        let size = 1 << maxLen
        var entries = [UInt32](repeating: 0, count: size)
        for sym in 0..<count {
            let len = lengths[sym]
            if len == 0 { continue }
            let c = nextCode[len]
            nextCode[len] += 1
            // reverse bits
            var r = 0
            var v = c
            for _ in 0..<len { r = (r << 1) | (v & 1); v >>= 1 }
            let entry = UInt32(sym << 4 | len)
            var idx = r
            while idx < size {
                entries[idx] = entry
                idx += 1 << len
            }
        }
        return Table(entries: entries, bits: maxLen)
    }

    static let fixedLit: Table = {
        var l = [Int](repeating: 0, count: 288)
        for i in 0..<144 { l[i] = 8 }
        for i in 144..<256 { l[i] = 9 }
        for i in 256..<280 { l[i] = 7 }
        for i in 280..<288 { l[i] = 8 }
        return buildTable(l, 288)!
    }()

    static let fixedDist: Table = {
        let l = [Int](repeating: 5, count: 30)
        return buildTable(l, 30)!
    }()

    /// Decompress raw DEFLATE data. `dst` must be large enough; returns bytes written or nil.
    /// `consumed` receives the number of input bytes used.
    public static func inflate(_ src: UnsafeRawBufferPointer, _ dst: UnsafeMutableRawBufferPointer, consumed: inout Int) -> Int? {
        guard let inBase = src.baseAddress?.assumingMemoryBound(to: UInt8.self),
              let outBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            consumed = 0
            return src.count == 0 ? 0 : nil
        }
        let inLen = src.count
        let outLen = dst.count
        var ip = 0
        var op = 0
        var bitBuf: UInt64 = 0
        var bitCnt = 0

        @inline(__always) func refill() {
            while bitCnt <= 56 && ip < inLen {
                bitBuf |= UInt64(inBase[ip]) << UInt64(bitCnt)
                ip += 1
                bitCnt += 8
            }
        }
        @inline(__always) func need(_ n: Int) -> Bool {
            if bitCnt < n { refill() }
            return bitCnt >= n
        }
        @inline(__always) func take(_ n: Int) -> Int {
            let v = Int(bitBuf & ((1 << UInt64(n)) - 1))
            bitBuf >>= UInt64(n)
            bitCnt -= n
            return v
        }
        func decode(_ t: Table) -> Int? {
            if bitCnt < t.bits { refill() }
            if t.bits == 0 { return nil }
            let idx = Int(bitBuf & ((1 << UInt64(t.bits)) - 1))
            let e = t.entries[idx]
            let len = Int(e & 15)
            if len == 0 || len > bitCnt { return nil }
            bitBuf >>= UInt64(len)
            bitCnt -= len
            return Int(e >> 4)
        }

        var final = false
        while !final {
            guard need(3) else { return nil }
            final = take(1) == 1
            let type = take(2)
            if type == 0 {
                // stored block: align to byte
                let drop = bitCnt % 8
                _ = take(drop)
                guard need(32) else { return nil }
                let len = take(16)
                let nlen = take(16)
                if len != (~nlen & 0xFFFF) { return nil }
                // drain whole bytes left in the bit buffer first
                var remaining = len
                while remaining > 0 && bitCnt >= 8 {
                    if op >= outLen { return nil }
                    outBase[op] = UInt8(take(8)); op += 1; remaining -= 1
                }
                if remaining > 0 {
                    if ip + remaining > inLen || op + remaining > outLen { return nil }
                    memcpy(outBase + op, inBase + ip, remaining)
                    ip += remaining; op += remaining
                }
                continue
            }
            var lit: Table
            var dist: Table
            if type == 1 {
                lit = fixedLit
                dist = fixedDist
            } else if type == 2 {
                guard need(14) else { return nil }
                let hlit = take(5) + 257
                let hdist = take(5) + 1
                let hclen = take(4) + 4
                var clLens = [Int](repeating: 0, count: 19)
                for i in 0..<hclen {
                    guard need(3) else { return nil }
                    clLens[clOrder[i]] = take(3)
                }
                guard let clTable = buildTable(clLens, 19) else { return nil }
                var lens = [Int](repeating: 0, count: hlit + hdist)
                var i = 0
                while i < hlit + hdist {
                    guard let sym = decode(clTable) else { return nil }
                    if sym < 16 {
                        lens[i] = sym; i += 1
                    } else if sym == 16 {
                        guard i > 0, need(2) else { return nil }
                        let prev = lens[i - 1]
                        let rep = 3 + take(2)
                        if i + rep > lens.count { return nil }
                        for _ in 0..<rep { lens[i] = prev; i += 1 }
                    } else if sym == 17 {
                        guard need(3) else { return nil }
                        let rep = 3 + take(3)
                        if i + rep > lens.count { return nil }
                        i += rep
                    } else {
                        guard need(7) else { return nil }
                        let rep = 11 + take(7)
                        if i + rep > lens.count { return nil }
                        i += rep
                    }
                }
                guard let lt = buildTable(Array(lens[0..<hlit]), hlit),
                      let dt = buildTable(Array(lens[hlit...]), hdist) else { return nil }
                lit = lt
                dist = dt
            } else {
                return nil
            }
            // Decode symbols
            let litEntries = lit.entries
            let litBits = lit.bits
            while true {
                if bitCnt < 48 { refill() }
                let e = litEntries[Int(bitBuf & ((1 << UInt64(litBits)) - 1))]
                let l = Int(e & 15)
                if l == 0 || l > bitCnt { return nil }
                bitBuf >>= UInt64(l)
                bitCnt -= l
                let sym = Int(e >> 4)
                if sym < 256 {
                    if op >= outLen { return nil }
                    outBase[op] = UInt8(sym)
                    op += 1
                    continue
                }
                if sym == 256 { break }
                let li = sym - 257
                if li >= 29 { return nil }
                var length = lengthBase[li]
                let le = lengthExtra[li]
                if le > 0 {
                    guard need(le) else { return nil }
                    length += take(le)
                }
                guard let ds = decode(dist), ds < 30 else { return nil }
                var distance = distBase[ds]
                let de = distExtra[ds]
                if de > 0 {
                    guard need(de) else { return nil }
                    distance += take(de)
                }
                if distance > op || op + length > outLen { return nil }
                var from = op - distance
                if distance >= length {
                    memcpy(outBase + op, outBase + from, length)
                    op += length
                } else if distance == 1 {
                    memset(outBase + op, Int32(outBase[from]), length)
                    op += length
                } else {
                    var n = length
                    while n > 0 {
                        outBase[op] = outBase[from]
                        op += 1; from += 1; n -= 1
                    }
                }
            }
        }
        // Return unused whole bytes of the bit buffer.
        consumed = ip - bitCnt / 8
        return op
    }

    /// Convenience: inflate into a new array with a known (or estimated) output size.
    public static func inflate(_ src: [UInt8], outputSize: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: outputSize)
        var consumed = 0
        let n = src.withUnsafeBytes { s in
            out.withUnsafeMutableBytes { d in inflate(s, d, consumed: &consumed) }
        }
        guard let written = n else { return nil }
        if written < out.count { out.removeLast(out.count - written) }
        return out
    }
}

public enum Gzip {
    /// Decompress a (possibly multi-member) gzip file.
    public static func decompress(_ data: [UInt8]) -> [UInt8]? {
        var result = [UInt8]()
        var pos = 0
        while pos + 18 <= data.count && data[pos] == 0x1F && data[pos + 1] == 0x8B {
            guard data[pos + 2] == 8 else { return nil }
            let flg = data[pos + 3]
            var p = pos + 10
            if flg & 4 != 0 {
                guard p + 2 <= data.count else { return nil }
                let xlen = Int(data[p]) | (Int(data[p + 1]) << 8)
                p += 2 + xlen
            }
            if flg & 8 != 0 { while p < data.count && data[p] != 0 { p += 1 }; p += 1 }
            if flg & 16 != 0 { while p < data.count && data[p] != 0 { p += 1 }; p += 1 }
            if flg & 2 != 0 { p += 2 }
            guard p < data.count else { return nil }
            // ISIZE of this member is unknown until we find the end; use the file trailer as a hint.
            var guess = 0
            if pos == 0 {
                let n = data.count
                guess = Int(data[n - 4]) | (Int(data[n - 3]) << 8) | (Int(data[n - 2]) << 16) | (Int(data[n - 1]) << 24)
            }
            var cap = max(guess, (data.count - p) * 4, 1 << 16)
            var produced: Int? = nil
            var consumed = 0
            var out = [UInt8]()
            while produced == nil {
                out = [UInt8](repeating: 0, count: cap)
                produced = data.withUnsafeBytes { s -> Int? in
                    let sub = UnsafeRawBufferPointer(rebasing: s[p...])
                    return out.withUnsafeMutableBytes { d in Inflate.inflate(sub, d, consumed: &consumed) }
                }
                if produced == nil {
                    if cap > (1 << 31) { return nil }
                    cap *= 2
                }
            }
            result.append(contentsOf: out[0..<produced!])
            pos = p + consumed + 8
        }
        return result.isEmpty && data.count > 0 ? nil : result
    }
}

/// CRC-32 (IEEE 802.3), used by gzip, PNG, UEFI.
public enum CRC32 {
    static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            t[i] = c
        }
        return t
    }()

    public static func checksum(_ data: UnsafeRawBufferPointer, initial: UInt32 = 0) -> UInt32 {
        var c = ~initial
        for b in data { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return ~c
    }

    public static func checksum(_ data: [UInt8]) -> UInt32 {
        return data.withUnsafeBytes { checksum($0) }
    }
}
