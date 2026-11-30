// FAT.swift
// Read-only FAT12/16/32 file system with long file names, exposed to EFI
// applications through EFI_SIMPLE_FILE_SYSTEM_PROTOCOL / EFI_FILE_PROTOCOL.

import Foundation

/// A byte range of a block device.
public final class Volume {
    let storage: BlockStorage
    let offset: UInt64
    let size: UInt64

    init(storage: BlockStorage, offset: UInt64, size: UInt64) {
        self.storage = storage
        self.offset = offset
        self.size = size
    }

    func read(_ off: UInt64, _ count: Int) -> [UInt8] {
        return storage.readBytes(offset + off, count) ?? [UInt8](repeating: 0, count: count)
    }
}

public final class FATVolume {
    public struct Entry {
        public var name: String
        public var isDir: Bool
        public var cluster: UInt32
        public var size: UInt32
        public var attr: UInt8
        public var date: UInt16
        public var time: UInt16
    }

    let vol: Volume
    let bytesPerSector: Int
    let sectorsPerCluster: Int
    let reservedSectors: Int
    let numFATs: Int
    let rootEntries: Int
    let totalSectors: Int
    let fatSize: Int
    let rootCluster: UInt32
    let fatType: Int        // 12, 16, 32
    let firstDataSector: Int
    let label: String
    var fatCache: [UInt8]? = nil

    var clusterSize: Int { return bytesPerSector * sectorsPerCluster }

    public init?(volume: Volume) {
        vol = volume
        let bs = volume.read(0, 512)
        guard bs.count == 512, bs[510] == 0x55, bs[511] == 0xAA else { return nil }
        let bps = Int(bs[11]) | (Int(bs[12]) << 8)
        let spc = Int(bs[13])
        guard [512, 1024, 2048, 4096].contains(bps), spc > 0, spc & (spc - 1) == 0 else { return nil }
        bytesPerSector = bps
        sectorsPerCluster = spc
        reservedSectors = Int(bs[14]) | (Int(bs[15]) << 8)
        numFATs = Int(bs[16])
        rootEntries = Int(bs[17]) | (Int(bs[18]) << 8)
        let ts16 = Int(bs[19]) | (Int(bs[20]) << 8)
        let fs16 = Int(bs[22]) | (Int(bs[23]) << 8)
        let ts32 = Int(bs[32]) | (Int(bs[33]) << 8) | (Int(bs[34]) << 16) | (Int(bs[35]) << 24)
        let fs32 = Int(bs[36]) | (Int(bs[37]) << 8) | (Int(bs[38]) << 16) | (Int(bs[39]) << 24)
        guard numFATs > 0, reservedSectors > 0 else { return nil }
        totalSectors = ts16 != 0 ? ts16 : ts32
        fatSize = fs16 != 0 ? fs16 : fs32
        guard totalSectors > 0, fatSize > 0 else { return nil }
        let rootDirSectors = (rootEntries * 32 + bps - 1) / bps
        firstDataSector = reservedSectors + numFATs * fatSize + rootDirSectors
        let dataSectors = totalSectors - firstDataSector
        guard dataSectors > 0 else { return nil }
        let clusters = dataSectors / spc
        if clusters < 4085 { fatType = 12 } else if clusters < 65525 { fatType = 16 } else { fatType = 32 }
        rootCluster = fatType == 32 ? (UInt32(bs[44]) | UInt32(bs[45]) << 8 | UInt32(bs[46]) << 16 | UInt32(bs[47]) << 24) : 0
        let labelOff = fatType == 32 ? 71 : 43
        label = String(decoding: bs[labelOff..<(labelOff + 11)], as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    func loadFAT() -> [UInt8] {
        if let f = fatCache { return f }
        let f = vol.read(UInt64(reservedSectors * bytesPerSector), fatSize * bytesPerSector)
        fatCache = f
        return f
    }

    func nextCluster(_ c: UInt32) -> UInt32? {
        let fat = loadFAT()
        var n: UInt32
        switch fatType {
        case 12:
            let o = Int(c) + Int(c) / 2
            guard o + 1 < fat.count else { return nil }
            let v = UInt32(fat[o]) | (UInt32(fat[o + 1]) << 8)
            n = (c & 1) != 0 ? v >> 4 : v & 0xFFF
            if n >= 0xFF8 { return nil }
        case 16:
            let o = Int(c) * 2
            guard o + 1 < fat.count else { return nil }
            n = UInt32(fat[o]) | (UInt32(fat[o + 1]) << 8)
            if n >= 0xFFF8 { return nil }
        default:
            let o = Int(c) * 4
            guard o + 3 < fat.count else { return nil }
            n = (UInt32(fat[o]) | UInt32(fat[o + 1]) << 8 | UInt32(fat[o + 2]) << 16 | UInt32(fat[o + 3]) << 24) & 0x0FFF_FFFF
            if n >= 0x0FFF_FFF8 { return nil }
        }
        if n < 2 { return nil }
        return n
    }

    func clusterOffset(_ c: UInt32) -> UInt64 {
        return UInt64((firstDataSector + (Int(c) - 2) * sectorsPerCluster) * bytesPerSector)
    }

    func readChain(_ start: UInt32, limit: Int? = nil) -> [UInt8] {
        var out = [UInt8]()
        var c = start
        var count = 0
        let maxClusters = totalSectors / max(sectorsPerCluster, 1) + 2
        while c >= 2 && count < maxClusters {
            out += vol.read(clusterOffset(c), clusterSize)
            if let l = limit, out.count >= l { break }
            guard let n = nextCluster(c) else { break }
            c = n
            count += 1
        }
        if let l = limit, out.count > l { out.removeLast(out.count - l) }
        return out
    }

    func readDirectory(_ cluster: UInt32) -> [Entry] {
        var raw: [UInt8]
        if cluster == 0 && fatType != 32 {
            let rootStart = UInt64((reservedSectors + numFATs * fatSize) * bytesPerSector)
            raw = vol.read(rootStart, rootEntries * 32)
        } else {
            raw = readChain(cluster == 0 ? rootCluster : cluster)
        }
        var entries = [Entry]()
        var lfn = [Int: [UInt16]]()
        var i = 0
        while i + 32 <= raw.count {
            let e = Array(raw[i..<(i + 32)])
            i += 32
            if e[0] == 0 { break }
            if e[0] == 0xE5 { lfn.removeAll(); continue }
            let attr = e[11]
            if attr == 0x0F {
                let ord = Int(e[0] & 0x1F)
                var chars = [UInt16]()
                for o in [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30] {
                    chars.append(UInt16(e[o]) | (UInt16(e[o + 1]) << 8))
                }
                lfn[ord] = chars
                continue
            }
            if (attr & 0x08) != 0 { lfn.removeAll(); continue } // volume label
            var name: String
            if !lfn.isEmpty {
                var units = [UInt16]()
                for k in lfn.keys.sorted() { units += lfn[k]! }
                if let z = units.firstIndex(of: 0) { units = Array(units[..<z]) }
                units = units.filter { $0 != 0xFFFF }
                name = String(decoding: units, as: UTF16.self)
            } else {
                let base = String(decoding: e[0..<8], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                let ext = String(decoding: e[8..<11], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                let lowerBase = (e[12] & 0x08) != 0
                let lowerExt = (e[12] & 0x10) != 0
                name = (lowerBase ? base.lowercased() : base) + (ext.isEmpty ? "" : "." + (lowerExt ? ext.lowercased() : ext))
            }
            lfn.removeAll()
            let cl = UInt32(e[26]) | (UInt32(e[27]) << 8) | (UInt32(e[20]) << 16) | (UInt32(e[21]) << 24)
            let size = UInt32(e[28]) | UInt32(e[29]) << 8 | UInt32(e[30]) << 16 | UInt32(e[31]) << 24
            let time = UInt16(e[22]) | (UInt16(e[23]) << 8)
            let date = UInt16(e[24]) | (UInt16(e[25]) << 8)
            entries.append(Entry(name: name, isDir: (attr & 0x10) != 0, cluster: cl, size: size, attr: attr, date: date, time: time))
        }
        return entries
    }

    /// Look up a path (backslash or slash separated, case-insensitive).
    public func lookup(_ path: String) -> Entry? {
        let comps = path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map(String.init).filter { $0 != "." && !$0.isEmpty }
        var cur = Entry(name: "\\", isDir: true, cluster: 0, size: 0, attr: 0x10, date: 0, time: 0)
        var stack = [Entry]()
        for c in comps {
            if c == ".." {
                if let p = stack.popLast() { cur = p } else { cur = Entry(name: "\\", isDir: true, cluster: 0, size: 0, attr: 0x10, date: 0, time: 0) }
                continue
            }
            guard cur.isDir else { return nil }
            guard let e = readDirectory(cur.cluster).first(where: { $0.name.caseInsensitiveCompare(c) == .orderedSame }) else { return nil }
            stack.append(cur)
            cur = e
        }
        return cur
    }

    public func readFile(_ path: String) -> [UInt8]? {
        guard let e = lookup(path), !e.isDir else { return nil }
        if e.size == 0 { return [] }
        return readChain(e.cluster, limit: Int(e.size))
    }

    public func listDirectory(_ path: String) -> [Entry]? {
        guard let e = lookup(path), e.isDir else { return nil }
        return readDirectory(e.cluster).filter { $0.name != "." && $0.name != ".." }
    }
}

/// EFI_FILE_PROTOCOL instances backed by a FAT volume.
final class EFIFileHandle {
    let fs: FATVolume
    let path: String
    let entry: FATVolume.Entry
    var position: UInt64 = 0
    var data: [UInt8]? = nil
    var dirEntries: [FATVolume.Entry]? = nil

    init(fs: FATVolume, path: String, entry: FATVolume.Entry) {
        self.fs = fs
        self.path = path
        self.entry = entry
    }
}

extension UEFIFirmware {

    /// Install EFI_SIMPLE_FILE_SYSTEM_PROTOCOL for a FAT volume on a handle.
    func installFileSystem(_ handle: Handle, _ fs: FATVolume) {
        let proto = alloc(16)
        bus.write64(proto, 0x0001_0000)
        bus.write64(proto + 8, gate { [unowned self] h in
            let root = FATVolume.Entry(name: "\\", isDir: true, cluster: 0, size: 0, attr: 0x10, date: 0, time: 0)
            let f = self.makeFile(EFIFileHandle(fs: fs, path: "\\", entry: root))
            self.w64(h.x[11], f)
            self.ret(h, EFIStatus.success)
        })
        instances[proto] = fs
        install(handle, .simpleFileSystem, proto)
    }

    func makeFile(_ fh: EFIFileHandle) -> UInt64 {
        let p = alloc(120)
        bus.write64(p, 0x0002_0000)
        let fns: [(Hart) -> Void] = [
            { [unowned self] h in self.fileOpen(h) },
            { [unowned self] h in self.instances.removeValue(forKey: h.x[10]); self.ret(h, EFIStatus.success) },   // Close
            { [unowned self] h in self.ret(h, EFIStatus.warnDeleteFailure) },                                      // Delete
            { [unowned self] h in self.fileRead(h) },
            { [unowned self] h in self.ret(h, EFIStatus.writeProtected) },                                         // Write
            { [unowned self] h in self.fileGetPosition(h) },
            { [unowned self] h in self.fileSetPosition(h) },
            { [unowned self] h in self.fileGetInfo(h) },
            { [unowned self] h in self.ret(h, EFIStatus.writeProtected) },                                         // SetInfo
            { [unowned self] h in self.ret(h, EFIStatus.success) },                                                // Flush
            { [unowned self] h in self.ret(h, EFIStatus.unsupported) },                                            // OpenEx
            { [unowned self] h in self.ret(h, EFIStatus.unsupported) },                                            // ReadEx
            { [unowned self] h in self.ret(h, EFIStatus.unsupported) },                                            // WriteEx
            { [unowned self] h in self.ret(h, EFIStatus.unsupported) },                                            // FlushEx
        ]
        for (i, f) in fns.enumerated() { bus.write64(p + 8 + UInt64(8 * i), fileGate(i, f)) }
        instances[p] = fh
        return p
    }

    /// File protocol gates are shared between all files: cache them.
    func fileGate(_ i: Int, _ f: @escaping (Hart) -> Void) -> UInt64 {
        if let g = fileGates[i] { return g }
        let g = gate(f)
        fileGates[i] = g
        return g
    }

    func fileOpen(_ h: Hart) {
        guard let cur = instances[h.x[10]] as? EFIFileHandle else { ret(h, EFIStatus.invalidParameter); return }
        let name = readUCS2(h.x[12])
        let mode = h.x[13]
        if (mode & 2) != 0 { ret(h, EFIStatus.writeProtected); return }
        var path: String
        if name.hasPrefix("\\") { path = name } else {
            let base = cur.entry.isDir ? cur.path : String(cur.path[..<(cur.path.lastIndex(of: "\\") ?? cur.path.startIndex)])
            path = (base.hasSuffix("\\") ? base : base + "\\") + name
        }
        guard let e = cur.fs.lookup(path) else { ret(h, EFIStatus.notFound); return }
        let f = makeFile(EFIFileHandle(fs: cur.fs, path: path, entry: e))
        w64(h.x[11], f)
        ret(h, EFIStatus.success)
    }

    func fileInfoBytes(_ e: FATVolume.Entry) -> [UInt8] {
        var b = [UInt8]()
        let name = UCS2.encode(e.name == "\\" ? "" : e.name)
        let size = 80 + name.count
        b += DevicePath.le64(UInt64(size))
        b += DevicePath.le64(UInt64(e.size))
        b += DevicePath.le64(UInt64((Int(e.size) + 4095) & ~4095))
        let t = efiTime(date: e.date, time: e.time)
        b += t; b += t; b += t
        var attr: UInt64 = 0
        if (e.attr & 0x01) != 0 { attr |= 0x01 }
        if (e.attr & 0x02) != 0 { attr |= 0x02 }
        if (e.attr & 0x04) != 0 { attr |= 0x04 }
        if e.isDir { attr |= 0x10 }
        if (e.attr & 0x20) != 0 { attr |= 0x20 }
        b += DevicePath.le64(attr)
        b += name
        return b
    }

    func efiTime(date: UInt16, time: UInt16) -> [UInt8] {
        var t = [UInt8](repeating: 0, count: 16)
        let year = 1980 + Int(date >> 9)
        t[0] = UInt8(year & 0xFF); t[1] = UInt8(year >> 8)
        t[2] = UInt8(max(1, (date >> 5) & 0xF))
        t[3] = UInt8(max(1, date & 0x1F))
        t[4] = UInt8(time >> 11)
        t[5] = UInt8((time >> 5) & 0x3F)
        t[6] = UInt8((time & 0x1F) * 2)
        t[12] = 0xFF; t[13] = 0x07
        return t
    }

    func fileRead(_ h: Hart) {
        guard let fh = instances[h.x[10]] as? EFIFileHandle else { ret(h, EFIStatus.invalidParameter); return }
        let sizePtr = h.x[11], buf = h.x[12]
        let want = Int(min(r64(sizePtr), 1 << 30))
        if fh.entry.isDir {
            if fh.dirEntries == nil {
                fh.dirEntries = (fh.entry.cluster == 0 && fh.path == "\\") ? fh.fs.listDirectory("\\") : fh.fs.readDirectory(fh.entry.cluster).filter { $0.name != "." && $0.name != ".." }
            }
            let list = fh.dirEntries ?? []
            if Int(fh.position) >= list.count { w64(sizePtr, 0); ret(h, EFIStatus.success); return }
            let info = fileInfoBytes(list[Int(fh.position)])
            if want < info.count { w64(sizePtr, UInt64(info.count)); ret(h, EFIStatus.bufferTooSmall); return }
            writeBytes(buf, info)
            w64(sizePtr, UInt64(info.count))
            fh.position += 1
            ret(h, EFIStatus.success)
            return
        }
        if fh.data == nil { fh.data = fh.fs.readFile(fh.path) ?? [] }
        let data = fh.data!
        let pos = Int(min(fh.position, UInt64(data.count)))
        let n = min(want, data.count - pos)
        if n > 0 { writeBytes(buf, Array(data[pos..<(pos + n)])) }
        fh.position += UInt64(n)
        w64(sizePtr, UInt64(n))
        ret(h, EFIStatus.success)
    }

    func fileGetPosition(_ h: Hart) {
        guard let fh = instances[h.x[10]] as? EFIFileHandle else { ret(h, EFIStatus.invalidParameter); return }
        if fh.entry.isDir { ret(h, EFIStatus.unsupported); return }
        w64(h.x[11], fh.position)
        ret(h, EFIStatus.success)
    }

    func fileSetPosition(_ h: Hart) {
        guard let fh = instances[h.x[10]] as? EFIFileHandle else { ret(h, EFIStatus.invalidParameter); return }
        let p = h.x[11]
        if fh.entry.isDir {
            if p == 0 { fh.position = 0; ret(h, EFIStatus.success) } else { ret(h, EFIStatus.unsupported) }
            return
        }
        fh.position = p == UInt64.max ? UInt64(fh.entry.size) : p
        ret(h, EFIStatus.success)
    }

    func fileGetInfo(_ h: Hart) {
        guard let fh = instances[h.x[10]] as? EFIFileHandle else { ret(h, EFIStatus.invalidParameter); return }
        let type = readGUID(h.x[11])
        let sizePtr = h.x[12], buf = h.x[13]
        var info: [UInt8]
        if type == .fileInfo {
            info = fileInfoBytes(fh.entry)
        } else if type == .fileSystemInfo {
            let label = UCS2.encode(fh.fs.label)
            info = DevicePath.le64(UInt64(36 + label.count))
            info.append(1); info += [0, 0, 0, 0, 0, 0, 0]   // ReadOnly + padding
            info += DevicePath.le64(fh.fs.vol.size)
            info += DevicePath.le64(0)
            info += DevicePath.le32(UInt32(fh.fs.clusterSize))
            info += label
        } else if type == .fileSystemVolumeLabel {
            info = UCS2.encode(fh.fs.label)
        } else {
            ret(h, EFIStatus.unsupported)
            return
        }
        let have = Int(min(r64(sizePtr), 1 << 30))
        w64(sizePtr, UInt64(info.count))
        if have < info.count { ret(h, EFIStatus.bufferTooSmall); return }
        writeBytes(buf, info)
        ret(h, EFIStatus.success)
    }
}

extension EFIStatus {
    public static let warnDeleteFailure: UInt64 = 2
}
