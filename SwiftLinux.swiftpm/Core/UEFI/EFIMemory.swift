// EFIMemory.swift
// UEFI memory map and page allocator.

import Foundation

public struct EFIMemoryDescriptor {
    public var type: EFIMemoryType
    public var start: UInt64
    public var pages: UInt64
    public var attribute: UInt64
    public var virtualStart: UInt64 = 0

    public var end: UInt64 { return start + pages * 4096 }
}

public final class EFIMemoryMap {
    public private(set) var regions: [EFIMemoryDescriptor] = []
    public private(set) var mapKey: UInt64 = 1
    /// Sizes of pool allocations (address -> pages)
    var pools: [UInt64: UInt64] = [:]

    public init() {}

    public func reset(ramBase: UInt64, ramSize: UInt64) {
        regions = [EFIMemoryDescriptor(type: .conventional, start: ramBase, pages: ramSize / 4096,
                                       attribute: EFIMemAttr.UC | EFIMemAttr.WC | EFIMemAttr.WT | EFIMemAttr.WB)]
        pools.removeAll()
        mapKey &+= 1
    }

    /// Add a non-RAM region (MMIO, gates) to the map.
    public func addSpecial(_ d: EFIMemoryDescriptor) {
        regions.append(d)
        regions.sort { $0.start < $1.start }
        mapKey &+= 1
    }

    static func attr(for type: EFIMemoryType, base: UInt64) -> UInt64 {
        var a = base
        if type == .runtimeServicesCode || type == .runtimeServicesData { a |= EFIMemAttr.RUNTIME }
        return a
    }

    /// Change the type of [start, start+pages) which must be inside a single region.
    @discardableResult
    func carve(_ start: UInt64, _ pages: UInt64, _ type: EFIMemoryType, requireType: EFIMemoryType?) -> Bool {
        let end = start + pages * 4096
        guard let idx = regions.firstIndex(where: { $0.start <= start && $0.end >= end }) else { return false }
        let r = regions[idx]
        if let req = requireType, r.type != req { return false }
        var newRegions = [EFIMemoryDescriptor]()
        let baseAttr = r.attribute & ~EFIMemAttr.RUNTIME
        if r.start < start {
            newRegions.append(EFIMemoryDescriptor(type: r.type, start: r.start, pages: (start - r.start) / 4096, attribute: r.attribute))
        }
        newRegions.append(EFIMemoryDescriptor(type: type, start: start, pages: pages, attribute: EFIMemoryMap.attr(for: type, base: baseAttr)))
        if end < r.end {
            newRegions.append(EFIMemoryDescriptor(type: r.type, start: end, pages: (r.end - end) / 4096, attribute: r.attribute))
        }
        regions.replaceSubrange(idx...idx, with: newRegions)
        coalesce()
        mapKey &+= 1
        return true
    }

    func coalesce() {
        var out = [EFIMemoryDescriptor]()
        for r in regions {
            if var last = out.last, last.type == r.type, last.end == r.start, last.attribute == r.attribute {
                last.pages += r.pages
                out[out.count - 1] = last
            } else {
                out.append(r)
            }
        }
        regions = out
    }

    /// AllocatePages. allocType: 0 = AnyPages, 1 = MaxAddress, 2 = Address.
    public func allocatePages(allocType: Int, type: EFIMemoryType, pages: UInt64, address: UInt64, align: UInt64 = 4096) -> UInt64? {
        if pages == 0 || pages > (1 << 36) { return nil }
        let size = pages * 4096
        switch allocType {
        case 2:
            if address & 0xFFF != 0 { return nil }
            return carve(address, pages, type, requireType: .conventional) ? address : nil
        default:
            let maxAddr: UInt64 = allocType == 1 ? address : UInt64.max
            // top-down search
            for r in regions.reversed() where r.type == .conventional {
                var top = min(r.end, maxAddr == UInt64.max ? r.end : maxAddr &+ 1)
                if top < r.start + size { continue }
                top -= size
                let a = top & ~(align - 1)
                if a < r.start { continue }
                if carve(a, pages, type, requireType: .conventional) { return a }
            }
            return nil
        }
    }

    public func freePages(_ address: UInt64, _ pages: UInt64) -> Bool {
        if pages == 0 || pages > (1 << 36) { return false }
        guard let r = regions.first(where: { $0.start <= address && $0.end >= address + pages * 4096 }),
              r.type != .conventional else { return false }
        return carve(address, pages, .conventional, requireType: nil)
    }

    public func allocatePool(type: EFIMemoryType, size: UInt64) -> UInt64? {
        if size > (1 << 40) { return nil }
        let pages = (max(size, 1) + 4095) / 4096
        guard let a = allocatePages(allocType: 0, type: type, pages: pages, address: 0) else { return nil }
        pools[a] = pages
        return a
    }

    public func freePool(_ address: UInt64) -> Bool {
        guard let pages = pools.removeValue(forKey: address) else { return false }
        return freePages(address, pages)
    }

    public func typeOf(_ address: UInt64) -> EFIMemoryType? {
        return regions.first(where: { $0.start <= address && $0.end > address })?.type
    }

    public static let descriptorSize: UInt64 = 48
}
