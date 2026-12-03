// WebEngineCore.swift
// Everything about running the WebAssembly engine except the web view itself:
// preparing engine.wasm, the files it may use, the network, and the messages
// exchanged with the engine page (Resources/engine-main.js). JITEngine adds
// the WKWebView; the test runner (rvemu) adds a browser driven by Playwright.

import Foundation
#if canImport(Compression)
import Compression
#endif
#if canImport(VMCore)
import VMCore
#endif

class WebEngineCore: RemoteEngine {
    var onConsole: (([UInt8]) -> Void)?
    var onLog: ((String) -> Void)?
    var onStats: ((Double) -> Void)?
    var onBootStatus: (([String], Int, Bool) -> Void)?
    var onFramebuffer: ((Int, Int, Data) -> Void)?
    var onState: ((RemoteEngineState) -> Void)?
    private(set) var keyboardReady = false
    private(set) var tabletReady = false

    private var files: EngineFileServer?
    private var nat: NATHost?
    private(set) var config: RemoteEngineConfig?
    private(set) var wasmURL: URL?
    private var started = false
    private(set) var finished = false
    private var netQueue: [String] = []
    private var netFlushPending = false

    /// Whether the app contains the engine (Resources/engine.svmz).
    static var isAvailable: Bool {
        return VMStore.bundledResource("engine", "svmz") != nil
    }

    // MARK: - Transport (subclasses)

    /// Load the engine page; it sends "ready" when it can take commands.
    func openTransport() {}
    /// Run a script in the engine page.
    func transport(_ script: String) {}
    /// Tear the page down.
    func closeTransport() {}
    /// The page is not cross-origin isolated (needed for several CPUs):
    /// returns true when the subclass loads it again in a way that may be.
    func reloadIsolated() -> Bool { return false }
    /// The page loaded (sent "ready").
    func pageReady() {}

    // MARK: - RemoteEngine

    func start(_ config: RemoteEngineConfig, folder: URL, portForwards: [(host: UInt16, guest: UInt16)]) {
        self.config = config
        files = EngineFileServer(roots: [folder.path])
        if config.net {
            let n = NATHost(portForwards: portForwards)
            n.onFrames = { [weak self] frames in
                let encoded = frames.map { Data($0).base64EncodedString() }
                DispatchQueue.main.async { self?.queueNet(encoded) }
            }
            n.onLog = { [weak self] s in DispatchQueue.main.async { self?.onLog?(s) } }
            n.start()
            nat = n
        }
        onState?(.starting)
        let prepared: (Result<URL, Error>) -> Void = { [weak self] result in
            guard let self = self, !self.finished else { return }
            switch result {
            case .success(let url):
                self.wasmURL = url
                self.openTransport()
            case .failure(let error):
                self.fail("JITエンジンを準備できません: \(error.localizedDescription)")
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = WebEngineCore.preparedWasm()
            DispatchQueue.main.async { prepared(result) }
        }
    }

    func sendInput(_ bytes: [UInt8]) {
        if bytes.isEmpty { return }
        call("engineInput('\(Data(bytes).base64EncodedString())')")
    }

    func control(_ command: Int, _ argument: Int) {
        call("engineControl(\(command), \(argument))")
    }

    func pointer(x: Double, y: Double, button: UInt16?, down: Bool) {
        let b = button.map { String($0) } ?? "null"
        call("enginePointer(\(x), \(y), \(b), \(down))")
    }

    func pause() { call("enginePause()") }

    func resume() { call("engineResume()") }

    func stop() {
        guard !finished else { return }
        if started {
            call("engineStop()")
            // The page answers with "off"; don't wait forever for a stuck engine.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.finish() }
        } else {
            finish()
        }
    }

    // MARK: - Engine binary

    /// engine.wasm unpacked from the app's resources into the caches folder.
    static func preparedWasm() -> Result<URL, Error> {
        guard let packed = VMStore.bundledResource("engine", "svmz") else {
            return .failure(SessionError.message("engine.svmz がありません"))
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: packed.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let stamp = Int((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let url = caches.appendingPathComponent("engine-\(size)-\(stamp).wasm")
        if FileManager.default.fileExists(atPath: url.path) { return .success(url) }
        do {
            // Remove engines unpacked by earlier versions of the app.
            for old in (try? FileManager.default.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil)) ?? []
            where old.lastPathComponent.hasPrefix("engine-") && old.pathExtension == "wasm" {
                try? FileManager.default.removeItem(at: old)
            }
            let tmp = caches.appendingPathComponent("engine-unpacking.tmp")
            try? FileManager.default.removeItem(at: tmp)
            try SVMZ.unpack(from: packed.path, to: tmp.path)
            try FileManager.default.moveItem(at: tmp, to: url)
            return .success(url)
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Helpers

    private func call(_ script: String) {
        guard started, !finished else { return }
        transport(script)
    }

    private func queueNet(_ frames: [String]) {
        netQueue += frames
        if netFlushPending { return }
        netFlushPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.netFlushPending = false
            let frames = self.netQueue
            self.netQueue.removeAll()
            if frames.isEmpty { return }
            self.call("engineNet([" + frames.map { "'\($0)'" }.joined(separator: ",") + "])")
        }
    }

    func fail(_ message: String) {
        guard !finished else { return }
        onConsole?(Array("\r\n\u{1B}[1;31m[SwiftLinux] \(message)\u{1B}[0m\r\n".utf8))
        onLog?(message)
        finish()
    }

    func finish() {
        guard !finished else { return }
        finished = true
        nat?.stop()
        nat = nil
        files?.closeAll()
        files = nil
        closeTransport()
        onState?(.poweredOff)
    }

    private static func number(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let b = v as? Bool { return b ? 1 : 0 }
        return nil
    }

    // MARK: - Messages from the page

    func received(_ m: [String: Any]) {
        guard !finished, let t = m["t"] as? String else { return }
        switch t {
        case "ready":
            pageReady()
            if let c = config, (c.cpus ?? 1) > 1, (WebEngineCore.number(m["isolated"]) ?? 0) == 0, reloadIsolated() {
                return
            }
            started = true
            guard let c = config, let data = try? JSONEncoder().encode(c), let json = String(data: data, encoding: .utf8) else {
                fail("設定を送れません")
                return
            }
            call("engineStart(\(json))")
        case "running":
            onState?(.running)
        case "console":
            if let b = m["b64"] as? String, let d = Data(base64Encoded: b) { onConsole?([UInt8](d)) }
        case "net":
            if let frames = m["frames"] as? [Any] {
                nat?.send(frames.compactMap { ($0 as? String).flatMap { Data(base64Encoded: $0) }.map { [UInt8]($0) } })
            }
        case "event":
            if let e = m["event"] as? [String: Any], e["t"] as? String == "boot" {
                let titles = (e["titles"] as? [Any])?.compactMap { $0 as? String } ?? []
                let selection = Int(WebEngineCore.number(e["selection"]) ?? 0)
                let active = (WebEngineCore.number(e["active"]) ?? 0) != 0
                onBootStatus?(titles, selection, active)
            }
        case "stats":
            if let mips = WebEngineCore.number(m["mips"]) { onStats?(mips) }
            if let st = WebEngineCore.number(m["status"]) {
                keyboardReady = (Int(st) & 1) != 0
                tabletReady = (Int(st) & 2) != 0
            }
        case "fb":
            if let y = WebEngineCore.number(m["y"]), let rows = WebEngineCore.number(m["rows"]),
               let b = m["b64"] as? String, let raw = Data(base64Encoded: b), let c = config, let d = c.display, d.count == 2 {
                let expected = Int(rows) * d[0] * 4
                let compressed = (WebEngineCore.number(m["z"]) ?? 0) != 0
                if let pixels = compressed ? WebEngineCore.inflateRaw(raw, expected: expected) : raw {
                    onFramebuffer?(Int(y), Int(rows), pixels)
                }
            }
            call("engineFbAck()")
        case "log":
            if let s = m["text"] as? String { onLog?(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        case "paused":
            onState?(.paused)
        case "resumed":
            onState?(.running)
        case "nofs":
            fail("JITエンジンがファイルを読めません。設定でエンジンを「ネイティブ」にしてください。")
        case "nowasm":
            fail("WebAssemblyが無効です（ロックダウンモードなど）。設定でエンジンを「ネイティブ」にしてください。")
        case "off":
            finish()
        default:
            break
        }
    }

    // MARK: - Requests from the page

    /// Answer a request of the page for `path` (e.g. "/engine.html",
    /// "/fs/read"): (status, content type, body).
    func serve(path: String, query: String?, body: Data?) -> (Int, String, Data) {
        if path.hasPrefix("/fs/") {
            guard let f = files else { return (503, "text/plain", Data()) }
            let r = f.handle(op: String(path.dropFirst(4)), query: EngineFileServer.parseQuery(query), body: body)
            return (r.status, r.contentType, r.data)
        }
        let name = (path as NSString).lastPathComponent
        if name == "engine.wasm", let u = wasmURL, let d = try? Data(contentsOf: u, options: .mappedIfSafe) {
            return (200, "application/wasm", d)
        }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        if ["engine", "engine-main", "engine-worker"].contains(base), ["html", "js"].contains(ext),
           let u = VMStore.bundledResource(base, ext), let d = try? Data(contentsOf: u) {
            return (200, ext == "html" ? "text/html; charset=utf-8" : "text/javascript; charset=utf-8", d)
        }
        return (404, "text/plain", Data("not found".utf8))
    }

    /// Raw DEFLATE (CompressionStream "deflate-raw" in the page).
    static func inflateRaw(_ data: Data, expected: Int) -> Data? {
        if expected <= 0 { return Data() }
        #if canImport(Compression)
        var out = Data(count: expected)
        let n: Int = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                guard let d = dst.bindMemory(to: UInt8.self).baseAddress,
                      let s = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(d, expected, s, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        return n == expected ? out : nil
        #else
        return Inflate.inflate([UInt8](data), outputSize: expected).map { Data($0) }
        #endif
    }
}
