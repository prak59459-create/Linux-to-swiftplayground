// SimpleDevices.swift
// CLINT (machine timer / software interrupt), Goldfish RTC and the SiFive
// test device used for power-off and reboot.

import Foundation

/// Core Local Interruptor: msip, mtimecmp and mtime for hart 0.
public final class CLINT: MMIODevice {
    public var msip: UInt32 = 0
    public var mtimecmp: UInt64 = UInt64.max
    public var timeSource: () -> UInt64 = { 0 }
    public var timeWriter: ((UInt64) -> Void)?
    /// Called when msip or mtimecmp changed.
    public var changed: (() -> Void)?

    public init() {}

    public func reset() {
        msip = 0
        mtimecmp = UInt64.max
    }

    public func mmioRead(_ offset: UInt64, _ size: Int) -> UInt64 {
        switch offset {
        case 0x0000: return UInt64(msip)
        case 0x4000: return size == 8 ? mtimecmp : mtimecmp & 0xFFFF_FFFF
        case 0x4004: return mtimecmp >> 32
        case 0xBFF8:
            let t = timeSource()
            return size == 8 ? t : t & 0xFFFF_FFFF
        case 0xBFFC: return timeSource() >> 32
        default: return 0
        }
    }

    public func mmioWrite(_ offset: UInt64, _ size: Int, _ value: UInt64) {
        switch offset {
        case 0x0000: msip = UInt32(value & 1)
        case 0x4000:
            if size == 8 { mtimecmp = value } else { mtimecmp = (mtimecmp & 0xFFFF_FFFF_0000_0000) | (value & 0xFFFF_FFFF) }
        case 0x4004:
            mtimecmp = (mtimecmp & 0xFFFF_FFFF) | ((value & 0xFFFF_FFFF) << 32)
        case 0xBFF8:
            if size == 8 { timeWriter?(value) }
        default: break
        }
        changed?()
    }
}

/// Google Goldfish real-time clock (nanoseconds since the Unix epoch).
public final class GoldfishRTC: MMIODevice {
    private var offsetNs: Int64 = 0
    private var latchedHigh: UInt32 = 0
    private var alarm: UInt64 = 0
    private var irqEnabled = false
    private var alarmPending = false
    public var irq: ((Bool) -> Void)?

    public init() {}

    public func nowNs() -> UInt64 {
        var tv = timeval()
        gettimeofday(&tv, nil)
        let ns = Int64(tv.tv_sec) * 1_000_000_000 + Int64(tv.tv_usec) * 1000
        return UInt64(bitPattern: ns &+ offsetNs)
    }

    public func mmioRead(_ offset: UInt64, _ size: Int) -> UInt64 {
        switch offset {
        case 0x00:
            let t = nowNs()
            latchedHigh = UInt32(truncatingIfNeeded: t >> 32)
            return t & 0xFFFF_FFFF
        case 0x04: return UInt64(latchedHigh)
        case 0x08: return alarm & 0xFFFF_FFFF
        case 0x0C: return alarm >> 32
        case 0x10: return irqEnabled ? 1 : 0
        case 0x18: return alarmPending ? 1 : 0
        default: return 0
        }
    }

    private var pendingLow: UInt32 = 0

    /// Set the wall clock (nanoseconds since the epoch).
    public func setTime(ns: UInt64) {
        var tv = timeval()
        gettimeofday(&tv, nil)
        let host = Int64(tv.tv_sec) * 1_000_000_000 + Int64(tv.tv_usec) * 1000
        offsetNs = Int64(bitPattern: ns) &- host
    }

    public func mmioWrite(_ offset: UInt64, _ size: Int, _ value: UInt64) {
        switch offset {
        case 0x00:
            pendingLow = UInt32(truncatingIfNeeded: value)
        case 0x04:
            let target = (UInt64(value & 0xFFFF_FFFF) << 32) | UInt64(pendingLow)
            var tv = timeval()
            gettimeofday(&tv, nil)
            let host = Int64(tv.tv_sec) * 1_000_000_000 + Int64(tv.tv_usec) * 1000
            offsetNs = Int64(bitPattern: target) &- host
        case 0x08:
            alarm = (alarm & 0xFFFF_FFFF_0000_0000) | (value & 0xFFFF_FFFF)
        case 0x0C:
            alarm = (alarm & 0xFFFF_FFFF) | ((value & 0xFFFF_FFFF) << 32)
        case 0x10:
            irqEnabled = (value & 1) != 0
        case 0x14:
            alarmPending = false
            irq?(false)
        case 0x1C:
            alarmPending = false
            irq?(false)
        default: break
        }
    }
}

/// SiFive test finisher: 0x5555 = power off, 0x7777 = reset, 0x3333 = fail.
public final class SiFiveTest: MMIODevice {
    public var onPowerOff: (() -> Void)?
    public var onReset: (() -> Void)?

    public init() {}

    public func mmioRead(_ offset: UInt64, _ size: Int) -> UInt64 { return 0 }

    public func mmioWrite(_ offset: UInt64, _ size: Int, _ value: UInt64) {
        guard offset == 0 else { return }
        switch value & 0xFFFF {
        case 0x5555, 0x3333: onPowerOff?()
        case 0x7777: onReset?()
        default: break
        }
    }
}
