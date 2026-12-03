// LoopbackHTTPServer.swift
// Minimal HTTP/1.1 server on 127.0.0.1 (one thread per connection,
// Connection: close). Every response makes the page cross-origin isolated,
// which the JIT engine needs for shared memory (one worker per CPU): used
// when the web view does not isolate pages of the app's own URL scheme, and
// by the test runner (rvemu).

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class LoopbackHTTPServer {
    typealias Handler = (_ path: String, _ query: String?, _ body: Data?) -> (Int, String, Data)
    let port: UInt16
    private let listenFD: Int32
    private let handler: Handler

    /// Listen on 127.0.0.1:`port` (0 picks a free port).
    init?(port: UInt16, handler: @escaping Handler) {
        self.handler = handler
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        if fd < 0 { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(fd, 64) == 0 else { close(fd); return nil }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &len) } }
        self.port = UInt16(bigEndian: actual.sin_port)
        listenFD = fd
    }

    func start() {
        let t = Thread { [self] in
            while true {
                let c = accept(self.listenFD, nil, nil)
                if c < 0 { if errno == EBADF || errno == EINVAL { return }; continue }
                #if canImport(Darwin)
                var one: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                #endif
                let w = Thread { self.serve(c) }
                w.start()
            }
        }
        t.start()
    }

    func stop() {
        shutdown(listenFD, Int32(SHUT_RDWR))
        close(listenFD)
    }

    private func sendAll(_ fd: Int32, _ data: Data) {
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            var off = 0
            while off < buf.count {
                let w = send(fd, base + off, buf.count - off, flags)
                if w <= 0 { return }
                off += w
            }
        }
    }

    private func serve(_ c: Int32) {
        defer { close(c) }
        var req = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        var headerEnd = -1
        while headerEnd < 0 {
            let r = recv(c, &buf, buf.count, 0)
            if r <= 0 { break }
            req.append(contentsOf: buf[0..<r])
            if let range = req.range(of: Data("\r\n\r\n".utf8)) { headerEnd = range.upperBound }
        }
        if headerEnd < 0 { return }
        let head = String(decoding: req[0..<headerEnd], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count >= 2 else { return }
        var length = 0
        for l in lines where l.lowercased().hasPrefix("content-length:") {
            length = Int(l.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
        }
        var body = req.subdata(in: headerEnd..<req.count)
        while body.count < length {
            let r = recv(c, &buf, buf.count, 0)
            if r <= 0 { break }
            body.append(contentsOf: buf[0..<r])
        }
        let target = parts[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let (status, type, data) = handler(String(target[0]), target.count > 1 ? String(target[1]) : nil,
                                           length > 0 ? body : nil)
        var header = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\n"
        header += "Content-Type: \(type)\r\nContent-Length: \(data.count)\r\nConnection: close\r\n"
        for (k, v) in LoopbackHTTPServer.isolationHeaders { header += "\(k): \(v)\r\n" }
        header += "Cache-Control: no-store\r\n\r\n"
        sendAll(c, Data(header.utf8))
        sendAll(c, data)
    }

    /// Response headers of a cross-origin isolated page (and its own workers
    /// and files): SharedArrayBuffer, shared WebAssembly memory.
    static let isolationHeaders: [(String, String)] = [
        ("Cross-Origin-Opener-Policy", "same-origin"),
        ("Cross-Origin-Embedder-Policy", "require-corp"),
        ("Cross-Origin-Resource-Policy", "same-origin"),
    ]
}
