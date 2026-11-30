// EFIVariables.swift
// UEFI variable store (NVRAM), persisted to a file.

import Foundation

public final class EFIVariableStore {
    public struct Variable {
        public var name: String
        public var guid: EFIGUID
        public var attributes: UInt32
        public var data: [UInt8]
    }

    public private(set) var vars: [Variable] = []
    let path: String?

    public static let nonVolatile: UInt32 = 1
    public static let bootService: UInt32 = 2
    public static let runtime: UInt32 = 4
    public static let appendWrite: UInt32 = 0x40

    public init(path: String?) {
        self.path = path
        load()
    }

    public func get(_ name: String, _ guid: EFIGUID) -> Variable? {
        return vars.first { $0.name == name && $0.guid == guid }
    }

    public func next(after: (String, EFIGUID)?, runtimeOnly: Bool) -> (String, EFIGUID)? {
        let visible = vars.filter { !runtimeOnly || ($0.attributes & EFIVariableStore.runtime) != 0 }
        guard let a = after else { return visible.first.map { ($0.name, $0.guid) } }
        guard let i = visible.firstIndex(where: { $0.name == a.0 && $0.guid == a.1 }) else { return nil }
        if i + 1 < visible.count { return (visible[i + 1].name, visible[i + 1].guid) }
        return nil
    }

    @discardableResult
    public func set(_ name: String, _ guid: EFIGUID, _ attrs: UInt32, _ data: [UInt8]) -> UInt64 {
        let idx = vars.firstIndex { $0.name == name && $0.guid == guid }
        let append = (attrs & EFIVariableStore.appendWrite) != 0
        let realAttrs = attrs & ~EFIVariableStore.appendWrite
        if data.isEmpty && !append {
            guard let i = idx else { return EFIStatus.notFound }
            let wasNV = (vars[i].attributes & EFIVariableStore.nonVolatile) != 0
            vars.remove(at: i)
            if wasNV { save() }
            return EFIStatus.success
        }
        if let i = idx {
            if append { vars[i].data += data } else { vars[i].data = data; vars[i].attributes = realAttrs }
        } else {
            if data.isEmpty { return EFIStatus.success }
            vars.append(Variable(name: name, guid: guid, attributes: realAttrs, data: data))
        }
        if (realAttrs & EFIVariableStore.nonVolatile) != 0 || (idx != nil && (vars[idx!].attributes & 1) != 0) { save() }
        return EFIStatus.success
    }

    /// Set a volatile boot+runtime variable in the global namespace.
    public func setVolatile(_ name: String, _ data: [UInt8]) {
        set(name, .globalVariable, EFIVariableStore.bootService | EFIVariableStore.runtime, data)
    }

    // MARK: - Boot options

    public struct LoadOption {
        public var attributes: UInt32
        public var description: String
        public var devicePath: [UInt8]
        public var optionalData: [UInt8]
    }

    public static func parseLoadOption(_ d: [UInt8]) -> LoadOption? {
        guard d.count >= 6 else { return nil }
        let attrs = UInt32(d[0]) | UInt32(d[1]) << 8 | UInt32(d[2]) << 16 | UInt32(d[3]) << 24
        let fpLen = Int(d[4]) | (Int(d[5]) << 8)
        var i = 6
        var units = [UInt16]()
        while i + 1 < d.count {
            let u = UInt16(d[i]) | (UInt16(d[i + 1]) << 8)
            i += 2
            if u == 0 { break }
            units.append(u)
        }
        guard i + fpLen <= d.count else { return nil }
        let dp = Array(d[i..<(i + fpLen)])
        let opt = Array(d[(i + fpLen)...])
        return LoadOption(attributes: attrs, description: String(decoding: units, as: UTF16.self), devicePath: dp, optionalData: opt)
    }

    public static func makeLoadOption(_ o: LoadOption) -> [UInt8] {
        var d = DevicePath.le32(o.attributes)
        d.append(UInt8(o.devicePath.count & 0xFF)); d.append(UInt8(o.devicePath.count >> 8))
        d += UCS2.encode(o.description)
        d += o.devicePath
        d += o.optionalData
        return d
    }

    public var bootOrder: [UInt16] {
        guard let v = get("BootOrder", .globalVariable) else { return [] }
        var out = [UInt16]()
        var i = 0
        while i + 1 < v.data.count { out.append(UInt16(v.data[i]) | (UInt16(v.data[i + 1]) << 8)); i += 2 }
        return out
    }

    public func setBootOrder(_ order: [UInt16]) {
        var d = [UInt8]()
        for o in order { d.append(UInt8(o & 0xFF)); d.append(UInt8(o >> 8)) }
        set("BootOrder", .globalVariable, 7, d)
    }

    public func bootOption(_ n: UInt16) -> LoadOption? {
        guard let v = get(String(format: "Boot%04X", n), .globalVariable) else { return nil }
        return EFIVariableStore.parseLoadOption(v.data)
    }

    public func setBootOption(_ n: UInt16, _ o: LoadOption) {
        set(String(format: "Boot%04X", n), .globalVariable, 7, EFIVariableStore.makeLoadOption(o))
    }

    // MARK: - Persistence (simple binary format)

    func load() {
        guard let p = path, let d = FileManager.default.contents(atPath: p) else { return }
        let b = [UInt8](d)
        guard b.count >= 8, Array(b[0..<8]) == Array("SVMNVRAM".utf8) else { return }
        var i = 8
        func u32() -> Int? {
            guard i + 4 <= b.count else { return nil }
            let v = Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24
            i += 4
            return v
        }
        while i < b.count {
            guard let nameLen = u32(), i + nameLen <= b.count else { break }
            let name = String(decoding: b[i..<(i + nameLen)], as: UTF8.self)
            i += nameLen
            guard i + 16 <= b.count else { break }
            let guid = EFIGUID(bytes: Array(b[i..<(i + 16)]))
            i += 16
            guard let attrs = u32(), let len = u32(), i + len <= b.count else { break }
            let data = Array(b[i..<(i + len)])
            i += len
            vars.append(Variable(name: name, guid: guid, attributes: UInt32(attrs), data: data))
        }
    }

    public func save() {
        guard let p = path else { return }
        var b = Array("SVMNVRAM".utf8)
        func u32(_ v: Int) { b += DevicePath.le32(UInt32(truncatingIfNeeded: v)) }
        for v in vars where (v.attributes & EFIVariableStore.nonVolatile) != 0 {
            let n = Array(v.name.utf8)
            u32(n.count); b += n
            b += v.guid.bytes
            u32(Int(v.attributes)); u32(v.data.count); b += v.data
        }
        FileManager.default.createFile(atPath: p, contents: Data(b))
    }
}
