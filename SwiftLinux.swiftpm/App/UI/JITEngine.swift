// JITEngine.swift
// Runs the WebAssembly build of the emulator in a hidden WKWebView. Apps
// cannot generate machine code on iPadOS, but WebKit can: it compiles the
// emulator's WebAssembly and every block of RISC-V code that the emulator
// translates into WebAssembly at run time, so the guest runs as native code.
//
// The page (Resources/engine.html, engine-main.js, engine-worker.js) talks to
// the app through a script message handler; files and engine.wasm are served
// through the "swiftlinux:" URL scheme. Several CPUs need a cross-origin
// isolated page (shared memory): every response carries the headers for it,
// and when WebKit does not isolate the app's scheme, the page is loaded from
// 127.0.0.1 instead (LoopbackHTTPServer). Everything else is in WebEngineCore.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import UIKit
import WebKit

final class JITEngine: WebEngineCore {
    static let scheme = "swiftlinux"

    private var webView: WKWebView?
    private var host: JITWebHost?
    private var server: LoopbackHTTPServer?
    private var triedLoopback = false
    private var loadingLoopback = false

    override func openTransport() {
        let h = JITWebHost()
        h.onMessage = { [weak self] m in self?.received(m) }
        h.onRequest = { [weak self] request in
            guard let self = self, let url = request.url else { return (404, "text/plain", Data()) }
            var body = request.httpBody
            if body == nil, let stream = request.httpBodyStream { body = JITEngine.readAll(stream) }
            return self.serve(path: url.path, query: url.query, body: body)
        }
        h.onFailure = { [weak self] message in self?.fail(message) }
        h.onLoadFailure = { [weak self] message in self?.loadFailed(message) }
        host = h
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(h, forURLScheme: JITEngine.scheme)
        cfg.websiteDataStore = .nonPersistent()
        let ucc = WKUserContentController()
        ucc.add(h, name: "engine")
        cfg.userContentController = ucc
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: cfg)
        wv.navigationDelegate = h
        wv.isUserInteractionEnabled = false
        wv.isOpaque = false
        wv.alpha = 0.02
        if #available(iOS 16.4, *) { wv.isInspectable = true }
        // A web view outside any window may be throttled: keep it in one.
        JITEngine.hostWindow()?.addSubview(wv)
        webView = wv
        wv.load(URLRequest(url: URL(string: "\(JITEngine.scheme)://app/engine.html")!))
    }

    override func transport(_ script: String) {
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    /// The page is not cross-origin isolated but the machine has several
    /// CPUs: load it from 127.0.0.1 (a secure context, where the isolation
    /// headers take effect) once.
    override func reloadIsolated() -> Bool {
        guard !triedLoopback, let wv = webView else { return false }
        triedLoopback = true
        guard let s = LoopbackHTTPServer(port: 0, handler: { [weak self] path, query, body in
            var result: (Int, String, Data) = (503, "text/plain", Data())
            DispatchQueue.main.sync {
                if let self = self { result = self.serve(path: path, query: query, body: body) }
            }
            return result
        }) else { return false }
        s.start()
        server = s
        loadingLoopback = true
        wv.load(URLRequest(url: URL(string: "http://127.0.0.1:\(s.port)/engine.html")!))
        return true
    }

    override func pageReady() {
        loadingLoopback = false
    }

    private func loadFailed(_ message: String) {
        if loadingLoopback, let wv = webView {
            // No page from 127.0.0.1: back to the app's scheme (one CPU).
            loadingLoopback = false
            server?.stop()
            server = nil
            onLog?("multi-core: 127.0.0.1 unavailable (\(message)), running 1 CPU")
            wv.load(URLRequest(url: URL(string: "\(JITEngine.scheme)://app/engine.html")!))
            return
        }
        fail(message)
    }

    override func closeTransport() {
        if let wv = webView {
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "engine")
            wv.stopLoading()
            wv.removeFromSuperview()
        }
        webView = nil
        host?.onMessage = nil
        host?.onRequest = nil
        host?.onFailure = nil
        host?.onLoadFailure = nil
        host = nil
        server?.stop()
        server = nil
    }

    private static func hostWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        return windows.first(where: { $0.isKeyWindow }) ?? windows.first
    }

    private static func readAll(_ stream: InputStream) -> Data {
        var out = Data()
        stream.open()
        defer { stream.close() }
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }
}

/// Receives WebKit's callbacks (on the main thread) and passes them on.
/// The web view retains it, so it holds the engine only through closures
/// that capture it weakly.
private final class JITWebHost: NSObject, WKScriptMessageHandler, WKURLSchemeHandler, WKNavigationDelegate {
    var onMessage: (([String: Any]) -> Void)?
    var onRequest: ((URLRequest) -> (Int, String, Data))?
    var onFailure: ((String) -> Void)?
    var onLoadFailure: ((String) -> Void)?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let m = message.body as? [String: Any] { onMessage?(m) }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let (status, type, data) = onRequest?(urlSchemeTask.request) ?? (404, "text/plain", Data())
        var headers = ["Content-Type": type, "Content-Length": String(data.count), "Cache-Control": "no-store"]
        for (k, v) in LoopbackHTTPServer.isolationHeaders { headers[k] = v }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            urlSchemeTask.didFailWithError(URLError(.cannotParseResponse))
            return
        }
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onFailure?("JITエンジンのプロセスが終了しました（メモリ不足の可能性があります。メモリを減らすか「ネイティブ」エンジンを使ってください）")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        onLoadFailure?("JITエンジンを読み込めません: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onLoadFailure?("JITエンジンを読み込めません: \(error.localizedDescription)")
    }
}
