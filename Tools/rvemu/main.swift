import Foundation
import VMCore
@testable import AppModel

setvbuf(stdout, nil, _IONBF, 0)
var args = Array(CommandLine.arguments.dropFirst())
if args.first == "unpack" {
    let t0 = Date()
    try SVMZ.unpack(from: args[1], to: args[2]) { p in fputs(String(format: "\r%.0f%%", p * 100), stderr) }
    fputs(String(format: "\nunpacked in %.1fs\n", Date().timeIntervalSince(t0)), stderr)
    exit(0)
}
if args.first == "unxz" {
    // rvemu unxz <file.xz> <output> [threads]: test of the app's .xz unpacker.
    let t0 = Date()
    do {
        try XZ.unpack(from: args[1], to: args[2], threads: args.count > 3 ? Int(args[3])! : 4) { p in
            fputs(String(format: "\r%.0f%%", p * 100), stderr)
        }
    } catch {
        print("unxz: \(error.localizedDescription)")
        exit(1)
    }
    fputs(String(format: "\nunpacked in %.1fs\n", Date().timeIntervalSince(t0)), stderr)
    exit(0)
}
if args.first == "xzwrap" {
    // rvemu xzwrap <file.xz> <prefix> [count]: write the first blocks as
    // one-block streams, as the app hands them to the Compression framework.
    let fd = open(args[1], O_RDONLY)
    var st = stat()
    _ = fstat(fd, &st)
    let list = try XZ.blocks(fd, fileSize: UInt64(st.st_size))
    for (n, b) in list.prefix(args.count > 3 ? Int(args[3])! : 3).enumerated() {
        let stored = Int(b.storedSize)
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: XZ.streamHeaderSize + stored + XZ.streamTrailerSpace)
        try XZ.readFully(fd, buf + XZ.streamHeaderSize, stored, b.fileOffset)
        let extra = XZ.makeStream(buf, b)
        FileManager.default.createFile(atPath: "\(args[2])\(n).xz", contents: Data(bytes: buf, count: XZ.streamHeaderSize + stored + extra))
        buf.deallocate()
        print("block \(n): output \(b.outputOffset) +\(b.uncompressedSize)")
    }
    exit(0)
}
if args.first == "desktoptest" {
    // rvemu desktoptest <docs> <image.raw.xz> <screenshot.png> [seconds] [cpus]
    // The app's path for a ready-made disk image from the OS catalog: make
    // the machine, unpack the image into its disk, boot it and save the
    // screen every 10 s (RVJIT=1: on the JIT engine in Chromium). Text in the
    // file named by RVKEYFILE is typed on the virtual keyboard.
    let docs = URL(fileURLWithPath: args[1])
    try? FileManager.default.removeItem(at: docs)
    try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
    if ProcessInfo.processInfo.environment["RVJIT"] == "1" {
        VMStore.resourceDirectory = "SwiftLinux.swiftpm/Resources"
        VMSession.remoteEngineFactory = { BrowserEngine() }
    }
    let store = VMStore(documents: docs)
    let vm = store.createEmptyVM(name: "Desktop", memoryMB: 2048, diskGB: 16, display: true,
                                 cpus: args.count > 5 ? Int(args[5])! : 4)
    let xz = store.folder(for: vm.id).appendingPathComponent("image.raw.xz")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: args[2]), to: xz)
    var unpacked: Bool? = nil
    let t0 = Date()
    store.installDiskImage(xz, to: vm.id) { ok in unpacked = ok }
    while unpacked == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
    guard unpacked == true, let cfg = store.config(vm.id) else { print("desktoptest: unpack failed: \(store.errorMessage ?? "")"); exit(1) }
    let disk = store.folder(for: vm.id).appendingPathComponent("disk0.img").path
    let size = (try? FileManager.default.attributesOfItem(atPath: disk))?[.size] as? UInt64 ?? 0
    print(String(format: "unpacked in %.1fs: disks %@, disk0 %.1f GB, xz kept: %@", Date().timeIntervalSince(t0),
                 cfg.disks.map { $0.fileName }.description, Double(size) / 1e9,
                 FileManager.default.fileExists(atPath: xz.path) ? "yes" : "no"))
    store.start(vm.id)
    let session = store.session(for: vm.id)
    let deadline = Date().addingTimeInterval(Double(args.count > 4 ? args[4] : "900")!)
    var lastShot = Date()
    let keyFile = ProcessInfo.processInfo.environment["RVKEYFILE"]
    while Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        if let f = keyFile, let s = try? String(contentsOfFile: f, encoding: .utf8) {
            unlink(f)
            session.displayType(s.replacingOccurrences(of: "\\n", with: "\n"))
        }
        if Date().timeIntervalSince(lastShot) >= 10, let fb = session.framebuffer, session.displayWidth > 0 {
            lastShot = Date()
            writePNG(args[3] + ".tmp", fb, session.displayWidth, session.displayHeight)
            rename(args[3] + ".tmp", args[3])
            print(String(format: "[%4.0fs] %@ %.0f MIPS", Date().timeIntervalSince(t0), "\(session.state)", session.mips))
        }
    }
    session.powerOff()
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    exit(0)
}
if args.first == "apptest" {
    // End-to-end test of the app model: create the bundled VM, boot it, type a command.
    let docs = URL(fileURLWithPath: args[1])
    try? FileManager.default.removeItem(at: docs)
    try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
    let store = VMStore(documents: docs)
    var created: UUID? = nil
    VMStore.resourceOverride = args[2]
    if ProcessInfo.processInfo.environment["RVJIT"] == "1" {
        // Run the machine on the WebAssembly engine in Chromium (as the app
        // does in a WKWebView). Needs Resources/engine.svmz and Playwright.
        VMStore.resourceDirectory = "SwiftLinux.swiftpm/Resources"
        VMSession.remoteEngineFactory = { BrowserEngine() }
    }
    store.createBundledAlpine(name: "Test Alpine") { id in created = id }
    let t0 = Date()
    while created == nil && Date().timeIntervalSince(t0) < 120 {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        if let e = store.errorMessage { print("error:", e); exit(1) }
    }
    guard let id = created else { print("create timed out"); exit(1) }
    print("created VM", id, "disks:", store.config(id)?.disks.map { $0.fileName } ?? [])
    store.start(id)
    let session = store.session(for: id)
    let deadline = Date().addingTimeInterval(Double(args.count > 3 ? args[3] : "240")!)
    var typed = false
    var bootChosen = false
    var step = 0
    func fail(_ why: String) -> Never {
        print(session.terminal.text())
        print("apptest: FAIL (\(why))")
        exit(1)
    }
    /// Find a word on screen and tap it like a finger would.
    func tap(_ word: String) -> Bool {
        let t = session.terminal
        for (y, row) in t.screen.enumerated() {
            let line = TerminalTap.text(row[0..<row.count])
            guard let r = line.range(of: " " + word, options: .backwards) else { continue }
            let col = line.distance(from: line.startIndex, to: r.lowerBound) + 1
            session.terminalTapped(col: col, row: y, back: 0)
            return true
        }
        return false
    }
    while Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let text = session.terminal.text()
        if !bootChosen && session.firmwareMenuActive && !session.bootOptions.isEmpty {
            bootChosen = true
            print("boot menu:", session.bootOptions, "selected", session.bootSelection)
            session.chooseBootOption(session.bootSelection)
        }
        if !typed && text.contains("root@swiftlinux") {
            typed = true
            session.type("echo APP-OK $((6*7)); uname -m\n")
        }
        if typed && step == 0 && text.contains("APP-OK 42") {
            print(text.split(separator: "\n").suffix(4).joined(separator: "\n"))
            if !bootChosen { fail("boot menu was not offered") }
            step = 1
            session.run("cd / && ls -la")
        } else if step == 1 && text.contains(" etc") && text.hasSuffix("/#") {
            if !tap("etc") { fail("etc not on screen") }
            guard let w = session.tappedWord, w.text == "etc", w.kind == .directory else {
                fail("tapped word: \(String(describing: session.tappedWord))")
            }
            print("tapped:", w.text, w.kind, w.actions.map { $0.title })
            session.perform(w.actions[0])
            step = 2
        } else if step == 2 && text.contains("root@swiftlinux:/etc#") {
            if session.tappedWord != nil { fail("action card still shown") }
            session.run("htop")
            step = 3
        } else if step == 3 && session.fullScreenApp && session.terminal.mouseMode != .none {
            print("htop: full screen, mouse mode", session.terminal.mouseMode, "sgr", session.terminal.sgrMouse)
            session.terminalTapped(col: 5, row: 5, back: 0)
            if session.tappedWord != nil { fail("word action inside a full-screen program") }
            session.padKey(.char("q"), display: false)
            step = 4
        } else if step == 4 && !session.fullScreenApp && session.terminal.mouseMode == .none {
            print("apptest: PASS (state \(session.state), \(String(format: "%.0f", session.mips)) MIPS)")
            session.powerOff()
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            exit(0)
        }
    }
    print("stopped at step", step)
    print(session.terminal.text())
    print("apptest: FAIL")
    exit(1)
}
if args.first == "loopbench" {
    // Interpreter micro benchmark: run a bare-metal binary in M-mode until it
    // reaches the `done` address, several times, and report the best speed.
    let bin = [UInt8](try Data(contentsOf: URL(fileURLWithPath: args[1])))
    let doneAddr = UInt64(args[2], radix: 16)!
    var best = Double.infinity
    var count: UInt64 = 0
    for _ in 0..<5 {
        let bus = Bus()
        let ram = MemoryRegion(base: 0x8000_0000, size: 64 << 20)
        bus.addRAM(ram)
        bus.writeData(0x8000_0000, bin)
        let h = Hart(bus: bus)
        h.reset(pc: 0x8000_0000)
        var n: UInt64 = 0
        let t0 = Date()
        while h.s.pointee.pc != doneAddr && n < 2_000_000_000 {
            n &+= UInt64(h.execute(1 << 16))
        }
        let el = Date().timeIntervalSince(t0)
        best = min(best, el)
        count = n
    }
    print(String(format: "loopbench: %.1f M instructions, best %.3f s, %.1f MIPS, %.2f ns/inst", Double(count) / 1e6, best, Double(count) / best / 1e6, best * 1e9 / Double(count)))
    exit(0)
}
if args.first == "engineserver" {
    // Test stand-in for the app's side of the WebAssembly engine: serves the
    // engine page, engine.wasm and the fs/ requests (EngineFileServer) over HTTP.
    //   rvemu engineserver <port> <resources dir> <engine.wasm> <allowed folder>...
    let resources = URL(fileURLWithPath: args[2])
    let wasmPath = args[3]
    let files = EngineFileServer(roots: Array(args.dropFirst(4)))
    let filesLock = NSLock()
    guard let server = LoopbackHTTPServer(port: UInt16(args[1])!, handler: { path, query, body in
        if path.hasPrefix("/fs/") {
            filesLock.lock()
            defer { filesLock.unlock() }
            let r = files.handle(op: String(path.dropFirst(4)), query: EngineFileServer.parseQuery(query), body: body)
            return (r.status, r.contentType, r.data)
        }
        if path == "/engine.wasm" {
            return (200, "application/wasm", (try? Data(contentsOf: URL(fileURLWithPath: wasmPath))) ?? Data())
        }
        let name = String(path.dropFirst())
        if !name.contains("/"), let d = try? Data(contentsOf: resources.appendingPathComponent(name)) {
            return (200, name.hasSuffix(".html") ? "text/html; charset=utf-8" : "application/javascript", d)
        }
        return (404, "text/plain", Data())
    }) else { print("cannot listen"); exit(1) }
    server.start()
    print("engineserver listening on \(server.port)")
    while true { sleep(1000) }
}
if args.first == "natbridge" {
    // The app's network for an emulator in another process (tests of the
    // WebAssembly engine): Ethernet frames on stdin/stdout, each prefixed with
    // its length (u32 little endian). Arguments: host:guest port forwards.
    let forwards: [(host: UInt16, guest: UInt16)] = args.dropFirst().compactMap { a in
        let p = a.split(separator: ":")
        guard p.count == 2, let h = UInt16(p[0]), let g = UInt16(p[1]) else { return nil }
        return (h, g)
    }
    let host = NATHost(portForwards: forwards)
    let outLock = NSLock()
    host.onFrames = { frames in
        outLock.lock()
        var buf = [UInt8]()
        for f in frames {
            let n = UInt32(f.count)
            buf += [UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8(n >> 24)]
            buf += f
        }
        var off = 0
        while off < buf.count {
            let w = buf.withUnsafeBytes { write(1, $0.baseAddress! + off, buf.count - off) }
            if w <= 0 { exit(0) }
            off += w
        }
        outLock.unlock()
    }
    host.onLog = { fputs($0 + "\n", stderr) }
    host.start()
    var pending = [UInt8]()
    var chunk = [UInt8](repeating: 0, count: 65536)
    while true {
        let r = chunk.withUnsafeMutableBytes { read(0, $0.baseAddress!, 65536) }
        if r <= 0 { break }
        pending += chunk[0..<r]
        var frames = [[UInt8]]()
        while pending.count >= 4 {
            let n = Int(pending[0]) | Int(pending[1]) << 8 | Int(pending[2]) << 16 | Int(pending[3]) << 24
            if pending.count < 4 + n { break }
            frames.append(Array(pending[4..<(4 + n)]))
            pending.removeFirst(4 + n)
        }
        host.send(frames)
    }
    host.stop()
    exit(0)
}
if args.first == "taptest" {
    // Unit checks for tapping on terminal text and mouse reports.
    var failures = 0
    func check(_ ok: Bool, _ what: String) {
        print(ok ? "ok  " : "FAIL", what)
        if !ok { failures += 1 }
    }
    let t = TerminalEmulator(cols: 80, rows: 10)
    t.feed(Array("total 8\r\n".utf8))
    t.feed(Array("drwxr-xr-x    2 root     root          4096 Nov 30 16:45 \u{1B}[1;34mbin\u{1B}[0m\r\n".utf8))
    t.feed(Array("lrwxrwxrwx    1 root     root            12 Nov 30 16:45 \u{1B}[1;36msh\u{1B}[0m -> /bin/busybox\r\n".utf8))
    t.feed(Array("-rwxr-xr-x    1 root     root           120 Nov 30 16:45 \u{1B}[1;32mrun.sh\u{1B}[0m\r\n".utf8))
    t.feed(Array("-rw-r--r--    1 root     root           120 Nov 30 16:45 notes.txt\r\n".utf8))
    t.feed(Array("\u{1B}[1;32mroot@swiftlinux\u{1B}[0m:\u{1B}[1;34m~\u{1B}[0m# see https://alpinelinux.org/. \u{1B}[1;34mdocs\u{1B}[0m  tool*  'my file'\r\n".utf8))
    func wordAt(_ row: Int, _ needle: String) -> TappedWord? {
        let line = TerminalTap.text(t.screen[row][0..<t.cols])
        guard let r = line.range(of: needle) else { return nil }
        return TerminalTap.word(in: t.screen[row], col: line.distance(from: line.startIndex, to: r.lowerBound))
    }
    check(wordAt(1, "bin")?.kind == .directory && wordAt(1, "bin")?.text == "bin", "ls -l directory")
    check(wordAt(1, "root") == nil, "ls -l owner column is ignored")
    check(wordAt(2, "sh ")?.kind == .link, "ls -l symlink")
    check(wordAt(2, "/bin/busybox")?.text == "/bin/busybox", "symlink target")
    check(wordAt(3, "run.sh")?.kind == .executable, "ls -l executable")
    check(wordAt(4, "notes.txt")?.kind == .other, "ls -l plain file")
    check(wordAt(5, "root@") == nil, "prompt is ignored")
    let url = wordAt(5, "https")
    check(url?.kind == .url && url?.text == "https://alpinelinux.org/", "web address: \(url?.text ?? "nil")")
    check(url?.actions.first?.hostURL != nil, "web address opens on the iPad")
    check(wordAt(5, "docs")?.kind == .directory, "coloured directory name")
    let tool = wordAt(5, "tool")
    check(tool?.kind == .executable && tool?.text == "tool", "ls -F executable marker")
    check(wordAt(5, "file'")?.text == "file", "quotes are stripped")
    check(TerminalTap.word(in: t.screen[0], col: 60) == nil, "blank space")
    check(TappedWord(text: "my dir", kind: .directory).actions[0].command == "cd 'my dir' && ls -la", "shell quoting")
    // Mouse reports
    check(t.mouseEvent(.left, col: 1, row: 1, press: true) == nil, "no mouse report unless requested")
    t.feed(Array("\u{1B}[?1000h".utf8))
    check(t.mouseEvent(.left, col: 0, row: 0, press: true) == [0x1B, 0x5B, 0x4D, 32, 33, 33], "X10 encoding press")
    check(t.mouseEvent(.left, col: 4, row: 2, press: false) == [0x1B, 0x5B, 0x4D, 35, 37, 35], "X10 encoding release")
    t.feed(Array("\u{1B}[?1006h".utf8))
    check(t.mouseEvent(.left, col: 9, row: 4, press: true).map { String(decoding: $0, as: UTF8.self) } == "\u{1B}[<0;10;5M", "SGR press")
    check(t.mouseEvent(.left, col: 9, row: 4, press: false).map { String(decoding: $0, as: UTF8.self) } == "\u{1B}[<0;10;5m", "SGR release")
    check(t.mouseEvent(.wheelUp, col: 0, row: 0, press: true).map { String(decoding: $0, as: UTF8.self) } == "\u{1B}[<64;1;1M", "SGR wheel")
    t.feed(Array("\u{1B}[?1000l\u{1B}[?1006l".utf8))
    check(t.mouseMode == .none && !t.sgrMouse, "mouse reports switched off")
    print(failures == 0 ? "taptest: PASS" : "taptest: FAIL (\(failures))")
    exit(failures == 0 ? 0 : 1)
}
if args.first == "termtest" {
    let t = TerminalEmulator(cols: 20, rows: 5)
    t.onResponse = { print("response:", String(decoding: $0, as: UTF8.self).debugDescription) }
    t.feed(Array("hello\r\nworld 日本語\u{1B}[1;31mred\u{1B}[0m\r\n\u{1B}[6n".utf8))
    t.feed(Array("abcdefghijklmnopqrstuvwxyz0123456789\r\n\u{1B}[2;3Hxx\u{1B}[K".utf8))
    print(t.text())
    print("cursor", t.cursorX, t.cursorY)
    exit(0)
}
var config = MachineConfig()
var kernel: String? = nil
var initrd: String? = nil
var cmdline = "console=ttyS0 earlycon=sbi"
var maxSeconds: Double = 0
var uefi = false
var firmware: String? = nil
var inputScript: [(Double, String)] = []
var screenshot: String? = nil
var keyScript: [(Double, String)] = []
var i = 0
while i < args.count {
    let a = args[i]
    func next() -> String { i += 1; return args[i] }
    switch a {
    case "-kernel": kernel = next()
    case "-initrd": initrd = next()
    case "-append": cmdline = next()
    case "-m": config.memoryMB = Int(next())!
    case "-smp": config.cpus = Int(next())!
    case "-drive": config.disks.append(DiskConfig(path: next()))
    case "-cdrom": config.disks.append(DiskConfig(path: next(), readOnly: true, isCDROM: true))
    case "-nonet": config.network = false
    case "-share": config.sharedFolder = next()
    case "-display": let p = next().split(separator: "x"); config.display = (Int(p[0])!, Int(p[1])!)
    case "-time": maxSeconds = Double(next())!
    case "-uefi": uefi = true
    case "-bios": firmware = next()
    case "-nvram": config.nvramPath = next()
    case "-screenshot": screenshot = next()
    case "-keys":
        let spec = next()
        let parts = spec.split(separator: ":", maxSplits: 1)
        keyScript.append((Double(parts[0])!, String(parts[1]).replacingOccurrences(of: "\\n", with: "\n")))
    case "-input":
        let spec = next()
        let parts = spec.split(separator: ":", maxSplits: 1)
        inputScript.append((Double(parts[0])!, String(parts[1]).replacingOccurrences(of: "\\n", with: "\n")))
    default:
        print("unknown arg \(a)"); exit(1)
    }
    i += 1
}
if uefi {
    config.boot = .uefi
} else if let k = kernel, firmware == nil {
    config.boot = .linux(kernel: k, initrd: initrd, cmdline: cmdline)
} else if let fw = firmware {
    config.boot = .firmware(path: fw, payload: kernel, initrd: initrd, cmdline: cmdline)
} else {
    config.boot = .uefi
}
let machine = try Machine(config: config)
if uefi {
    let fw = UEFIFirmware(nvramPath: config.nvramPath)
    if let k = kernel { fw.directKernel = (k, initrd, cmdline) }
    machine.firmware = fw
}
machine.onConsoleOutput = { bytes in
    bytes.withUnsafeBytes { _ = fwrite($0.baseAddress!, 1, bytes.count, stdout) }
}
machine.onLog = { s in fputs("[vm] \(s)\n", stderr) }
let done = DispatchSemaphore(value: 0)
machine.onPowerStateChange = { st in
    if st == .poweredOff { done.signal() }
}
let start = Date()
if let lim = ProcessInfo.processInfo.environment["RVMAXINSN"], let limit = UInt64(lim) {
    Thread {
        while machine.instructionsExecuted < limit { usleep(20000) }
        let el = Date().timeIntervalSince(start)
        fputs(String(format: "\n[vm] reached %llu instructions in %.2fs (%.1f MIPS)\n", machine.instructionsExecuted, el, Double(machine.instructionsExecuted) / el / 1e6), stderr)
        exit(0)
    }.start()
}
var profile = [UInt64: Int]()
let profLock = NSLock()
if ProcessInfo.processInfo.environment["RVPROF"] != nil {
    Thread {
        while true {
            usleep(1000)
            let pc = machine.hart.s.pointee.pc
            profLock.lock(); profile[pc, default: 0] += 1; profLock.unlock()
        }
    }.start()
}
machine.start()
if let every = ProcessInfo.processInfo.environment["RVSHOTEVERY"].flatMap(Double.init), let shot = screenshot,
   let v = machine.vram, let d = config.display {
    // Refresh the screenshot periodically (to watch a graphical boot).
    Thread {
        while true {
            Thread.sleep(forTimeInterval: every)
            writePNG(shot + ".tmp", v.host, d.width, d.height)
            rename(shot + ".tmp", shot)
        }
    }.start()
}
if ProcessInfo.processInfo.environment["RVMIPS"] != nil {
    // Print the emulator speed once per second (for benchmarking).
    Thread {
        var last = machine.instructionsExecuted
        var lastT = Date()
        while true {
            Thread.sleep(forTimeInterval: 1)
            let n = machine.instructionsExecuted
            let t = Date()
            fputs(String(format: "[mips] %.1f\n", Double(n &- last) / t.timeIntervalSince(lastT) / 1e6), stderr)
            last = n
            lastT = t
        }
    }.start()
}
// stdin passthrough
let stdinThread = Thread {
    var buf = [UInt8](repeating: 0, count: 256)
    while true {
        let n = read(0, &buf, 256)
        if n <= 0 { break }
        machine.sendConsoleInput(Array(buf[0..<n]))
    }
}
if inputScript.isEmpty { stdinThread.start() }
func typeKeys(_ s: String) {
    machine.post {
        guard let kb = machine.keyboard else { return }
        for c in s.utf8 {
            if let (code, shift) = KeyCodes.forCharacter(c) {
                if shift { kb.key(KeyCodes.leftShift, down: true) }
                kb.key(code, down: true); kb.key(code, down: false)
                if shift { kb.key(KeyCodes.leftShift, down: false) }
            }
        }
    }
}
if let keyFile = ProcessInfo.processInfo.environment["RVKEYFILE"] {
    // Type the contents of this file on the virtual keyboard whenever it appears
    // (then delete it): drive a graphical guest by hand.
    Thread {
        while true {
            Thread.sleep(forTimeInterval: 0.5)
            if let s = try? String(contentsOfFile: keyFile, encoding: .utf8) {
                unlink(keyFile)
                typeKeys(s.replacingOccurrences(of: "\\n", with: "\n"))
            }
        }
    }.start()
}
for (t, s) in keyScript {
    let delay = t - Date().timeIntervalSince(start)
    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
    typeKeys(s)
}
for (t, s) in inputScript {
    let delay = t - Date().timeIntervalSince(start)
    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
    machine.sendConsoleInput(Array(s.utf8))
}
if maxSeconds > 0 {
    let remaining = maxSeconds - Date().timeIntervalSince(start)
    _ = done.wait(timeout: .now() + max(0, remaining))
} else {
    done.wait()
}
if let shot = screenshot, let v = machine.vram, let d = config.display {
    writePNG(shot, v.host, d.width, d.height)
}
let el = Date().timeIntervalSince(start)
if !profile.isEmpty, let mapPath = ProcessInfo.processInfo.environment["RVPROF"] {
    var syms = [(UInt64, String)]()
    if let text = try? String(contentsOfFile: mapPath, encoding: .utf8) {
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count >= 3, let a = UInt64(parts[0], radix: 16) { syms.append((a, String(parts[2]))) }
        }
    }
    syms.sort { $0.0 < $1.0 }
    var bySym = [String: Int]()
    profLock.lock()
    for (pc, c) in profile {
        var lo = 0, hi = syms.count - 1, best = -1
        while lo <= hi { let mid = (lo + hi) / 2; if syms[mid].0 <= pc { best = mid; lo = mid + 1 } else { hi = mid - 1 } }
        let name = best >= 0 ? syms[best].1 : String(format: "%llx", pc)
        bySym[name, default: 0] += c
    }
    profLock.unlock()
    let total = bySym.values.reduce(0, +)
    for (k, v) in bySym.sorted(by: { $0.value > $1.value }).prefix(40) {
        fputs(String(format: "%6.2f%% %@\n", Double(v) * 100 / Double(total), k), stderr)
    }
}
fputs(String(format: "\n[vm] %.1fs, %.1f M instructions, %.1f MIPS avg\n", el, Double(machine.instructionsExecuted)/1e6, Double(machine.instructionsExecuted)/el/1e6), stderr)
exit(0)

func writePNG(_ path: String, _ fb: UnsafeMutableRawPointer, _ w: Int, _ h: Int) {
    func be32(_ v: UInt32) -> [UInt8] { return [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    func chunk(_ type: String, _ data: [UInt8]) -> [UInt8] {
        let t = Array(type.utf8)
        return be32(UInt32(data.count)) + t + data + be32(CRC32.checksum(t + data))
    }
    var raw = [UInt8]()
    raw.reserveCapacity((w * 3 + 1) * h)
    let px = fb.assumingMemoryBound(to: UInt32.self)
    for y in 0..<h {
        raw.append(0)
        for x in 0..<w {
            let v = px[y * w + x]
            raw.append(UInt8((v >> 16) & 0xFF)); raw.append(UInt8((v >> 8) & 0xFF)); raw.append(UInt8(v & 0xFF))
        }
    }
    // zlib stream with stored blocks
    var z: [UInt8] = [0x78, 0x01]
    var i = 0
    while i < raw.count {
        let n = min(65535, raw.count - i)
        let final: UInt8 = i + n >= raw.count ? 1 : 0
        z.append(final)
        z += [UInt8(n & 0xFF), UInt8(n >> 8), UInt8(~n & 0xFF), UInt8((~n >> 8) & 0xFF)]
        z += raw[i..<(i + n)]
        i += n
    }
    var a: UInt32 = 1, b: UInt32 = 0
    for c in raw { a = (a + UInt32(c)) % 65521; b = (b + a) % 65521 }
    z += be32((b << 16) | a)
    var png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    png += chunk("IHDR", be32(UInt32(w)) + be32(UInt32(h)) + [8, 2, 0, 0, 0])
    png += chunk("IDAT", z)
    png += chunk("IEND", [])
    FileManager.default.createFile(atPath: path, contents: Data(png))
}
