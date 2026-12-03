// HTTPServer.swift
// The JIT engine page in Chromium for tests (served by the app's
// LoopbackHTTPServer).

import Foundation
#if canImport(Glibc)
import Glibc
#endif
@testable import AppModel

/// The JIT engine for tests: WebEngineCore with the page in Chromium (driven
/// by Wasm/host/browser-host.cjs through Playwright) instead of a WKWebView.
final class BrowserEngine: WebEngineCore {
    static var hostScript = "Wasm/host/browser-host.cjs"
    private var server: LoopbackHTTPServer?
    private var process: Process?
    private var input: FileHandle?

    override func openTransport() {
        guard let s = LoopbackHTTPServer(port: 0, handler: { [weak self] path, query, body in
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
