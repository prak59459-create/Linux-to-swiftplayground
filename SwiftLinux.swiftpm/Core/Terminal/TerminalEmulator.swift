// TerminalEmulator.swift
// An xterm-compatible terminal state machine (screen model only, no UI).

import Foundation

public struct TermColor: Equatable {
    /// 0...255 = palette index, 256 = default, >= 0x1000000 = RGB | 0x1000000
    public var value: UInt32
    public static let defaultColor = TermColor(value: 256)
    public static func rgb(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> TermColor {
        var v: UInt32 = 0x100_0000
        v |= UInt32(r) << 16
        v |= UInt32(g) << 8
        v |= UInt32(b)
        return TermColor(value: v)
    }
    public var isDefault: Bool { return value == 256 }
    public var isRGB: Bool { return value >= 0x100_0000 }
}

public struct TermAttr: OptionSet, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let bold = TermAttr(rawValue: 1)
    public static let dim = TermAttr(rawValue: 2)
    public static let italic = TermAttr(rawValue: 4)
    public static let underline = TermAttr(rawValue: 8)
    public static let inverse = TermAttr(rawValue: 16)
    public static let hidden = TermAttr(rawValue: 32)
    public static let strike = TermAttr(rawValue: 64)
}

public struct TermCell: Equatable {
    /// Unicode scalar; 0 = empty, 0xFFFF_FFFF = right half of a wide character.
    public var ch: UInt32 = 0
    public var fg: TermColor = .defaultColor
    public var bg: TermColor = .defaultColor
    public var attr: TermAttr = []
    public static let blank = TermCell()
    public static let wideTail: UInt32 = 0xFFFF_FFFF
}

public final class TerminalEmulator {
    public private(set) var cols: Int
    public private(set) var rows: Int
    public private(set) var screen: [[TermCell]]
    private var mainScreen: [[TermCell]]
    private var altScreen: [[TermCell]]
    public private(set) var usingAltScreen = false
    public private(set) var scrollback: [[TermCell]] = []
    public var maxScrollback = 3000

    public private(set) var cursorX = 0
    public private(set) var cursorY = 0
    public private(set) var cursorVisible = true
    public private(set) var appCursorKeys = false
    public private(set) var bracketedPaste = false

    /// Mouse reporting requested by the application (xterm modes 9, 1000, 1002, 1003).
    public enum MouseMode: Int {
        case none = 0, x10 = 9, normal = 1000, buttonEvent = 1002, anyEvent = 1003
    }
    public private(set) var mouseMode: MouseMode = .none
    /// SGR extended mouse coordinates (mode 1006).
    public private(set) var sgrMouse = false
    private var wrapPending = false
    private var autoWrap = true
    private var originMode = false
    private var insertMode = false
    private var scrollTop = 0
    private var scrollBottom: Int
    private var tabStops: Set<Int> = []

    private var curFG = TermColor.defaultColor
    private var curBG = TermColor.defaultColor
    private var curAttr: TermAttr = []
    private var saved: (Int, Int, TermColor, TermColor, TermAttr, Bool)? = nil
    private var g0DEC = false
    private var g1DEC = false
    private var useG1 = false
    private var lastChar: UInt32 = 0x20

    // Parser
    private enum State { case ground, escape, escInter, csi, osc, oscEsc, charset }
    private var state = State.ground
    private var params: [Int] = []
    private var curParam: Int? = nil
    private var privateMarker: UInt8 = 0
    private var intermediates: [UInt8] = []
    private var oscBuf: [UInt8] = []
    private var charsetTarget: UInt8 = 0
    private var utf8Buf: [UInt8] = []
    private var utf8Need = 0

    /// Bytes the terminal sends back to the host (device status reports).
    public var onResponse: (([UInt8]) -> Void)?
    /// Window title set by OSC 0/2.
    public private(set) var title = ""
    /// Incremented on every change (for redraw scheduling).
    public private(set) var generation: UInt64 = 0

    public init(cols: Int = 80, rows: Int = 25) {
        self.cols = max(cols, 2)
        self.rows = max(rows, 2)
        let blankRow = [TermCell](repeating: .blank, count: self.cols)
        screen = [[TermCell]](repeating: blankRow, count: self.rows)
        mainScreen = screen
        altScreen = screen
        scrollBottom = self.rows - 1
        resetTabs()
    }

    private func resetTabs() {
        tabStops = Set(stride(from: 8, to: max(cols, 9), by: 8))
    }

    // MARK: - Resize

    public func resize(cols newCols: Int, rows newRows: Int) {
        let c = max(newCols, 2), r = max(newRows, 2)
        if c == cols && r == rows { return }
        func fit(_ buf: [[TermCell]], keepBottom: Bool) -> [[TermCell]] {
            var b = buf.map { row -> [TermCell] in
                if row.count >= c { return Array(row.prefix(c)) }
                return row + [TermCell](repeating: .blank, count: c - row.count)
            }
            if b.count > r {
                let extra = b.count - r
                if keepBottom {
                    if !usingAltScreen { for row in b.prefix(extra) { pushScrollback(row) } }
                    b.removeFirst(extra)
                } else {
                    b.removeLast(extra)
                }
            } else if b.count < r {
                b += [[TermCell]](repeating: [TermCell](repeating: .blank, count: c), count: r - b.count)
            }
            return b
        }
        // Keep the cursor line visible when shrinking.
        let keepBottom = cursorY >= r
        let shift = keepBottom ? (rows - r) : 0
        if usingAltScreen {
            altScreen = fit(screen, keepBottom: false)
            mainScreen = fit(mainScreen, keepBottom: keepBottom)
            screen = altScreen
        } else {
            mainScreen = fit(screen, keepBottom: keepBottom)
            altScreen = fit(altScreen, keepBottom: false)
            screen = mainScreen
        }
        cols = c
        rows = r
        cursorY = min(max(cursorY - shift, 0), r - 1)
        cursorX = min(cursorX, c - 1)
        scrollTop = 0
        scrollBottom = r - 1
        wrapPending = false
        resetTabs()
        generation &+= 1
    }

    private func pushScrollback(_ row: [TermCell]) {
        scrollback.append(row)
        if scrollback.count > maxScrollback { scrollback.removeFirst(scrollback.count - maxScrollback) }
    }

    // MARK: - Input

    public func feed(_ bytes: [UInt8]) {
        for b in bytes { feedByte(b) }
        generation &+= 1
    }

    private func feedByte(_ b: UInt8) {
        // UTF-8 assembly in ground state
        if state == .ground || state == .osc {
            if utf8Need > 0 {
                if b & 0xC0 == 0x80 {
                    utf8Buf.append(b)
                    utf8Need -= 1
                    if utf8Need == 0 {
                        let s = String(decoding: utf8Buf, as: UTF8.self)
                        utf8Buf.removeAll()
                        if state == .osc { oscBuf += Array(s.utf8) } else {
                            for u in s.unicodeScalars { printChar(u.value) }
                        }
                    }
                    return
                }
                utf8Buf.removeAll()
                utf8Need = 0
            }
            if b >= 0xC2 && b <= 0xF4 {
                utf8Buf = [b]
                utf8Need = b >= 0xF0 ? 3 : (b >= 0xE0 ? 2 : 1)
                return
            }
        }
        switch state {
        case .ground:
            if b < 0x20 || b == 0x7F { control(b) } else if b < 0x80 { printChar(UInt32(b)) }
        case .escape:
            escape(b)
        case .escInter:
            state = .ground
        case .charset:
            let dec = b == 0x30
            if charsetTarget == 0x28 { g0DEC = dec } else if charsetTarget == 0x29 { g1DEC = dec }
            state = .ground
        case .csi:
            csiByte(b)
        case .osc:
            if b == 0x07 { finishOSC(); state = .ground }
            else if b == 0x1B { state = .oscEsc }
            else { oscBuf.append(b) }
        case .oscEsc:
            finishOSC()
            state = .ground
            if b != 0x5C { feedByte(b) }
        }
    }

    private func control(_ b: UInt8) {
        switch b {
        case 0x07: break
        case 0x08:
            if cursorX > 0 { cursorX -= 1 }
            wrapPending = false
        case 0x09:
            var x = cursorX + 1
            while x < cols - 1 && !tabStops.contains(x) { x += 1 }
            cursorX = min(x, cols - 1)
            wrapPending = false
        case 0x0A, 0x0B, 0x0C:
            lineFeed()
        case 0x0D:
            cursorX = 0
            wrapPending = false
        case 0x0E: useG1 = true
        case 0x0F: useG1 = false
        case 0x1B:
            state = .escape
            intermediates.removeAll()
        default: break
        }
    }

    private func escape(_ b: UInt8) {
        state = .ground
        switch b {
        case 0x5B: // [
            state = .csi
            params.removeAll()
            curParam = nil
            privateMarker = 0
            intermediates.removeAll()
        case 0x5D: // ]
            state = .osc
            oscBuf.removeAll()
        case 0x28, 0x29: // ( )
            charsetTarget = b
            state = .charset
        case 0x37: saveCursor()
        case 0x38: restoreCursor()
        case 0x44: lineFeed()
        case 0x45: cursorX = 0; lineFeed()
        case 0x48: tabStops.insert(cursorX)
        case 0x4D: reverseIndex()
        case 0x63: fullReset()
        case 0x3D, 0x3E: break
        case 0x20...0x2F:
            state = .escInter
        default: break
        }
    }

    private func csiByte(_ b: UInt8) {
        switch b {
        case 0x30...0x39:
            curParam = (curParam ?? 0) * 10 + Int(b - 0x30)
            if curParam! > 100_000 { curParam = 100_000 }
        case 0x3B, 0x3A:
            params.append(curParam ?? -1)
            curParam = nil
        case 0x3C...0x3F:
            privateMarker = b
        case 0x20...0x2F:
            intermediates.append(b)
        case 0x40...0x7E:
            params.append(curParam ?? -1)
            curParam = nil
            state = .ground
            dispatchCSI(b)
        default:
            if b < 0x20 { control(b) } else { state = .ground }
        }
    }

    private func p(_ i: Int, _ def: Int) -> Int {
        if i < params.count, params[i] >= 0 { return params[i] == 0 && def > 0 ? def : params[i] }
        return def
    }

    private func dispatchCSI(_ f: UInt8) {
        if !intermediates.isEmpty {
            // e.g. DECSCUSR (CSI Ps SP q), DECSTR (CSI ! p)
            if f == 0x70 && intermediates == [0x21] { softReset() }
            return
        }
        if privateMarker == 0x3F {
            if f == 0x68 || f == 0x6C { setPrivateModes(f == 0x68) }
            return
        }
        if privateMarker == 0x3E || privateMarker == 0x3D {
            if f == 0x63 { respond("\u{1B}[>0;10;1c") }
            return
        }
        switch f {
        case 0x41: moveCursor(dy: -p(0, 1))
        case 0x42, 0x65: moveCursor(dy: p(0, 1))
        case 0x43, 0x61: moveCursor(dx: p(0, 1))
        case 0x44: moveCursor(dx: -p(0, 1))
        case 0x45: cursorX = 0; moveCursor(dy: p(0, 1))
        case 0x46: cursorX = 0; moveCursor(dy: -p(0, 1))
        case 0x47, 0x60: cursorX = min(max(p(0, 1) - 1, 0), cols - 1); wrapPending = false
        case 0x48, 0x66:
            let row = p(0, 1) - 1 + (originMode ? scrollTop : 0)
            cursorY = min(max(row, 0), rows - 1)
            cursorX = min(max(p(1, 1) - 1, 0), cols - 1)
            wrapPending = false
        case 0x64:
            cursorY = min(max(p(0, 1) - 1, 0), rows - 1)
            wrapPending = false
        case 0x49:
            for _ in 0..<p(0, 1) { control(0x09) }
        case 0x5A:
            for _ in 0..<p(0, 1) {
                var x = cursorX - 1
                while x > 0 && !tabStops.contains(x) { x -= 1 }
                cursorX = max(x, 0)
            }
        case 0x4A: eraseDisplay(p(0, 0))
        case 0x4B: eraseLine(p(0, 0))
        case 0x4C: insertLines(p(0, 1))
        case 0x4D: deleteLines(p(0, 1))
        case 0x40: insertChars(p(0, 1))
        case 0x50: deleteChars(p(0, 1))
        case 0x58: eraseChars(p(0, 1))
        case 0x53: scrollUp(p(0, 1))
        case 0x54: scrollDown(p(0, 1))
        case 0x62:
            for _ in 0..<min(p(0, 1), cols * rows) { printChar(lastChar) }
        case 0x63: respond("\u{1B}[?62;22c")
        case 0x67:
            if p(0, 0) == 0 { tabStops.remove(cursorX) } else if p(0, 0) == 3 { tabStops.removeAll() }
        case 0x68, 0x6C:
            for i in 0..<params.count where params[i] == 4 { insertMode = f == 0x68 }
        case 0x6D: sgr()
        case 0x6E:
            if p(0, 0) == 5 { respond("\u{1B}[0n") }
            if p(0, 0) == 6 { respond("\u{1B}[\(cursorY + 1);\(cursorX + 1)R") }
        case 0x72:
            let top = p(0, 1) - 1
            let bottom = (params.count > 1 && params[1] > 0) ? params[1] - 1 : rows - 1
            if top < bottom && bottom < rows {
                scrollTop = max(top, 0)
                scrollBottom = bottom
                cursorX = 0
                cursorY = originMode ? scrollTop : 0
                wrapPending = false
            }
        case 0x73: saveCursor()
        case 0x75: restoreCursor()
        case 0x74:
            if p(0, 0) == 18 { respond("\u{1B}[8;\(rows);\(cols)t") }
        default: break
        }
    }

    private func setPrivateModes(_ on: Bool) {
        for m in params {
            switch m {
            case 1: appCursorKeys = on
            case 6: originMode = on; cursorX = 0; cursorY = on ? scrollTop : 0
            case 7: autoWrap = on
            case 25: cursorVisible = on
            case 47, 1047: switchScreen(on, clear: m == 1047)
            case 1049:
                if on { saveCursor(); switchScreen(true, clear: true) } else { switchScreen(false, clear: false); restoreCursor() }
            case 2004: bracketedPaste = on
            case 9, 1000, 1002, 1003:
                if on {
                    mouseMode = MouseMode(rawValue: m) ?? .none
                } else if mouseMode.rawValue == m {
                    mouseMode = .none
                }
            case 1006: sgrMouse = on
            default: break
            }
        }
    }

    private func switchScreen(_ alt: Bool, clear: Bool) {
        if alt == usingAltScreen { return }
        if alt {
            mainScreen = screen
            if clear { altScreen = blankScreen() }
            screen = altScreen
        } else {
            altScreen = screen
            screen = mainScreen
        }
        usingAltScreen = alt
    }

    private func blankScreen() -> [[TermCell]] {
        return [[TermCell]](repeating: [TermCell](repeating: blankCell(), count: cols), count: rows)
    }

    private func blankCell() -> TermCell {
        var c = TermCell.blank
        c.bg = curBG
        return c
    }

    private func respond(_ s: String) {
        onResponse?(Array(s.utf8))
    }

    private func finishOSC() {
        let s = String(decoding: oscBuf, as: UTF8.self)
        if let semi = s.firstIndex(of: ";") {
            let code = s[..<semi]
            if code == "0" || code == "2" { title = String(s[s.index(after: semi)...]) }
        }
        oscBuf.removeAll()
    }

    // MARK: - SGR

    static let ansi16: [TermColor] = (0..<16).map { TermColor(value: UInt32($0)) }

    private func sgr() {
        var i = 0
        if params.isEmpty { params = [0] }
        while i < params.count {
            let v = params[i] < 0 ? 0 : params[i]
            switch v {
            case 0: curAttr = []; curFG = .defaultColor; curBG = .defaultColor
            case 1: curAttr.insert(.bold)
            case 2: curAttr.insert(.dim)
            case 3: curAttr.insert(.italic)
            case 4: curAttr.insert(.underline)
            case 5, 6: break
            case 7: curAttr.insert(.inverse)
            case 8: curAttr.insert(.hidden)
            case 9: curAttr.insert(.strike)
            case 21, 22: curAttr.remove(.bold); curAttr.remove(.dim)
            case 23: curAttr.remove(.italic)
            case 24: curAttr.remove(.underline)
            case 27: curAttr.remove(.inverse)
            case 28: curAttr.remove(.hidden)
            case 29: curAttr.remove(.strike)
            case 30...37: curFG = TermColor(value: UInt32(v - 30))
            case 39: curFG = .defaultColor
            case 40...47: curBG = TermColor(value: UInt32(v - 40))
            case 49: curBG = .defaultColor
            case 90...97: curFG = TermColor(value: UInt32(v - 90 + 8))
            case 100...107: curBG = TermColor(value: UInt32(v - 100 + 8))
            case 38, 48:
                var color: TermColor? = nil
                if i + 2 < params.count && params[i + 1] == 5 {
                    color = TermColor(value: UInt32(max(0, min(255, params[i + 2]))))
                    i += 2
                } else if i + 4 < params.count && params[i + 1] == 2 {
                    color = .rgb(UInt8(max(0, min(255, params[i + 2]))), UInt8(max(0, min(255, params[i + 3]))),
                                 UInt8(max(0, min(255, params[i + 4]))))
                    i += 4
                }
                if let c = color { if v == 38 { curFG = c } else { curBG = c } }
            default: break
            }
            i += 1
        }
    }

    // MARK: - Output primitives

    /// Code point ranges that occupy two terminal cells (CJK, fullwidth forms, emoji).
    static let wideRanges: [ClosedRange<UInt32>] = [
        0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
        0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
        0xFFE0...0xFFE6, 0x1F300...0x1F64F, 0x1F900...0x1F9FF, 0x20000...0x3FFFD,
    ]

    public static func charWidth(_ c: UInt32) -> Int {
        if c < 0x1100 { return 1 }
        for r in wideRanges where r.contains(c) { return 2 }
        if (0x0300...0x036F).contains(c) { return 0 }
        if (0x200B...0x200F).contains(c) { return 0 }
        if c == 0xFE0F { return 0 }
        return 1
    }

    static let decGraphics: [UInt32: UInt32] = [
        0x60: 0x25C6, 0x61: 0x2592, 0x66: 0x00B0, 0x67: 0x00B1, 0x6A: 0x2518, 0x6B: 0x2510, 0x6C: 0x250C,
        0x6D: 0x2514, 0x6E: 0x253C, 0x6F: 0x23BA, 0x70: 0x23BB, 0x71: 0x2500, 0x72: 0x23BC, 0x73: 0x23BD,
        0x74: 0x251C, 0x75: 0x2524, 0x76: 0x2534, 0x77: 0x252C, 0x78: 0x2502, 0x79: 0x2264, 0x7A: 0x2265,
        0x7B: 0x03C0, 0x7C: 0x2260, 0x7D: 0x00A3, 0x7E: 0x00B7,
    ]

    private func printChar(_ raw: UInt32) {
        var c = raw
        if (useG1 ? g1DEC : g0DEC), let m = TerminalEmulator.decGraphics[c] { c = m }
        let w = TerminalEmulator.charWidth(c)
        if w == 0 { return }
        lastChar = c
        if wrapPending {
            wrapPending = false
            if autoWrap {
                cursorX = 0
                lineFeed()
            }
        }
        if w == 2 && cursorX == cols - 1 {
            if autoWrap { put(0x20, at: cursorX); cursorX = 0; lineFeed() } else { return }
        }
        if insertMode { insertChars(w) }
        put(c, at: cursorX)
        if w == 2 && cursorX + 1 < cols {
            var tail = screen[cursorY][cursorX + 1]
            tail.ch = TermCell.wideTail
            tail.fg = curFG; tail.bg = curBG; tail.attr = curAttr
            screen[cursorY][cursorX + 1] = tail
        }
        if cursorX + w >= cols {
            cursorX = cols - 1
            wrapPending = true
        } else {
            cursorX += w
        }
    }

    private func put(_ c: UInt32, at x: Int) {
        screen[cursorY][x] = TermCell(ch: c, fg: curFG, bg: curBG, attr: curAttr)
    }

    private func lineFeed() {
        wrapPending = false
        if cursorY == scrollBottom {
            scrollUp(1)
        } else if cursorY < rows - 1 {
            cursorY += 1
        }
    }

    private func reverseIndex() {
        wrapPending = false
        if cursorY == scrollTop { scrollDown(1) } else if cursorY > 0 { cursorY -= 1 }
    }

    private func moveCursor(dx: Int = 0, dy: Int = 0) {
        cursorX = min(max(cursorX + dx, 0), cols - 1)
        let top = cursorY >= scrollTop && cursorY <= scrollBottom ? scrollTop : 0
        let bottom = cursorY >= scrollTop && cursorY <= scrollBottom ? scrollBottom : rows - 1
        cursorY = min(max(cursorY + dy, top), bottom)
        wrapPending = false
    }

    private func blankRow() -> [TermCell] {
        return [TermCell](repeating: blankCell(), count: cols)
    }

    private func scrollUp(_ n: Int) {
        let count = min(n, scrollBottom - scrollTop + 1)
        for _ in 0..<count {
            let row = screen.remove(at: scrollTop)
            if scrollTop == 0 && !usingAltScreen { pushScrollback(row) }
            screen.insert(blankRow(), at: scrollBottom)
        }
    }

    private func scrollDown(_ n: Int) {
        let count = min(n, scrollBottom - scrollTop + 1)
        for _ in 0..<count {
            screen.remove(at: scrollBottom)
            screen.insert(blankRow(), at: scrollTop)
        }
    }

    private func insertLines(_ n: Int) {
        guard cursorY >= scrollTop && cursorY <= scrollBottom else { return }
        for _ in 0..<min(n, scrollBottom - cursorY + 1) {
            screen.remove(at: scrollBottom)
            screen.insert(blankRow(), at: cursorY)
        }
        cursorX = 0
        wrapPending = false
    }

    private func deleteLines(_ n: Int) {
        guard cursorY >= scrollTop && cursorY <= scrollBottom else { return }
        for _ in 0..<min(n, scrollBottom - cursorY + 1) {
            screen.remove(at: cursorY)
            screen.insert(blankRow(), at: scrollBottom)
        }
        cursorX = 0
        wrapPending = false
    }

    private func insertChars(_ n: Int) {
        let count = min(n, cols - cursorX)
        var row = screen[cursorY]
        for _ in 0..<count {
            row.insert(blankCell(), at: cursorX)
            row.removeLast()
        }
        screen[cursorY] = row
        wrapPending = false
    }

    private func deleteChars(_ n: Int) {
        let count = min(n, cols - cursorX)
        var row = screen[cursorY]
        row.removeSubrange(cursorX..<(cursorX + count))
        row += [TermCell](repeating: blankCell(), count: count)
        screen[cursorY] = row
        wrapPending = false
    }

    private func eraseChars(_ n: Int) {
        let end = min(cursorX + n, cols)
        for x in cursorX..<end { screen[cursorY][x] = blankCell() }
        wrapPending = false
    }

    private func eraseLine(_ mode: Int) {
        let (a, b): (Int, Int)
        switch mode {
        case 1: (a, b) = (0, cursorX + 1)
        case 2: (a, b) = (0, cols)
        default: (a, b) = (cursorX, cols)
        }
        for x in a..<min(b, cols) { screen[cursorY][x] = blankCell() }
        wrapPending = false
    }

    private func eraseDisplay(_ mode: Int) {
        switch mode {
        case 1:
            for y in 0..<cursorY { screen[y] = blankRow() }
            eraseLine(1)
        case 2, 3:
            for y in 0..<rows { screen[y] = blankRow() }
            if mode == 3 { scrollback.removeAll() }
        default:
            eraseLine(0)
            if cursorY + 1 < rows { for y in (cursorY + 1)..<rows { screen[y] = blankRow() } }
        }
        wrapPending = false
    }

    private func saveCursor() {
        saved = (cursorX, cursorY, curFG, curBG, curAttr, g0DEC)
    }

    private func restoreCursor() {
        if let s = saved {
            cursorX = min(s.0, cols - 1); cursorY = min(s.1, rows - 1)
            curFG = s.2; curBG = s.3; curAttr = s.4; g0DEC = s.5
        } else {
            cursorX = 0; cursorY = 0
        }
        wrapPending = false
    }

    private func softReset() {
        curAttr = []; curFG = .defaultColor; curBG = .defaultColor
        scrollTop = 0; scrollBottom = rows - 1
        originMode = false; insertMode = false; autoWrap = true
        cursorVisible = true; appCursorKeys = false
        g0DEC = false; g1DEC = false; useG1 = false
    }

    private func fullReset() {
        softReset()
        if usingAltScreen { switchScreen(false, clear: false) }
        screen = blankScreen()
        scrollback.removeAll()
        cursorX = 0; cursorY = 0
        wrapPending = false
        bracketedPaste = false
        mouseMode = .none
        sgrMouse = false
        resetTabs()
    }

    // MARK: - Snapshot helpers

    /// Plain text of the visible screen (for tests and copy).
    public func text() -> String {
        var lines = [String]()
        for row in screen {
            var s = ""
            for c in row where c.ch != TermCell.wideTail {
                s.unicodeScalars.append(Unicode.Scalar(c.ch == 0 ? 0x20 : c.ch) ?? " ")
            }
            while s.hasSuffix(" ") { s.removeLast() }
            lines.append(s)
        }
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// Mouse buttons for `mouseEvent`.
    public enum MouseButton: Int {
        case left = 0, middle = 1, right = 2, wheelUp = 64, wheelDown = 65
    }

    /// Encode a mouse press or release at a cell (0-based) for the application,
    /// or nil when the application did not ask for mouse reports.
    public func mouseEvent(_ button: MouseButton, col: Int, row: Int, press: Bool) -> [UInt8]? {
        if mouseMode == .none { return nil }
        let isWheel = button == .wheelUp || button == .wheelDown
        if !press && (mouseMode == .x10 || isWheel) { return nil }
        let x = max(0, min(cols - 1, col)) + 1
        let y = max(0, min(rows - 1, row)) + 1
        if sgrMouse {
            let final = press ? "M" : "m"
            return Array("\u{1B}[<\(button.rawValue);\(x);\(y)\(final)".utf8)
        }
        let code: Int = press ? button.rawValue : 3
        var out: [UInt8] = [0x1B, 0x5B, 0x4D]
        out.append(UInt8(32 + code))
        out.append(UInt8(min(255, 32 + x)))
        out.append(UInt8(min(255, 32 + y)))
        return out
    }

    /// The cells of a visible row (`back` > 0 looks into the scrollback).
    public func visibleRow(_ y: Int, back: Int) -> [TermCell]? {
        let src = y - back
        if src < 0 {
            let i = scrollback.count + src
            return i >= 0 ? scrollback[i] : nil
        }
        return src < screen.count ? screen[src] : nil
    }

    /// Encode a key for the guest given the current modes.
    public func cursorKey(_ k: Character) -> [UInt8] {
        let prefix = appCursorKeys ? "\u{1B}O" : "\u{1B}["
        return Array((prefix + String(k)).utf8)
    }

    /// 256-color palette (xterm) as RGB.
    public static func paletteRGB(_ index: Int) -> (UInt8, UInt8, UInt8) {
        let base: [(UInt8, UInt8, UInt8)] = [
            (0, 0, 0), (205, 49, 49), (13, 188, 121), (229, 229, 16), (36, 114, 200), (188, 63, 188), (17, 168, 205), (229, 229, 229),
            (102, 102, 102), (241, 76, 76), (35, 209, 139), (245, 245, 67), (59, 142, 234), (214, 112, 214), (41, 184, 219), (255, 255, 255),
        ]
        if index < 16 { return base[max(0, index)] }
        if index < 232 {
            let i = index - 16
            let steps: [UInt8] = [0, 95, 135, 175, 215, 255]
            return (steps[i / 36], steps[(i / 6) % 6], steps[i % 6])
        }
        let g = UInt8(8 + (index - 232) * 10)
        return (g, g, g)
    }
}
