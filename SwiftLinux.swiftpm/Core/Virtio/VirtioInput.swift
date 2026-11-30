// VirtioInput.swift
// virtio-input keyboard and absolute pointer (tablet) for the graphical display.

import Foundation

public final class VirtioInput: VirtioBackend {
    public enum Kind { case keyboard, tablet }

    public let deviceID: UInt32 = 18
    public weak var transport: VirtioMMIO?
    public let kind: Kind
    private var select: UInt8 = 0
    private var subsel: UInt8 = 0
    private var pending: [(UInt16, UInt16, UInt32)] = []

    static let EV_SYN: UInt16 = 0, EV_KEY: UInt16 = 1, EV_REL: UInt16 = 2, EV_ABS: UInt16 = 3, EV_REP: UInt16 = 0x14
    public static let BTN_LEFT: UInt16 = 0x110, BTN_RIGHT: UInt16 = 0x111, BTN_MIDDLE: UInt16 = 0x112
    static let BTN_TOUCH: UInt16 = 0x14A
    public static let absMax: UInt32 = 32767

    public init(kind: Kind) { self.kind = kind }

    public var deviceFeatures: UInt64 { return 0 }
    public var queueMaxSizes: [Int] { return [64, 64] }

    public var isReady: Bool { return transport?.isDriverOK ?? false }

    private func configData() -> [UInt8] {
        switch select {
        case 0x01: // ID_NAME
            return Array((kind == .keyboard ? "SwiftVM Keyboard" : "SwiftVM Tablet").utf8)
        case 0x02:
            return Array("swiftvm-\(kind == .keyboard ? "kbd" : "tablet")".utf8)
        case 0x03: // DEVIDS: bustype, vendor, product, version
            return [0x06, 0x00, 0xF4, 0x1A, kind == .keyboard ? 0x01 : 0x03, 0x00, 0x01, 0x00]
        case 0x10: // PROP_BITS
            return []
        case 0x11: // EV_BITS
            var bm = [UInt8](repeating: 0, count: 128)
            func set(_ bit: Int) { if bit / 8 < bm.count { bm[bit / 8] |= UInt8(1 << (bit % 8)) } }
            switch (kind, UInt16(subsel)) {
            case (.keyboard, VirtioInput.EV_KEY):
                for k in 1..<256 { set(k) }
            case (.keyboard, VirtioInput.EV_REP):
                return [0x03]
            case (.tablet, VirtioInput.EV_KEY):
                set(Int(VirtioInput.BTN_LEFT)); set(Int(VirtioInput.BTN_RIGHT)); set(Int(VirtioInput.BTN_MIDDLE))
            case (.tablet, VirtioInput.EV_ABS):
                set(0); set(1)
            case (.tablet, VirtioInput.EV_REL):
                set(8)  // REL_WHEEL
            default:
                return []
            }
            var n = bm.count
            while n > 0 && bm[n - 1] == 0 { n -= 1 }
            return Array(bm[0..<n])
        case 0x12: // ABS_INFO
            if kind == .tablet && subsel <= 1 {
                var b = [UInt8]()
                b += DevicePath.le32(0)
                b += DevicePath.le32(VirtioInput.absMax)
                b += DevicePath.le32(0)
                b += DevicePath.le32(0)
                b += DevicePath.le32(0)
                return b
            }
            return []
        default:
            return []
        }
    }

    public func configRead(_ offset: Int, _ size: Int) -> UInt64 {
        let data = configData()
        var cfg = [UInt8](repeating: 0, count: 136)
        cfg[0] = select
        cfg[1] = subsel
        cfg[2] = UInt8(min(data.count, 128))
        for i in 0..<min(data.count, 128) { cfg[8 + i] = data[i] }
        var v: UInt64 = 0
        for i in 0..<size where offset + i < cfg.count { v |= UInt64(cfg[offset + i]) << (8 * UInt64(i)) }
        return v
    }

    public func configWrite(_ offset: Int, _ size: Int, _ value: UInt64) {
        if offset == 0 { select = UInt8(truncatingIfNeeded: value); if size > 1 { subsel = UInt8(truncatingIfNeeded: value >> 8) } }
        if offset == 1 { subsel = UInt8(truncatingIfNeeded: value) }
    }

    public func reset() {
        pending.removeAll()
        select = 0
        subsel = 0
    }

    public func queueNotify(_ q: Int) {
        guard let t = transport else { return }
        if q == 1 {
            // status queue (LEDs): consume and ignore
            let sq = t.queues[1]
            var any = false
            while let c = sq.pop() { sq.push(c, written: 0); any = true }
            if any { t.notifyUsed(1) }
            return
        }
        flush()
    }

    func flush() {
        guard let t = transport, t.isDriverOK, !pending.isEmpty else { return }
        let q = t.queues[0]
        var any = false
        while !pending.isEmpty, let chain = q.pop() {
            let (type, code, value) = pending.removeFirst()
            var e = [UInt8](repeating: 0, count: 8)
            e[0] = UInt8(type & 0xFF); e[1] = UInt8(type >> 8)
            e[2] = UInt8(code & 0xFF); e[3] = UInt8(code >> 8)
            e[4] = UInt8(value & 0xFF); e[5] = UInt8((value >> 8) & 0xFF); e[6] = UInt8((value >> 16) & 0xFF); e[7] = UInt8(value >> 24)
            let n = q.write(chain, e)
            q.push(chain, written: n)
            any = true
        }
        if any { t.notifyUsed(0) }
    }

    func queue(_ type: UInt16, _ code: UInt16, _ value: UInt32) {
        if pending.count > 4096 { pending.removeFirst(1024) }
        pending.append((type, code, value))
    }

    // MARK: - Host API (call on the emulator thread)

    public func key(_ code: UInt16, down: Bool) {
        queue(VirtioInput.EV_KEY, code, down ? 1 : 0)
        queue(VirtioInput.EV_SYN, 0, 0)
        flush()
    }

    /// Absolute pointer position, x/y in 0...1.
    public func pointer(x: Double, y: Double) {
        let xv = UInt32(max(0, min(1, x)) * Double(VirtioInput.absMax))
        let yv = UInt32(max(0, min(1, y)) * Double(VirtioInput.absMax))
        queue(VirtioInput.EV_ABS, 0, xv)
        queue(VirtioInput.EV_ABS, 1, yv)
        queue(VirtioInput.EV_SYN, 0, 0)
        flush()
    }

    public func button(_ code: UInt16, down: Bool) {
        queue(VirtioInput.EV_KEY, code, down ? 1 : 0)
        queue(VirtioInput.EV_SYN, 0, 0)
        flush()
    }

    public func wheel(_ delta: Int32) {
        queue(VirtioInput.EV_REL, 8, UInt32(bitPattern: delta))
        queue(VirtioInput.EV_SYN, 0, 0)
        flush()
    }
}

/// Keyboard code conversion helpers (USB HID usage -> Linux input key codes).
public enum KeyCodes {
    public static let hidToLinux: [UInt16] = {
        var t = [UInt16](repeating: 0, count: 256)
        let letters: [UInt16] = [30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44]
        for i in 0..<26 { t[0x04 + i] = letters[i] }
        for i in 0..<10 { t[0x1E + i] = UInt16(2 + i) }
        let rest: [(Int, UInt16)] = [
            (0x28, 28), (0x29, 1), (0x2A, 14), (0x2B, 15), (0x2C, 57), (0x2D, 12), (0x2E, 13), (0x2F, 26),
            (0x30, 27), (0x31, 43), (0x32, 43), (0x33, 39), (0x34, 40), (0x35, 41), (0x36, 51), (0x37, 52),
            (0x38, 53), (0x39, 58), (0x3A, 59), (0x3B, 60), (0x3C, 61), (0x3D, 62), (0x3E, 63), (0x3F, 64),
            (0x40, 65), (0x41, 66), (0x42, 67), (0x43, 68), (0x44, 87), (0x45, 88), (0x46, 99), (0x47, 70),
            (0x48, 119), (0x49, 110), (0x4A, 102), (0x4B, 104), (0x4C, 111), (0x4D, 107), (0x4E, 109),
            (0x4F, 106), (0x50, 105), (0x51, 108), (0x52, 103), (0x53, 69), (0x54, 98), (0x55, 55), (0x56, 74),
            (0x57, 78), (0x58, 96), (0x59, 79), (0x5A, 80), (0x5B, 81), (0x5C, 75), (0x5D, 76), (0x5E, 77),
            (0x5F, 71), (0x60, 72), (0x61, 73), (0x62, 82), (0x63, 83), (0x64, 86), (0x65, 127),
            (0x87, 89), (0x88, 93), (0x89, 124), (0x8A, 92), (0x8B, 94), (0x90, 122), (0x91, 123),
            (0xE0, 29), (0xE1, 42), (0xE2, 56), (0xE3, 125), (0xE4, 97), (0xE5, 54), (0xE6, 100), (0xE7, 126),
        ]
        for (h, l) in rest { t[h] = l }
        return t
    }()

    public static let leftShift: UInt16 = 42
    public static let leftCtrl: UInt16 = 29

    /// US-layout key for an ASCII character: (keycode, needsShift).
    public static func forCharacter(_ c: UInt8) -> (UInt16, Bool)? {
        switch c {
        case 0x61...0x7A: return (hidToLinux[0x04 + Int(c - 0x61)], false)
        case 0x41...0x5A: return (hidToLinux[0x04 + Int(c - 0x41)], true)
        case 0x31...0x39: return (UInt16(2 + Int(c - 0x31)), false)
        case 0x30: return (11, false)
        case 0x20: return (57, false)
        case 0x0A, 0x0D: return (28, false)
        case 0x09: return (15, false)
        case 0x08, 0x7F: return (14, false)
        case 0x1B: return (1, false)
        default: break
        }
        let table: [UInt8: (UInt16, Bool)] = [
            0x21: (2, true), 0x40: (3, true), 0x23: (4, true), 0x24: (5, true), 0x25: (6, true), 0x5E: (7, true),
            0x26: (8, true), 0x2A: (9, true), 0x28: (10, true), 0x29: (11, true), 0x2D: (12, false), 0x5F: (12, true),
            0x3D: (13, false), 0x2B: (13, true), 0x5B: (26, false), 0x7B: (26, true), 0x5D: (27, false), 0x7D: (27, true),
            0x5C: (43, false), 0x7C: (43, true), 0x3B: (39, false), 0x3A: (39, true), 0x27: (40, false), 0x22: (40, true),
            0x60: (41, false), 0x7E: (41, true), 0x2C: (51, false), 0x3C: (51, true), 0x2E: (52, false), 0x3E: (52, true),
            0x2F: (53, false), 0x3F: (53, true),
        ]
        return table[c]
    }
}
