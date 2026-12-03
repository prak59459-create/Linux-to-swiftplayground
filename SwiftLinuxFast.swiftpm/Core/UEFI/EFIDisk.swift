// EFIDisk.swift
// Block devices for the firmware: whole disks, GPT/MBR partitions and
// El Torito (CD-ROM) boot images, with BlockIO / DiskIO / file systems.

import Foundation

public final class EFIBlockDevice {
    public let storage: BlockStorage
    public let offset: UInt64
    public let size: UInt64
    public let blockSize: Int
    public let readOnly: Bool
    public let isPartition: Bool
    public let removable: Bool
    public var devicePath: [UInt8] = []
    public var handle: UInt64 = 0
    public var fat: FATVolume?
    public var label: String = ""
    public var isESP = false
    public var partitionGUID: [UInt8] = []
    var blockIO: UInt64 = 0
    var media: UInt64 = 0
    var diskIO: UInt64 = 0

    init(storage: BlockStorage, offset: UInt64, size: UInt64, blockSize: Int, isPartition: Bool, removable: Bool) {
        self.storage = storage
        self.offset = offset
        self.size = size
        self.blockSize = blockSize
        self.readOnly = storage.readOnly
        self.isPartition = isPartition
        self.removable = removable
    }
}

extension UEFIFirmware {

    func scanDisks() {
        guard let m = machine else { return }
        for (i, blk) in m.blockDevices.enumerated() {
            let st = blk.storage
            let isCD = blk.serial.hasPrefix("cdrom")
            let bs = isCD ? 2048 : 512
            let disk = EFIBlockDevice(storage: st, offset: 0, size: st.size, blockSize: bs, isPartition: false, removable: isCD)
            disk.devicePath = DevicePath.vendorHW(.swiftVMDisk, [UInt8(i)])
            disk.label = isCD ? "CD-ROM \(i)" : "Disk \(i)"
            registerBlockDevice(disk)
            var parts = [EFIBlockDevice]()
            if isCD { parts += elTorito(disk) }
            parts += partitionTable(disk)
            if parts.isEmpty {
                // Superfloppy: FAT directly on the disk
                if let fs = FATVolume(volume: Volume(storage: st, offset: 0, size: st.size)) {
                    disk.fat = fs
                    if let hd = handles[disk.handle] { installFileSystem(hd, fs) }
                }
            }
            for p in parts { registerBlockDevice(p) }
        }
    }

    func registerBlockDevice(_ d: EFIBlockDevice) {
        let hd = newHandle()
        d.handle = hd.id
        install(hd, .devicePath, allocBytes(d.devicePath + DevicePath.end))
        // EFI_BLOCK_IO_MEDIA
        let media = alloc(48)
        bus.write32(media, 0)
        bus.write8(media + 4, d.removable ? 1 : 0)
        bus.write8(media + 5, 1)
        bus.write8(media + 6, d.isPartition ? 1 : 0)
        bus.write8(media + 7, d.readOnly ? 1 : 0)
        bus.write8(media + 8, 0)
        bus.write32(media + 12, UInt32(d.blockSize))
        bus.write32(media + 16, 0)
        bus.write64(media + 24, d.size / UInt64(d.blockSize) &- 1)
        bus.write32(media + 40, 1)
        d.media = media
        // EFI_BLOCK_IO_PROTOCOL
        let bio = alloc(48)
        bus.write64(bio, 0x0002_0001)
        bus.write64(bio + 8, media)
        bus.write64(bio + 16, gate { [unowned self] h in self.ret(h, EFIStatus.success) })
        bus.write64(bio + 24, gate { [unowned self] h in self.blockRead(h, d) })
        bus.write64(bio + 32, gate { [unowned self] h in self.blockWrite(h, d) })
        bus.write64(bio + 40, gate { [unowned self] h in d.storage.flush(); self.ret(h, EFIStatus.success) })
        d.blockIO = bio
        install(hd, .blockIO, bio)
        // EFI_DISK_IO_PROTOCOL
        let dio = alloc(24)
        bus.write64(dio, 0x0001_0000)
        bus.write64(dio + 8, gate { [unowned self] h in self.diskRead(h, d) })
        bus.write64(dio + 16, gate { [unowned self] h in self.diskWrite(h, d) })
        d.diskIO = dio
        install(hd, .diskIO, dio)
        if d.isESP { install(hd, .espPartition, 0) }
        if d.isPartition, d.fat == nil, let fs = FATVolume(volume: Volume(storage: d.storage, offset: d.offset, size: d.size)) {
            d.fat = fs
        }
        if d.isPartition, let fs = d.fat { installFileSystem(hd, fs) }
        disks.append(d)
    }

    func transfer(_ d: EFIBlockDevice, _ offset: UInt64, _ count: Int, _ buf: UInt64, write: Bool) -> UInt64 {
        if count == 0 { return EFIStatus.success }
        if offset + UInt64(count) > d.size { return EFIStatus.invalidParameter }
        if write && d.readOnly { return EFIStatus.writeProtected }
        let pa = phys(buf)
        if let p = bus.hostPointer(pa, length: UInt64(count)) {
            if !write { bus.noteWrite(pa, count) }
            let ok = write ? d.storage.write(d.offset + offset, p, count) : d.storage.read(d.offset + offset, p, count)
            return ok ? EFIStatus.success : EFIStatus.deviceError
        }
        if write {
            let data = readBytes(buf, count)
            return d.storage.writeBytes(d.offset + offset, data) ? EFIStatus.success : EFIStatus.deviceError
        } else {
            guard let data = d.storage.readBytes(d.offset + offset, count) else { return EFIStatus.deviceError }
            writeBytes(buf, data)
            return EFIStatus.success
        }
    }

    func blockRead(_ h: Hart, _ d: EFIBlockDevice) {
        let lba = h.x[12], buf = h.x[14]
        guard let size = size(h.x[13]), lba < (1 << 40) else { ret(h, EFIStatus.invalidParameter); return }
        if size % d.blockSize != 0 { ret(h, EFIStatus.badBufferSize); return }
        ret(h, transfer(d, lba * UInt64(d.blockSize), size, buf, write: false))
    }

    func blockWrite(_ h: Hart, _ d: EFIBlockDevice) {
        let lba = h.x[12], buf = h.x[14]
        guard let size = size(h.x[13]), lba < (1 << 40) else { ret(h, EFIStatus.invalidParameter); return }
        if size % d.blockSize != 0 { ret(h, EFIStatus.badBufferSize); return }
        ret(h, transfer(d, lba * UInt64(d.blockSize), size, buf, write: true))
    }

    func diskRead(_ h: Hart, _ d: EFIBlockDevice) {
        guard let n = size(h.x[13]), h.x[12] < (1 << 50) else { ret(h, EFIStatus.invalidParameter); return }
        ret(h, transfer(d, h.x[12], n, h.x[14], write: false))
    }

    func diskWrite(_ h: Hart, _ d: EFIBlockDevice) {
        guard let n = size(h.x[13]), h.x[12] < (1 << 50) else { ret(h, EFIStatus.invalidParameter); return }
        ret(h, transfer(d, h.x[12], n, h.x[14], write: true))
    }

    // MARK: - Partition tables

    func partitionTable(_ disk: EFIBlockDevice) -> [EFIBlockDevice] {
        let st = disk.storage
        guard let mbr = st.readBytes(0, 512), mbr[510] == 0x55, mbr[511] == 0xAA else { return [] }
        var parts = [EFIBlockDevice]()
        // GPT?
        if let hdr = st.readBytes(512, 92), Array(hdr[0..<8]) == Array("EFI PART".utf8) {
            let entriesLBA = UEFIFirmware.le64(hdr, 72)
            let count = Int(UEFIFirmware.le32(hdr, 80))
            let esize = Int(UEFIFirmware.le32(hdr, 84))
            guard esize >= 128, count < 1024,
                  let table = st.readBytes(entriesLBA * 512, count * esize) else { return [] }
            var number: UInt32 = 0
            for i in 0..<count {
                number += 1
                let e = Array(table[(i * esize)..<(i * esize + esize)])
                let typeGUID = Array(e[0..<16])
                if typeGUID.allSatisfy({ $0 == 0 }) { continue }
                let first = UEFIFirmware.le64(e, 32), last = UEFIFirmware.le64(e, 40)
                guard last >= first else { continue }
                let start = first * 512, size = (last - first + 1) * 512
                guard start + size <= st.size else { continue }
                let p = EFIBlockDevice(storage: st, offset: start, size: size, blockSize: 512, isPartition: true, removable: disk.removable)
                p.partitionGUID = Array(e[16..<32])
                p.isESP = EFIGUID(bytes: typeGUID) == .espPartition
                p.devicePath = disk.devicePath + DevicePath.hardDrive(partition: number, start: first, size: last - first + 1,
                                                                       signature: p.partitionGUID, gpt: true)
                var nameUnits = [UInt16]()
                for off in stride(from: 56, to: 128, by: 2) { nameUnits.append(LE.u16(e, off)) }
                let z = nameUnits.firstIndex(of: 0) ?? nameUnits.count
                p.label = String(decoding: nameUnits[..<z], as: UTF16.self)
                parts.append(p)
            }
            return parts
        }
        // MBR
        let sig = Array(mbr[440..<444])
        for i in 0..<4 {
            let e = Array(mbr[(446 + 16 * i)..<(446 + 16 * i + 16)])
            let type = e[4]
            if type == 0 || type == 0xEE || type == 0x05 || type == 0x0F { continue }
            let lba = UEFIFirmware.le32(e, 8), n = UEFIFirmware.le32(e, 12)
            if n == 0 { continue }
            let start = lba * 512, size = n * 512
            guard start + size <= st.size else { continue }
            let p = EFIBlockDevice(storage: st, offset: start, size: size, blockSize: 512, isPartition: true, removable: disk.removable)
            p.isESP = type == 0xEF
            p.devicePath = disk.devicePath + DevicePath.hardDrive(partition: UInt32(i + 1), start: lba, size: n, signature: sig, gpt: false)
            p.label = "Partition \(i + 1)"
            parts.append(p)
        }
        return parts
    }

    /// Find the EFI boot image in an ISO 9660 El Torito boot catalog.
    func elTorito(_ disk: EFIBlockDevice) -> [EFIBlockDevice] {
        let st = disk.storage
        guard let brvd = st.readBytes(17 * 2048, 2048), brvd[0] == 0,
              Array(brvd[1..<6]) == Array("CD001".utf8),
              String(decoding: brvd[7..<30], as: UTF8.self) == "EL TORITO SPECIFICATION" else { return [] }
        let catLBA = UEFIFirmware.le32(brvd, 0x47)
        guard let cat = st.readBytes(catLBA * 2048, 2048), cat[0] == 1, cat[30] == 0x55, cat[31] == 0xAA else { return [] }
        // Like EDK2, every bootable entry becomes a child device whatever its
        // platform ID: non-x86 ISOs (openSUSE's riscv64 media, for one) put
        // the EFI FAT image in the default entry with platform 0. Entries that
        // hold no FAT file system are simply never offered as boot options.
        var results = [EFIBlockDevice]()
        var seen = Set<UInt64>()
        var entryIndex: UInt32 = 0
        func addEntry(_ e: [UInt8]) {
            entryIndex += 1
            guard e[0] == 0x88 else { return }
            let sectors = UEFIFirmware.le16(e, 6)
            let rba = UEFIFirmware.le32(e, 8)
            guard rba != 0, !seen.contains(rba) else { return }
            var size = sectors * 512
            let start = rba * 2048
            if let bpb = st.readBytes(start, 512), bpb[510] == 0x55, bpb[511] == 0xAA {
                // The catalog's 16-bit sector count is often 0, 1 or capped;
                // the FAT boot sector knows the real volume size.
                let ts16 = UEFIFirmware.le16(bpb, 19), ts32 = UEFIFirmware.le32(bpb, 32)
                let bps = UEFIFirmware.le16(bpb, 11)
                let fatSize = (ts16 != 0 ? ts16 : ts32) * UInt64(bps)
                if [512, 1024, 2048, 4096].contains(bps), fatSize > size, start + fatSize <= st.size { size = fatSize }
            }
            guard size > 0, start + size <= st.size else { return }
            seen.insert(rba)
            let p = EFIBlockDevice(storage: st, offset: start, size: size, blockSize: 2048, isPartition: true, removable: true)
            p.isESP = true
            p.devicePath = disk.devicePath + DevicePath.cdrom(entry: entryIndex, start: rba, size: (size + 2047) / 2048)
            p.label = "El Torito EFI image"
            results.append(p)
        }
        // EFI sections first so that their images win over a BIOS default.
        var efi = [[UInt8]](), other = [[UInt8]]()
        if cat[1] == 0xEF { efi.append(Array(cat[32..<64])) } else { other.append(Array(cat[32..<64])) }
        var off = 64
        while off + 32 <= cat.count {
            let hdr = cat[off]
            if hdr != 0x90 && hdr != 0x91 { break }
            let plat = cat[off + 1]
            let n = Int(UEFIFirmware.le16(Array(cat[off..<(off + 32)]), 2))
            off += 32
            for _ in 0..<n {
                guard off + 32 <= cat.count else { break }
                let e = Array(cat[off..<(off + 32)])
                if plat == 0xEF { efi.append(e) } else { other.append(e) }
                off += 32
            }
            if hdr == 0x91 { break }
        }
        for e in efi + other { addEntry(e) }
        return results
    }
}
