// LinuxLoader.swift
// Direct Linux boot (RISC-V boot protocol) and raw M-mode firmware loading.

import Foundation

public enum LinuxLoader {

    /// Read a whole file (decompressing gzip transparently).
    public static func loadFile(_ path: String) throws -> [UInt8] {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw MachineError.cannotReadFile(path)
        }
        var bytes = [UInt8](data)
        if bytes.count > 2 && bytes[0] == 0x1F && bytes[1] == 0x8B {
            if let d = Gzip.decompress(bytes) { bytes = d } else { throw MachineError.badImage("corrupt gzip: \(path)") }
        }
        return bytes
    }

    static func le64(_ b: [UInt8], _ o: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(b[o + i]) << (8 * UInt64(i)) }
        return v
    }

    /// Information from the RISC-V Linux Image header.
    public struct ImageHeader {
        public var textOffset: UInt64
        public var imageSize: UInt64
        public var valid: Bool
    }

    public static func parseHeader(_ k: [UInt8]) -> ImageHeader {
        guard k.count >= 64 else { return ImageHeader(textOffset: 0x20_0000, imageSize: UInt64(k.count), valid: false) }
        let magic2 = Array(k[0x38..<0x3C])
        let valid = magic2 == [0x52, 0x53, 0x43, 0x05] || Array(k[0x30..<0x35]) == Array("RISCV".utf8)
        var off = le64(k, 8)
        var size = le64(k, 16)
        if !valid { off = 0x20_0000; size = UInt64(k.count) }
        if size < UInt64(k.count) { size = UInt64(k.count) }
        return ImageHeader(textOffset: off, imageSize: size, valid: valid)
    }

    public static func boot(machine m: Machine, kernelPath: String, initrdPath: String?, cmdline: String) throws {
        let kernel = try loadFile(kernelPath)
        let hdr = parseHeader(kernel)
        let ramBase = MemMap.ramBase
        let ramEnd = ramBase + m.ramSize
        let kernelAddr = ramBase + (hdr.textOffset == 0 ? 0x20_0000 : hdr.textOffset)
        guard kernelAddr + hdr.imageSize < ramEnd else { throw MachineError.badImage("kernel does not fit in RAM") }
        m.bus.writeData(kernelAddr, kernel)

        // Device tree goes at the top of RAM, initrd just below it.
        let dtbAddr = (ramEnd - 0x10_0000) & ~UInt64(0xFFFF)
        var initrdRange: (UInt64, UInt64)? = nil
        if let ip = initrdPath {
            let initrd = try loadFileRaw(ip)
            let start = (dtbAddr - UInt64(initrd.count) - 0x1000) & ~UInt64(0xFFF)
            guard start > kernelAddr + hdr.imageSize else { throw MachineError.badImage("initrd does not fit in RAM") }
            m.bus.writeData(start, initrd)
            initrdRange = (start, start + UInt64(initrd.count))
        }
        let dt = m.makeDeviceTree(cmdline: cmdline, initrd: initrdRange)
        let dtb = DeviceTree.build(dt)
        m.bus.writeData(dtbAddr, dtb)
        m.prepareSupervisorEntry(pc: kernelAddr, a0: 0, a1: dtbAddr)
    }

    /// Read a file without decompression (initramfs may itself be compressed).
    static func loadFileRaw(_ path: String) throws -> [UInt8] {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw MachineError.cannotReadFile(path)
        }
        return [UInt8](data)
    }

    /// Boot an M-mode firmware (e.g. OpenSBI fw_jump) with an optional S-mode payload at +2 MiB.
    public static func bootFirmware(machine m: Machine, firmwarePath: String, payloadPath: String?,
                                    initrdPath: String? = nil, cmdline: String) throws {
        let fw = try loadFileRaw(firmwarePath)
        m.bus.writeData(MemMap.ramBase, fw)
        var payloadEnd = MemMap.ramBase + 0x20_0000
        if let p = payloadPath {
            let payload = try loadFile(p)
            m.bus.writeData(MemMap.ramBase + 0x20_0000, payload)
            payloadEnd += max(UInt64(payload.count), parseHeader(payload).imageSize)
        }
        let ramEnd = MemMap.ramBase + m.ramSize
        let dtbAddr = (ramEnd - 0x10_0000) & ~UInt64(0xFFFF)
        var initrdRange: (UInt64, UInt64)? = nil
        if let ip = initrdPath {
            let initrd = try loadFileRaw(ip)
            let start = (dtbAddr - UInt64(initrd.count) - 0x1000) & ~UInt64(0xFFF)
            guard start > payloadEnd else { throw MachineError.badImage("initrd does not fit in RAM") }
            m.bus.writeData(start, initrd)
            initrdRange = (start, start + UInt64(initrd.count))
        }
        let dtb = DeviceTree.build(m.makeDeviceTree(cmdline: cmdline, initrd: initrdRange))
        m.bus.writeData(dtbAddr, dtb)
        let s = m.hart.s
        m.hart.hleSBI = false
        s.pointee.priv = Priv.M
        s.pointee.pc = MemMap.ramBase
        m.hart.x[10] = 0
        m.hart.x[11] = dtbAddr
        m.hart.x[12] = 0
        m.hart.flushTLB()
    }
}
