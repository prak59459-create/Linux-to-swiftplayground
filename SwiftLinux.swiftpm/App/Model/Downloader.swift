// Downloader.swift
// Downloads OS installer images with progress reporting.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class Downloader: NSObject, URLSessionDownloadDelegate {
    private var session: URLSession!
    private var task: URLSessionDownloadTask?
    private var destination: URL?
    private var progressHandler: ((Double) -> Void)?
    private var completionHandler: ((Error?) -> Void)?

    override init() {
        super.init()
        session = URLSession(configuration: .default, delegate: self, delegateQueue: OperationQueue.main)
    }

    /// Find the current file name for catalog entries that point at a directory.
    func resolve(_ entry: OSCatalogEntry, completion: @escaping (URL?) -> Void) {
        guard let list = entry.checksumFile, let match = entry.match,
              let base = URL(string: entry.url), let listURL = URL(string: list, relativeTo: base) else {
            completion(URL(string: entry.url))
            return
        }
        let t = URLSession.shared.dataTask(with: listURL) { data, _, _ in
            var found: URL? = nil
            if let d = data, let text = String(data: d, encoding: .utf8) {
                for line in text.split(separator: "\n") {
                    let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                    guard let last = parts.last else { continue }
                    var name = String(last)
                    if name.hasPrefix("*") { name.removeFirst() }
                    if name.hasSuffix(match) { found = URL(string: name, relativeTo: base)?.absoluteURL }
                }
            }
            DispatchQueue.main.async { completion(found) }
        }
        t.resume()
    }

    func download(_ url: URL, to dst: URL, progress: @escaping (Double) -> Void, completion: @escaping (Error?) -> Void) {
        destination = dst
        progressHandler = progress
        completionHandler = completion
        let t = session.downloadTask(with: url)
        task = t
        t.resume()
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            progressHandler?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let dst = destination else { return }
        do {
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: dst)
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode >= 400 {
                try? FileManager.default.removeItem(at: dst)
                finish(NSError(domain: "SwiftLinux", code: http.statusCode,
                               userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]))
                return
            }
            finish(nil)
        } catch {
            finish(error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let e = error { finish(e) }
    }

    private func finish(_ e: Error?) {
        let c = completionHandler
        completionHandler = nil
        progressHandler = nil
        task = nil
        c?(e)
    }
}
