// EngineFileServer.swift
// File access for the WebAssembly engine. The engine runs in a web view and
// cannot open files itself: its WASI layer sends synchronous requests to
// fs/<op>?... URLs, which the app answers here. Only files inside the given
// folders (the VM's folder) can be opened.

import Foundation
#if canImport(Darwin)
import Darwin
private func sysOpen(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 { return Darwin.open(path, flags, mode) }
#else
import Glibc
private func sysOpen(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 { return Glibc.open(path, flags, mode) }
#endif

final class EngineFileServer {
    struct Response {
        var status: Int
        var contentType: String
        var data: Data
    }

    /// WASI error numbers returned to the engine.
    enum Errno: Int {
        case access = 2, exist = 20, inval = 28, io = 29, isdir = 31, noent = 44, notcapable = 76
    }

    private let roots: [String]
    private var files: [Int: (fd: Int32, writable: Bool)] = [:]
    private var nextHandle = 1

    init(roots: [String]) {
        self.roots = roots.map { EngineFileServer.canonical($0) ?? $0 }
    }

    deinit {
        closeAll()
    }

    func closeAll() {
        for (_, f) in files { close(f.fd) }
        files.removeAll()
    }

    // MARK: - Requests

    func handle(op: String, query: [String: String], body: Data?) -> Response {
        switch op {
        case "ping":
            return json(["ok": true])
        case "echo":
            let b = body ?? Data()
            return json(["n": b.count, "sum": b.reduce(0) { $0 + Int($1) }])
        case "open":
            return open(query)
        case "read":
            return read(query)
        case "write":
            return write(query, body)
        case "truncate":
            guard let f = file(query), let size = Int64(query["size"] ?? "") else { return error(.inval) }
            return ftruncate(f.fd, off_t(size)) == 0 ? json(["ok": true]) : error(.io)
        case "sync":
            guard let f = file(query) else { return error(.inval) }
            _ = fsync(f.fd)
            return json(["ok": true])
        case "close":
            if let h = Int(query["h"] ?? ""), let f = files.removeValue(forKey: h) { close(f.fd) }
            return json(["ok": true])
        case "stat":
            guard let p = allowedPath(query["path"]) else { return error(.notcapable) }
            var st = stat()
            if stat(p, &st) != 0 { return error(.noent) }
            return json(["size": Int(st.st_size), "dir": (st.st_mode & S_IFMT) == S_IFDIR])
        case "rename":
            guard let a = allowedPath(query["from"]), let b = allowedPath(query["to"]) else { return error(.notcapable) }
            return rename(a, b) == 0 ? json(["ok": true]) : error(.io)
        case "unlink":
            guard let p = allowedPath(query["path"]) else { return error(.notcapable) }
            return unlink(p) == 0 ? json(["ok": true]) : error(.noent)
        default:
            return Response(status: 404, contentType: "text/plain", data: Data("unknown request".utf8))
        }
    }

    private func open(_ q: [String: String]) -> Response {
        guard let p = allowedPath(q["path"]) else { return error(.notcapable) }
        let write = q["write"] == "1"
        var flags: Int32 = write ? O_RDWR : O_RDONLY
        if q["create"] == "1" { flags |= O_CREAT }
        if q["excl"] == "1" { flags |= O_EXCL }
        if q["trunc"] == "1" { flags |= O_TRUNC }
        var st = stat()
        if stat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR { return error(.isdir) }
        let fd = sysOpen(p, flags, 0o644)
        if fd < 0 {
            switch errno {
            case EEXIST: return error(.exist)
            case EACCES, EPERM, EROFS: return error(.access)
            default: return error(.noent)
            }
        }
        if fstat(fd, &st) != 0 { close(fd); return error(.io) }
        let h = nextHandle
        nextHandle += 1
        files[h] = (fd, write)
        return json(["h": h, "size": Int(st.st_size)])
    }

    private func read(_ q: [String: String]) -> Response {
        guard let f = file(q), let off = Int64(q["off"] ?? ""), let len = Int(q["len"] ?? ""),
              off >= 0, len >= 0, len <= 64 << 20 else { return error(.inval) }
        var data = Data(count: len)
        var done = 0
        let ok: Bool = data.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress else { return true }
            while done < len {
                let r = pread(f.fd, base + done, len - done, off_t(off) + off_t(done))
                if r < 0 { return false }
                if r == 0 { break }
                done += r
            }
            return true
        }
        if !ok { return Response(status: 500, contentType: "text/plain", data: Data("read failed".utf8)) }
        if done < len { data.count = done }
        return Response(status: 200, contentType: "application/octet-stream", data: data)
    }

    private func write(_ q: [String: String], _ body: Data?) -> Response {
        guard let f = file(q), f.writable, let off = Int64(q["off"] ?? ""), off >= 0 else { return error(.inval) }
        let bytes: Data
        if let b64 = q["b64"] {
            guard let d = Data(base64Encoded: b64) else { return error(.inval) }
            bytes = d
        } else {
            bytes = body ?? Data()
        }
        var done = 0
        let ok: Bool = bytes.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return true }
            while done < bytes.count {
                let r = pwrite(f.fd, base + done, bytes.count - done, off_t(off) + off_t(done))
                if r <= 0 { return false }
                done += r
            }
            return true
        }
        return ok ? json(["n": done]) : error(.io)
    }

    // MARK: - Helpers

    private func file(_ q: [String: String]) -> (fd: Int32, writable: Bool)? {
        guard let h = Int(q["h"] ?? "") else { return nil }
        return files[h]
    }

    /// Absolute path for a WASI path (relative to "/"), if it lies inside one
    /// of the allowed folders.
    func allowedPath(_ wasiPath: String?) -> String? {
        guard let raw = wasiPath, !raw.isEmpty else { return nil }
        let path = raw.hasPrefix("/") ? raw : "/" + raw
        if path.split(separator: "/").contains("..") { return nil }
        let url = URL(fileURLWithPath: path)
        // Existing files: resolve symbolic links; new files: resolve the folder.
        let resolved: String
        if let c = EngineFileServer.canonical(path) {
            resolved = c
        } else if let dir = EngineFileServer.canonical(url.deletingLastPathComponent().path) {
            resolved = (dir as NSString).appendingPathComponent(url.lastPathComponent)
        } else {
            return nil
        }
        for r in roots where resolved == r || resolved.hasPrefix(r.hasSuffix("/") ? r : r + "/") {
            return resolved
        }
        return nil
    }

    static func canonical(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    private func json(_ object: [String: Any]) -> Response {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return Response(status: 200, contentType: "application/json", data: data)
    }

    private func error(_ e: Errno) -> Response {
        return json(["error": e.rawValue])
    }

    /// Parse "a=1&b=2" (percent-encoded).
    static func parseQuery(_ query: String?) -> [String: String] {
        var out = [String: String]()
        guard let q = query else { return out }
        for part in q.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[0])
            let value = kv.count > 1 ? (String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "") : ""
            out[key] = value
        }
        return out
    }
}
