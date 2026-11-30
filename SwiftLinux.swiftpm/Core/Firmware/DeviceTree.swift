// DeviceTree.swift
// Minimal flattened device tree (DTB) builder.

import Foundation

public final class DTNode {
    public let name: String
    public var props: [(String, [UInt8])] = []
    public var children: [DTNode] = []

    public init(_ name: String) { self.name = name }

    @discardableResult
    public func child(_ name: String) -> DTNode {
        let n = DTNode(name)
        children.append(n)
        return n
    }

    public func prop(_ name: String) { props.append((name, [])) }

    public func prop(_ name: String, _ s: String) {
        var b = Array(s.utf8); b.append(0)
        props.append((name, b))
    }

    public func prop(_ name: String, strings: [String]) {
        var b = [UInt8]()
        for s in strings { b.append(contentsOf: Array(s.utf8)); b.append(0) }
        props.append((name, b))
    }

    public func prop(_ name: String, u32 values: [UInt32]) {
        var b = [UInt8]()
        for v in values { b.append(contentsOf: DTNode.be32(v)) }
        props.append((name, b))
    }

    public func prop(_ name: String, u32 value: UInt32) { prop(name, u32: [value]) }

    public func prop(_ name: String, u64 values: [UInt64]) {
        var b = [UInt8]()
        for v in values {
            b.append(contentsOf: DTNode.be32(UInt32(truncatingIfNeeded: v >> 32)))
            b.append(contentsOf: DTNode.be32(UInt32(truncatingIfNeeded: v)))
        }
        props.append((name, b))
    }

    public func prop(_ name: String, bytes: [UInt8]) { props.append((name, bytes)) }

    /// reg = <addr-hi addr-lo size-hi size-lo> (2 address cells, 2 size cells)
    public func reg(_ addr: UInt64, _ size: UInt64) {
        prop("reg", u64: [addr, size])
    }

    public func setProp(_ name: String, _ value: [UInt8]) {
        if let i = props.firstIndex(where: { $0.0 == name }) { props[i].1 = value } else { props.append((name, value)) }
    }

    public func find(_ name: String) -> DTNode? {
        return children.first { $0.name == name }
    }

    static func be32(_ v: UInt32) -> [UInt8] {
        return [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }
}

public enum DeviceTree {
    /// Serialize a tree to DTB (version 17).
    public static func build(_ root: DTNode, bootCPU: UInt32 = 0, reserve: [(UInt64, UInt64)] = []) -> [UInt8] {
        var strings = [UInt8]()
        var stringOffsets = [String: Int]()
        var structure = [UInt8]()

        func off(_ s: String) -> UInt32 {
            if let o = stringOffsets[s] { return UInt32(o) }
            let o = strings.count
            strings.append(contentsOf: Array(s.utf8)); strings.append(0)
            stringOffsets[s] = o
            return UInt32(o)
        }
        func put32(_ v: UInt32) { structure.append(contentsOf: DTNode.be32(v)) }
        func align4() { while structure.count % 4 != 0 { structure.append(0) } }

        func emit(_ n: DTNode) {
            put32(1) // FDT_BEGIN_NODE
            structure.append(contentsOf: Array(n.name.utf8)); structure.append(0)
            align4()
            for (k, v) in n.props {
                put32(3) // FDT_PROP
                put32(UInt32(v.count))
                put32(off(k))
                structure.append(contentsOf: v)
                align4()
            }
            for c in n.children { emit(c) }
            put32(2) // FDT_END_NODE
        }
        emit(root)
        put32(9) // FDT_END

        let headerSize = 40
        var rsv = [UInt8]()
        for (a, s) in reserve {
            rsv.append(contentsOf: DTNode.be32(UInt32(truncatingIfNeeded: a >> 32)))
            rsv.append(contentsOf: DTNode.be32(UInt32(truncatingIfNeeded: a)))
            rsv.append(contentsOf: DTNode.be32(UInt32(truncatingIfNeeded: s >> 32)))
            rsv.append(contentsOf: DTNode.be32(UInt32(truncatingIfNeeded: s)))
        }
        rsv.append(contentsOf: [UInt8](repeating: 0, count: 16))
        let offRsv = 48  // 8-byte aligned after header
        let offStruct = offRsv + rsv.count
        let offStrings = offStruct + structure.count
        let total = offStrings + strings.count
        var out = [UInt8]()
        out.reserveCapacity(total + 8)
        func h(_ v: UInt32) { out.append(contentsOf: DTNode.be32(v)) }
        h(0xD00D_FEED)
        h(UInt32(total))
        h(UInt32(offStruct))
        h(UInt32(offStrings))
        h(UInt32(offRsv))
        h(17)          // version
        h(16)          // last compatible version
        h(bootCPU)
        h(UInt32(strings.count))
        h(UInt32(structure.count))
        while out.count < offRsv { out.append(0) }
        _ = headerSize
        out.append(contentsOf: rsv)
        out.append(contentsOf: structure)
        out.append(contentsOf: strings)
        return out
    }
}
