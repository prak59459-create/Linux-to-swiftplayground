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
if args.first == "apptest" {
    // End-to-end test of the app model: create the bundled VM, boot it, type a command.
    let docs = URL(fileURLWithPath: args[1])
    try? FileManager.default.removeItem(at: docs)
    try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
    let store = VMStore(documents: docs)
    var created: UUID? = nil
    VMStore.resourceOverride = args[2]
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
    while Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let text = session.terminal.text()
        if !typed && text.contains("root@swiftlinux") {
            typed = true
            session.type("echo APP-OK $((6*7)); uname -m\n")
        }
        if typed && text.contains("APP-OK 42") {
            print(text.split(separator: "\n").suffix(4).joined(separator: "\n"))
            print("apptest: PASS (state \(session.state), \(String(format: "%.0f", session.mips)) MIPS)")
            session.powerOff()
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            exit(0)
        }
    }
    print(session.terminal.text())
    print("apptest: FAIL")
    exit(1)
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
for (t, s) in keyScript {
    let delay = t - Date().timeIntervalSince(start)
    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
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
