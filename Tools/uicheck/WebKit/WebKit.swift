// Minimal WebKit stand-in for type-checking the app on Linux.
import Foundation
#if canImport(FoundationNetworking)
@_exported import FoundationNetworking
#endif
import UIKit

public protocol WKScriptMessageHandler: NSObjectProtocol {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage)
}
public protocol WKURLSchemeTask: NSObjectProtocol {
    var request: URLRequest { get }
    func didReceive(_ response: URLResponse)
    func didReceive(_ data: Data)
    func didFinish()
    func didFailWithError(_ error: Error)
}
public protocol WKURLSchemeHandler: NSObjectProtocol {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask)
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask)
}
public protocol WKNavigationDelegate: NSObjectProtocol {}
open class WKNavigation: NSObject {}
open class WKScriptMessage: NSObject {
    open var body: Any { return 0 }
}
open class WKUserContentController: NSObject {
    public override init() {}
    open func add(_ handler: WKScriptMessageHandler, name: String) {}
    open func removeScriptMessageHandler(forName name: String) {}
}
open class WKWebsiteDataStore: NSObject {
    open class func nonPersistent() -> WKWebsiteDataStore { return WKWebsiteDataStore() }
}
open class WKWebViewConfiguration: NSObject {
    public override init() {}
    open var userContentController = WKUserContentController()
    open var websiteDataStore = WKWebsiteDataStore()
    open func setURLSchemeHandler(_ handler: WKURLSchemeHandler?, forURLScheme scheme: String) {}
}
open class WKWebView: UIView {
    public init(frame: CGRect, configuration: WKWebViewConfiguration) { self.configuration = configuration; super.init(frame: frame) }
    public required init?(coder: NSCoder) { configuration = WKWebViewConfiguration(); super.init(coder: coder) }
    public let configuration: WKWebViewConfiguration
    open weak var navigationDelegate: WKNavigationDelegate?
    open var isInspectable = false
    @discardableResult open func load(_ request: URLRequest) -> WKNavigation? { return nil }
    open func evaluateJavaScript(_ script: String, completionHandler: ((Any?, Error?) -> Void)? = nil) {}
    open func stopLoading() {}
}
