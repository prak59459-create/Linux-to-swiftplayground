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
            if let b = m.consoleReadByte() { x[10] = UInt64(b) } else { x[10] = UInt64.max }
            return .handled
        case 0x03:
            hart.s.pointee.mip &= ~IRQ.SSIP
            x[10] = 0
            return .handled
        case 0x04:
            hart.s.pointee.mip |= IRQ.SSIP
            x[10] = 0
            return .handled
        case 0x05:
            x[10] = 0
            return .handled
        case 0x06, 0x07:
            hart.flushTLB()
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

        // ---- IPI (single hart: only hart 0 can be targeted)
        case SBI.extIPI:
            if fid == 0 {
                let mask = a0, base = a1
                if base == UInt64.max || (base == 0 && (mask & 1) != 0) {
                    hart.s.pointee.mip |= IRQ.SSIP
                    hart.s.pointee.breakBatch = true
                }
            } else { err = SBI.errNotSupported }

        // ---- Remote fences
        case SBI.extRFence:
            switch fid {
            case 0: hart.flushDecodedCode()          // remote FENCE.I
            case 1, 2: hart.flushTLB()
            default: err = SBI.errNotSupported
            }

        // ---- Hart state management
        case SBI.extHSM:
            switch fid {
            case 0: err = a0 == 0 ? SBI.errAlreadyAvailable : SBI.errInvalidParam
            case 1: err = SBI.errFailed
            case 2: if a0 == 0 { value = 0 } else { err = SBI.errInvalidParam }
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
                while got.count < n, let b = m.consoleReadByte() { got.append(b) }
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
