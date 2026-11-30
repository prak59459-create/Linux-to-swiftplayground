// VirtioBlock.swift
// virtio-blk device and disk image backends.

import Foundation

/// Random-access storage backing a virtual disk.
public protocol BlockStorage: AnyObject {
    var size: UInt64 { get }
    var readOnly: Bool { get }
    func read(_ offset: UInt64, _ dst: UnsafeMutableRawPointer, _ count: Int) -> Bool
    func write(_ offset: UInt64, _ src: UnsafeRawPointer, _ count: Int) -> Bool
    func flush()
}

public extension BlockStorage {
    func readBytes(_ offset: UInt64, _ count: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: count)
        let ok = out.withUnsafeMutableBytes { read(offset, $0.baseAddress!, count) }
        return ok ? out : nil
    }

    @discardableResult
    func writeBytes(_ offset: UInt64, _ data: [UInt8]) -> Bool {
        return data.withUnsafeBytes { write(offset, $0.baseAddress!, data.count) }
    }
}

/// A raw disk image file accessed with pread/pwrite.
public final class FileDisk: BlockStorage {
    public let path: String
    public let readOnly: Bool
    public private(set) var size: UInt64
    private var fd: Int32

    public init?(path: String, readOnly: Bool) {
        self.path = path
        self.readOnly = readOnly
        fd = open(path, readOnly ? O_RDONLY : O_RDWR)
        if fd < 0 { return nil }
        var st = stat()
        if fstat(fd, &st) != 0 { close(fd); return nil }
        size = UInt64(st.st_size)
    }

    deinit { if fd >= 0 { close(fd) } }

    public func read(_ offset: UInt64, _ dst: UnsafeMutableRawPointer, _ count: Int) -> Bool {
        var done = 0
        while done < count {
            let r = pread(fd, dst + done, count - done, off_t(offset) + off_t(done))
            if r < 0 { if errno == EINTR { continue }; return false }
            if r == 0 {
                // Past end of file: zero fill
                memset(dst + done, 0, count - done)
                return true
            }
            done += r
        }
        return true
    }

    public func write(_ offset: UInt64, _ src: UnsafeRawPointer, _ count: Int) -> Bool {
        if readOnly { return false }
        var done = 0
        while done < count {
            let r = pwrite(fd, src + done, count - done, off_t(offset) + off_t(done))
            if r < 0 { if errno == EINTR { continue }; return false }
            done += r
        }
        if offset + UInt64(count) > size { size = offset + UInt64(count) }
        return true
    }

    public func flush() {
        if !readOnly { fsync(fd) }
    }
}

/// In-memory disk (used for generated media).
public final class MemoryDisk: BlockStorage {
    public var data: [UInt8]
    public let readOnly: Bool
    public var size: UInt64 { return UInt64(data.count) }

    public init(data: [UInt8], readOnly: Bool = false) {
        self.data = data
        self.readOnly = readOnly
    }

    public func read(_ offset: UInt64, _ dst: UnsafeMutableRawPointer, _ count: Int) -> Bool {
        let o = Int(offset)
        if o >= data.count { memset(dst, 0, count); return true }
        let n = min(count, data.count - o)
        data.withUnsafeBytes { memcpy(dst, $0.baseAddress! + o, n) }
        if n < count { memset(dst + n, 0, count - n) }
        return true
    }

    public func write(_ offset: UInt64, _ src: UnsafeRawPointer, _ count: Int) -> Bool {
        if readOnly { return false }
        let o = Int(offset)
        if o + count > data.count { data.append(contentsOf: [UInt8](repeating: 0, count: o + count - data.count)) }
        data.withUnsafeMutableBytes { memcpy($0.baseAddress! + o, src, count) }
        return true
    }

    public func flush() {}
}

public final class VirtioBlock: VirtioBackend {
    public let deviceID: UInt32 = 2
    public weak var transport: VirtioMMIO?
    public let storage: BlockStorage
    public let serial: String

    public init(storage: BlockStorage, serial: String) {
        self.storage = storage
        self.serial = serial
    }

    public var deviceFeatures: UInt64 {
        var f: UInt64 = (1 << 2) | (1 << 6) | (1 << 9)   // SEG_MAX, BLK_SIZE, FLUSH
        if storage.readOnly { f |= 1 << 5 }               // RO
        return f
    }

    public var queueMaxSizes: [Int] { return [256] }

    public func configRead(_ offset: Int, _ size: Int) -> UInt64 {
        var cfg = [UInt8](repeating: 0, count: 64)
        func put(_ o: Int, _ v: UInt64, _ n: Int) { for i in 0..<n { cfg[o + i] = UInt8((v >> (8 * UInt64(i))) & 0xFF) } }
        put(0, storage.size / 512, 8)
        put(8, 1 << 20, 4)       // size_max
        put(12, 126, 4)          // seg_max
        put(16, 0, 2); cfg[18] = 16; cfg[19] = 63
        put(20, 512, 4)          // blk_size
        put(34, 1, 2)            // num_queues
        var v: UInt64 = 0
        for i in 0..<size where offset + i < cfg.count { v |= UInt64(cfg[offset + i]) << (8 * UInt64(i)) }
        return v
    }

    public func reset() {}

    public func queueNotify(_ qi: Int) {
        guard let t = transport, qi == 0 else { return }
        let q = t.queues[0]
        var any = false
        while let chain = q.pop() {
            let written = process(chain, q)
            q.push(chain, written: written)
            any = true
        }
        if any { t.notifyUsed(0) }
    }

    private func process(_ chain: VirtqChain, _ q: Virtqueue) -> Int {
        let hdr = q.read(chain, offset: 0, count: 16)
        guard hdr.count == 16, let statusSeg = chain.writable.last, statusSeg.len >= 1 else { return 0 }
        let type = UInt32(hdr[0]) | (UInt32(hdr[1]) << 8) | (UInt32(hdr[2]) << 16) | (UInt32(hdr[3]) << 24)
        var sector: UInt64 = 0
        for i in 0..<8 { sector |= UInt64(hdr[8 + i]) << (8 * UInt64(i)) }
        let statusAddr = statusSeg.addr + UInt64(statusSeg.len - 1)
        let bus = q.bus
        var status: UInt8 = 0
        var written = 1
        switch type {
        case 0: // IN
            var off = sector * 512
            // all writable segments except the final status byte
            for (idx, seg) in chain.writable.enumerated() {
                var len = seg.len
                if idx == chain.writable.count - 1 { len -= 1 }
                if len <= 0 { continue }
                if let p = bus.hostPointer(seg.addr, length: UInt64(len)) {
                    if !storage.read(off, p, len) { status = 1 }
                } else {
                    var tmp = [UInt8](repeating: 0, count: len)
                    let ok = tmp.withUnsafeMutableBytes { storage.read(off, $0.baseAddress!, len) }
                    if !ok { status = 1 }
                    bus.writeData(seg.addr, tmp)
                }
                off += UInt64(len)
                written += len
            }
        case 1: // OUT
            if storage.readOnly { status = 1; break }
            var off = sector * 512
            var skip = 16
            for seg in chain.readable {
                if skip >= seg.len { skip -= seg.len; continue }
                let addr = seg.addr + UInt64(skip)
                let len = seg.len - skip
                skip = 0
                if let p = bus.hostPointer(addr, length: UInt64(len)) {
                    if !storage.write(off, p, len) { status = 1 }
                } else if let tmp = bus.readData(addr, len) {
                    if !storage.writeBytes(off, tmp) { status = 1 }
                }
                off += UInt64(len)
            }
        case 4: // FLUSH
            storage.flush()
        case 8: // GET_ID
            var id = Array(serial.utf8.prefix(20))
            while id.count < 20 { id.append(0) }
            if let seg = chain.writable.first, seg.len > 1 {
                bus.writeData(seg.addr, Array(id.prefix(seg.len - (chain.writable.count == 1 ? 1 : 0))))
                written += min(20, seg.len)
            }
        default:
            status = 2 // UNSUPP
        }
        bus.write8(statusAddr, status)
        return written
    }
}
