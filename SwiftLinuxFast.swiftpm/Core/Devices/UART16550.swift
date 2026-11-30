// UART16550.swift
// NS16550A compatible serial port (the guest console, ttyS0).

import Foundation

public final class UART16550: MMIODevice {
    // Registers
    private var ier: UInt8 = 0
    private var lcr: UInt8 = 0
    private var mcr: UInt8 = 0
    private var scr: UInt8 = 0
    private var dll: UInt8 = 1
    private var dlm: UInt8 = 0
    private var fcr: UInt8 = 0
    private var thrInterruptPending = false
    private var rxFifo = [UInt8]()
    private var rxHead = 0

    /// Interrupt line callback (level).
    public var irq: ((Bool) -> Void)?
    /// Bytes written by the guest.
    public var output: ((UInt8) -> Void)?

    private var irqLevel = false

    public init() {}

    public func reset() {
        ier = 0; lcr = 0; mcr = 0; scr = 0; dll = 1; dlm = 0; fcr = 0
        thrInterruptPending = false
        rxFifo.removeAll(); rxHead = 0
        updateIRQ()
    }

    /// Number of bytes waiting to be read by the guest.
    public var rxCount: Int { return rxFifo.count - rxHead }

    /// Queue input from the host (keyboard).
    public func receive(_ bytes: [UInt8]) {
        if rxHead > 4096 {
            rxFifo.removeFirst(rxHead)
            rxHead = 0
        }
        rxFifo.append(contentsOf: bytes)
        updateIRQ()
    }

    /// Remove and return all buffered input (used by firmware console).
    public func drainInput() -> [UInt8] {
        if rxCount == 0 { return [] }
        let out = Array(rxFifo[rxHead...])
        rxFifo.removeAll(keepingCapacity: true)
        rxHead = 0
        updateIRQ()
        return out
    }

    /// Whether the receive buffer can accept more host input without growing large.
    public var canAcceptInput: Bool { return rxCount < 256 }

    private var lsr: UInt8 {
        var v: UInt8 = 0x60   // THRE | TEMT: transmitter always empty
        if rxCount > 0 { v |= 0x01 }
        return v
    }

    private var iir: UInt8 {
        let fifoBits: UInt8 = (fcr & 1) != 0 ? 0xC0 : 0x00
        if (ier & 0x01) != 0 && rxCount > 0 { return fifoBits | 0x04 }
        if (ier & 0x02) != 0 && thrInterruptPending { return fifoBits | 0x02 }
        return fifoBits | 0x01
    }

    private func updateIRQ() {
        let level = (iir & 0x01) == 0
        if level != irqLevel {
            irqLevel = level
            irq?(level)
        }
    }

    public func mmioRead(_ offset: UInt64, _ size: Int) -> UInt64 {
        let dlab = (lcr & 0x80) != 0
        var v: UInt8 = 0
        switch offset {
        case 0:
            if dlab { v = dll } else {
                if rxCount > 0 {
                    v = rxFifo[rxHead]
                    rxHead += 1
                    if rxHead == rxFifo.count { rxFifo.removeAll(keepingCapacity: true); rxHead = 0 }
                }
            }
        case 1:
            v = dlab ? dlm : ier
        case 2:
            v = iir
            if (v & 0x0F) == 0x02 { thrInterruptPending = false }
        case 3: v = lcr
        case 4: v = mcr
        case 5: v = lsr
        case 6:
            // MSR: report CTS, DSR, DCD (and loopback mapping)
            if (mcr & 0x10) != 0 {
                // loopback: RTS->CTS, DTR->DSR, OUT1->RI, OUT2->DCD
                let cts: UInt8 = (mcr & 0x02) << 3
                let dsr: UInt8 = (mcr & 0x01) << 5
                let ri: UInt8 = (mcr & 0x04) << 4
                let dcd: UInt8 = (mcr & 0x08) << 4
                v = cts | dsr | ri | dcd
            } else {
                v = 0xB0
            }
        case 7: v = scr
        default: v = 0
        }
        updateIRQ()
        return UInt64(v)
    }

    public func mmioWrite(_ offset: UInt64, _ size: Int, _ value: UInt64) {
        let b = UInt8(truncatingIfNeeded: value)
        let dlab = (lcr & 0x80) != 0
        switch offset {
        case 0:
            if dlab { dll = b } else {
                if (mcr & 0x10) != 0 {
                    rxFifo.append(b)   // loopback
                } else {
                    output?(b)
                }
                thrInterruptPending = true
            }
        case 1:
            if dlab { dlm = b } else {
                let old = ier
                ier = b & 0x0F
                if (ier & 0x02) != 0 && (old & 0x02) == 0 { thrInterruptPending = true }
            }
        case 2:
            fcr = b
            if (b & 0x02) != 0 { rxFifo.removeAll(); rxHead = 0 }
        case 3: lcr = b
        case 4: mcr = b & 0x1F
        case 7: scr = b
        default: break
        }
        updateIRQ()
    }
}
