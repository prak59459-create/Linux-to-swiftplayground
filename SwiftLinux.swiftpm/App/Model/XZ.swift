// XZ.swift
// Unpacks .xz files (the format of the ready-made disk images in the OS
// catalog) into sparse raw disk images.
//
// The blocks listed in the index at the end of the file are independent, so
// several are decoded at once. On Apple platforms the Compression framework
// decodes each block (wrapped in a one-block stream); the LZMA2 decoder below
// is the fallback and what runs on Linux. Runs of zeros are not written, so
// the free space of the image takes no room on the iPad.

import Foundation
#if canImport(Compression)
import Compression
#endif
#if canImport(VMCore)
import VMCore
#endif

enum XZ {
    struct Failure: Error, LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { return message }
    }

    static let corrupt = Failure("xz ファイルが壊れています（もう一度ダウンロードしてください）")

    /// One compressed block, as listed in the index.
    struct Block {
        /// Offset of the block header in the file.
        var fileOffset: UInt64
        var unpaddedSize: UInt64
        var uncompressedSize: UInt64
        /// Where its data goes in the unpacked file.
        var outputOffset: UInt64
        /// Integrity check type of its stream.
        var check: UInt8

        /// Size in the file (header, data, padding and check).
        var storedSize: UInt64 { return (unpaddedSize + 3) & ~3 }
    }

    static func checkSize(_ type: UInt8) -> Int {
        switch type {
        case 0: return 0
        case 1...3: return 4
        case 4...6: return 8
        case 7...9: return 16
        case 10...12: return 32
        default: return 64
        }
    }

    // MARK: - File helpers

    static func le32(_ b: UnsafePointer<UInt8>) -> UInt32 {
        return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }

    static func le64(_ b: UnsafePointer<UInt8>) -> UInt64 {
        return UInt64(le32(b)) | UInt64(le32(b + 4)) << 32
    }

    static func crc32(_ p: UnsafePointer<UInt8>, _ n: Int) -> UInt32 {
        return CRC32.checksum(UnsafeRawBufferPointer(start: p, count: n))
    }

    static func readFully(_ fd: Int32, _ dst: UnsafeMutablePointer<UInt8>, _ count: Int, _ offset: UInt64) throws {
        var done = 0
        while done < count {
            let r = pread(fd, dst + done, count - done, off_t(offset) + off_t(done))
            if r < 0 {
                if errno == EINTR { continue }
                throw Failure("xz ファイルを読めません (errno \(errno))")
            }
            if r == 0 { throw corrupt }
            done += r
        }
    }

    static func read(_ fd: Int32, _ offset: UInt64, _ count: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        try out.withUnsafeMutableBufferPointer { try readFully(fd, $0.baseAddress!, count, offset) }
        return out
    }

    /// xz variable-length integer.
    static func varint(_ b: UnsafePointer<UInt8>, _ i: inout Int, _ end: Int) throws -> UInt64 {
        var v: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard i < end, shift <= 56 else { throw corrupt }
            let c = b[i]
            i += 1
            v |= UInt64(c & 0x7F) << shift
            if c & 0x80 == 0 { return v }
            shift += 7
        }
    }

    // MARK: - Index

    static let headerMagic: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]

    /// The blocks of all streams in the file, in order.
    static func blocks(_ fd: Int32, fileSize: UInt64) throws -> [Block] {
        var streams = [[Block]]()
        var end = fileSize
        guard fileSize >= 32, fileSize % 4 == 0 else { throw Failure("xz 形式ではありません") }
        while end > 0 {
            guard end >= 32 else { throw corrupt }
            let footer = try read(fd, end - 12, 12)
            if footer[8] == 0 && footer[9] == 0 && footer[10] == 0 && footer[11] == 0 {
                end -= 4      // stream padding
                continue
            }
            guard footer[10] == 0x59, footer[11] == 0x5A else { throw Failure("xz 形式ではありません") }
            let backward = try footer.withUnsafeBufferPointer { f -> UInt64 in
                guard crc32(f.baseAddress! + 4, 6) == le32(f.baseAddress!) else { throw corrupt }
                return (UInt64(le32(f.baseAddress! + 4)) + 1) * 4
            }
            guard footer[8] == 0, footer[9] & 0xF0 == 0 else { throw Failure("この xz ファイルの形式には対応していません") }
            let check = footer[9]
            guard backward <= 1 << 30, end >= 24 + backward else { throw corrupt }
            let indexStart = end - 12 - backward
            let index = try read(fd, indexStart, Int(backward))
            var list = [Block]()
            var stored: UInt64 = 0
            try index.withUnsafeBufferPointer { ib in
                let b = ib.baseAddress!
                let n = ib.count
                guard b[0] == 0, crc32(b, n - 4) == le32(b + n - 4) else { throw corrupt }
                var i = 1
                let count = try varint(b, &i, n - 4)
                guard count <= UInt64(n) else { throw corrupt }
                for _ in 0..<count {
                    let unpadded = try varint(b, &i, n - 4)
                    let size = try varint(b, &i, n - 4)
                    guard unpadded >= 5, unpadded < 1 << 50, size < 1 << 50 else { throw corrupt }
                    list.append(Block(fileOffset: stored, unpaddedSize: unpadded, uncompressedSize: size,
                                      outputOffset: 0, check: check))
                    stored += (unpadded + 3) & ~3
                }
                while i < n - 4 {
                    guard b[i] == 0 else { throw corrupt }
                    i += 1
                }
            }
            guard indexStart >= stored + 12 else { throw corrupt }
            let start = indexStart - stored - 12
            let header = try read(fd, start, 12)
            guard Array(header[0..<6]) == headerMagic, header[6] == footer[8], header[7] == footer[9] else { throw corrupt }
            try header.withUnsafeBufferPointer { h in
                guard crc32(h.baseAddress! + 6, 2) == le32(h.baseAddress! + 8) else { throw corrupt }
            }
            for k in list.indices { list[k].fileOffset += start + 12 }
            streams.insert(list, at: 0)
            end = start
        }
        var out = [Block]()
        var pos: UInt64 = 0
        for s in streams {
            for var b in s {
                b.outputOffset = pos
                pos += b.uncompressedSize
                out.append(b)
            }
        }
        return out
    }

    /// Uncompressed size of an .xz file (from its index).
    static func uncompressedSize(of path: String) throws -> UInt64 {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw Failure("xz ファイルを開けません") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw Failure("xz ファイルを開けません") }
        return try blocks(fd, fileSize: UInt64(st.st_size)).reduce(0) { $0 + $1.uncompressedSize }
    }

    // MARK: - Unpacking

    /// Expand `src` into a sparse file at `dst` (made at least `minimumSize`
    /// bytes long). `progress` gets values in 0...1 from any thread; when
    /// `isCancelled` returns true the work stops with CancellationError.
    static func unpack(from src: String, to dst: String, minimumSize: UInt64 = 0,
                       threads: Int = ProcessInfo.processInfo.activeProcessorCount,
                       isCancelled: () -> Bool = { false },
                       progress: ((Double) -> Void)? = nil) throws {
        let fd = open(src, O_RDONLY)
        guard fd >= 0 else { throw Failure("xz ファイルを開けません") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw Failure("xz ファイルを開けません") }
        let list = try blocks(fd, fileSize: UInt64(st.st_size))
        let total = list.reduce(0) { $0 + $1.uncompressedSize }

        let out = open(dst, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard out >= 0 else { throw Failure("ディスクイメージを作れません") }
        defer { close(out) }
        guard ftruncate(out, off_t(max(total, minimumSize))) == 0 else {
            throw Failure("ディスクイメージを作れません（空き容量を確認してください）")
        }

        let lock = NSLock()
        var next = 0
        var done: UInt64 = 0
        var failure: Error? = nil
        let workers = max(1, min(threads, 4, list.count))
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while true {
                lock.lock()
                if failure == nil && isCancelled() { failure = CancellationError() }
                if failure != nil || next >= list.count {
                    lock.unlock()
                    return
                }
                let b = list[next]
                next += 1
                lock.unlock()
                do {
                    try unpackBlock(b, from: fd, to: out)
                } catch {
                    lock.lock()
                    if failure == nil { failure = error }
                    lock.unlock()
                    return
                }
                lock.lock()
                done += b.uncompressedSize
                let d = done
                lock.unlock()
                progress?(total > 0 ? Double(d) / Double(total) : 1)
            }
        }
        if let f = failure { throw f }
        progress?(1)
    }

    /// Room around a block read into memory for a stream header before it and
    /// an index and footer after it (see `systemDecode`).
    static let streamHeaderSize = 12
    static let streamTrailerSpace = 64

    static func unpackBlock(_ b: Block, from fd: Int32, to out: Int32) throws {
        let stored = Int(b.storedSize)
        let space = streamHeaderSize + stored + checkSize(b.check) + streamTrailerSpace
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: space)
        defer { buf.deallocate() }
        try readFully(fd, buf + streamHeaderSize, stored, b.fileOffset)
        let writer = SparseWriter(fd: out, offset: b.outputOffset)
        #if canImport(Compression)
        if try systemDecode(b, buf, writer) { return }
        #endif
        try decodeBlock(buf + streamHeaderSize, stored, b, writer)
    }

    #if canImport(Compression)
    /// Decode one block with the Compression framework (COMPRESSION_LZMA reads
    /// xz streams): wrap it in a stream of its own. `buf` has the block at
    /// offset `streamHeaderSize` and room after it. Returns false if the
    /// framework could not decode it.
    static func systemDecode(_ b: Block, _ buf: UnsafeMutablePointer<UInt8>, _ writer: SparseWriter) throws -> Bool {
        guard b.uncompressedSize <= 512 << 20 else { return false }
        let stored = Int(b.storedSize)
        let stream = makeStream(buf, b)
        let size = Int(b.uncompressedSize)
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: size + 1)
        defer { dst.deallocate() }
        let n = compression_decode_buffer(dst, size + 1, buf, streamHeaderSize + stored + stream, nil, COMPRESSION_LZMA)
        guard n == size else { return false }
        try writer.write(dst, size)
        return true
    }
    #endif

    /// Turn the block at `buf + streamHeaderSize` into a complete one-block
    /// stream: write the stream header before it and the index and footer
    /// after it. Returns the number of bytes added after the block.
    @discardableResult
    static func makeStream(_ buf: UnsafeMutablePointer<UInt8>, _ b: Block) -> Int {
        // Stream header: magic, flags, CRC32 of the flags.
        for (i, m) in headerMagic.enumerated() { buf[i] = m }
        buf[6] = 0
        buf[7] = b.check
        putLE32(buf + 8, crc32(buf + 6, 2))
        // Index: indicator, one record, padding, CRC32.
        let index = buf + streamHeaderSize + Int(b.storedSize)
        var i = 0
        func put(_ v: UInt64) {
            var v = v
            while v >= 0x80 {
                index[i] = UInt8(v & 0x7F) | 0x80
                i += 1
                v >>= 7
            }
            index[i] = UInt8(v)
            i += 1
        }
        index[0] = 0
        i = 1
        put(1)
        put(b.unpaddedSize)
        put(b.uncompressedSize)
        while i % 4 != 0 {
            index[i] = 0
            i += 1
        }
        putLE32(index + i, crc32(index, i))
        i += 4
        // Footer: CRC32, backward size, flags, magic.
        let footer = index + i
        putLE32(footer + 4, UInt32(i / 4 - 1))
        footer[8] = 0
        footer[9] = b.check
        putLE32(footer, crc32(footer + 4, 6))
        footer[10] = 0x59
        footer[11] = 0x5A
        return i + 12
    }

    static func putLE32(_ p: UnsafeMutablePointer<UInt8>, _ v: UInt32) {
        p[0] = UInt8(v & 0xFF)
        p[1] = UInt8((v >> 8) & 0xFF)
        p[2] = UInt8((v >> 16) & 0xFF)
        p[3] = UInt8(v >> 24)
    }

    /// Decode one block (header, LZMA2 data, padding, check) with the Swift decoder.
    static func decodeBlock(_ p: UnsafePointer<UInt8>, _ count: Int, _ b: Block, _ writer: SparseWriter) throws {
        let csize = checkSize(b.check)
        guard count >= 8 + csize, Int(b.unpaddedSize) <= count else { throw corrupt }
        // Block header
        let hsize = (Int(p[0]) + 1) * 4
        guard p[0] != 0, hsize + csize <= Int(b.unpaddedSize), crc32(p, hsize - 4) == le32(p + hsize - 4) else { throw corrupt }
        let flags = p[1]
        guard flags & 0x3C == 0 else { throw Failure("この xz ファイルの形式には対応していません") }
        var i = 2
        if flags & 0x40 != 0 { _ = try varint(p, &i, hsize - 4) }
        if flags & 0x80 != 0 {
            guard try varint(p, &i, hsize - 4) == b.uncompressedSize else { throw corrupt }
        }
        var dictSize = 0
        for f in 0...Int(flags & 3) {
            let id = try varint(p, &i, hsize - 4)
            let psize = Int(try varint(p, &i, hsize - 4))
            guard i + psize <= hsize - 4 else { throw corrupt }
            // Only LZMA2 alone (what xz uses for disk images).
            guard id == 0x21, psize == 1, f == Int(flags & 3) else {
                throw Failure("この xz ファイルのフィルタ (\(id)) には対応していません")
            }
            let d = Int(p[i])
            guard d <= 40 else { throw corrupt }
            dictSize = d == 40 ? Int(UInt32.max) : (2 | (d & 1)) << (d / 2 + 11)
            i += psize
        }
        let dataEnd = Int(b.unpaddedSize) - csize
        let size = Int(b.uncompressedSize)
        // Decode into a buffer holding the whole block when it is not huge
        // (xz -T makes blocks of a few times the dictionary size), otherwise
        // into a circular dictionary.
        let cap = max(1, size <= 256 << 20 ? size : max(min(dictSize, size), 1 << 20))
        var sum32: UInt32 = 0
        var sum64 = ~UInt64(0)
        var written = 0
        var writeError: Error? = nil
        let check = b.check
        let decoder = LZMA2Decoder(capacity: cap, dictSize: dictSize) { ptr, n in
            if written + n > size { return false }
            switch check {
            case 1: sum32 = CRC32.checksum(UnsafeRawBufferPointer(start: ptr, count: n), initial: sum32)
            case 4: sum64 = CRC64.update(sum64, ptr, n)
            default: break
            }
            written += n
            do { try writer.write(ptr, n) } catch { writeError = error; return false }
            return true
        }
        let used = try decoder.decode(p + hsize, dataEnd - hsize)
        if let e = writeError { throw e }
        guard used == dataEnd - hsize, written == size else { throw corrupt }
        // Block padding, then the check.
        let checkAt = (dataEnd + 3) & ~3
        for j in dataEnd..<checkAt where p[j] != 0 { throw corrupt }
        switch check {
        case 1: guard le32(p + checkAt) == sum32 else { throw corrupt }
        case 4: guard le64(p + checkAt) == ~sum64 else { throw corrupt }
        default: break   // SHA-256 and others: not verified
        }
    }
}

/// Writes data at increasing offsets of a file, skipping blocks of zeros.
final class SparseWriter {
    let fd: Int32
    var offset: UInt64
    static let zeroChunk = 64 << 10
    static let zeros: UnsafeMutableRawPointer = {
        let p = UnsafeMutableRawPointer.allocate(byteCount: zeroChunk, alignment: 16)
        memset(p, 0, zeroChunk)
        return p
    }()

    init(fd: Int32, offset: UInt64) {
        self.fd = fd
        self.offset = offset
    }

    func write(_ p: UnsafePointer<UInt8>, _ count: Int) throws {
        var i = 0
        while i < count {
            let n = min(SparseWriter.zeroChunk - Int(offset % UInt64(SparseWriter.zeroChunk)), count - i)
            if memcmp(p + i, SparseWriter.zeros, n) != 0 {
                var done = 0
                while done < n {
                    let r = pwrite(fd, p + i + done, n - done, off_t(offset) + off_t(done))
                    if r < 0 {
                        if errno == EINTR { continue }
                        throw XZ.Failure(errno == ENOSPC ? "iPad の空き容量が足りません" : "ディスクイメージに書き込めません (errno \(errno))")
                    }
                    done += r
                }
            }
            i += n
            offset += UInt64(n)
        }
    }
}

/// CRC-64 (ECMA-182), the usual xz check.
enum CRC64 {
    static let table: [UInt64] = {
        var t = [UInt64](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt64(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xC96C_5795_D787_0F42 ^ (c >> 1) : c >> 1 }
            t[i] = c
        }
        return t
    }()

    /// `crc` is the running value (start with ~0, finish with ~).
    static func update(_ crc: UInt64, _ p: UnsafePointer<UInt8>, _ n: Int) -> UInt64 {
        var c = crc
        table.withUnsafeBufferPointer { t in
            for i in 0..<n { c = t[Int((c ^ UInt64(p[i])) & 0xFF)] ^ (c >> 8) }
        }
        return c
    }
}

/// LZMA2 decoder. Output goes through `sink` in order; it returns false to stop.
final class LZMA2Decoder {
    let dict: UnsafeMutablePointer<UInt8>
    let cap: Int
    let dictSize: Int
    let sink: (UnsafePointer<UInt8>, Int) -> Bool
    var pos = 0           // next write position in `dict`
    var flushed = 0       // dict[flushed..<pos] has not been given to the sink
    var full = 0          // bytes available for matches
    var total = 0         // bytes since the last dictionary reset (for pb/lp)
    var stopped = false

    var lc = 0, lp = 0, pb = 0
    var state = 0
    var rep0 = 0, rep1 = 0, rep2 = 0, rep3 = 0
    let probs: UnsafeMutablePointer<UInt16>

    // Offsets into `probs`.
    static let isMatch = 0
    static let isRep = 192
    static let isRepG0 = 204
    static let isRepG1 = 216
    static let isRepG2 = 228
    static let isRep0Long = 240
    static let posSlot = 432
    static let specPos = 688
    static let align = 803
    static let matchLen = 819
    static let repLen = 1333
    static let literal = 1847
    static let count = literal + 0x300 << 4

    init(capacity: Int, dictSize: Int, sink: @escaping (UnsafePointer<UInt8>, Int) -> Bool) {
        cap = capacity
        self.dictSize = dictSize
        self.sink = sink
        dict = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        probs = UnsafeMutablePointer<UInt16>.allocate(capacity: LZMA2Decoder.count)
    }

    deinit {
        dict.deallocate()
        probs.deallocate()
    }

    func flush() {
        if pos > flushed && !stopped {
            if !sink(dict + flushed, pos - flushed) { stopped = true }
        }
        flushed = pos
        if pos == cap {
            pos = 0
            flushed = 0
        }
    }

    func resetDict() {
        flush()
        full = 0
        total = 0
    }

    func resetState() {
        state = 0
        rep0 = 0; rep1 = 0; rep2 = 0; rep3 = 0
        probs.initialize(repeating: 1024, count: LZMA2Decoder.literal + 0x300 << (lc + lp))
    }

    func setProps(_ b: Int) throws {
        guard b < 9 * 5 * 5 else { throw XZ.corrupt }
        lc = b % 9
        lp = (b / 9) % 5
        pb = b / 45
        guard lc + lp <= 4, pb <= 4 else { throw XZ.corrupt }
    }

    /// Decode LZMA2 data; returns the number of bytes used (up to the end marker).
    func decode(_ input: UnsafePointer<UInt8>, _ count: Int) throws -> Int {
        var p = 0
        var needDictReset = true
        var needProps = true
        while true {
            guard p < count else { throw XZ.corrupt }
            let control = Int(input[p])
            p += 1
            if control == 0 { break }
            if control >= 0xE0 || control == 1 {
                needProps = true
                needDictReset = false
                resetDict()
            } else if needDictReset {
                throw XZ.corrupt
            }
            if control >= 0x80 {
                guard count - p >= 4 else { throw XZ.corrupt }
                let unpacked = ((control & 0x1F) << 16) + (Int(input[p]) << 8) + Int(input[p + 1]) + 1
                let packed = (Int(input[p + 2]) << 8) + Int(input[p + 3]) + 1
                p += 4
                if control >= 0xC0 {
                    guard p < count else { throw XZ.corrupt }
                    try setProps(Int(input[p]))
                    p += 1
                    needProps = false
                    resetState()
                } else if needProps {
                    throw XZ.corrupt
                } else if control >= 0xA0 {
                    resetState()
                }
                guard count - p >= packed, packed >= 5, input[p] == 0 else { throw XZ.corrupt }
                var rc = RangeDecoder(input + p, input + p + packed)
                try lzma(&rc, unpacked)
                guard rc.p == input + p + packed, rc.code == 0 else { throw XZ.corrupt }
                p += packed
            } else {
                guard control <= 2, count - p >= 2 else { throw XZ.corrupt }
                let size = (Int(input[p]) << 8) + Int(input[p + 1]) + 1
                p += 2
                guard count - p >= size else { throw XZ.corrupt }
                var k = 0
                while k < size {
                    let n = min(size - k, cap - pos)
                    memcpy(dict + pos, input + p + k, n)
                    pos += n
                    k += n
                    if pos == cap { flush() }
                }
                total += size
                full = min(full + size, cap)
                p += size
            }
            if stopped { throw XZ.corrupt }
        }
        flush()
        if stopped { throw XZ.corrupt }
        return p
    }

    @inline(__always) func byteAt(_ dist: Int) -> UInt8 {
        var i = pos - dist - 1
        if i < 0 { i += cap }
        return dict[i]
    }

    @inline(__always) func put(_ b: UInt8) {
        dict[pos] = b
        pos += 1
        total += 1
        if full < cap { full += 1 }
        if pos == cap { flush() }
    }

    @inline(__always) func copyMatch(_ dist: Int, _ len: Int) {
        var src = pos - dist - 1
        if src < 0 { src += cap }
        if pos + len <= cap && src + len <= cap {
            if dist == 0 {
                memset(dict + pos, Int32(dict[src]), len)
            } else if src < pos && dist + 1 < len {
                for k in 0..<len { dict[pos + k] = dict[src + k] }
            } else {
                memmove(dict + pos, dict + src, len)
            }
            pos += len
            if pos == cap { flush() }
        } else {
            for _ in 0..<len {
                dict[pos] = dict[src]
                src += 1
                if src == cap { src = 0 }
                pos += 1
                if pos == cap { flush() }
            }
        }
        total += len
        full = min(full + len, cap)
    }

    @inline(__always) func length(_ rc: inout RangeDecoder, _ base: UnsafeMutablePointer<UInt16>, _ posState: Int) -> Int {
        if rc.bit(base) == 0 { return rc.tree(base + 2 + posState << 3, 3) }
        if rc.bit(base + 1) == 0 { return 8 + rc.tree(base + 130 + posState << 3, 3) }
        return 16 + rc.tree(base + 258, 8)
    }

    /// One LZMA chunk producing `size` bytes.
    func lzma(_ rc: inout RangeDecoder, _ size: Int) throws {
        typealias D = LZMA2Decoder
        var remaining = size
        let pbMask = (1 << pb) - 1
        let lpMask = (1 << lp) - 1
        let pr = probs
        while remaining > 0 {
            let posState = total & pbMask
            if rc.bit(pr + D.isMatch + state << 4 + posState) == 0 {
                let prev = full > 0 ? Int(byteAt(0)) : 0
                let lit = pr + D.literal + 0x300 * (((total & lpMask) << lc) + (prev >> (8 - lc)))
                var sym = 1
                if state >= 7 {
                    guard rep0 < full else { throw XZ.corrupt }
                    var match = Int(byteAt(rep0))
                    repeat {
                        let mbit = (match >> 7) & 1
                        match <<= 1
                        let bit = rc.bit(lit + (1 + mbit) << 8 + sym)
                        sym = sym << 1 | bit
                        if mbit != bit { break }
                    } while sym < 0x100
                }
                while sym < 0x100 { sym = sym << 1 | rc.bit(lit + sym) }
                put(UInt8(truncatingIfNeeded: sym))
                state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6)
                remaining -= 1
                continue
            }
            var len: Int
            if rc.bit(pr + D.isRep + state) != 0 {
                if rc.bit(pr + D.isRepG0 + state) == 0 {
                    if rc.bit(pr + D.isRep0Long + state << 4 + posState) == 0 {
                        guard rep0 < full else { throw XZ.corrupt }
                        state = state < 7 ? 9 : 11
                        put(byteAt(rep0))
                        remaining -= 1
                        continue
                    }
                } else {
                    let dist: Int
                    if rc.bit(pr + D.isRepG1 + state) == 0 {
                        dist = rep1
                    } else {
                        if rc.bit(pr + D.isRepG2 + state) == 0 {
                            dist = rep2
                        } else {
                            dist = rep3
                            rep3 = rep2
                        }
                        rep2 = rep1
                    }
                    rep1 = rep0
                    rep0 = dist
                }
                len = length(&rc, pr + D.repLen, posState)
                state = state < 7 ? 8 : 11
            } else {
                rep3 = rep2
                rep2 = rep1
                rep1 = rep0
                len = length(&rc, pr + D.matchLen, posState)
                state = state < 7 ? 7 : 10
                let slot = rc.tree(pr + D.posSlot + min(len, 3) << 6, 6)
                var dist = slot
                if slot >= 4 {
                    let direct = (slot >> 1) - 1
                    dist = (2 | (slot & 1)) << direct
                    if slot < 14 {
                        dist += rc.reverseTree(pr + D.specPos + dist - slot, direct)
                    } else {
                        dist += rc.direct(direct - 4) << 4
                        dist += rc.reverseTree(pr + D.align, 4)
                    }
                }
                rep0 = dist
            }
            guard rep0 < full, rep0 < dictSize else { throw XZ.corrupt }
            len += 2
            guard len <= remaining else { throw XZ.corrupt }
            copyMatch(rep0, len)
            remaining -= len
        }
        if rc.bad { throw XZ.corrupt }
    }
}

/// LZMA range decoder over one chunk of input.
struct RangeDecoder {
    var range: UInt32 = 0xFFFF_FFFF
    var code: UInt32
    var p: UnsafePointer<UInt8>
    let end: UnsafePointer<UInt8>
    var bad = false

    /// `start` has at least 5 bytes; the first is zero.
    init(_ start: UnsafePointer<UInt8>, _ end: UnsafePointer<UInt8>) {
        code = UInt32(start[1]) << 24 | UInt32(start[2]) << 16 | UInt32(start[3]) << 8 | UInt32(start[4])
        p = start + 5
        self.end = end
    }

    @inline(__always) mutating func normalize() {
        if range < 0x0100_0000 {
            range <<= 8
            if p < end {
                code = code << 8 | UInt32(p.pointee)
                p += 1
            } else {
                code <<= 8
                bad = true
            }
        }
    }

    @inline(__always) mutating func bit(_ prob: UnsafeMutablePointer<UInt16>) -> Int {
        let v = UInt32(prob.pointee)
        let bound = (range >> 11) &* v
        if code < bound {
            range = bound
            prob.pointee = UInt16(truncatingIfNeeded: v &+ ((2048 &- v) >> 5))
            normalize()
            return 0
        }
        range &-= bound
        code &-= bound
        prob.pointee = UInt16(truncatingIfNeeded: v &- (v >> 5))
        normalize()
        return 1
    }

    @inline(__always) mutating func tree(_ probs: UnsafeMutablePointer<UInt16>, _ bits: Int) -> Int {
        var m = 1
        for _ in 0..<bits { m = m << 1 | bit(probs + m) }
        return m - (1 << bits)
    }

    @inline(__always) mutating func reverseTree(_ probs: UnsafeMutablePointer<UInt16>, _ bits: Int) -> Int {
        var m = 1
        var sym = 0
        for i in 0..<bits {
            let b = bit(probs + m)
            m = m << 1 | b
            sym |= b << i
        }
        return sym
    }

    @inline(__always) mutating func direct(_ bits: Int) -> Int {
        var res = 0
        for _ in 0..<bits {
            range >>= 1
            code &-= range
            let t = 0 &- (code >> 31)
            code &+= range & t
            normalize()
            res = res << 1 + Int(t &+ 1)
        }
        return res
    }
}
