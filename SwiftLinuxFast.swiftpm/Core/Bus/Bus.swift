// Bus.swift
// Physical address space: RAM regions with host backing + MMIO devices.

import Foundation

/// A memory-mapped I/O device.
public protocol MMIODevice: AnyObject {
    /// Read `size` bytes (1, 2, 4 or 8) at `offset` from the device base.
    func mmioRead(_ offset: UInt64, _ size: Int) -> UInt64
    /// Write `size` bytes at `offset`.
    func mmioWrite(_ offset: UInt64, _ size: Int, _ value: UInt64)
}

/// Host-backed memory region (RAM, VRAM, ROM).
public final class MemoryRegion {
    public let base: UInt64
    public let size: UInt64
    public let host: UnsafeMutableRawPointer
    public let readOnly: Bool
    private let ownsMemory: Bool
    private let mapped: Bool
    /// Known to be all zero (fresh memory the guest has not run on yet).
    private var pristine = true

    /// Allocate zero-filled memory lazily (pages are committed on first touch).
    public init(base: UInt64, size: UInt64, readOnly: Bool = false) {
        self.base = base
        self.size = size
        self.readOnly = readOnly
        let len = Int(size)
        #if os(Linux) || canImport(Darwin)
        let p = mmap(nil, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        if let p = p, p != MAP_FAILED {
            self.host = p
            self.mapped = true
        } else {
            self.host = UnsafeMutableRawPointer.allocate(byteCount: len, alignment: 4096)
            memset(self.host, 0, len)
            self.mapped = false
        }
        #else
        self.host = UnsafeMutableRawPointer.allocate(byteCount: len, alignment: 4096)
        memset(self.host, 0, len)
        self.mapped = false
        #endif
        self.ownsMemory = true
    }

    /// Memory that is already zero and stays allocated for the life of the
    /// process (see `reserveLinear`).
    public init(base: UInt64, size: UInt64, zeroedHost: UnsafeMutableRawPointer) {
        self.base = base
        self.size = size
        self.readOnly = false
        self.host = zeroedHost
        self.ownsMemory = false
        self.mapped = false
    }

    #if os(WASI)
    /// Largest guest RAM of the WebAssembly build: offsets into it must fit
    /// in Int, which is 32 bits there.
    public static let linearLimit: UInt64 = 2016 << 20

    /// Guest RAM straight from the WebAssembly memory, up to `bytes` (at
    /// least `minimum`), in 256 MB steps: fresh memory is already zero, so the
    /// host commits pages only when the guest touches them (a malloc would
    /// clear, and so commit, all of it). Returns the start and the size
    /// obtained, or nil.
    public static func reserveLinear(upTo bytes: UInt64, minimum: UInt64) -> (UnsafeMutableRawPointer, UInt64)? {
        let page: UInt64 = 65536
        let step: UInt64 = 256 << 20
        let want = (min(bytes, linearLimit) + page - 1) / page * page
        var start: UnsafeMutableRawPointer? = nil
        var got: UInt64 = 0
        while got < want {
            let n = min(step, want - got)
            guard let p = sbrk(Int(n)), p != UnsafeMutableRawPointer(bitPattern: -1) else { break }
            if let s = start, p != s + Int(got) { break }
            if start == nil { start = p }
            got += n
        }
        guard let s = start, got >= minimum else { return nil }
        return (s, got)
    }
    #endif

    deinit {
        if ownsMemory {
            #if os(Linux) || canImport(Darwin)
            if mapped { munmap(host, Int(size)); return }
            #endif
            host.deallocate()
        }
    }

    @inline(__always) public func contains(_ pa: UInt64) -> Bool {
        return pa &- base < size
    }

    /// Zero the whole region (used on reset) and give the pages back to the OS.
    public func clear() {
        if pristine {
            // Still zero: clearing would only commit every page.
            pristine = false
            return
        }
        #if os(Linux) || canImport(Darwin)
        if mapped {
            // Replace the mapping with fresh zero pages at the same address. This
            // avoids touching (and therefore committing) every page of guest RAM.
            let p = mmap(host, Int(size), PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0)
            if p == nil || p == MAP_FAILED || p != host {
                memset(host, 0, Int(size))
            }
            return
        }
        #endif
        memset(host, 0, Int(size))
    }
}

struct MMIOMapping {
    let base: UInt64
    let size: UInt64
    let device: MMIODevice
}

/// The system bus.
public final class Bus {
    public private(set) var regions: [MemoryRegion] = []
    private var mmio: [MMIOMapping] = []
    /// Main RAM (the first region added with isRAM == true).
    public private(set) var ram: MemoryRegion!

    /// Physical range whose instruction fetches are intercepted by firmware (HLE gates).
    public var gateBase: UInt64 = 0
    public var gateSize: UInt64 = 0

    /// Called when a MMIO access touches an unmapped address (for debugging).
    public var onUnmapped: ((UInt64, Bool) -> Void)?
    /// Held around device accesses when several harts run.
    public var mmioLock: NSRecursiveLock?

    /// Per main-RAM page: bit h set when hart h has decoded instructions from it.
    public private(set) var codeFlags: UnsafeMutablePointer<UInt8> = Bus.noFlags
    /// Per main-RAM page: incremented when the page is rewritten by a device or
    /// the firmware, which invalidates instructions decoded from it.
    public private(set) var codeGen: UnsafeMutablePointer<UInt32> = Bus.noGens
    public private(set) var ramPages = 0
    static let noFlags = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
    static let noGens = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)

    public init() {}

    deinit {
        if ramPages > 0 {
            codeFlags.deallocate()
            codeGen.deallocate()
        }
    }

    public func addRAM(_ region: MemoryRegion) {
        if ram == nil {
            ram = region
            ramPages = Int(region.size >> 12)
            codeFlags = .allocate(capacity: ramPages)
            codeFlags.initialize(repeating: 0, count: ramPages)
            codeGen = .allocate(capacity: ramPages)
            codeGen.initialize(repeating: 0, count: ramPages)
        }
        regions.append(region)
    }

    /// Note that guest memory was written by something other than a CPU store
    /// (DMA, firmware, loaders): decoded instructions from it become stale.
    public func noteWrite(_ pa: UInt64, _ length: Int) {
        guard let r = ram, length > 0 else { return }
        let off = pa &- r.base
        if off >= r.size { return }
        var end = off &+ UInt64(length)
        if end > r.size || end < off { end = r.size }
        var p = Int(off >> 12)
        let last = Int((end &- 1) >> 12)
        while p <= last {
            if codeFlags[p] != 0 {
                if (codeFlags[p] & Bus.jitBit) != 0 { jitCodeDirty = true }
                codeFlags[p] = 0
                codeGen[p] &+= 1
            }
            p += 1
        }
    }

    /// codeFlags bit of pages with translated code (Hart.jitBit).
    static let jitBit: UInt8 = 0x80
    /// Several harts: a hart marked a host page as holding translated code;
    /// the other harts must drop their write-TLB entries for it.
    public var peerPurge: ((Hart, UnsafeMutableRawPointer) -> Void)?
    /// A device overwrote a page with translated code: jump caches must be
    /// cleared before translated code runs again.
    public var jitCodeDirty = false

    /// Mark a RAM page's code as changed.
    public func bumpCodeGen(_ ppn: Int) {
        if ppn >= 0 && ppn < ramPages { codeGen[ppn] &+= 1 }
    }

    /// Forget all decoded-code bookkeeping (machine reset).
    public func resetCodeTracking() {
        if ramPages > 0 {
            memset(UnsafeMutableRawPointer(codeFlags), 0, ramPages)
            var i = 0
            while i < ramPages { codeGen[i] &+= 1; i += 1 }
        }
    }

    public func addRegion(_ region: MemoryRegion) {
        regions.append(region)
    }

    public func map(_ device: MMIODevice, base: UInt64, size: UInt64) {
        mmio.append(MMIOMapping(base: base, size: size, device: device))
        mmio.sort { $0.base < $1.base }
    }

    /// Host pointer for a physical address if it lies in a RAM-like region.
    @inline(__always)
    public func hostPointer(_ pa: UInt64) -> UnsafeMutableRawPointer? {
        if let r = ram, pa &- r.base < r.size {
            return r.host + Int(truncatingIfNeeded: pa &- r.base)
        }
        for r in regions where pa &- r.base < r.size {
            return r.host + Int(truncatingIfNeeded: pa &- r.base)
        }
        return nil
    }

    /// Host pointer of the region containing a whole range.
    public func hostPointer(_ pa: UInt64, length: UInt64) -> UnsafeMutableRawPointer? {
        for r in regions where pa >= r.base && pa &+ length <= r.base &+ r.size && pa &+ length >= pa {
            return r.host + Int(truncatingIfNeeded: pa &- r.base)
        }
        return nil
    }

    /// Whether writes to this page are allowed through the TLB.
    public func isWritableRAM(_ pa: UInt64) -> Bool {
        for r in regions where pa &- r.base < r.size { return !r.readOnly }
        return false
    }

    @inline(__always)
    public func isGate(_ pa: UInt64) -> Bool {
        return pa &- gateBase < gateSize
    }

    func findMMIO(_ pa: UInt64) -> MMIOMapping? {
        for m in mmio where pa &- m.base < m.size { return m }
        return nil
    }

    /// Physical read. Returns nil on access fault.
    public func read(_ pa: UInt64, _ size: Int) -> UInt64? {
        if let p = hostPointer(pa) {
            switch size {
            case 1: return UInt64(p.load(as: UInt8.self))
            case 2: return UInt64(p.loadUnaligned(as: UInt16.self))
            case 4: return UInt64(p.loadUnaligned(as: UInt32.self))
            default: return p.loadUnaligned(as: UInt64.self)
            }
        }
        if let m = findMMIO(pa) {
            if let l = mmioLock {
                l.lock()
                defer { l.unlock() }
                return m.device.mmioRead(pa &- m.base, size)
            }
            return m.device.mmioRead(pa &- m.base, size)
        }
        onUnmapped?(pa, false)
        return nil
    }

    /// Physical write. Returns false on access fault.
    public func write(_ pa: UInt64, _ size: Int, _ value: UInt64) -> Bool {
        for r in regions where pa &- r.base < r.size {
            if r.readOnly { return false }
            noteWrite(pa, size)
            let p = r.host + Int(truncatingIfNeeded: pa &- r.base)
            switch size {
            case 1: p.storeBytes(of: UInt8(truncatingIfNeeded: value), as: UInt8.self)
            case 2: p.storeBytes(of: UInt16(truncatingIfNeeded: value), as: UInt16.self)
            case 4: p.storeBytes(of: UInt32(truncatingIfNeeded: value), as: UInt32.self)
            default: p.storeBytes(of: value, as: UInt64.self)
            }
            return true
        }
        if let m = findMMIO(pa) {
            if let l = mmioLock {
                l.lock()
                m.device.mmioWrite(pa &- m.base, size, value)
                l.unlock()
                return true
            }
            m.device.mmioWrite(pa &- m.base, size, value)
            return true
        }
        onUnmapped?(pa, true)
        return false
    }

    // MARK: - Bulk helpers used by firmware and DMA-capable devices

    /// Copy bytes out of guest physical memory. Returns false if not RAM.
    @discardableResult
    public func readBytes(_ pa: UInt64, _ dst: UnsafeMutableRawPointer, _ count: Int) -> Bool {
        if count == 0 { return true }
        guard let p = hostPointer(pa, length: UInt64(count)) else {
            // Fallback byte by byte (crosses regions or MMIO)
            for i in 0..<count {
                guard let b = read(pa &+ UInt64(i), 1) else { return false }
                dst.storeBytes(of: UInt8(truncatingIfNeeded: b), toByteOffset: i, as: UInt8.self)
            }
            return true
        }
        memcpy(dst, p, count)
        return true
    }

    @discardableResult
    public func writeBytes(_ pa: UInt64, _ src: UnsafeRawPointer, _ count: Int) -> Bool {
        if count == 0 { return true }
        guard let p = hostPointer(pa, length: UInt64(count)) else {
            for i in 0..<count {
                let b = src.load(fromByteOffset: i, as: UInt8.self)
                if !write(pa &+ UInt64(i), 1, UInt64(b)) { return false }
            }
            return true
        }
        noteWrite(pa, count)
        memcpy(p, src, count)
        return true
    }

    public func readData(_ pa: UInt64, _ count: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: count)
        let ok = out.withUnsafeMutableBytes { readBytes(pa, $0.baseAddress!, count) }
        return ok ? out : nil
    }

    @discardableResult
    public func writeData(_ pa: UInt64, _ data: [UInt8]) -> Bool {
        return data.withUnsafeBytes { writeBytes(pa, $0.baseAddress!, data.count) }
    }

    public func read8(_ pa: UInt64) -> UInt8 { return UInt8(truncatingIfNeeded: read(pa, 1) ?? 0) }
    public func read16(_ pa: UInt64) -> UInt16 { return UInt16(truncatingIfNeeded: read(pa, 2) ?? 0) }
    public func read32(_ pa: UInt64) -> UInt32 { return UInt32(truncatingIfNeeded: read(pa, 4) ?? 0) }
    public func read64(_ pa: UInt64) -> UInt64 { return read(pa, 8) ?? 0 }
    public func write8(_ pa: UInt64, _ v: UInt8) { _ = write(pa, 1, UInt64(v)) }
    public func write16(_ pa: UInt64, _ v: UInt16) { _ = write(pa, 2, UInt64(v)) }
    public func write32(_ pa: UInt64, _ v: UInt32) { _ = write(pa, 4, UInt64(v)) }
    public func write64(_ pa: UInt64, _ v: UInt64) { _ = write(pa, 8, v) }

    public func fill(_ pa: UInt64, _ value: UInt8, _ count: Int) {
        if let p = hostPointer(pa, length: UInt64(count)) {
            noteWrite(pa, count)
            memset(p, Int32(value), count)
        } else {
            for i in 0..<count { write8(pa &+ UInt64(i), value) }
        }
    }
}
