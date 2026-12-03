// VMSession.swift
// A running (or stopped) virtual machine as seen by the user interface.

import Foundation
#if canImport(VMCore)
import VMCore
#endif
#if canImport(Combine)
import Combine
#endif

final class VMSession: ObservableObject {
    enum State: Equatable {
        case stopped
        case running
        case paused
    }

    let id: UUID
    @Published private(set) var state: State = .stopped
    @Published private(set) var mips: Double = 0
    @Published private(set) var lastMessage: String = ""
    /// Next typed character is sent with Control (key bar toggle).
    @Published var ctrlLatched = false
    /// Next typed character is sent with Alt/Meta (ESC prefix).
    @Published var altLatched = false
    /// UEFI boot options while the firmware waits for a choice (tap to boot).
    @Published private(set) var bootOptions: [String] = []
    @Published private(set) var bootSelection = 0
    @Published private(set) var firmwareMenuActive = false
    /// A word tapped in the terminal (drives the action menu).
    @Published var tappedWord: TappedWord? = nil
    /// A full-screen program (editor, pager...) is using the terminal.
    @Published private(set) var fullScreenApp = false

    let terminal = TerminalEmulator(cols: 80, rows: 25)
    private(set) var machine: Machine?
    /// The JIT engine running this machine (instead of `machine`).
    private(set) var remote: RemoteEngine?
    /// Creates JIT engines (set by the app when WebKit is available).
    static var remoteEngineFactory: (() -> RemoteEngine)? = nil
    /// Whether the machine runs on the JIT engine.
    @Published private(set) var usingJIT = false
    /// Screen contents received from the JIT engine.
    private var remoteFramebuffer: UnsafeMutableRawPointer?
    private(set) var displayWidth = 0
    private(set) var displayHeight = 0
    private var scopedFolder: URL?
    private var statsTimer: Timer?

    /// Called on the main thread whenever terminal contents changed.
    var onTerminalUpdate: (() -> Void)?

    init(id: UUID) {
        self.id = id
        terminal.onResponse = { [weak self] bytes in
            self?.send(bytes)
        }
    }

    var isRunning: Bool { return state != .stopped }

    // MARK: - Lifecycle

    func start(config: VMConfig, folder: URL, defaultShare: URL) throws {
        guard machine == nil, remote == nil else { return }
        if config.usesJIT(available: VMSession.remoteEngineFactory != nil), let make = VMSession.remoteEngineFactory {
            try startRemote(make(), config: config, folder: folder)
            return
        }
        var mc = MachineConfig()
        mc.memoryMB = config.memoryMB
        mc.cpus = config.cpuCount
        mc.disks = config.disks.map {
            DiskConfig(path: folder.appendingPathComponent($0.fileName).path, readOnly: $0.readOnly, isCDROM: $0.isCDROM)
        }
        mc.network = config.network
        mc.portForwards = config.portForwards.compactMap { pf in
            guard pf.hostPort > 0 && pf.hostPort < 65536 && pf.guestPort > 0 && pf.guestPort < 65536 else { return nil }
            return (UInt16(pf.hostPort), UInt16(pf.guestPort))
        }
        if config.display {
            mc.display = (config.displayWidth, config.displayHeight)
            displayWidth = config.displayWidth
            displayHeight = config.displayHeight
        } else {
            displayWidth = 0
            displayHeight = 0
        }
        if config.shareEnabled {
            if let bm = config.shareBookmark {
                #if !os(Linux)
                var stale = false
                if let url = try? URL(resolvingBookmarkData: bm, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
                    if url.startAccessingSecurityScopedResource() { scopedFolder = url }
                    mc.sharedFolder = url.path
                }
                #endif
                _ = bm
            } else {
                try? FileManager.default.createDirectory(at: defaultShare, withIntermediateDirectories: true)
                mc.sharedFolder = defaultShare.path
            }
        }
        let nvram = folder.appendingPathComponent("nvram.bin").path
        mc.nvramPath = nvram
        switch config.boot {
        case .uefi:
            mc.boot = .uefi
        case .linux:
            guard let k = config.kernelFile else { throw SessionError.message("カーネルファイルが設定されていません") }
            mc.boot = .linux(kernel: folder.appendingPathComponent(k).path,
                             initrd: config.initrdFile.map { folder.appendingPathComponent($0).path },
                             cmdline: config.cmdline)
        case .firmware:
            guard let fw = config.firmwareFile else { throw SessionError.message("ファームウェアファイルが設定されていません") }
            mc.boot = .firmware(path: folder.appendingPathComponent(fw).path,
                                payload: config.kernelFile.map { folder.appendingPathComponent($0).path },
                                initrd: config.initrdFile.map { folder.appendingPathComponent($0).path },
                                cmdline: config.cmdline)
        }
        let m = try Machine(config: mc)
        if config.boot == .uefi {
            let fw = UEFIFirmware(nvramPath: nvram)
            fw.onBootStatus = { [weak self] titles, selection, active in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.bootOptions = titles
                    self.bootSelection = selection
                    self.firmwareMenuActive = active
                }
            }
            m.firmware = fw
        }
        m.onConsoleOutput = { [weak self] bytes in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.terminal.feed(bytes)
                let alt = self.terminal.usingAltScreen
                if alt != self.fullScreenApp { self.fullScreenApp = alt }
                self.onTerminalUpdate?()
            }
        }
        m.onPowerStateChange = { [weak self] st in
            DispatchQueue.main.async { self?.powerStateChanged(st) }
        }
        m.onLog = { [weak self] s in
            DispatchQueue.main.async { self?.lastMessage = s }
        }
        machine = m
        state = .running
        terminal.feed(Array("\u{1B}[0m\u{1B}[2J\u{1B}[H\u{1B}[1;36m[SwiftLinux] \(config.name) を起動しています…\u{1B}[0m\r\n".utf8))
        onTerminalUpdate?()
        m.start()
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, let m = self.machine else { return }
            self.mips = m.mips
        }
    }

    private func powerStateChanged(_ st: PowerState) {
        switch st {
        case .running: state = .running
        case .paused: state = .paused
        case .poweredOff:
            terminal.feed(Array("\r\n\u{1B}[1;33m[SwiftLinux] 電源がオフになりました\u{1B}[0m\r\n".utf8))
            onTerminalUpdate?()
            cleanup()
        }
    }

    private func cleanup() {
        statsTimer?.invalidate()
        statsTimer = nil
        firmwareMenuActive = false
        bootOptions = []
        tappedWord = nil
        fullScreenApp = false
        machine = nil
        remote = nil
        usingJIT = false
        if let fb = remoteFramebuffer {
            fb.deallocate()
            remoteFramebuffer = nil
        }
        state = .stopped
        mips = 0
        if let u = scopedFolder {
            #if !os(Linux)
            u.stopAccessingSecurityScopedResource()
            #endif
            _ = u
            scopedFolder = nil
        }
    }

    /// Hard power off.
    func powerOff() {
        if let r = remote { r.stop(); return }
        guard let m = machine else { return }
        m.stop()
    }

    /// Reset the machine.
    func reboot() {
        if let r = remote { r.control(RemoteEngineCommand.reboot, 0); return }
        machine?.reboot()
    }

    func pause() {
        if let r = remote { r.pause(); return }
        machine?.pause()
    }

    func resume() {
        if let r = remote { r.resume(); return }
        machine?.resume()
    }

    // MARK: - JIT engine

    private func startRemote(_ r: RemoteEngine, config: VMConfig, folder: URL) throws {
        func path(_ name: String) -> String { return folder.appendingPathComponent(name).path }
        var rc = RemoteEngineConfig(memoryMB: config.memoryMB, boot: "uefi",
                                    drives: config.disks.map {
                                        RemoteEngineConfig.Drive(path: path($0.fileName), readOnly: $0.readOnly || $0.isCDROM, cdrom: $0.isCDROM)
                                    },
                                    nvram: path("nvram.bin"), net: config.network)
        rc.cpus = config.cpuCount
        switch config.boot {
        case .uefi:
            break
        case .linux:
            guard let k = config.kernelFile else { throw SessionError.message("カーネルファイルが設定されていません") }
            rc.boot = "linux"
            rc.kernel = path(k)
            rc.initrd = config.initrdFile.map(path)
            rc.cmdline = config.cmdline
        case .firmware:
            guard let fw = config.firmwareFile else { throw SessionError.message("ファームウェアファイルが設定されていません") }
            rc.boot = "firmware"
            rc.firmware = path(fw)
            rc.kernel = config.kernelFile.map(path)
            rc.initrd = config.initrdFile.map(path)
            rc.cmdline = config.cmdline
        }
        if config.display {
            rc.display = [config.displayWidth, config.displayHeight]
            displayWidth = config.displayWidth
            displayHeight = config.displayHeight
            let bytes = config.displayWidth * config.displayHeight * 4
            let fb = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
            memset(fb, 0, bytes)
            remoteFramebuffer = fb
        } else {
            displayWidth = 0
            displayHeight = 0
        }
        r.onConsole = { [weak self] bytes in
            guard let self = self else { return }
            self.terminal.feed(bytes)
            let alt = self.terminal.usingAltScreen
            if alt != self.fullScreenApp { self.fullScreenApp = alt }
            self.onTerminalUpdate?()
        }
        r.onLog = { [weak self] s in self?.lastMessage = s }
        r.onStats = { [weak self] mips in self?.mips = mips }
        r.onBootStatus = { [weak self] titles, selection, active in
            guard let self = self else { return }
            self.bootOptions = titles
            self.bootSelection = selection
            self.firmwareMenuActive = active
        }
        r.onFramebuffer = { [weak self] y, rows, pixels in
            guard let self = self, let fb = self.remoteFramebuffer else { return }
            let rowBytes = self.displayWidth * 4
            let start = y * rowBytes
            let count = min(pixels.count, rows * rowBytes, self.displayHeight * rowBytes - start)
            if y < 0 || count <= 0 { return }
            pixels.withUnsafeBytes { src in
                if let base = src.baseAddress { memcpy(fb + start, base, count) }
            }
        }
        r.onState = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .starting, .running: if self.remote != nil { self.state = .running }
            case .paused: self.state = .paused
            case .poweredOff:
                self.terminal.feed(Array("\r\n\u{1B}[1;33m[SwiftLinux] 電源がオフになりました\u{1B}[0m\r\n".utf8))
                self.onTerminalUpdate?()
                self.cleanup()
            }
        }
        remote = r
        usingJIT = true
        state = .running
        terminal.feed(Array("\u{1B}[0m\u{1B}[2J\u{1B}[H\u{1B}[1;36m[SwiftLinux] \(config.name) を起動しています（JITエンジン）…\u{1B}[0m\r\n".utf8))
        onTerminalUpdate?()
        let forwards: [(host: UInt16, guest: UInt16)] = config.portForwards.compactMap { pf in
            guard pf.hostPort > 0 && pf.hostPort < 65536 && pf.guestPort > 0 && pf.guestPort < 65536 else { return nil }
            return (UInt16(pf.hostPort), UInt16(pf.guestPort))
        }
        r.start(rc, folder: folder, portForwards: forwards)
    }

    // MARK: - Tap-only helpers

    /// Run a shell command (or just type it when `enter` is false).
    func run(_ command: String, enter: Bool = true) {
        ctrlLatched = false
        altLatched = false
        var bytes = Array(command.utf8)
        if enter { bytes.append(0x0D) }
        send(bytes)
    }

    /// Boot the n-th UEFI boot option (from the on-screen boot menu).
    func chooseBootOption(_ index: Int) {
        if let r = remote {
            firmwareMenuActive = false
            r.control(RemoteEngineCommand.bootOption, index)
            return
        }
        guard let m = machine else { return }
        firmwareMenuActive = false
        m.post { [weak m] in
            (m?.firmware as? UEFIFirmware)?.bootManager?.hostChoice = index
        }
    }

    /// Stop the boot countdown and show the firmware's own menu.
    func openFirmwareMenu() {
        if let r = remote { r.control(RemoteEngineCommand.firmwareMenu, 0); return }
        guard let m = machine else { return }
        m.post { [weak m] in
            (m?.firmware as? UEFIFirmware)?.bootManager?.hostOpenMenu = true
        }
    }

    /// Keys of the on-screen control pad.
    enum PadKey: Equatable {
        case up, down, left, right, enter, escape, tab, space, backspace
        case pageUp, pageDown, home, end, ctrlC, ctrlD
        case char(Character)
    }

    /// Press a control-pad key on the terminal, or on the graphical display
    /// when `display` is true and the guest has a keyboard driver.
    func padKey(_ k: PadKey, display: Bool) {
        if display && displayKeyboardReady {
            switch k {
            case .up: tapDisplayKey(103)
            case .down: tapDisplayKey(108)
            case .left: tapDisplayKey(105)
            case .right: tapDisplayKey(106)
            case .enter: tapDisplayKey(28)
            case .escape: tapDisplayKey(1)
            case .tab: tapDisplayKey(15)
            case .space: tapDisplayKey(57)
            case .backspace: tapDisplayKey(14)
            case .pageUp: tapDisplayKey(104)
            case .pageDown: tapDisplayKey(109)
            case .home: tapDisplayKey(102)
            case .end: tapDisplayKey(107)
            case .ctrlC: tapDisplayKey(46, ctrl: true)
            case .ctrlD: tapDisplayKey(32, ctrl: true)
            case .char(let c): displayType(String(c))
            }
            return
        }
        switch k {
        case .up: sendSpecial(.up)
        case .down: sendSpecial(.down)
        case .left: sendSpecial(.left)
        case .right: sendSpecial(.right)
        case .enter: send([0x0D])
        case .escape: sendSpecial(.escape)
        case .tab: sendSpecial(.tab)
        case .space: type(" ")
        case .backspace: send([0x7F])
        case .pageUp: sendSpecial(.pageUp)
        case .pageDown: sendSpecial(.pageDown)
        case .home: sendSpecial(.home)
        case .end: sendSpecial(.end)
        case .ctrlC: send([0x03])
        case .ctrlD: send([0x04])
        case .char(let c): type(String(c))
        }
    }

    private func tapDisplayKey(_ code: UInt16, ctrl: Bool = false) {
        if ctrl { displayKey(KeyCodes.leftCtrl, down: true) }
        displayKey(code, down: true)
        displayKey(code, down: false)
        if ctrl { displayKey(KeyCodes.leftCtrl, down: false) }
    }

    /// A tap on the terminal at a cell; `back` is how many lines the view is
    /// scrolled into the history. Full-screen programs that asked for the mouse
    /// get a click; otherwise the tapped word is offered with actions.
    func terminalTapped(col: Int, row: Int, back: Int) {
        guard isRunning, !firmwareMenuActive else { return }
        let t = terminal
        if back == 0, let press = t.mouseEvent(.left, col: col, row: row, press: true) {
            var bytes = press
            if let release = t.mouseEvent(.left, col: col, row: row, press: false) { bytes += release }
            send(bytes)
            return
        }
        if back == 0 && t.usingAltScreen { return }
        guard let cells = t.visibleRow(row, back: back) else { return }
        tappedWord = TerminalTap.word(in: cells, col: col)
    }

    /// A vertical swipe over the terminal (`lines` > 0: finger moved down).
    /// Full-screen programs get mouse wheel events or arrow keys; returns false
    /// when the view should scroll its own history instead.
    func terminalScrolled(lines: Int, col: Int, row: Int) -> Bool {
        let t = terminal
        if lines == 0 { return t.usingAltScreen || t.mouseMode != .none }
        let count = min(abs(lines), 10)
        if t.mouseMode != .none {
            let button: TerminalEmulator.MouseButton = lines > 0 ? .wheelUp : .wheelDown
            var bytes = [UInt8]()
            for _ in 0..<count {
                if let e = t.mouseEvent(button, col: col, row: row, press: true) { bytes += e }
            }
            if !bytes.isEmpty { send(bytes) }
            return true
        }
        if t.usingAltScreen {
            for _ in 0..<count { sendSpecial(lines > 0 ? .up : .down) }
            return true
        }
        return false
    }

    /// Tell the shell the current terminal size.
    func fitTerminal() {
        run("stty cols \(terminal.cols) rows \(terminal.rows)")
    }

    /// Run one of the suggested actions for a tapped word.
    func perform(_ action: TappedWord.Action) {
        tappedWord = nil
        if action.hostURL != nil { return }
        run(action.command, enter: action.run)
    }

    // MARK: - Console input

    func send(_ bytes: [UInt8]) {
        if let r = remote { r.sendInput(bytes); return }
        machine?.sendConsoleInput(bytes)
    }

    /// Text typed on the keyboard (applies the Ctrl/Alt latches).
    func type(_ text: String) {
        var out = [UInt8]()
        for ch in text {
            var bytes = Array(String(ch).utf8)
            if ch == "\n" { bytes = [0x0D] }
            if ctrlLatched, bytes.count == 1 {
                bytes = [VMSession.controlCode(bytes[0])]
                ctrlLatched = false
            }
            if altLatched {
                bytes = [0x1B] + bytes
                altLatched = false
            }
            out += bytes
        }
        send(out)
    }

    static func controlCode(_ b: UInt8) -> UInt8 {
        switch b {
        case 0x61...0x7A: return b - 0x60
        case 0x41...0x5A: return b - 0x40
        case 0x40, 0x20: return 0x00
        case 0x5B: return 0x1B
        case 0x5C: return 0x1C
        case 0x5D: return 0x1D
        case 0x5E: return 0x1E
        case 0x5F, 0x2F: return 0x1F
        case 0x3F: return 0x7F
        default: return b
        }
    }

    /// Special keys for the terminal.
    enum SpecialKey {
        case up, down, left, right, home, end, pageUp, pageDown, insert, delete, escape, tab, backTab
        case function(Int)
    }

    func sendSpecial(_ k: SpecialKey) {
        let app = terminal.appCursorKeys
        let seq: String
        switch k {
        case .up: seq = app ? "\u{1B}OA" : "\u{1B}[A"
        case .down: seq = app ? "\u{1B}OB" : "\u{1B}[B"
        case .right: seq = app ? "\u{1B}OC" : "\u{1B}[C"
        case .left: seq = app ? "\u{1B}OD" : "\u{1B}[D"
        case .home: seq = "\u{1B}[H"
        case .end: seq = "\u{1B}[F"
        case .pageUp: seq = "\u{1B}[5~"
        case .pageDown: seq = "\u{1B}[6~"
        case .insert: seq = "\u{1B}[2~"
        case .delete: seq = "\u{1B}[3~"
        case .escape: seq = "\u{1B}"
        case .tab: seq = "\t"
        case .backTab: seq = "\u{1B}[Z"
        case .function(let n):
            let table = ["\u{1B}OP", "\u{1B}OQ", "\u{1B}OR", "\u{1B}OS", "\u{1B}[15~", "\u{1B}[17~", "\u{1B}[18~",
                         "\u{1B}[19~", "\u{1B}[20~", "\u{1B}[21~", "\u{1B}[23~", "\u{1B}[24~"]
            seq = (n >= 1 && n <= 12) ? table[n - 1] : ""
        }
        var bytes = Array(seq.utf8)
        if altLatched { bytes = [0x1B] + bytes; altLatched = false }
        send(bytes)
    }

    func paste(_ text: String) {
        var bytes = Array(text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r").utf8)
        if terminal.bracketedPaste { bytes = Array("\u{1B}[200~".utf8) + bytes + Array("\u{1B}[201~".utf8) }
        send(bytes)
    }

    // MARK: - Graphical display input

    var framebuffer: UnsafeMutableRawPointer? {
        return machine?.vram?.host ?? remoteFramebuffer
    }

    /// A key press/release on the graphical display (Linux input key code).
    func displayKey(_ code: UInt16, down: Bool) {
        if let r = remote {
            if r.keyboardReady { r.control(down ? RemoteEngineCommand.keyDown : RemoteEngineCommand.keyUp, Int(code)) }
            return
        }
        guard let m = machine else { return }
        m.post { [weak m] in
            guard let m = m else { return }
            if let kb = m.keyboard, kb.isReady {
                kb.key(code, down: down)
            }
        }
    }

    /// Whether the guest has a keyboard driver bound (otherwise we fall back to the console).
    var displayKeyboardReady: Bool {
        if let r = remote { return r.keyboardReady }
        return machine?.keyboard?.isReady ?? false
    }

    /// Type text on the graphical display.
    func displayType(_ text: String) {
        guard machine != nil || remote != nil else { return }
        if !displayKeyboardReady {
            type(text)
            return
        }
        for scalar in text.unicodeScalars {
            guard scalar.value < 128 else { continue }
            var c = UInt8(scalar.value)
            if c == 0x0A { c = 0x0D }
            guard let (code, shift) = KeyCodes.forCharacter(c) else { continue }
            let ctrl = ctrlLatched
            if ctrl { displayKey(KeyCodes.leftCtrl, down: true) }
            if shift { displayKey(KeyCodes.leftShift, down: true) }
            displayKey(code, down: true)
            displayKey(code, down: false)
            if shift { displayKey(KeyCodes.leftShift, down: false) }
            if ctrl { displayKey(KeyCodes.leftCtrl, down: false); ctrlLatched = false }
        }
    }

    func displayBackspace() {
        if !displayKeyboardReady { send([0x7F]); return }
        displayKey(14, down: true)
        displayKey(14, down: false)
    }

    /// Absolute pointer position (0...1) and left button state.
    func pointer(x: Double, y: Double, pressed: Bool?) {
        if let r = remote {
            if r.tabletReady { r.pointer(x: x, y: y, button: pressed == nil ? nil : VirtioInput.BTN_LEFT, down: pressed ?? false) }
            return
        }
        guard let m = machine else { return }
        m.post { [weak m] in
            guard let t = m?.tablet, t.isReady else { return }
            t.pointer(x: x, y: y)
            if let p = pressed { t.button(VirtioInput.BTN_LEFT, down: p) }
        }
    }

    func rightClick(x: Double, y: Double) {
        if let r = remote {
            if r.tabletReady {
                r.pointer(x: x, y: y, button: VirtioInput.BTN_RIGHT, down: true)
                r.pointer(x: x, y: y, button: VirtioInput.BTN_RIGHT, down: false)
            }
            return
        }
        guard let m = machine else { return }
        m.post { [weak m] in
            guard let t = m?.tablet, t.isReady else { return }
            t.pointer(x: x, y: y)
            t.button(VirtioInput.BTN_RIGHT, down: true)
            t.button(VirtioInput.BTN_RIGHT, down: false)
        }
    }

    func scroll(_ delta: Int32) {
        if let r = remote {
            if r.tabletReady { r.control(RemoteEngineCommand.wheel, Int(delta)) }
            return
        }
        guard let m = machine else { return }
        m.post { [weak m] in
            guard let t = m?.tablet, t.isReady else { return }
            t.wheel(delta)
        }
    }
}

enum SessionError: Error, LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}
