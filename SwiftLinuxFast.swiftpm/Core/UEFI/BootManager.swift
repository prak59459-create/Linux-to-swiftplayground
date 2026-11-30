// BootManager.swift
// UEFI boot manager: boot options from NVRAM, removable media fallback,
// direct kernel boot, and an interactive text menu on the console.

import Foundation

public final class BootManager {
    unowned let fw: UEFIFirmware

    public struct Option {
        public var title: String
        public var kind: Kind
        public enum Kind {
            case loadOption(number: UInt16, option: EFIVariableStore.LoadOption)
            case file(device: EFIBlockDevice, path: String)
            case directKernel
            case reboot
            case powerOff
        }
    }

    enum State {
        case countdown(deadline: UInt64, lastShown: Int)
        case menu
        case booting
    }

    var state: State = .menu
    var options: [Option] = []
    var selection = 0
    var message = ""
    var menuDirty = true
    var initrdHandle: UInt64 = 0
    var initrdBytes: [UInt8] = []
    public var timeoutSeconds = 3
    /// Boot option chosen in the host user interface (set on the emulator thread).
    public var hostChoice: Int? = nil
    /// The host user interface asked to stop the countdown and show the menu.
    public var hostOpenMenu = false

    /// Tell the host UI which options exist and whether the firmware is waiting for a choice.
    func report(active: Bool) {
        fw.onBootStatus?(options.map { $0.title }, selection, active)
    }

    init(firmware: UEFIFirmware) {
        fw = firmware
    }

    func log(_ s: String) { fw.log(s) }

    var console: EFIConsole { return fw.console }

    func out(_ s: String) { fw.machine?.consoleWrite(Array(s.replacingOccurrences(of: "\n", with: "\r\n").utf8)) }

    // MARK: - Option discovery

    func discover() {
        options.removeAll()
        let vars = fw.variables
        for n in vars.bootOrder {
            if let o = vars.bootOption(n), (o.attributes & 1) != 0 {
                options.append(Option(title: o.description.isEmpty ? String(format: "Boot%04X", n) : o.description,
                                      kind: .loadOption(number: n, option: o)))
            }
        }
        if fw.directKernel != nil {
            options.append(Option(title: "Linux kernel (direct EFI boot)", kind: .directKernel))
        }
        for d in fw.disks where d.isPartition {
            guard let fs = d.fat else { continue }
            if let e = fs.lookup("\\EFI\\BOOT\\BOOTRISCV64.EFI"), !e.isDir {
                options.append(Option(title: "EFI Boot: \(diskName(d))", kind: .file(device: d, path: "\\EFI\\BOOT\\BOOTRISCV64.EFI")))
            }
        }
        // Boot loaders installed without a boot entry (e.g. grub-install --no-nvram):
        // look for \EFI\<vendor>\*riscv64.efi on every EFI system partition.
        for d in fw.disks where d.isPartition {
            guard let fs = d.fat, let vendors = fs.listDirectory("\\EFI") else { continue }
            for v in vendors where v.isDir && v.name.uppercased() != "BOOT" {
                guard let files = fs.listDirectory("\\EFI\\" + v.name) else { continue }
                for f in files where !f.isDir && f.name.lowercased().hasSuffix("riscv64.efi") {
                    let path = "\\EFI\\\(v.name)\\\(f.name)"
                    let known = options.contains { opt in
                        if case .loadOption(_, let lo) = opt.kind {
                            return DevicePath.text(lo.devicePath).lowercased().hasSuffix(path.lowercased())
                        }
                        return false
                    }
                    if !known {
                        options.append(Option(title: "\(v.name) (\(f.name)) – \(diskName(d))", kind: .file(device: d, path: path)))
                    }
                }
            }
        }
        options.append(Option(title: "Reboot", kind: .reboot))
        options.append(Option(title: "Power off", kind: .powerOff))
    }

    func diskName(_ d: EFIBlockDevice) -> String {
        let parent = fw.disks.first { !$0.isPartition && $0.storage === d.storage }
        let base = parent?.label ?? "Disk"
        return d.label.isEmpty ? base : "\(base) (\(d.label))"
    }

    var defaultOption: Int? {
        if let next = fw.variables.get("BootNext", .globalVariable), next.data.count >= 2 {
            let n = UInt16(next.data[0]) | (UInt16(next.data[1]) << 8)
            fw.variables.set("BootNext", .globalVariable, 0, [])
            if let i = options.firstIndex(where: { if case .loadOption(let num, _) = $0.kind { return num == n }; return false }) {
                return i
            }
        }
        return options.firstIndex { opt in
            switch opt.kind {
            case .reboot, .powerOff: return false
            default: return true
            }
        }
    }

    // MARK: - State machine

    func start() {
        discover()
        fw.variables.setVolatile("SecureBoot", [0])
        fw.variables.setVolatile("SetupMode", [1])
        fw.variables.setVolatile("PlatformLang", Array("en-US".utf8) + [0])
        fw.variables.setVolatile("PlatformLangCodes", Array("en-US".utf8) + [0])
        fw.variables.setVolatile("Lang", Array("eng".utf8) + [0])
        fw.variables.setVolatile("LangCodes", Array("eng".utf8) + [0])
        fw.variables.setVolatile("OsIndicationsSupported", DevicePath.le64(1))  // BOOT_TO_FW_UI
        out("\u{1B}[0m\nSwiftVM UEFI Firmware v1.0 (RISC-V 64-bit)\n")
        // "Reboot into firmware setup" (e.g. GRUB's fwsetup / systemctl reboot --firmware-setup)
        var toSetup = false
        if let ind = fw.variables.get("OsIndications", .globalVariable), let first = ind.data.first, (first & 1) != 0 {
            toSetup = true
            var data = ind.data
            data[0] &= ~UInt8(1)
            fw.variables.set("OsIndications", .globalVariable, ind.attributes, data)
        }
        if toSetup {
            selection = defaultOption ?? 0
            message = "Firmware setup requested by the operating system."
            state = .menu
            menuDirty = true
        } else if let d = defaultOption {
            selection = d
            state = .countdown(deadline: Machine.monotonicNs() + UInt64(timeoutSeconds) * 1_000_000_000, lastShown: -1)
        } else {
            message = "No bootable device found."
            state = .menu
            menuDirty = true
        }
        report(active: true)
    }

    /// Called every time the CPU reaches the boot manager gate.
    func step(_ h: Hart) {
        if let c = hostChoice {
            hostChoice = nil
            if c >= 0 && c < options.count {
                if case .countdown = state { out("\r\u{1B}[K") }
                selection = c
                boot(h, c)
                return
            }
        }
        if hostOpenMenu {
            hostOpenMenu = false
            if case .countdown = state {
                state = .menu
                menuDirty = true
                out("\n")
            }
        }
        switch state {
        case .booting:
            // Should not happen: an image returned without going through imageReturned.
            state = .menu
            menuDirty = true
        case .countdown(let deadline, let lastShown):
            if let k = console.nextKey() {
                if k.scan == 0x17 || k.scan == 0x0C || k.char == 0x1B || k.scan == 0x10 {
                    state = .menu
                    menuDirty = true
                    out("\n")
                    break
                }
                if k.char == 0x0D { boot(h, selection); return }
            }
            let now = Machine.monotonicNs()
            if now >= deadline {
                out("\r\u{1B}[K")
                boot(h, selection)
                return
            }
            let remaining = Int((deadline - now) / 1_000_000_000) + 1
            if remaining != lastShown {
                out("\rPress ESC for boot menu. Booting \"\(options[selection].title)\" in \(remaining)s... ")
                state = .countdown(deadline: deadline, lastShown: remaining)
            }
            fw.machine?.requestIdle(ms: 50)
        case .menu:
            if menuDirty { drawMenu(); menuDirty = false }
            while let k = console.nextKey() {
                switch (k.scan, k.char) {
                case (0x01, _):
                    selection = (selection + options.count - 1) % options.count; menuDirty = true
                case (0x02, _):
                    selection = (selection + 1) % options.count; menuDirty = true
                case (_, 0x0D):
                    boot(h, selection); return
                case (_, let c) where c >= 0x31 && c <= 0x39:
                    let i = Int(c - 0x31)
                    if i < options.count { selection = i; boot(h, i); return }
                default:
                    break
                }
            }
            if menuDirty { drawMenu(); menuDirty = false }
            fw.machine?.requestIdle(ms: 50)
        }
    }

    func drawMenu() {
        report(active: true)
        var s = "\u{1B}[0m\u{1B}[2J\u{1B}[H"
        s += "\u{1B}[1;37;44m  SwiftVM UEFI Boot Manager                                                    \u{1B}[0m\n\n"
        for (i, o) in options.enumerated() {
            let marker = i == selection ? "\u{1B}[7m > " : "   "
            s += "\(marker)\(i + 1). \(o.title)\u{1B}[0m\n"
        }
        s += "\n"
        if !message.isEmpty { s += "\u{1B}[33m\(message)\u{1B}[0m\n\n" }
        s += "\u{1B}[2mUp/Down: select   Enter: boot   1-9: quick select\u{1B}[0m\n"
        out(s)
    }

    func imageExited(status: UInt64) {
        message = String(format: "Boot option returned (status 0x%llx).", status)
        state = .menu
        menuDirty = true
        discover()
        selection = min(selection, options.count - 1)
    }

    // MARK: - Booting

    func fail(_ msg: String) {
        log(msg)
        message = msg
        state = .menu
        menuDirty = true
    }

    func boot(_ h: Hart, _ index: Int) {
        guard index < options.count else { return }
        let opt = options[index]
        switch opt.kind {
        case .reboot:
            report(active: false)
            fw.machine?.requestReboot()
            fw.machine?.requestIdle(ms: 10)
            return
        case .powerOff:
            report(active: false)
            fw.machine?.requestPowerOff()
            fw.machine?.requestIdle(ms: 10)
            return
        case .directKernel:
            bootDirectKernel(h)
        case .file(let device, let path):
            guard let data = device.fat?.readFile(path) else { fail("Cannot read \(path)"); return }
            let fileDP = DevicePath.filePath(path)
            let (handle, st) = fw.loadImage(data, parent: 0, deviceHandle: device.handle, filePath: fileDP,
                                            fullPath: device.devicePath + fileDP)
            if st != EFIStatus.success { fail(String(format: "Load error 0x%llx for %@", st, path)); return }
            launch(h, handle, title: opt.title)
        case .loadOption(let number, let lo):
            guard let (data, device, file, full) = resolve(lo.devicePath) else {
                fail("Boot option \"\(opt.title)\": device or file not found")
                return
            }
            let (handle, st) = fw.loadImage(data, parent: 0, deviceHandle: device, filePath: file, fullPath: full)
            if st != EFIStatus.success { fail(String(format: "Load error 0x%llx", st)); return }
            if !lo.optionalData.isEmpty { fw.setLoadOptions(handle, lo.optionalData) }
            fw.variables.setVolatile("BootCurrent", [UInt8(number & 0xFF), UInt8(number >> 8)])
            launch(h, handle, title: opt.title)
        }
    }

    func launch(_ h: Hart, _ handle: UInt64, title: String) {
        out("\u{1B}[0m\nBooting \(title)...\n")
        state = .booting
        report(active: false)
        h.x[2] = fw.firmwareStackTop
        _ = fw.startImage(h, handle: handle, returnPC: fw.bootManagerGate)
    }

    /// Resolve a boot option device path: full path, or short-form starting at HD() / File().
    func resolve(_ dp: [UInt8]) -> (data: [UInt8], device: UInt64, file: [UInt8], full: [UInt8])? {
        let nodes = DevicePath.nodes(dp)
        guard !nodes.isEmpty else { return nil }
        if let f = fw.readFile(devicePath: dp) {
            return (f.data, f.device, f.file, dp)
        }
        // Short form: HD(...) node first -> match partition GUID / signature
        let fileNodes = nodes.filter { $0[0] == 4 && $0[1] == 4 }
        var path = ""
        for n in fileNodes {
            let comp = UCS2.decode(Array(n[4...]))
            path += (path.isEmpty || path.hasSuffix("\\") || comp.hasPrefix("\\")) ? comp : "\\" + comp
        }
        if let hd = nodes.first(where: { $0[0] == 4 && $0[1] == 1 }), hd.count >= 42 {
            let sig = Array(hd[24..<40])
            for d in fw.disks where d.isPartition {
                let dpNodes = DevicePath.nodes(d.devicePath)
                guard let mine = dpNodes.last, mine.count >= 42 else { continue }
                if Array(mine[24..<40]) == sig, let fs = d.fat, let data = fs.readFile(path) {
                    let fileDP = fileNodes.flatMap { $0 }
                    return (data, d.handle, fileDP, d.devicePath + fileDP)
                }
            }
        }
        // File only: search all volumes
        if nodes.allSatisfy({ $0[0] == 4 && $0[1] == 4 }) {
            for d in fw.disks where d.fat != nil {
                if let data = d.fat!.readFile(path) {
                    let fileDP = fileNodes.flatMap { $0 }
                    return (data, d.handle, fileDP, d.devicePath + fileDP)
                }
            }
        }
        return nil
    }

    func bootDirectKernel(_ h: Hart) {
        guard let dk = fw.directKernel else { return }
        let kernel: [UInt8]
        do { kernel = try LinuxLoader.loadFile(dk.kernel) } catch { fail("Cannot read kernel: \(error)"); return }
        let (handle, st) = fw.loadImage(kernel, parent: 0, deviceHandle: 0, filePath: [], fullPath: [])
        if st != EFIStatus.success { fail(String(format: "Kernel is not an EFI image (0x%llx)", st)); return }
        if let ip = dk.initrd {
            do { initrdBytes = try LinuxLoader.loadFileRaw(ip) } catch { fail("Cannot read initrd"); return }
            installInitrdLoadFile()
        }
        fw.setLoadOptions(handle, UCS2.encode(dk.cmdline))
        launch(h, handle, title: "Linux kernel")
    }

    /// LINUX_EFI_INITRD_MEDIA_GUID + EFI_LOAD_FILE2_PROTOCOL serving the initrd.
    func installInitrdLoadFile() {
        if initrdHandle != 0 { return }
        let proto = fw.alloc(8)
        fw.bus.write64(proto, fw.gate { [unowned self] h in
            let sizePtr = h.x[13], buf = h.x[14]
            let have = self.fw.r64(sizePtr)
            self.fw.w64(sizePtr, UInt64(self.initrdBytes.count))
            if buf == 0 || have < UInt64(self.initrdBytes.count) { self.fw.ret(h, EFIStatus.bufferTooSmall); return }
            self.fw.writeBytes(buf, self.initrdBytes)
            self.fw.ret(h, EFIStatus.success)
        })
        let hd = fw.newHandle()
        fw.install(hd, .devicePath, fw.allocBytes(DevicePath.vendorMedia(.linuxInitrdMedia) + DevicePath.end))
        fw.install(hd, .loadFile2, proto)
        initrdHandle = hd.id
    }
}
