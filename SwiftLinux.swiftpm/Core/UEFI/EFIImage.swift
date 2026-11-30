// EFIImage.swift
// PE/COFF loading and the image services (LoadImage, StartImage, Exit, UnloadImage).

import Foundation

struct PEInfo {
    var entryRVA: UInt64
    var imageBase: UInt64
    var sizeOfImage: UInt64
    var sizeOfHeaders: Int
    var sectionAlignment: UInt64
    var subsystem: UInt16
    var machine: UInt16
    var sections: [(va: UInt64, vsize: UInt64, rawSize: Int, rawPtr: Int)]
    var relocRVA: UInt64
    var relocSize: UInt64
}

extension UEFIFirmware {

    static func le16(_ b: [UInt8], _ o: Int) -> UInt64 { return UInt64(b[o]) | (UInt64(b[o + 1]) << 8) }
    static func le32(_ b: [UInt8], _ o: Int) -> UInt64 { return le16(b, o) | (le16(b, o + 2) << 16) }
    static func le64(_ b: [UInt8], _ o: Int) -> UInt64 { return le32(b, o) | (le32(b, o + 4) << 32) }

    static func parsePE(_ d: [UInt8]) -> PEInfo? {
        guard d.count > 0x40, d[0] == 0x4D, d[1] == 0x5A else { return nil }
        let pe = Int(le32(d, 0x3C))
        guard pe + 24 < d.count, d[pe] == 0x50, d[pe + 1] == 0x45, d[pe + 2] == 0, d[pe + 3] == 0 else { return nil }
        let machine = UInt16(le16(d, pe + 4))
        let nsec = Int(le16(d, pe + 6))
        let optSize = Int(le16(d, pe + 20))
        let opt = pe + 24
        guard opt + optSize <= d.count, optSize >= 112 else { return nil }
        let magic = le16(d, opt)
        guard magic == 0x20B else { return nil }   // PE32+
        var info = PEInfo(entryRVA: le32(d, opt + 16), imageBase: le64(d, opt + 24),
                          sizeOfImage: le32(d, opt + 56), sizeOfHeaders: Int(le32(d, opt + 60)),
                          sectionAlignment: le32(d, opt + 32), subsystem: UInt16(le16(d, opt + 68)),
                          machine: machine, sections: [], relocRVA: 0, relocSize: 0)
        let ndirs = Int(le32(d, opt + 108))
        if ndirs > 5 && opt + 112 + 6 * 8 <= d.count {
            info.relocRVA = le32(d, opt + 112 + 40)
            info.relocSize = le32(d, opt + 112 + 44)
        }
        var sh = opt + optSize
        for _ in 0..<nsec {
            guard sh + 40 <= d.count else { break }
            info.sections.append((va: le32(d, sh + 12), vsize: le32(d, sh + 8), rawSize: Int(le32(d, sh + 16)), rawPtr: Int(le32(d, sh + 20))))
            sh += 40
        }
        return info
    }

    /// Load a PE image into guest memory and create its handle.
    func loadImage(_ data: [UInt8], parent: UInt64, deviceHandle: UInt64, filePath: [UInt8], fullPath: [UInt8]) -> (UInt64, UInt64) {
        guard let pe = UEFIFirmware.parsePE(data) else { return (0, EFIStatus.loadError) }
        if pe.machine != 0x5064 {
            log(String(format: "image machine type 0x%x is not RISC-V 64", pe.machine))
            return (0, EFIStatus.unsupported)
        }
        let memType: EFIMemoryType
        switch pe.subsystem {
        case 11: memType = .bootServicesCode
        case 12: memType = .runtimeServicesCode
        default: memType = .loaderCode
        }
        let size = (pe.sizeOfImage + 4095) & ~UInt64(4095)
        let pages = size / 4096
        let align: UInt64 = size >= (1 << 20) ? (2 << 20) : max(4096, pe.sectionAlignment)
        guard let base = memmap.allocatePages(allocType: 0, type: memType, pages: pages, address: 0, align: align) else {
            return (0, EFIStatus.outOfResources)
        }
        bus.fill(base, 0, Int(size))
        bus.writeData(base, Array(data.prefix(min(pe.sizeOfHeaders, data.count))))
        for s in pe.sections {
            let n = min(s.rawSize, Int(s.vsize == 0 ? UInt64(s.rawSize) : s.vsize))
            if n > 0 && s.rawPtr < data.count && s.va + UInt64(n) <= size {
                let end = min(s.rawPtr + n, data.count)
                bus.writeData(base + s.va, Array(data[s.rawPtr..<end]))
            }
        }
        // Base relocations
        let delta = base &- pe.imageBase
        if delta != 0 && pe.relocSize > 0 {
            var off: UInt64 = 0
            while off + 8 <= pe.relocSize {
                let blockAddr = base + pe.relocRVA + off
                let pageRVA = UInt64(bus.read32(blockAddr))
                let blockSize = UInt64(bus.read32(blockAddr + 4))
                if blockSize < 8 { break }
                var e: UInt64 = 8
                while e + 2 <= blockSize {
                    let entry = bus.read16(blockAddr + e)
                    let type = entry >> 12
                    let target = base + pageRVA + UInt64(entry & 0xFFF)
                    switch type {
                    case 10: bus.write64(target, bus.read64(target) &+ delta)
                    case 3: bus.write32(target, bus.read32(target) &+ UInt32(truncatingIfNeeded: delta))
                    default: break
                    }
                    e += 2
                }
                off += blockSize
            }
        }
        // Image handle + EFI_LOADED_IMAGE_PROTOCOL
        let handle = newHandle()
        let li = alloc(96)
        bus.write32(li, 0x1000)
        bus.write64(li + 8, parent)
        bus.write64(li + 16, systemTable)
        bus.write64(li + 24, deviceHandle)
        bus.write64(li + 32, filePath.isEmpty ? 0 : allocBytes(filePath + DevicePath.end))
        bus.write64(li + 64, base)
        bus.write64(li + 72, pe.sizeOfImage)
        bus.write32(li + 80, EFIMemoryType.loaderCode.rawValue)
        bus.write32(li + 84, EFIMemoryType.loaderData.rawValue)
        bus.write64(li + 88, gate { [unowned self] h in self.unloadImage(h.x[10]); self.ret(h, EFIStatus.success) })
        install(handle, .loadedImage, li)
        if !fullPath.isEmpty {
            install(handle, .loadedImageDevicePath, allocBytes(fullPath + DevicePath.end))
        }
        let img = Image(handle: handle.id)
        img.base = base
        img.pages = pages
        img.entry = base + pe.entryRVA
        img.size = pe.sizeOfImage
        img.loadedImageProto = li
        images[handle.id] = img
        log(String(format: "loaded image at 0x%llx size 0x%llx entry 0x%llx", base, pe.sizeOfImage, img.entry))
        return (handle.id, EFIStatus.success)
    }

    /// Set the load options (command line) of a loaded image.
    func setLoadOptions(_ imageHandle: UInt64, _ options: [UInt8]) {
        guard let img = images[imageHandle] else { return }
        let a = options.isEmpty ? 0 : allocBytes(options, .loaderData)
        bus.write32(img.loadedImageProto + 48, UInt32(options.count))
        bus.write64(img.loadedImageProto + 56, a)
        img.loadOptions = a
    }

    func unloadImage(_ handle: UInt64) {
        guard let img = images.removeValue(forKey: handle) else { return }
        _ = memmap.freePages(img.base, img.pages)
        removeHandle(handle)
    }

    /// Resolve a device path to a file on a FAT volume.
    func readFile(devicePath dp: [UInt8]) -> (data: [UInt8], device: UInt64, file: [UInt8])? {
        let target = DevicePath.nodes(dp)
        for id in handlesWith(.simpleFileSystem) {
            guard let ddp = devicePathOf(id) else { continue }
            let nodes = DevicePath.nodes(ddp)
            guard nodes.count <= target.count, Array(target.prefix(nodes.count)) == nodes else { continue }
            let rest = Array(target.dropFirst(nodes.count))
            var path = ""
            for n in rest where n[0] == 4 && n[1] == 4 {
                let comp = UCS2.decode(Array(n[4...]))
                if path.isEmpty || path.hasSuffix("\\") || comp.hasPrefix("\\") { path += comp } else { path += "\\" + comp }
            }
            guard let fsIface = handles[id]?.protocols[.simpleFileSystem],
                  let vol = instances[fsIface] as? FATVolume else { continue }
            if let data = vol.readFile(path) {
                return (data, id, rest.flatMap { $0 })
            }
        }
        return nil
    }

    func bsLoadImage(_ h: Hart) {
        let parent = h.x[11], dpPtr = h.x[12], src = h.x[13], srcSize = Int(h.x[14]), out = h.x[15]
        var data: [UInt8]
        var device: UInt64 = 0
        var filePath = [UInt8]()
        var full = [UInt8]()
        if dpPtr != 0 { full = readDevicePath(dpPtr); full = DevicePath.nodes(full).flatMap { $0 } }
        if src != 0 && srcSize > 0 {
            data = readBytes(src, srcSize)
            // best effort: find a device for the path
            if !full.isEmpty {
                let nodes = DevicePath.nodes(full)
                for id in handleOrder {
                    if let ddp = devicePathOf(id) {
                        let dn = DevicePath.nodes(ddp)
                        if !dn.isEmpty && dn.count <= nodes.count && Array(nodes.prefix(dn.count)) == dn { device = id }
                    }
                }
                filePath = DevicePath.nodes(full).filter { $0[0] == 4 && $0[1] == 4 }.flatMap { $0 }
            }
        } else if !full.isEmpty, let f = readFile(devicePath: full) {
            data = f.data
            device = f.device
            filePath = f.file
        } else {
            ret(h, EFIStatus.notFound)
            return
        }
        let (handle, status) = loadImage(data, parent: parent, deviceHandle: device, filePath: filePath, fullPath: full)
        if status == EFIStatus.success { w64(out, handle) }
        ret(h, status)
    }

    /// Transfer control to an image. `returnPC` is where execution continues when it exits.
    func startImage(_ h: Hart, handle: UInt64, returnPC: UInt64, exitDataSizePtr: UInt64 = 0, exitDataPtr: UInt64 = 0) -> Bool {
        guard let img = images[handle] else { return false }
        var saved = SavedContext(x: [UInt64](repeating: 0, count: 32), f: [UInt64](repeating: 0, count: 32),
                                 returnPC: returnPC, imageHandle: handle, exitStatusPtrs: (exitDataSizePtr, exitDataPtr))
        for i in 0..<32 { saved.x[i] = h.x[i]; saved.f[i] = h.f[i] }
        contextStack.append(saved)
        img.started = true
        h.x[10] = handle
        h.x[11] = systemTable
        h.x[1] = imageReturnGate
        h.x[2] = h.x[2] & ~UInt64(15)
        h.s.pointee.pc = img.entry
        h.s.pointee.mstatus |= (1 << MStatus.fsShift)
        return true
    }

    func bsStartImage(_ h: Hart) {
        let handle = h.x[10]
        guard images[handle] != nil else { ret(h, EFIStatus.invalidParameter); return }
        _ = startImage(h, handle: handle, returnPC: h.x[1], exitDataSizePtr: h.x[11], exitDataPtr: h.x[12])
    }

    /// An image returned from its entry point or called Exit().
    func imageReturned(_ h: Hart, status: UInt64) {
        guard let ctx = contextStack.popLast() else {
            log("image returned with no context")
            machine?.requestPowerOff()
            return
        }
        for i in 1..<32 { h.x[i] = ctx.x[i] }
        for i in 0..<32 { h.f[i] = ctx.f[i] }
        if ctx.exitStatusPtrs.0 != 0 { w64(ctx.exitStatusPtrs.0, 0) }
        if ctx.exitStatusPtrs.1 != 0 { w64(ctx.exitStatusPtrs.1, 0) }
        // EFI applications are unloaded when they exit.
        if let img = images[ctx.imageHandle], memmap.typeOf(img.base) == .loaderCode {
            unloadImage(ctx.imageHandle)
        }
        h.x[10] = status
        h.s.pointee.pc = ctx.returnPC
        if ctx.returnPC == bootManagerGate {
            bootManager.imageExited(status: status)
        }
    }

    func bsExit(_ h: Hart) {
        let handle = h.x[10], status = h.x[11]
        if let top = contextStack.last, top.imageHandle == handle {
            imageReturned(h, status: status)
            return
        }
        // Exiting an image that was loaded but not started: just unload it.
        if let img = images[handle], !img.started {
            unloadImage(handle)
            ret(h, EFIStatus.success)
            return
        }
        // Exit from a nested image further up the stack: unwind to it.
        if let idx = contextStack.lastIndex(where: { $0.imageHandle == handle }) {
            contextStack.removeSubrange((idx + 1)...)
            imageReturned(h, status: status)
            return
        }
        ret(h, EFIStatus.invalidParameter)
    }

    func bsUnloadImage(_ h: Hart) {
        let handle = h.x[10]
        guard images[handle] != nil else { ret(h, EFIStatus.invalidParameter); return }
        unloadImage(handle)
        ret(h, EFIStatus.success)
    }
}
