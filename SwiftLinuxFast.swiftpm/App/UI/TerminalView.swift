// TerminalView.swift
// UIKit view that renders the terminal emulator and handles keyboard input.

import SwiftUI
import UIKit

struct TerminalContainer: UIViewRepresentable {
    let session: VMSession
    var fontSize: CGFloat
    /// The terminal is the visible screen (takes keyboard input).
    var active: Bool = true

    func makeUIView(context: Context) -> TerminalUIView {
        let v = TerminalUIView(session: session)
        v.fontSize = fontSize
        v.isActive = active
        return v
    }

    func updateUIView(_ uiView: TerminalUIView, context: Context) {
        if uiView.fontSize != fontSize {
            uiView.fontSize = fontSize
        }
        if uiView.isActive != active {
            uiView.isActive = active
        }
    }
}

/// Shared helpers for mapping hardware keys to terminal input.
enum ConsoleKeys {
    /// Handle special keys / control combinations. Returns true if consumed.
    static func handle(_ key: UIKey, session: VMSession) -> Bool {
        let mods = key.modifierFlags
        switch key.keyCode {
        case .keyboardUpArrow: session.sendSpecial(.up); return true
        case .keyboardDownArrow: session.sendSpecial(.down); return true
        case .keyboardLeftArrow: session.sendSpecial(.left); return true
        case .keyboardRightArrow: session.sendSpecial(.right); return true
        case .keyboardEscape: session.sendSpecial(.escape); return true
        case .keyboardTab: session.sendSpecial(mods.contains(.shift) ? .backTab : .tab); return true
        case .keyboardHome: session.sendSpecial(.home); return true
        case .keyboardEnd: session.sendSpecial(.end); return true
        case .keyboardPageUp: session.sendSpecial(.pageUp); return true
        case .keyboardPageDown: session.sendSpecial(.pageDown); return true
        case .keyboardDeleteForward: session.sendSpecial(.delete); return true
        default: break
        }
        let raw = key.keyCode.rawValue
        if raw >= 0x3A && raw <= 0x45 {
            session.sendSpecial(.function(raw - 0x3A + 1))
            return true
        }
        if mods.contains(.control) {
            let chars = key.charactersIgnoringModifiers
            let bytes = Array(chars.utf8)
            if bytes.count == 1 {
                session.send([VMSession.controlCode(bytes[0])])
                return true
            }
        }
        if mods.contains(.alternate) && !mods.contains(.command) {
            let chars = key.charactersIgnoringModifiers
            let bytes = Array(chars.utf8)
            if bytes.count == 1 {
                session.send([0x1B, bytes[0]])
                return true
            }
        }
        return false
    }
}

final class TerminalUIView: UIView, UIKeyInput {
    let session: VMSession
    var fontSize: CGFloat = 14 {
        didSet { updateFont() }
    }

    private var font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    private var boldFont = UIFont.monospacedSystemFont(ofSize: 14, weight: .bold)
    private var cellW: CGFloat = 8
    private var cellH: CGFloat = 17
    private var displayLink: CADisplayLink?
    private var lastGeneration: UInt64 = UInt64.max
    private var scrollBack = 0
    private var panAccumulator: CGFloat = 0
    private var palette: [UIColor] = []
    private let defaultFG = UIColor(white: 0.88, alpha: 1)
    private let defaultBG = UIColor.black
    private var observer: NSObjectProtocol?
    /// An empty input view: the view keeps hardware keyboard focus without
    /// covering the screen with the software keyboard.
    private let hiddenKeyboard = UIView(frame: .zero)

    private var wantsSoftKeyboard = false

    /// Show the software keyboard (toggled from the key bar). Losing the
    /// focus, e.g. when the keyboard is dismissed, hides it again.
    var softKeyboard: Bool {
        get { return wantsSoftKeyboard }
        set {
            if newValue != wantsSoftKeyboard {
                wantsSoftKeyboard = newValue
                reloadInputViews()
            }
        }
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { wantsSoftKeyboard = false }
        return resigned
    }

    /// The terminal is the visible screen.
    var isActive = true {
        didSet {
            if isActive && window != nil && !isFirstResponder { becomeFirstResponder() }
        }
    }

    override var inputView: UIView? {
        return softKeyboard ? nil : hiddenKeyboard
    }

    // UITextInputTraits
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var keyboardType: UIKeyboardType = .default
    var returnKeyType: UIReturnKeyType = .default

    init(session: VMSession) {
        self.session = session
        super.init(frame: .zero)
        backgroundColor = .black
        isOpaque = true
        contentMode = .redraw
        isMultipleTouchEnabled = true
        palette = (0..<256).map { i in
            let (r, g, b) = TerminalEmulator.paletteRGB(i)
            return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        }
        updateFont()
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        addGestureRecognizer(tap)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        addGestureRecognizer(pan)
        observer = NotificationCenter.default.addObserver(forName: .swiftLinuxToggleKeyboard, object: nil, queue: .main) { [weak self] note in
            guard let self = self, let id = note.object as? UUID, id == self.session.id, self.window != nil, self.isActive else { return }
            self.softKeyboard.toggle()
            if !self.isFirstResponder { self.becomeFirstResponder() }
        }
        session.onTerminalUpdate = { [weak self] in
            self?.scrollBack = 0
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
    }

    private func updateFont() {
        font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        boldFont = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        let size = ("M" as NSString).size(withAttributes: [.font: font])
        cellW = max(4, ceil(size.width * 100) / 100)
        cellH = max(8, ceil(font.lineHeight))
        setNeedsLayout()
        setNeedsDisplay()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            if displayLink == nil {
                let link = CADisplayLink(target: self, selector: #selector(tick))
                link.preferredFramesPerSecond = 30
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
            if isActive {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.isActive, self.window != nil else { return }
                    self.becomeFirstResponder()
                }
            }
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    @objc private func tick() {
        let g = session.terminal.generation
        if g != lastGeneration {
            lastGeneration = g
            setNeedsDisplay()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Ignore transient zero-sized layouts (they would truncate the screen).
        guard bounds.width > cellW * 20, bounds.height > cellH * 5 else { return }
        let cols = max(20, Int(bounds.width / cellW))
        let rows = max(5, Int(bounds.height / cellH))
        let t = session.terminal
        if cols != t.cols || rows != t.rows {
            t.resize(cols: cols, rows: rows)
        }
        setNeedsDisplay()
    }

    // MARK: - Drawing

    private func color(_ c: TermColor, fg: Bool, bold: Bool) -> UIColor {
        if c.isDefault { return fg ? defaultFG : defaultBG }
        if c.isRGB {
            let v = c.value
            return UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
        var idx = Int(c.value & 0xFF)
        if fg && bold && idx < 8 { idx += 8 }
        return palette[idx]
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let t = session.terminal
        ctx.setFillColor(defaultBG.cgColor)
        ctx.fill(bounds)
        let sb = t.scrollback
        let offset = min(scrollBack, sb.count)
        for y in 0..<t.rows {
            let src = y - offset
            let row: [TermCell]
            if src < 0 {
                let i = sb.count + src
                if i < 0 { continue }
                row = sb[i]
            } else {
                if src >= t.screen.count { continue }
                row = t.screen[src]
            }
            drawRow(row, y: y, cols: t.cols, ctx: ctx)
        }
        if offset == 0 && t.cursorVisible && session.isRunning {
            let r = CGRect(x: CGFloat(t.cursorX) * cellW, y: CGFloat(t.cursorY) * cellH, width: cellW, height: cellH)
            ctx.setFillColor(UIColor(white: 0.9, alpha: isFirstResponder ? 0.55 : 0.25).cgColor)
            ctx.fill(r)
        }
        if offset > 0 {
            let label = "▲ \(offset) 行前" as NSString
            label.draw(at: CGPoint(x: bounds.width - 120, y: 4),
                       withAttributes: [.font: UIFont.systemFont(ofSize: 12), .foregroundColor: UIColor.systemYellow])
        }
    }

    private func drawRow(_ row: [TermCell], y: Int, cols: Int, ctx: CGContext) {
        let n = min(cols, row.count)
        let py = CGFloat(y) * cellH
        var x = 0
        while x < n {
            let cell = row[x]
            if cell.ch == TermCell.wideTail { x += 1; continue }
            let bold = cell.attr.contains(.bold)
            var fg = color(cell.fg, fg: true, bold: bold)
            var bg = color(cell.bg, fg: false, bold: false)
            if cell.attr.contains(.inverse) { swap(&fg, &bg) }
            if cell.attr.contains(.hidden) { fg = bg }
            if cell.attr.contains(.dim) { fg = fg.withAlphaComponent(0.6) }
            // Extend a run of plain ASCII cells with the same style.
            var end = x + 1
            if cell.ch < 0x80 {
                while end < n {
                    let c = row[end]
                    if c.ch >= 0x80 || c.fg != cell.fg || c.bg != cell.bg || c.attr != cell.attr { break }
                    end += 1
                }
            } else if x + 1 < n && row[x + 1].ch == TermCell.wideTail {
                end = x + 2
            }
            let px = CGFloat(x) * cellW
            let width = CGFloat(end - x) * cellW
            if bg != defaultBG {
                ctx.setFillColor(bg.cgColor)
                ctx.fill(CGRect(x: px, y: py, width: width, height: cellH))
            }
            var text = ""
            var hasInk = false
            for i in x..<end {
                let ch = row[i].ch
                if ch == TermCell.wideTail { continue }
                if ch == 0 || ch == 0x20 {
                    text.append(" ")
                } else if let u = Unicode.Scalar(ch) {
                    text.unicodeScalars.append(u)
                    hasInk = true
                }
            }
            if hasInk {
                var attrs: [NSAttributedString.Key: Any] = [.font: bold ? boldFont : font, .foregroundColor: fg]
                if cell.attr.contains(.underline) { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if cell.attr.contains(.strike) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                (text as NSString).draw(at: CGPoint(x: px, y: py), withAttributes: attrs)
            } else if cell.attr.contains(.underline) {
                ctx.setFillColor(fg.cgColor)
                ctx.fill(CGRect(x: px, y: py + cellH - 2, width: width, height: 1))
            }
            x = end
        }
    }

    // MARK: - Gestures

    /// Cell under a point of the view.
    private func cell(at p: CGPoint) -> (Int, Int) {
        let t = session.terminal
        let col = max(0, min(t.cols - 1, Int(p.x / cellW)))
        let row = max(0, min(t.rows - 1, Int(p.y / cellH)))
        return (col, row)
    }

    /// Tap: a click for programs that use the mouse, otherwise actions for the tapped word.
    @objc private func tapped(_ g: UITapGestureRecognizer) {
        if !isFirstResponder { becomeFirstResponder() }
        let (col, row) = cell(at: g.location(in: self))
        session.terminalTapped(col: col, row: row, back: scrollBack)
        if session.tappedWord == nil && scrollBack != 0 {
            scrollBack = 0
            setNeedsDisplay()
        }
    }

    /// Swipe: scroll the history, or scroll inside full-screen programs.
    @objc private func panned(_ g: UIPanGestureRecognizer) {
        let dy = g.translation(in: self).y
        g.setTranslation(.zero, in: self)
        panAccumulator += dy
        let lines = Int(panAccumulator / cellH)
        if lines != 0 {
            panAccumulator -= CGFloat(lines) * cellH
            let (col, row) = cell(at: g.location(in: self))
            if scrollBack == 0 && session.terminalScrolled(lines: lines, col: col, row: row) {
                // The program scrolls itself.
            } else {
                let maxBack = session.terminal.scrollback.count
                scrollBack = max(0, min(maxBack, scrollBack + lines))
                setNeedsDisplay()
            }
        }
        if g.state == .ended || g.state == .cancelled { panAccumulator = 0 }
    }

    // MARK: - Keyboard

    override var canBecomeFirstResponder: Bool { return true }

    var hasText: Bool { return true }

    func insertText(_ text: String) {
        scrollBack = 0
        session.type(text)
    }

    func deleteBackward() {
        scrollBack = 0
        if session.ctrlLatched { session.ctrlLatched = false }
        session.send([0x7F])
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for p in presses {
            if let key = p.key, ConsoleKeys.handle(key, session: session) {
                scrollBack = 0
                continue
            }
            unhandled.insert(p)
        }
        if !unhandled.isEmpty {
            super.pressesBegan(unhandled, with: event)
        }
    }
}
