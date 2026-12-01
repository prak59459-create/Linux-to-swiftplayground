// HTTPServer.swift
// Minimal HTTP/1.1 server for tests of the WebAssembly engine page (one
// thread per connection, Connection: close).

import Foundation
#if canImport(Glibc)
import Glibc
#endif
@testable import AppModel

final class HTTPServer {
    typealias Handler = (_ path: String, _ query: String?, _ body: Data?) -> (Int, String, Data)
    let port: UInt16
    private let listenFD: Int32
    private let handler: Handler

    /// Listen on 127.0.0.1:`port` (0 picks a free port).
    init?(port: UInt16, handler: @escaping Handler) {
        self.handler = handler
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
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
        data.withUnsafeBytes { buf in
            var off = 0
            while off < buf.count {
                let w = send(fd, buf.baseAddress! + off, buf.count - off, Int32(MSG_NOSIGNAL))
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
        header += "Cache-Control: no-store\r\n\r\n"
        sendAll(c, Data(header.utf8))
        sendAll(c, data)
    }
}

/// The JIT engine for tests: WebEngineCore with the page in Chromium (driven
/// by Wasm/host/browser-host.cjs through Playwright) instead of a WKWebView.
final class BrowserEngine: WebEngineCore {
    static var hostScript = "Wasm/host/browser-host.cjs"
    private var server: HTTPServer?
    private var process: Process?
    private var input: FileHandle?

    override func openTransport() {
        guard let s = HTTPServer(port: 0, handler: { [weak self] path, query, body in
            var result: (Int, String, Data) = (503, "text/plain", Data())
            DispatchQueue.main.sync {
                if let self = self { result = self.serve(path: path, query: query, body: body) }
            }
            return result
        }) else {
            fail("cannot start the test server")
            return
        }
        s.start()
        server = s
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["node", BrowserEngine.hostScript, "http://127.0.0.1:\(s.port)/engine.html"]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        do { try p.run() } catch { fail("cannot run node: \(error)"); return }
        process = p
        input = inPipe.fileHandleForWriting
        let reader = outPipe.fileHandleForReading
        Thread { [weak self] in
            var pending = Data()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let nl = pending.firstIndex(of: 0x0A) {
                    let line = pending.subdata(in: pending.startIndex..<nl)
                    pending.removeSubrange(pending.startIndex...nl)
                    if let m = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                        DispatchQueue.main.async { self?.received(m) }
                    }
                }
            }
        }.start()
    }

    override func transport(_ script: String) {
        input?.write(Data((script.replacingOccurrences(of: "\n", with: " ") + "\n").utf8))
    }

    override func closeTransport() {
        try? input?.close()
        input = nil
        process?.terminate()
        process = nil
        server?.stop()
        server = nil
    }
}
