// VirtioMMIO.swift
// virtio-mmio (version 2) transport and split virtqueue handling.

import Foundation

public protocol VirtioBackend: AnyObject {
    /// Virtio device ID (1 = net, 2 = block, 4 = rng, 9 = 9p, 16 = gpu, 18 = input).
    var deviceID: UInt32 { get }
    /// Device feature bits (VIRTIO_F_VERSION_1 is added by the transport).
    var deviceFeatures: UInt64 { get }
    /// Maximum size of each virtqueue.
    var queueMaxSizes: [Int] { get }
    func configRead(_ offset: Int, _ size: Int) -> UInt64
    func configWrite(_ offset: Int, _ size: Int, _ value: UInt64)
    /// The driver made buffers available on queue `q`.
    func queueNotify(_ q: Int)
    /// Device reset by the driver.
    func reset()
    /// DRIVER_OK was set.
    func driverOK()
    var transport: VirtioMMIO? { get set }
}

public extension VirtioBackend {
    func configWrite(_ offset: Int, _ size: Int, _ value: UInt64) {}
    func driverOK() {}
}

/// A segment of a descriptor chain.
public struct VirtqSegment {
    public let addr: UInt64
    public let len: Int
    public let writable: Bool
}

/// One request taken from the available ring.
public struct VirtqChain {
    public let head: UInt16
    public var readable: [VirtqSegment] = []
    public var writable: [VirtqSegment] = []

    public var readableLength: Int { return readable.reduce(0) { $0 + $1.len } }
    public var writableLength: Int { return writable.reduce(0) { $0 + $1.len } }
}

public final class Virtqueue {
    public var size: Int = 0
    public var maxSize: Int
    public var ready = false
    public var descAddr: UInt64 = 0
    public var availAddr: UInt64 = 0
    public var usedAddr: UInt64 = 0
    public var lastAvail: UInt16 = 0
    unowned let bus: Bus

    init(maxSize: Int, bus: Bus) {
        self.maxSize = maxSize
        self.bus = bus
    }

    func reset() {
        size = 0; ready = false; descAddr = 0; availAddr = 0; usedAddr = 0; lastAvail = 0
    }

    public var availIdx: UInt16 { return bus.read16(availAddr + 2) }
    public var availFlags: UInt16 { return bus.read16(availAddr) }

    public var hasAvailable: Bool {
        return ready && size > 0 && availIdx != lastAvail
    }

    /// Take the next available chain.
    public func pop() -> VirtqChain? {
        guard ready, size > 0 else { return nil }
        let idx = availIdx
        if idx == lastAvail { return nil }
        let slot = UInt64(Int(lastAvail) % size)
        let head = bus.read16(availAddr + 4 + 2 * slot)
        lastAvail = lastAvail &+ 1
        var chain = VirtqChain(head: head)
        var table = descAddr
        var tableSize = size
        var i = Int(head)
        var guardCount = 0
        while guardCount < 1024 {
            guardCount += 1
            if i >= tableSize { break }
            let d = table + UInt64(i) * 16
            let addr = bus.read64(d)
            let len = Int(bus.read32(d + 8))
            let flags = bus.read16(d + 12)
            let next = bus.read16(d + 14)
            if (flags & 4) != 0 {
                // Indirect table
                table = addr
                tableSize = len / 16
                i = 0
                continue
            }
            let seg = VirtqSegment(addr: addr, len: len, writable: (flags & 2) != 0)
            if seg.writable { chain.writable.append(seg) } else { chain.readable.append(seg) }
            if (flags & 1) == 0 { break }
            i = Int(next)
        }
        return chain
    }

    /// Return a chain to the driver.
    public func push(_ chain: VirtqChain, written: Int) {
        let usedIdx = bus.read16(usedAddr + 2)
        let slot = UInt64(Int(usedIdx) % size)
        let e = usedAddr + 4 + 8 * slot
        bus.write32(e, UInt32(chain.head))
        bus.write32(e + 4, UInt32(written))
        bus.write16(usedAddr + 2, usedIdx &+ 1)
    }

    // MARK: - Data helpers

    /// Gather all readable bytes of a chain.
    public func readAll(_ chain: VirtqChain) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(chain.readableLength)
        for s in chain.readable {
            if let b = bus.readData(s.addr, s.len) { out.append(contentsOf: b) }
        }
        return out
    }

    /// Scatter bytes into the writable part of a chain. Returns bytes written.
    @discardableResult
    public func write(_ chain: VirtqChain, _ data: [UInt8], offset: Int = 0) -> Int {
        return data.withUnsafeBytes { buf -> Int in
            return write(chain, buf.baseAddress!, data.count, offset: offset)
        }
    }

    @discardableResult
    public func write(_ chain: VirtqChain, _ src: UnsafeRawPointer, _ count: Int, offset: Int = 0) -> Int {
        var skip = offset
        var done = 0
        for s in chain.writable {
            if done >= count { break }
            if skip >= s.len { skip -= s.len; continue }
            let n = min(s.len - skip, count - done)
            bus.writeBytes(s.addr + UInt64(skip), src + done, n)
            done += n
            skip = 0
        }
        return done
    }

    /// Read `count` bytes starting at `offset` within the readable part.
    public func read(_ chain: VirtqChain, offset: Int, count: Int) -> [UInt8] {
        var out = [UInt8]()
        var skip = offset
        var remaining = count
        for s in chain.readable {
            if remaining <= 0 { break }
            if skip >= s.len { skip -= s.len; continue }
            let n = min(s.len - skip, remaining)
            if let b = bus.readData(s.addr + UInt64(skip), n) { out.append(contentsOf: b) }
            remaining -= n
            skip = 0
        }
        return out
    }
}

public final class VirtioMMIO: MMIODevice {
    public let backend: VirtioBackend
    public let bus: Bus
    public private(set) var queues: [Virtqueue] = []
    private var status: UInt32 = 0
    private var deviceFeatureSel: UInt32 = 0
    private var driverFeatureSel: UInt32 = 0
    public private(set) var driverFeatures: UInt64 = 0
    private var queueSel: Int = 0
    private var interruptStatus: UInt32 = 0
    private var configGeneration: UInt32 = 0
    private var shmSel: UInt32 = 0
    public var irq: ((Bool) -> Void)?

    static let featureVersion1: UInt64 = 1 << 32
    static let featureIndirect: UInt64 = 1 << 28

    public init(backend: VirtioBackend, bus: Bus) {
        self.backend = backend
        self.bus = bus
        for m in backend.queueMaxSizes { queues.append(Virtqueue(maxSize: m, bus: bus)) }
        backend.transport = self
    }

    public var features: UInt64 {
        return backend.deviceFeatures | VirtioMMIO.featureVersion1 | VirtioMMIO.featureIndirect
    }

    public var isDriverOK: Bool { return (status & 4) != 0 }

    public func reset() {
        status = 0
        driverFeatures = 0
        queueSel = 0
        interruptStatus = 0
        for q in queues { q.reset() }
        irq?(false)
        backend.reset()
    }

    /// Set by hosts where device I/O must run on the boot hart (the multi-core
    /// WebAssembly engine, whose other workers cannot reach the files): true
    /// when the hart running now must leave queue notifications to it.
    nonisolated(unsafe) public static var deferIO: (() -> Bool)? = nil
    /// Called when a notification was deferred (wakes the boot hart).
    nonisolated(unsafe) public static var onDeferred: (() -> Void)? = nil
    private var deferredQueues: UInt64 = 0

    /// Boot hart: run the queue notifications deferred by other harts.
    public func runDeferred() {
        if deferredQueues == 0 { return }
        let q = deferredQueues
        deferredQueues = 0
        guard isDriverOK else { return }
        for i in 0..<queues.count where (q >> UInt64(i)) & 1 != 0 { backend.queueNotify(i) }
    }

    private func notify(_ idx: Int) {
        if let d = VirtioMMIO.deferIO, d() {
            deferredQueues |= 1 << UInt64(idx)
            VirtioMMIO.onDeferred?()
        } else {
            backend.queueNotify(idx)
        }
    }

    /// Signal used-buffer notification.
    public func notifyUsed(_ q: Int) {
        if q < queues.count && (queues[q].availFlags & 1) != 0 && interruptStatus == 0 {
            // Driver asked not to be interrupted; it polls the used ring.
            return
        }
        interruptStatus |= 1
        irq?(true)
    }

    /// Signal a configuration change.
    public func notifyConfigChange() {
        configGeneration &+= 1
        interruptStatus |= 2
        irq?(true)
    }

    public func mmioRead(_ offset: UInt64, _ size: Int) -> UInt64 {
        if offset >= 0x100 {
            return backend.configRead(Int(offset - 0x100), size)
        }
        switch offset {
        case 0x000: return 0x7472_6976
        case 0x004: return 2
        case 0x008: return UInt64(backend.deviceID)
        case 0x00C: return 0x554D_4551
        case 0x010:
            let f = features
            return deviceFeatureSel == 0 ? f & 0xFFFF_FFFF : (deviceFeatureSel == 1 ? f >> 32 : 0)
        case 0x034:
            return queueSel < queues.count ? UInt64(queues[queueSel].maxSize) : 0
        case 0x044:
            return queueSel < queues.count && queues[queueSel].ready ? 1 : 0
        case 0x060: return UInt64(interruptStatus)
        case 0x070: return UInt64(status)
        case 0x0B4, 0x0B8: return UInt64(UInt32.max) // SHM length: none (-1)
        case 0x0BC, 0x0C0: return UInt64(UInt32.max)
        case 0x0FC: return UInt64(configGeneration)
        default: return 0
        }
    }

    public func mmioWrite(_ offset: UInt64, _ size: Int, _ value: UInt64) {
        if offset >= 0x100 {
            backend.configWrite(Int(offset - 0x100), size, value)
            return
        }
        let v = UInt32(truncatingIfNeeded: value)
        let q: Virtqueue? = queueSel < queues.count ? queues[queueSel] : nil
        switch offset {
        case 0x014: deviceFeatureSel = v
        case 0x020:
            if driverFeatureSel == 0 {
                driverFeatures = (driverFeatures & 0xFFFF_FFFF_0000_0000) | UInt64(v)
            } else if driverFeatureSel == 1 {
                driverFeatures = (driverFeatures & 0xFFFF_FFFF) | (UInt64(v) << 32)
            }
        case 0x024: driverFeatureSel = v
        case 0x030: queueSel = Int(v)
        case 0x038: if let q = q { q.size = min(Int(v), q.maxSize) }
        case 0x044:
            if let q = q {
                q.ready = v == 1
                if !q.ready { q.lastAvail = 0 }
            }
        case 0x050:
            let idx = Int(v & 0xFFFF)
            if idx < queues.count && isDriverOK { notify(idx) }
        case 0x064:
            interruptStatus &= ~v
            if interruptStatus == 0 { irq?(false) }
        case 0x070:
            if v == 0 {
                reset()
            } else {
                let wasOK = isDriverOK
                status = v
                if isDriverOK && !wasOK {
                    backend.driverOK()
                    // Process anything queued before DRIVER_OK.
                    for i in 0..<queues.count where queues[i].hasAvailable { notify(i) }
                }
            }
        case 0x080: q.map { $0.descAddr = ($0.descAddr & 0xFFFF_FFFF_0000_0000) | UInt64(v) }
        case 0x084: q.map { $0.descAddr = ($0.descAddr & 0xFFFF_FFFF) | (UInt64(v) << 32) }
        case 0x090: q.map { $0.availAddr = ($0.availAddr & 0xFFFF_FFFF_0000_0000) | UInt64(v) }
        case 0x094: q.map { $0.availAddr = ($0.availAddr & 0xFFFF_FFFF) | (UInt64(v) << 32) }
        case 0x0A0: q.map { $0.usedAddr = ($0.usedAddr & 0xFFFF_FFFF_0000_0000) | UInt64(v) }
        case 0x0A4: q.map { $0.usedAddr = ($0.usedAddr & 0xFFFF_FFFF) | (UInt64(v) << 32) }
        case 0x0AC: shmSel = v
        default: break
        }
    }
}
