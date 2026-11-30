// EFITypes.swift
// UEFI constants, GUIDs, status codes and device-path helpers.

import Foundation

public struct EFIGUID: Hashable, CustomStringConvertible {
    public var bytes: [UInt8]

    public init(bytes: [UInt8]) {
        self.bytes = bytes.count == 16 ? bytes : [UInt8](repeating: 0, count: 16)
    }

    /// Parse "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx".
    public init(_ s: String) {
        let hex = s.replacingOccurrences(of: "-", with: "")
        var raw = [UInt8]()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            raw.append(UInt8(hex[idx..<next], radix: 16) ?? 0)
            idx = next
        }
        // first three fields are little endian
        var b = [UInt8](repeating: 0, count: 16)
        if raw.count == 16 {
            b[0] = raw[3]; b[1] = raw[2]; b[2] = raw[1]; b[3] = raw[0]
            b[4] = raw[5]; b[5] = raw[4]
            b[6] = raw[7]; b[7] = raw[6]
            for i in 8..<16 { b[i] = raw[i] }
        }
        bytes = b
    }

    public static let zero = EFIGUID(bytes: [UInt8](repeating: 0, count: 16))

    public var description: String {
        let b = bytes
        return String(format: "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
                      b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
    }

    // Protocols and tables
    public static let loadedImage = EFIGUID("5b1b31a1-9562-11d2-8e3f-00a0c969723b")
    public static let loadedImageDevicePath = EFIGUID("bc62157e-3e33-4fec-9920-2d3b36d750df")
    public static let devicePath = EFIGUID("09576e91-6d3f-11d2-8e39-00a0c969723b")
    public static let simpleTextIn = EFIGUID("387477c1-69c7-11d2-8e39-00a0c969723b")
    public static let simpleTextInEx = EFIGUID("dd9e7534-7762-4698-8c14-f58517a625aa")
    public static let simpleTextOut = EFIGUID("387477c2-69c7-11d2-8e39-00a0c969723b")
    public static let gop = EFIGUID("9042a9de-23dc-4a38-96fb-7aded080516a")
    public static let blockIO = EFIGUID("964e5b21-6459-11d2-8e39-00a0c969723b")
    public static let diskIO = EFIGUID("ce345171-ba0b-11d2-8e4f-00a0c969723b")
    public static let simpleFileSystem = EFIGUID("964e5b22-6459-11d2-8e39-00a0c969723b")
    public static let fileInfo = EFIGUID("09576e92-6d3f-11d2-8e39-00a0c969723b")
    public static let fileSystemInfo = EFIGUID("09576e93-6d3f-11d2-8e39-00a0c969723b")
    public static let fileSystemVolumeLabel = EFIGUID("db47d7d3-fe81-11d3-9a35-0090273fc14d")
    public static let rng = EFIGUID("3152bca5-eade-433d-862e-c01cdc291f44")
    public static let rngAlgorithmRaw = EFIGUID("e43176d7-b6e8-4827-b784-7ffdc4b68561")
    public static let riscvBoot = EFIGUID("ccd15fec-6f73-4eec-8395-3e69e4b940bf")
    public static let loadFile2 = EFIGUID("4006c0c1-fcb3-403e-996d-4a6c8724e06d")
    public static let loadFile = EFIGUID("56ec3091-954c-11d2-8e3f-00a0c969723b")
    public static let linuxInitrdMedia = EFIGUID("5568e427-68fc-4f3d-ac74-ca555231cc68")
    public static let deviceTree = EFIGUID("b1b621d5-f19c-41a5-830b-d9152c69aae0")
    public static let rtProperties = EFIGUID("eb66918a-7eef-402a-842e-931d21c38ae9")
    public static let globalVariable = EFIGUID("8be4df61-93ca-11d2-aa0d-00e098032b8c")
    public static let espPartition = EFIGUID("c12a7328-f81f-11d2-ba4b-00a0c93ec93b")
    public static let partitionInfo = EFIGUID("8cf2f62c-bc9b-4821-808d-ec9ec421a1a0")
    public static let unicodeCollation2 = EFIGUID("a4c751fc-23ae-4c3e-92e9-4964cf63f349")
    public static let devicePathToText = EFIGUID("8b843e20-8132-4852-90cc-551a4e4a7f1c")
    public static let swiftVMDisk = EFIGUID("8a5f6a4c-2b1d-4e8e-9c3a-5357564d4449")
    public static let swiftVMBootManager = EFIGUID("8a5f6a4c-2b1d-4e8e-9c3a-5357564d424d")
    public static let systemdLoader = EFIGUID("4a67b082-0a4c-41cf-b6c7-440b29bb8c4f")
}

public enum EFIStatus {
    static let err: UInt64 = 1 << 63
    public static let success: UInt64 = 0
    public static let loadError: UInt64 = err | 1
    public static let invalidParameter: UInt64 = err | 2
    public static let unsupported: UInt64 = err | 3
    public static let badBufferSize: UInt64 = err | 4
    public static let bufferTooSmall: UInt64 = err | 5
    public static let notReady: UInt64 = err | 6
    public static let deviceError: UInt64 = err | 7
    public static let writeProtected: UInt64 = err | 8
    public static let outOfResources: UInt64 = err | 9
    public static let volumeCorrupted: UInt64 = err | 10
    public static let volumeFull: UInt64 = err | 11
    public static let noMedia: UInt64 = err | 12
    public static let mediaChanged: UInt64 = err | 13
    public static let notFound: UInt64 = err | 14
    public static let accessDenied: UInt64 = err | 15
    public static let timeout: UInt64 = err | 18
    public static let notStarted: UInt64 = err | 19
    public static let alreadyStarted: UInt64 = err | 20
    public static let aborted: UInt64 = err | 21
    public static let securityViolation: UInt64 = err | 26
    public static let endOfFile: UInt64 = err | 31
}

public enum EFIMemoryType: UInt32 {
    case reserved = 0
    case loaderCode = 1
    case loaderData = 2
    case bootServicesCode = 3
    case bootServicesData = 4
    case runtimeServicesCode = 5
    case runtimeServicesData = 6
    case conventional = 7
    case unusable = 8
    case acpiReclaim = 9
    case acpiNVS = 10
    case mmio = 11
    case mmioPortSpace = 12
    case palCode = 13
    case persistent = 14
}

public enum EFIMemAttr {
    public static let UC: UInt64 = 0x1
    public static let WC: UInt64 = 0x2
    public static let WT: UInt64 = 0x4
    public static let WB: UInt64 = 0x8
    public static let RUNTIME: UInt64 = 1 << 63
}

/// UCS-2 helpers
public enum UCS2 {
    public static func encode(_ s: String, nul: Bool = true) -> [UInt8] {
        var out = [UInt8]()
        for u in s.utf16 { out.append(UInt8(u & 0xFF)); out.append(UInt8(u >> 8)) }
        if nul { out.append(0); out.append(0) }
        return out
    }

    public static func decode(_ b: [UInt8]) -> String {
        var units = [UInt16]()
        var i = 0
        while i + 1 < b.count {
            let u = UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
            if u == 0 { break }
            units.append(u)
            i += 2
        }
        return String(decoding: units, as: UTF16.self)
    }
}

/// Device path construction.
public enum DevicePath {
    public static func node(_ type: UInt8, _ sub: UInt8, _ data: [UInt8]) -> [UInt8] {
        let len = 4 + data.count
        return [type, sub, UInt8(len & 0xFF), UInt8(len >> 8)] + data
    }

    public static let end: [UInt8] = [0x7F, 0xFF, 4, 0]

    public static func le32(_ v: UInt32) -> [UInt8] {
        return [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]
    }

    public static func le64(_ v: UInt64) -> [UInt8] {
        var b = [UInt8]()
        for i in 0..<8 { b.append(UInt8((v >> (8 * UInt64(i))) & 0xFF)) }
        return b
    }

    public static func vendorHW(_ guid: EFIGUID, _ data: [UInt8]) -> [UInt8] {
        return node(1, 4, guid.bytes + data)
    }

    public static func vendorMedia(_ guid: EFIGUID, _ data: [UInt8] = []) -> [UInt8] {
        return node(4, 3, guid.bytes + data)
    }

    public static func hardDrive(partition: UInt32, start: UInt64, size: UInt64, signature: [UInt8], gpt: Bool) -> [UInt8] {
        var d = le32(partition) + le64(start) + le64(size)
        var sig = signature
        while sig.count < 16 { sig.append(0) }
        d += sig.prefix(16)
        d.append(gpt ? 2 : 1)
        d.append(gpt ? 2 : 1)
        return node(4, 1, d)
    }

    public static func cdrom(entry: UInt32, start: UInt64, size: UInt64) -> [UInt8] {
        return node(4, 2, le32(entry) + le64(start) + le64(size))
    }

    public static func filePath(_ path: String) -> [UInt8] {
        return node(4, 4, UCS2.encode(path))
    }

    /// Split a device path into nodes (excluding the end node).
    public static func nodes(_ dp: [UInt8]) -> [[UInt8]] {
        var out = [[UInt8]]()
        var i = 0
        while i + 4 <= dp.count {
            let type = dp[i]
            let sub = dp[i + 1]
            let len = Int(dp[i + 2]) | (Int(dp[i + 3]) << 8)
            if len < 4 || i + len > dp.count { break }
            if type == 0x7F && sub == 0xFF { break }
            out.append(Array(dp[i..<(i + len)]))
            if type == 0x7F { break }
            i += len
        }
        return out
    }

    /// Text form (for menus and debugging).
    public static func text(_ dp: [UInt8]) -> String {
        var parts = [String]()
        for n in nodes(dp) {
            let t = n[0], s = n[1]
            let d = Array(n[4...])
            switch (t, s) {
            case (1, 4):
                parts.append("VenHw(\(EFIGUID(bytes: Array(d.prefix(16)))))")
            case (4, 1):
                let pn = UInt32(d[0]) | UInt32(d[1]) << 8 | UInt32(d[2]) << 16 | UInt32(d[3]) << 24
                parts.append("HD(\(pn))")
            case (4, 2):
                parts.append("CDROM")
            case (4, 3):
                parts.append("VenMedia")
            case (4, 4):
                parts.append(UCS2.decode(d))
            default:
                parts.append(String(format: "Node(%d,%d)", t, s))
            }
        }
        return parts.joined(separator: "/")
    }
}
