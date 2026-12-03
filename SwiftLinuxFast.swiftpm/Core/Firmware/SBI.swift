// SBI.swift
// High-level emulation of the RISC-V Supervisor Binary Interface (v2.0).
// The guest kernel runs in S-mode and its ECALLs are serviced here in Swift,
// replacing M-mode firmware such as OpenSBI.

import Foundation

public final class SBI {
    public static let success: Int64 = 0
    public static let errFailed: Int64 = -1
    public static let errNotSupported: Int64 = -2
    public static let errInvalidParam: Int64 = -3
    public static let errDenied: Int64 = -4
    public static let errInvalidAddress: Int64 = -5
    public static let errAlreadyAvailable: Int64 = -6

    static let extBase: UInt64 = 0x10
    static let extTime: UInt64 = 0x5449_4D45
    static let extIPI: UInt64 = 0x0073_5049
    static let extRFence: UInt64 = 0x5246_4E43
    static let extHSM: UInt64 = 0x0048_534D
    static let extSRST: UInt64 = 0x5352_5354
    static let extDBCN: UInt64 = 0x4442_434E

    weak var machine: Machine?

    init(machine: Machine) {
        self.machine = machine
    }

    func setTimer(_ hart: Hart, _ value: UInt64) {
        hart.s.pointee.sbiTimecmp = value
        hart.s.pointee.mip &= ~IRQ.STIP
        if hart.timeSource() >= value {
            hart.s.pointee.mip |= IRQ.STIP
        }
        hart.s.pointee.breakBatch = true
    }

    /// Harts selected by an SBI hart mask.
    func targets(_ m: Machine, _ mask: UInt64, _ base: UInt64) -> [Hart]? {
        if base == UInt64.max { return m.harts }
        var out = [Hart]()
        var bit: UInt64 = 0
        while bit < 64 {
            if (mask >> bit) & 1 != 0 {
                let id = base &+ bit
                if id >= UInt64(m.harts.count) { return nil }
                out.append(m.harts[Int(id)])
            }
            bit += 1
        }
        return out
    }

    /// Run `bits` (TLB flush, FENCE.I) on the target harts and wait until done.
    func remoteFence(_ hart: Hart, _ targets: [Hart], _ bits: UInt64) {
        var waits = [(Hart, UInt64)]()
        for t in targets {
            if t === hart {
                if (bits & Hart.reqFlushTLB) != 0 { hart.flushTLB() }
                if (bits & Hart.reqFenceI) != 0 { hart.fenceI() }
            } else if t.runState == HartRunState.started {
                waits.append((t, t.requestRemote(bits)))
            }
        }
        if waits.isEmpty { return }
        var spins = 0
        while true {
            var done = true
            for (t, ticket) in waits where !t.remoteDone(ticket) {
                // A hart that stopped meanwhile has nothing left to flush.
                if t.runState != HartRunState.started { continue }
                done = false
                break
            }
            if done || machine == nil { return }
            // Serve requests aimed at this hart so that two harts fencing each
            // other cannot deadlock.
            hart.serviceRemote()
            spins += 1
            if let y = Machine.smpYield {
                // Harts on other workers: let them run (see WorkerSMP).
                y()
            } else if spins > 64 { usleep(50) } else { sched_yield() }
        }
    }

    func handle(_ hart: Hart) -> ECallResult {
        guard let m = machine else { return .notHandled }
        let x = hart.x
        let eid = x[17]
        let fid = x[16]
        let a0 = x[10], a1 = x[11], a2 = x[12]
        var err: Int64 = SBI.success
        var value: UInt64 = 0

        switch eid {
        // ---- Legacy extensions (v0.1)
        case 0x00:
            setTimer(hart, a0)
            x[10] = 0
            return .handled
        case 0x01:
            m.consoleWrite([UInt8(truncatingIfNeeded: a0)])
            x[10] = 0
            return .handled
        case 0x02:
            if let b = m.withDevices({ m.consoleReadByte() }) { x[10] = UInt64(b) } else { x[10] = UInt64.max }
            return .handled
        case 0x03:
            hart.s.pointee.mip &= ~IRQ.SSIP
            x[10] = 0
            return .handled
        case 0x04:
            // Legacy send_ipi: a0 points to a hart mask in guest memory.
            var mask: UInt64 = 1
            if a0 != 0, let pa = hart.probeTranslate(a0) { mask = m.bus.read64(pa) }
            for t in targets(m, mask, 0) ?? [] { t.sendIPI() }
            x[10] = 0
            return .handled
        case 0x05:
            remoteFence(hart, m.harts, Hart.reqFenceI)
            x[10] = 0
            return .handled
        case 0x06, 0x07:
            remoteFence(hart, m.harts, Hart.reqFlushTLB)
            x[10] = 0
            return .handled
        case 0x08:
            m.requestPowerOff()
            x[10] = 0
            return .handled

        // ---- Base
        case SBI.extBase:
            switch fid {
            case 0: value = 0x0200_0000           // spec v2.0
            case 1: value = 0x5357                 // implementation id ("SW")
            case 2: value = 0x0001_0000
            case 3:
                switch a0 {
                case 0x00...0x08, SBI.extBase, SBI.extTime, SBI.extIPI, SBI.extRFence, SBI.extHSM, SBI.extSRST, SBI.extDBCN:
                    value = 1
                default:
                    value = 0
                }
            case 4, 5, 6: value = 0
            default: err = SBI.errNotSupported
            }

        // ---- Timer
        case SBI.extTime:
            if fid == 0 { setTimer(hart, a0) } else { err = SBI.errNotSupported }

        // ---- IPI
        case SBI.extIPI:
            if fid == 0 {
                if let ts = targets(m, a0, a1) {
                    for t in ts { t.sendIPI() }
                } else { err = SBI.errInvalidParam }
            } else { err = SBI.errNotSupported }

        // ---- Remote fences
        case SBI.extRFence:
            if let ts = targets(m, a0, a1) {
                switch fid {
                case 0: remoteFence(hart, ts, Hart.reqFenceI)
                case 1, 2: remoteFence(hart, ts, Hart.reqFlushTLB)
                default: err = SBI.errNotSupported
                }
            } else { err = SBI.errInvalidParam }

        // ---- Hart state management
        case SBI.extHSM:
            switch fid {
            case 0: // hart_start(hartid, start_addr, opaque)
                if a0 >= UInt64(m.harts.count) {
                    err = SBI.errInvalidParam
                } else {
                    let t = m.harts[Int(a0)]
                    if t.runState != HartRunState.stopped {
                        err = SBI.errAlreadyAvailable
                    } else {
                        t.s.pointee.startAddr = a1
                        t.s.pointee.startOpaque = a2
                        if t.changeRunState(from: HartRunState.stopped, to: HartRunState.startPending) {
                            t.waiter.wake()
                        } else {
                            err = SBI.errAlreadyAvailable
                        }
                    }
                }
            case 1: // hart_stop: the boot hart keeps running the devices
                if hart.index == 0 {
                    err = SBI.errFailed
                } else {
                    hart.runState = HartRunState.stopped
                    hart.s.pointee.breakBatch = true
                }
            case 2: // hart_get_status
                if a0 < UInt64(m.harts.count) {
                    let st = m.harts[Int(a0)].runState
                    value = st == HartRunState.startPending ? 2 : st
                } else { err = SBI.errInvalidParam }
            case 3:
                // Retentive suspend behaves like WFI.
                if a0 & 0x8000_0000 == 0 {
                    hart.s.pointee.wfi = true
                } else { err = SBI.errNotSupported }
            default: err = SBI.errNotSupported
            }

        // ---- System reset
        case SBI.extSRST:
            if fid == 0 {
                switch a0 {
                case 0: m.requestPowerOff()
                case 1, 2: m.requestReboot()
                default: err = SBI.errInvalidParam
                }
                // The boot hart carries out the request; others stop right away.
                if err == SBI.success && hart.index != 0 {
                    hart.runState = HartRunState.stopped
                    hart.s.pointee.breakBatch = true
                }
            } else { err = SBI.errNotSupported }

        // ---- Debug console
        case SBI.extDBCN:
            switch fid {
            case 0: // write
                let n = Int(min(a0, 65536))
                let pa = a1 | (a2 << 32)
                if let bytes = m.bus.readData(pa, n) {
                    m.consoleWrite(bytes)
                    value = UInt64(n)
                } else { err = SBI.errInvalidParam }
            case 1: // read
                let n = Int(min(a0, 4096))
                let pa = a1 | (a2 << 32)
                var got = [UInt8]()
                m.withDevices {
                    while got.count < n, let b = m.consoleReadByte() { got.append(b) }
                }
                if !got.isEmpty { m.bus.writeData(pa, got) }
                value = UInt64(got.count)
            case 2:
                m.consoleWrite([UInt8(truncatingIfNeeded: a0)])
            default:
                err = SBI.errNotSupported
            }

        default:
            err = SBI.errNotSupported
        }
        x[10] = UInt64(bitPattern: err)
        x[11] = value
        return .handled
    }
}
