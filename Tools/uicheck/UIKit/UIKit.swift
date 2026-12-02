// Minimal UIKit / CoreGraphics / QuartzCore stand-ins for type-checking on Linux.
@_exported import Foundation

public struct Selector { public init(_ s: String) {} }

open class CGColor {}
public final class CGColorSpace {}
public func CGColorSpaceCreateDeviceRGB() -> CGColorSpace { return CGColorSpace() }
public final class CGDataProvider { public init?(data: CFData) {} }
public typealias CFData = NSData
public struct CGBitmapInfo: OptionSet { public let rawValue: UInt32; public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let byteOrder32Little = CGBitmapInfo(rawValue: 2 << 12) }
public enum CGImageAlphaInfo: UInt32 { case none = 0, premultipliedLast, premultipliedFirst, last, first, noneSkipLast, noneSkipFirst }
public enum CGColorRenderingIntent: Int32 { case defaultIntent = 0 }
public final class CGImage {
    public init?(width: Int, height: Int, bitsPerComponent: Int, bitsPerPixel: Int, bytesPerRow: Int, space: CGColorSpace,
                 bitmapInfo: CGBitmapInfo, provider: CGDataProvider, decode: UnsafePointer<CGFloat>?,
                 shouldInterpolate: Bool, intent: CGColorRenderingIntent) {}
}
public final class CGContext {
    public func setFillColor(_ c: CGColor) {}
    public func fill(_ r: CGRect) {}
}
public func UIGraphicsGetCurrentContext() -> CGContext? { return nil }

public struct CALayerContentsGravity { public static let resizeAspect = CALayerContentsGravity() }
public struct CALayerContentsFilter { public static let linear = CALayerContentsFilter(); public static let nearest = CALayerContentsFilter() }
open class CALayer {
    public init() {}
    open var frame: CGRect = .zero
    open var contents: Any?
    open var contentsGravity = CALayerContentsGravity.resizeAspect
    open var magnificationFilter = CALayerContentsFilter.linear
    open var minificationFilter = CALayerContentsFilter.linear
    open func addSublayer(_ l: CALayer) {}
}
public enum CATransaction {
    public static func begin() {}
    public static func commit() {}
    public static func setDisableActions(_ b: Bool) {}
}
open class CADisplayLink {
    public init(target: Any, selector: Selector) {}
    open var preferredFramesPerSecond: Int = 0
    open func add(to: RunLoop, forMode: RunLoop.Mode) {}
    open func invalidate() {}
}

open class UIColor: NSObject {
    public init(white: CGFloat, alpha: CGFloat) {}
    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {}
    public static var black: UIColor { return UIColor(white: 0, alpha: 1) }
    public static var systemYellow: UIColor { return UIColor(white: 0, alpha: 1) }
    public static var systemBackground: UIColor { return UIColor(white: 0, alpha: 1) }
    public static var secondarySystemBackground: UIColor { return UIColor(white: 0, alpha: 1) }
    public static var tertiarySystemBackground: UIColor { return UIColor(white: 0, alpha: 1) }
    open var cgColor: CGColor { return CGColor() }
    open func withAlphaComponent(_ a: CGFloat) -> UIColor { return self }
}

open class UIFont: NSObject {
    public struct Weight { public static let regular = Weight(); public static let bold = Weight(); public static let medium = Weight() }
    public static func monospacedSystemFont(ofSize: CGFloat, weight: Weight) -> UIFont { return UIFont() }
    public static func systemFont(ofSize: CGFloat) -> UIFont { return UIFont() }
    open var lineHeight: CGFloat { return 16 }
}

public struct NSUnderlineStyle: OptionSet { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue }
    public static let single = NSUnderlineStyle(rawValue: 1) }
extension NSAttributedString.Key {
    public static let font = NSAttributedString.Key("NSFont")
    public static let foregroundColor = NSAttributedString.Key("NSColor")
    public static let underlineStyle = NSAttributedString.Key("NSUnderline")
    public static let strikethroughStyle = NSAttributedString.Key("NSStrikethrough")
}
extension NSString {
    public func draw(at: CGPoint, withAttributes: [NSAttributedString.Key: Any]?) {}
    public func size(withAttributes: [NSAttributedString.Key: Any]?) -> CGSize { return .zero }
}

public enum UIKeyboardHIDUsage: Int {
    case keyboardErrorRollOver = 1
    case keyboardTab = 0x2B, keyboardEscape = 0x29
    case keyboardHome = 0x4A, keyboardPageUp = 0x4B, keyboardDeleteForward = 0x4C, keyboardEnd = 0x4D, keyboardPageDown = 0x4E
    case keyboardRightArrow = 0x4F, keyboardLeftArrow = 0x50, keyboardDownArrow = 0x51, keyboardUpArrow = 0x52
}
public struct UIKeyModifierFlags: OptionSet { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue }
    public static let shift = UIKeyModifierFlags(rawValue: 1); public static let control = UIKeyModifierFlags(rawValue: 2)
    public static let alternate = UIKeyModifierFlags(rawValue: 4); public static let command = UIKeyModifierFlags(rawValue: 8) }
open class UIKey: NSObject {
    open var keyCode: UIKeyboardHIDUsage { return .keyboardTab }
    open var modifierFlags: UIKeyModifierFlags { return [] }
    open var charactersIgnoringModifiers: String { return "" }
}
open class UIPress: NSObject { open var key: UIKey? { return nil } }
open class UIEvent: NSObject { open var allTouches: Set<UITouch>? { return nil } }
open class UIPressesEvent: UIEvent {}
open class UITouch: NSObject { open func location(in view: UIView?) -> CGPoint { return .zero } }

public enum UITextAutocorrectionType: Int { case `default`, no, yes }
public enum UITextAutocapitalizationType: Int { case none, words, sentences, allCharacters }
public enum UITextSpellCheckingType: Int { case `default`, no, yes }
public enum UITextSmartQuotesType: Int { case `default`, no, yes }
public enum UITextSmartDashesType: Int { case `default`, no, yes }
public enum UITextSmartInsertDeleteType: Int { case `default`, no, yes }
public enum UIKeyboardAppearance: Int { case `default`, dark, light }
public enum UIKeyboardType: Int { case `default`, asciiCapable, numberPad }
public enum UIReturnKeyType: Int { case `default`, go }
public protocol UITextInputTraits {}
public protocol UIKeyInput: UITextInputTraits {
    var hasText: Bool { get }
    func insertText(_ text: String)
    func deleteBackward()
}

open class UIBarButtonItemGroup: NSObject {}
open class UITextInputAssistantItem: NSObject {
    open var leadingBarButtonGroups: [UIBarButtonItemGroup] = []
    open var trailingBarButtonGroups: [UIBarButtonItemGroup] = []
}
open class UIScene: NSObject {}
open class UIWindowScene: UIScene {
    open var windows: [UIWindow] { return [] }
}
open class UIApplication: NSObject {
    public static let shared = UIApplication()
    open var connectedScenes: Set<UIScene> { return [] }
    public struct OpenExternalURLOptionsKey: Hashable { public init(_ s: String) {} }
    open func open(_ url: URL, options: [OpenExternalURLOptionsKey: Any] = [:], completionHandler: ((Bool) -> Void)? = nil) {}
}
open class UIResponder: NSObject {
    open var inputView: UIView? { return nil }
    open var inputAssistantItem: UITextInputAssistantItem { return UITextInputAssistantItem() }
    open func reloadInputViews() {}
    open var canBecomeFirstResponder: Bool { return false }
    open var isFirstResponder: Bool { return false }
    @discardableResult open func becomeFirstResponder() -> Bool { return true }
    @discardableResult open func resignFirstResponder() -> Bool { return true }
    open func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {}
    open func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {}
    open func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {}
    open func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {}
    open func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
    open func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {}
    open func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {}
}
open class UIWindow: UIView {
    open var isKeyWindow: Bool { return false }
}
open class UIView: UIResponder {
    public enum ContentMode: Int { case scaleToFill, redraw }
    public init(frame: CGRect) {}
    public required init?(coder: NSCoder) {}
    open var bounds: CGRect = .zero
    open var frame: CGRect = .zero
    open var backgroundColor: UIColor?
    open var isOpaque = false
    open var isHidden = false
    open var alpha: CGFloat = 1
    open var contentMode = ContentMode.scaleToFill
    open var isMultipleTouchEnabled = false
    open var isUserInteractionEnabled = true
    open func addSubview(_ v: UIView) {}
    open func removeFromSuperview() {}
    open var layer = CALayer()
    open var window: UIWindow? { return nil }
    open func addGestureRecognizer(_ g: UIGestureRecognizer) {}
    open func setNeedsDisplay() {}
    open func setNeedsLayout() {}
    open func layoutSubviews() {}
    open func draw(_ rect: CGRect) {}
    open func didMoveToWindow() {}
}
public struct UIScrollTypeMask: OptionSet { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue }
    public static let all = UIScrollTypeMask(rawValue: 3) }
open class UIGestureRecognizer: NSObject {
    public enum State: Int { case possible, began, changed, ended, cancelled, failed }
    public init(target: Any?, action: Selector?) {}
    open var state: State { return .possible }
    open var allowedTouchTypes: [NSNumber] = []
    open func location(in view: UIView?) -> CGPoint { return .zero }
}
open class UITapGestureRecognizer: UIGestureRecognizer { open var numberOfTouchesRequired = 1 }
open class UIHoverGestureRecognizer: UIGestureRecognizer {}
open class UIPanGestureRecognizer: UIGestureRecognizer {
    open var allowedScrollTypesMask: UIScrollTypeMask = []
    open func translation(in view: UIView?) -> CGPoint { return .zero }
    open func setTranslation(_ t: CGPoint, in view: UIView?) {}
}
open class UIPasteboard: NSObject {
    public static let general = UIPasteboard()
    open var string: String?
}

// Darwin-only Foundation APIs used by the app.
extension URL {
    public func startAccessingSecurityScopedResource() -> Bool { return false }
    public func stopAccessingSecurityScopedResource() {}
    public func bookmarkData(options: BookmarkCreationOptionsStub = [], includingResourceValuesForKeys keys: [URLResourceKey]?, relativeTo url: URL?) throws -> Data { return Data() }
}
public struct BookmarkCreationOptionsStub: OptionSet { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue } }
