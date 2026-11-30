// EFIConsole.swift
// Simple Text Input/Output protocols on top of the serial terminal, and the
// Graphics Output Protocol on top of the framebuffer.

import Foundation

public struct EFIKey: Equatable {
    public var scan: UInt16
    public var char: UInt16
    public init(scan: UInt16, char: UInt16) { self.scan = scan; self.char = char }
}

public final class EFIConsole {
    unowned let fw: UEFIFirmware
    var conIn: UInt64 = 0
    var conInEx: UInt64 = 0
    var conOut: UInt64 = 0
    var modeStruct: UInt64 = 0
    var handle: UInt64 = 0
    var keyEvent: UInt64 = 0
    var keyEventEx: UInt64 = 0
    var keys: [EFIKey] = []
    var pending: [UInt8] = []
    var col = 0
    var row = 0
    let cols = 80
    let rows = 25
    var attribute: UInt64 = 0x07

    init(firmware: UEFIFirmware) {
        fw = firmware
    }

    var keyAvailable: Bool {
        pumpInput()
        return !keys.isEmpty
    }

    func install() {
        // Text input
        conIn = fw.alloc(24)
        fw.bus.write64(conIn, fw.gate { [unowned self] h in self.keys.removeAll(); self.fw.ret(h, EFIStatus.success) })
        fw.bus.write64(conIn + 8, fw.gate { [unowned self] h in self.readKey(h, ex: false) })
        keyEvent = fw.createEvent(type: UEFIFirmware.evtNotifyWait)
        fw.events[keyEvent]?.isKeyEvent = true
        fw.bus.write64(conIn + 16, keyEvent)

        // Text input ex
        conInEx = fw.alloc(48)
        fw.bus.write64(conInEx, fw.gate { [unowned self] h in self.keys.removeAll(); self.fw.ret(h, EFIStatus.success) })
        fw.bus.write64(conInEx + 8, fw.gate { [unowned self] h in self.readKey(h, ex: true) })
        keyEventEx = fw.createEvent(type: UEFIFirmware.evtNotifyWait)
        fw.events[keyEventEx]?.isKeyEvent = true
        fw.bus.write64(conInEx + 16, keyEventEx)
        let ok = fw.gate { [unowned self] h in self.fw.ret(h, EFIStatus.success) }
        fw.bus.write64(conInEx + 24, ok)  // SetState
        fw.bus.write64(conInEx + 32, fw.gate { [unowned self] h in
            self.fw.w64(h.x[13], 0x7E30_0000_0000)
            self.fw.ret(h, EFIStatus.success)
        })                                 // RegisterKeyNotify
        fw.bus.write64(conInEx + 40, ok)  // UnregisterKeyNotify

        // Text output
        conOut = fw.alloc(80)
        modeStruct = fw.alloc(24)
        let fns: [(Hart) -> Void] = [
            { [unowned self] h in self.clear(); self.fw.ret(h, EFIStatus.success) },     // Reset
            { [unowned self] h in self.outputString(h) },                                // OutputString
            { [unowned self] h in self.fw.ret(h, EFIStatus.success) },                   // TestString
            { [unowned self] h in self.queryMode(h) },                                   // QueryMode
            { [unowned self] h in
                if h.x[11] == 0 { self.clear(); self.fw.ret(h, EFIStatus.success) } else { self.fw.ret(h, EFIStatus.unsupported) }
            },                                                                            // SetMode
            { [unowned self] h in self.setAttribute(h.x[11]); self.fw.ret(h, EFIStatus.success) },
            { [unowned self] h in self.clear(); self.fw.ret(h, EFIStatus.success) },     // ClearScreen
            { [unowned self] h in self.setCursor(Int(h.x[11]), Int(h.x[12])); self.fw.ret(h, EFIStatus.success) },
            { [unowned self] h in
                self.emit(h.x[11] != 0 ? "\u{1B}[?25h" : "\u{1B}[?25l")
                self.fw.bus.write8(self.modeStruct + 20, h.x[11] != 0 ? 1 : 0)
                self.fw.ret(h, EFIStatus.success)
            },                                                                            // EnableCursor
        ]
        for (i, f) in fns.enumerated() { fw.bus.write64(conOut + UInt64(8 * i), fw.gate(f)) }
        fw.bus.write64(conOut + 72, modeStruct)
        fw.bus.write32(modeStruct, 1)       // MaxMode
        fw.bus.write32(modeStruct + 4, 0)   // Mode
        fw.bus.write32(modeStruct + 8, 0x07)
        fw.bus.write8(modeStruct + 20, 1)

        let hd = fw.newHandle()
        fw.install(hd, .simpleTextIn, conIn)
        fw.install(hd, .simpleTextInEx, conInEx)
        fw.install(hd, .simpleTextOut, conOut)
        fw.install(hd, .devicePath, fw.allocBytes(DevicePath.vendorHW(EFIGUID("d3b36f2c-d551-11d4-9a46-0090273fc14d"), []) + DevicePath.end))
        handle = hd.id
        let st = fw.systemTable
        fw.bus.write64(st + 40, hd.id)
        fw.bus.write64(st + 48, conIn)
        fw.bus.write64(st + 56, hd.id)
        fw.bus.write64(st + 64, conOut)
        fw.bus.write64(st + 72, hd.id)
        fw.bus.write64(st + 80, conOut)
        fw.updateSystemTableCRC()
    }

    // MARK: - Output

    func emit(_ s: String) {
        let bytes: [UInt8] = Array(s.utf8)
        fw.machine?.consoleWrite(bytes)
    }

    func syncMode() {
        fw.bus.write32(modeStruct + 8, UInt32(attribute))
        fw.bus.write32(modeStruct + 12, UInt32(col))
        fw.bus.write32(modeStruct + 16, UInt32(row))
    }

    func clear() {
        emit("\u{1B}[0m\u{1B}[2J\u{1B}[H")
        applyAttribute()
        col = 0; row = 0
        syncMode()
    }

    func setCursor(_ c: Int, _ r: Int) {
        col = min(max(c, 0), cols - 1)
        row = min(max(r, 0), rows - 1)
        emit("\u{1B}[\(row + 1);\(col + 1)H")
        syncMode()
    }

    static let ansiMap = [0, 4, 2, 6, 1, 5, 3, 7]

    func applyAttribute() {
        let fg = Int(attribute & 0xF)
        let bg = Int((attribute >> 4) & 0x7)
        let fgCode = (fg >= 8 ? 90 : 30) + EFIConsole.ansiMap[fg & 7]
        let bgCode = 40 + EFIConsole.ansiMap[bg]
        emit("\u{1B}[0;\(fgCode);\(bgCode)m")
    }

    func setAttribute(_ a: UInt64) {
        attribute = a & 0x7F
        applyAttribute()
        syncMode()
    }

    func outputString(_ h: Hart) {
        let s = fw.readUCS2(h.x[11], max: 8192)
        var out = ""
        for ch in s.unicodeScalars {
            switch ch.value {
            case 0x0D: col = 0; out.unicodeScalars.append(ch)
            case 0x0A: row = min(row + 1, rows - 1); out.unicodeScalars.append(ch)
            case 0x08: if col > 0 { col -= 1 }; out.unicodeScalars.append(ch)
            default:
                col += 1
                if col >= cols { col = 0; row = min(row + 1, rows - 1) }
                out.unicodeScalars.append(ch)
            }
        }
        emit(out)
        syncMode()
        fw.ret(h, EFIStatus.success)
    }

    func queryMode(_ h: Hart) {
        if h.x[11] != 0 { fw.ret(h, EFIStatus.unsupported); return }
        fw.w64(h.x[12], UInt64(cols))
        fw.w64(h.x[13], UInt64(rows))
        fw.ret(h, EFIStatus.success)
    }

    // MARK: - Input

    /// Move bytes typed by the user into the key queue.
    func pumpInput() {
        guard let m = fw.machine else { return }
        let bytes = m.takeConsoleInput()
        if !bytes.isEmpty { pending += bytes }
        parsePending(final: true)
    }

    func parsePending(final: Bool) {
        while !pending.isEmpty {
            let b = pending[0]
            if b == 0x1B {
                if pending.count == 1 {
                    keys.append(EFIKey(scan: 0x17, char: 0))
                    pending.removeFirst()
                    continue
                }
                if let (key, len) = parseEscape(pending) {
                    if let k = key { keys.append(k) }
                    pending.removeFirst(len)
                    continue
                }
                // incomplete or unknown sequence: treat ESC as a key
                keys.append(EFIKey(scan: 0x17, char: 0))
                pending.removeFirst()
                continue
            }
            if b == 0x7F || b == 0x08 { keys.append(EFIKey(scan: 0, char: 0x08)); pending.removeFirst(); continue }
            if b == 0x0A || b == 0x0D { keys.append(EFIKey(scan: 0, char: 0x0D)); pending.removeFirst(); continue }
            if b < 0x80 { keys.append(EFIKey(scan: 0, char: UInt16(b))); pending.removeFirst(); continue }
            // UTF-8 multi-byte
            let len = b >= 0xF0 ? 4 : (b >= 0xE0 ? 3 : 2)
            if pending.count < len { if final { pending.removeFirst() }; break }
            let s = String(decoding: pending.prefix(len), as: UTF8.self)
            pending.removeFirst(len)
            if let u = s.utf16.first { keys.append(EFIKey(scan: 0, char: u)) }
        }
    }

    func parseEscape(_ p: [UInt8]) -> (EFIKey?, Int)? {
        guard p.count >= 2 else { return nil }
        if p[1] == 0x4F, p.count >= 3 { // SS3
            switch p[2] {
            case 0x50: return (EFIKey(scan: 0x0B, char: 0), 3)
            case 0x51: return (EFIKey(scan: 0x0C, char: 0), 3)
            case 0x52: return (EFIKey(scan: 0x0D, char: 0), 3)
            case 0x53: return (EFIKey(scan: 0x0E, char: 0), 3)
            case 0x48: return (EFIKey(scan: 0x05, char: 0), 3)
            case 0x46: return (EFIKey(scan: 0x06, char: 0), 3)
            case 0x41: return (EFIKey(scan: 0x01, char: 0), 3)
            case 0x42: return (EFIKey(scan: 0x02, char: 0), 3)
            case 0x43: return (EFIKey(scan: 0x03, char: 0), 3)
            case 0x44: return (EFIKey(scan: 0x04, char: 0), 3)
            default: return (nil, 3)
            }
        }
        guard p[1] == 0x5B else { return nil }
        var i = 2
        var num = 0
        while i < p.count, p[i] >= 0x30 && p[i] <= 0x39 { num = num * 10 + Int(p[i] - 0x30); i += 1 }
        while i < p.count, p[i] == 0x3B || (p[i] >= 0x30 && p[i] <= 0x39) { i += 1 }  // modifiers
        guard i < p.count else { return nil }
        let fin = p[i]
        let len = i + 1
        switch fin {
        case 0x41: return (EFIKey(scan: 0x01, char: 0), len)
        case 0x42: return (EFIKey(scan: 0x02, char: 0), len)
        case 0x43: return (EFIKey(scan: 0x03, char: 0), len)
        case 0x44: return (EFIKey(scan: 0x04, char: 0), len)
        case 0x48: return (EFIKey(scan: 0x05, char: 0), len)
        case 0x46: return (EFIKey(scan: 0x06, char: 0), len)
        case 0x7E:
            let map: [Int: UInt16] = [1: 0x05, 2: 0x07, 3: 0x08, 4: 0x06, 5: 0x09, 6: 0x0A, 7: 0x05, 8: 0x06,
                                      11: 0x0B, 12: 0x0C, 13: 0x0D, 14: 0x0E, 15: 0x0F, 17: 0x10, 18: 0x11,
                                      19: 0x12, 20: 0x13, 21: 0x14, 23: 0x15, 24: 0x16]
            if let s = map[num] { return (EFIKey(scan: s, char: 0), len) }
            return (nil, len)
        default:
            return (nil, len)
        }
    }

    func nextKey() -> EFIKey? {
        pumpInput()
        if keys.isEmpty { return nil }
        return keys.removeFirst()
    }

    /// Busy-polling detection: boot loaders often spin on ReadKeyStroke.
    private var emptyReads = 0
    private var emptyWindowStart: UInt64 = 0

    func readKey(_ h: Hart, ex: Bool) {
        guard let k = nextKey() else {
            if let e = fw.events[keyEvent] { e.signaled = false }
            if let e = fw.events[keyEventEx] { e.signaled = false }
            let now = Machine.monotonicNs()
            if now &- emptyWindowStart > 100_000_000 {
                emptyWindowStart = now
                emptyReads = 0
            }
            emptyReads += 1
            if emptyReads > 20 {
                // Throttle: sleep a little (woken early by input) instead of burning the CPU.
                fw.machine?.requestIdle(ms: 8)
            }
            fw.ret(h, EFIStatus.notReady)
            return
        }
        emptyReads = 0
        let p = h.x[11]
        fw.w16(p, k.scan)
        fw.w16(p + 2, k.char)
        if ex {
            fw.w32(p + 4, 0x8000_0000)   // shift state valid, no modifiers
            fw.w8(p + 8, 0x80)           // toggle state valid
        }
        if keys.isEmpty {
            if let e = fw.events[keyEvent] { e.signaled = false }
            if let e = fw.events[keyEventEx] { e.signaled = false }
        }
        fw.ret(h, EFIStatus.success)
    }
}

/// EFI_GRAPHICS_OUTPUT_PROTOCOL backed by the machine's framebuffer.
public final class EFIGraphicsOutput {
    unowned let fw: UEFIFirmware
    let width: Int
    let height: Int
    var proto: UInt64 = 0
    var mode: UInt64 = 0
    var info: UInt64 = 0

    init(firmware: UEFIFirmware, width: Int, height: Int) {
        fw = firmware
        self.width = width
        self.height = height
    }

    func install() {
        proto = fw.alloc(32)
        mode = fw.alloc(40)
        info = fw.alloc(36)
        fw.bus.write32(info, 0)
        fw.bus.write32(info + 4, UInt32(width))
        fw.bus.write32(info + 8, UInt32(height))
        fw.bus.write32(info + 12, 1)                 // PixelBlueGreenRedReserved8BitPerColor
        fw.bus.write32(info + 32, UInt32(width))
        fw.bus.write32(mode, 1)
        fw.bus.write32(mode + 4, 0)
        fw.bus.write64(mode + 8, info)
        fw.bus.write64(mode + 16, 36)
        fw.bus.write64(mode + 24, MemMap.fbBase)
        fw.bus.write64(mode + 32, UInt64(width * height * 4))
        fw.bus.write64(proto, fw.gate { [unowned self] h in
            // QueryMode(this, mode, *sizeOfInfo, **info)
            if h.x[11] != 0 { self.fw.ret(h, EFIStatus.invalidParameter); return }
            self.fw.w64(h.x[12], 36)
            let copy = self.fw.alloc(36)
            self.fw.bus.writeData(copy, self.fw.bus.readData(self.info, 36) ?? [])
            self.fw.w64(h.x[13], copy)
            self.fw.ret(h, EFIStatus.success)
        })
        fw.bus.write64(proto + 8, fw.gate { [unowned self] h in
            if h.x[11] != 0 { self.fw.ret(h, EFIStatus.unsupported); return }
            if let fb = self.fw.bus.hostPointer(MemMap.fbBase, length: UInt64(self.width * self.height * 4)) {
                memset(fb, 0, self.width * self.height * 4)
            }
            self.fw.ret(h, EFIStatus.success)
        })
        fw.bus.write64(proto + 16, fw.gate { [unowned self] h in self.blt(h) })
        fw.bus.write64(proto + 24, mode)
        let hd = fw.newHandle()
        fw.install(hd, .gop, proto)
        fw.install(hd, .devicePath, fw.allocBytes(DevicePath.vendorHW(EFIGUID("8a5f6a4c-2b1d-4e8e-9c3a-535756474f50"), []) + DevicePath.end))
    }

    func blt(_ h: Hart) {
        let buf = fw.arg(h, 1), op = fw.arg(h, 2)
        let lim: UInt64 = 1 << 16
        let args = (3...9).map { fw.arg(h, $0) }
        if args[0..<6].contains(where: { $0 > lim }) || args[6] > (1 << 24) {
            fw.ret(h, EFIStatus.invalidParameter); return
        }
        let sx = Int(args[0]), sy = Int(args[1]), dx = Int(args[2]), dy = Int(args[3])
        let w = Int(args[4]), hgt = Int(args[5])
        var delta = Int(args[6])
        if delta == 0 { delta = w * 4 }
        guard w > 0, hgt > 0, let fb = fw.bus.hostPointer(MemMap.fbBase, length: UInt64(width * height * 4)) else {
            fw.ret(h, EFIStatus.success); return
        }
        let pitch = width * 4
        switch op {
        case 0: // VideoFill
            guard dx + w <= width, dy + hgt <= height else { fw.ret(h, EFIStatus.invalidParameter); return }
            let px = fw.r32(buf)
            for y in 0..<hgt {
                let row = (fb + (dy + y) * pitch + dx * 4).assumingMemoryBound(to: UInt32.self)
                for x in 0..<w { row[x] = px }
            }
        case 1: // VideoToBltBuffer
            guard sx + w <= width, sy + hgt <= height else { fw.ret(h, EFIStatus.invalidParameter); return }
            for y in 0..<hgt {
                let src = fb + (sy + y) * pitch + sx * 4
                let bytes = [UInt8](UnsafeRawBufferPointer(start: src, count: w * 4))
                fw.writeBytes(buf + UInt64((dy + y) * delta + dx * 4), bytes)
            }
        case 2: // BufferToVideo
            guard dx + w <= width, dy + hgt <= height else { fw.ret(h, EFIStatus.invalidParameter); return }
            for y in 0..<hgt {
                let bytes = fw.readBytes(buf + UInt64((sy + y) * delta + sx * 4), w * 4)
                _ = bytes.withUnsafeBytes { memcpy(fb + (dy + y) * pitch + dx * 4, $0.baseAddress!, w * 4) }
            }
        case 3: // VideoToVideo
            guard sx + w <= width, sy + hgt <= height, dx + w <= width, dy + hgt <= height else {
                fw.ret(h, EFIStatus.invalidParameter); return
            }
            if dy > sy {
                for y in stride(from: hgt - 1, through: 0, by: -1) {
                    memmove(fb + (dy + y) * pitch + dx * 4, fb + (sy + y) * pitch + sx * 4, w * 4)
                }
            } else {
                for y in 0..<hgt {
                    memmove(fb + (dy + y) * pitch + dx * 4, fb + (sy + y) * pitch + sx * 4, w * 4)
                }
            }
        default:
            fw.ret(h, EFIStatus.invalidParameter); return
        }
        fw.ret(h, EFIStatus.success)
    }
}
