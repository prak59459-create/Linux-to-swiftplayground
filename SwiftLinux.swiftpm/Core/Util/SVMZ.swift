// SVMZ.swift
// Sparse, chunk-compressed disk image format used for the bundled OS image.
// See scripts/svmz.py for the format description.

import Foundation
#if canImport(Compression)
import Compression
#endif

public enum SVMZ {
    public enum Failure: Error { case badFormat, io, corrupt }

    static func le64(_ b: [UInt8], _ o: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(b[o + i]) << (8 * UInt64(i)) }
        return v
    }

    static func le32(_ b: [UInt8], _ o: Int) -> UInt32 {
        return UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }

    /// Decompress raw DEFLATE data into `dst` (exact output size known).
    static func inflate(_ src: [UInt8], _ dst: UnsafeMutableRawPointer, _ size: Int) -> Bool {
        #if canImport(Compression)
        let n = src.withUnsafeBytes { s -> Int in
            compression_decode_buffer(dst.assumingMemoryBound(to: UInt8.self), size,
                                      s.baseAddress!.assumingMemoryBound(to: UInt8.self), src.count,
                                      nil, COMPRESSION_ZLIB)
        }
        if n == size { return true }
        #endif
        var consumed = 0
        let r = src.withUnsafeBytes { s in
            Inflate.inflate(s, UnsafeMutableRawBufferPointer(start: dst, count: size), consumed: &consumed)
        }
        return r == size
    }

    /// Expand an .svmz file into a (sparse) raw disk image.
    /// `progress` is called with values in 0...1. `extraSize` grows the virtual disk.
    public static func unpack(from src: String, to dst: String, progress: ((Double) -> Void)? = nil) throws {
        guard let fh = FileHandle(forReadingAtPath: src) else { throw Failure.io }
        defer { fh.closeFile() }
        let head = [UInt8](fh.readData(ofLength: 24))
        guard head.count == 24, Array(head[0..<8]) == Array("SVMZ0001".utf8) else { throw Failure.badFormat }
        let total = le64(head, 8)
        let chunk = Int(le32(head, 16))
        let count = Int(le32(head, 20))
        let table = [UInt8](fh.readData(ofLength: count * 16))
        guard table.count == count * 16, chunk > 0 else { throw Failure.badFormat }

        let fd = open(dst, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        if fd < 0 { throw Failure.io }
        defer { close(fd) }
        if ftruncate(fd, off_t(total)) != 0 { throw Failure.io }
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buf.deallocate() }
        for i in 0..<count {
            let off = le64(table, i * 16)
            let len = Int(le32(table, i * 16 + 8))
            let flags = le32(table, i * 16 + 12)
            if len > 0 {
                fh.seek(toFileOffset: off)
                let data = [UInt8](fh.readData(ofLength: len))
                guard data.count == len else { throw Failure.corrupt }
                if flags & 1 != 0 {
                    data.withUnsafeBytes { memcpy(buf, $0.baseAddress!, min(len, chunk)) }
                } else if !inflate(data, buf, chunk) {
                    throw Failure.corrupt
                }
                let want = Int(min(UInt64(chunk), total - UInt64(i) * UInt64(chunk)))
                var done = 0
                while done < want {
                    let w = pwrite(fd, buf + done, want - done, off_t(i * chunk + done))
                    if w <= 0 { throw Failure.io }
                    done += w
                }
            }
            if i % 16 == 0 { progress?(Double(i) / Double(count)) }
        }
        progress?(1)
    }
}
