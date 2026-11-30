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

    let terminal = TerminalEmulator(cols: 80, rows: 25)
    private(set) var machine: Machine?
    private(set) var displayWidth = 0
    private(set) var displayHeight = 0
    private var scopedFolder: URL?
    private var statsTimer: Timer?

    /// Called on the main thread whenever terminal contents changed.
    var onTerminalUpdate: (() -> Void)?

    init(id: UUID) {
        self.id = id
        terminal.onResponse = { [weak self] bytes in
            self?.machine?.sendConsoleInput(bytes)
        }
    }

    var isRunning: Bool { return state != .stopped }

    // MARK: - Lifecycle

    func start(config: VMConfig, folder: URL, defaultShare: URL) throws {
        guard machine == nil else { return }
        var mc = MachineConfig()
        mc.memoryMB = config.memoryMB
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
            m.firmware = UEFIFirmware(nvramPath: nvram)
        }
        m.onConsoleOutput = { [weak self] bytes in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.terminal.feed(bytes)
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
        machine = nil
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
        guard let m = machine else { return }
        m.stop()
    }

    /// Ask the guest to shut down (ACPI-less: we send the command through the console).
    func reboot() {
        machine?.reboot()
    }

    func pause() {
        machine?.pause()
    }

    func resume() {
        machine?.resume()
    }

    // MARK: - Console input

    func send(_ bytes: [UInt8]) {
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
        return machine?.vram?.host
    }

    /// A key press/release on the graphical display (Linux input key code).
    func displayKey(_ code: UInt16, down: Bool) {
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
        return machine?.keyboard?.isReady ?? false
    }

    /// Type text on the graphical display.
    func displayType(_ text: String) {
        guard machine != nil else { return }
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
        guard let m = machine else { return }
        m.post { [weak m] in
            guard let t = m?.tablet, t.isReady else { return }
            t.pointer(x: x, y: y)
            if let p = pressed { t.button(VirtioInput.BTN_LEFT, down: p) }
        }
    }

    func rightClick(x: Double, y: Double) {
        guard let m = machine else { return }
        m.post { [weak m] in
            guard let t = m?.tablet, t.isReady else { return }
            t.pointer(x: x, y: y)
            t.button(VirtioInput.BTN_RIGHT, down: true)
            t.button(VirtioInput.BTN_RIGHT, down: false)
        }
    }

    func scroll(_ delta: Int32) {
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
