// HartSMP.swift
// Support for several harts running on different host threads: inter-hart
// interrupts, remote fences, external interrupt lines and atomic memory
// operations implemented with host compare-and-swap.

import Foundation

/// SBI hart states (hart state management extension).
public enum HartRunState {
    public static let started: UInt64 = 0
    public static let stopped: UInt64 = 1
    public static let startPending: UInt64 = 2
    public static let stopPending: UInt64 = 3
}

extension Hart {
    /// Request bits for `requestRemote`.
    public static let reqFlushTLB: UInt64 = 1
    public static let reqFenceI: UInt64 = 2

    /// Current SBI hart state.
    public var runState: UInt64 {
        get { return hsmPtr.load(as: UInt64.self) }
        set {
            HostAtomic.fence()
            hsmPtr.storeBytes(of: newValue, as: UInt64.self)
            HostAtomic.fence()
        }
    }

    /// Atomically change the SBI hart state. Returns false if it was not `from`.
    public func changeRunState(from: UInt64, to: UInt64) -> Bool {
        return HostAtomic.cas64(hsmPtr, from, to)
    }

    /// Owner thread: take interrupts and requests sent by other harts.
    public func serviceRemote() {
        if ipiPtr.load(as: UInt64.self) != 0 {
            let ipi = HostAtomic.take64(ipiPtr)
            if ipi != 0 { s.pointee.mip |= ipi }
        }
        let seq = reqSeqPtr.load(as: UInt64.self)
        if seq == doneSeqPtr.load(as: UInt64.self) && asyncPtr.load(as: UInt64.self) == 0 { return }
        HostAtomic.fence()
        let bits = HostAtomic.take64(asyncPtr)
        if (bits & Hart.reqFlushTLB) != 0 { flushTLB() }
        if (bits & Hart.reqFenceI) != 0 { flushDecodedCode() }
        HostAtomic.fence()
        doneSeqPtr.storeBytes(of: seq, as: UInt64.self)
        HostAtomic.fence()
    }

    /// Any thread: whether IPIs or requests are waiting for this hart.
    public var hasRemoteWork: Bool {
        if ipiPtr.load(as: UInt64.self) != 0 { return true }
        if asyncPtr.load(as: UInt64.self) != 0 { return true }
        return reqSeqPtr.load(as: UInt64.self) != doneSeqPtr.load(as: UInt64.self)
    }

    /// Other thread: ask this hart to perform `bits`. Returns a ticket for `remoteDone`.
    public func requestRemote(_ bits: UInt64) -> UInt64 {
        HostAtomic.or64(asyncPtr, bits)
        let ticket = HostAtomic.add64(reqSeqPtr, 1)
        s.pointee.breakBatch = true
        jitCtx.pointee.stop = 1
        waiter.wake()
        return ticket
    }

    /// Whether the request with `ticket` has been carried out.
    public func remoteDone(_ ticket: UInt64) -> Bool {
        return doneSeqPtr.load(as: UInt64.self) >= ticket
    }

    /// Any thread: raise a supervisor software interrupt on this hart.
    public func sendIPI() {
        HostAtomic.or64(ipiPtr, IRQ.SSIP)
        s.pointee.breakBatch = true
        jitCtx.pointee.stop = 1
        waiter.wake()
    }

    /// Device code (holding the machine's I/O lock): external interrupt line.
    public func setExternalIRQ(_ mask: UInt64, _ level: Bool) {
        let old = s.pointee.hwipExt
        let nv = level ? (old | mask) : (old & ~mask)
        if nv != old {
            s.pointee.hwipExt = nv
            s.pointee.breakBatch = true
            if level { jitCtx.pointee.stop = 1; waiter.wake() }
        }
    }

    // MARK: - Atomic memory operations on host memory

    /// Read-modify-write for an AMO on a host pointer, atomic when several harts run.
    /// Returns false for an unknown operation.
    func amoHost(_ f5: UInt32, _ isD: Bool, _ p: UnsafeMutableRawPointer, _ src: UInt64, _ rd: Int) -> Bool {
        if isD {
            while true {
                let old = p.load(as: UInt64.self)
                var nv: UInt64
                switch f5 {
                case 0x01: nv = src
                case 0x00: nv = old &+ src
                case 0x04: nv = old ^ src
                case 0x0C: nv = old & src
                case 0x08: nv = old | src
                case 0x10: nv = Int64(bitPattern: old) < Int64(bitPattern: src) ? old : src
                case 0x14: nv = Int64(bitPattern: old) > Int64(bitPattern: src) ? old : src
                case 0x18: nv = old < src ? old : src
                case 0x1C: nv = old > src ? old : src
                default: return false
                }
                if !smp {
                    p.storeBytes(of: nv, as: UInt64.self)
                } else if !HostAtomic.cas64(p, old, nv) {
                    continue
                }
                x[rd] = old
                return true
            }
        }
        let s32 = UInt32(truncatingIfNeeded: src)
        while true {
            let o32 = p.load(as: UInt32.self)
            var r: UInt32
            switch f5 {
            case 0x01: r = s32
            case 0x00: r = o32 &+ s32
            case 0x04: r = o32 ^ s32
            case 0x0C: r = o32 & s32
            case 0x08: r = o32 | s32
            case 0x10: r = Int32(bitPattern: o32) < Int32(bitPattern: s32) ? o32 : s32
            case 0x14: r = Int32(bitPattern: o32) > Int32(bitPattern: s32) ? o32 : s32
            case 0x18: r = o32 < s32 ? o32 : s32
            case 0x1C: r = o32 > s32 ? o32 : s32
            default: return false
            }
            if !smp {
                p.storeBytes(of: r, as: UInt32.self)
            } else if !HostAtomic.cas32(p, o32, r) {
                continue
            }
            x[rd] = sext32(UInt64(o32))
            return true
        }
    }

    /// Host pointer for an atomic access to `va` (translated for a store), or nil
    /// if it is not plain RAM. Raises the exception on a translation fault.
    func atomicHostPointer(_ va: UInt64, _ size: Int) -> (UnsafeMutableRawPointer?, Bool) {
        guard let pa = translate(va, Hart.accStore) else { return (nil, false) }
        guard let hp = bus.hostPointer(pa), bus.isWritableRAM(pa) else { return (nil, true) }
        let page = hp - Int(truncatingIfNeeded: pa & 0xFFF)
        let ppn = ramPageNumber(page)
        if ppn >= 0 && (bus.codeFlags[ppn] & storeCheckMask) != 0 {
            _ = storeToCodePage(page, ppn, Int(truncatingIfNeeded: pa & 0xFFF), size)
        }
        return (hp, true)
    }
}
