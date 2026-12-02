// DisplayView.swift
// Shows the guest framebuffer and forwards touch / pointer / keyboard input
// to the virtio tablet and keyboard.

import SwiftUI
import UIKit

struct DisplayContainer: UIViewRepresentable {
    let session: VMSession

    func makeUIView(context: Context) -> FramebufferUIView {
        return FramebufferUIView(session: session)
    }

    func updateUIView(_ uiView: FramebufferUIView, context: Context) {}
}

final class FramebufferUIView: UIView, UIKeyInput {
    let session: VMSession
    private let imageLayer = CALayer()
    private var displayLink: CADisplayLink?
    private var pressed: [Int: UInt16] = [:]
    private var observer: NSObjectProtocol?
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let hiddenKeyboard = UIView(frame: .zero)

    private var wantsSoftKeyboard = false

    /// Show the software keyboard (toggled from the display bar). Losing the
    /// focus, e.g. when the keyboard is dismissed, hides it again.
    var softKeyboard: Bool {
        get { return wantsSoftKeyboard }
        set {
            if newValue != wantsSoftKeyboard {
                wantsSoftKeyboard = newValue
                reloadInputViews()
            }
        }
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { wantsSoftKeyboard = false }
        return resigned
    }

    override var inputView: UIView? {
        return softKeyboard ? nil : hiddenKeyboard
    }

    // UITextInputTraits
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var keyboardType: UIKeyboardType = .asciiCapable

    init(session: VMSession) {
        self.session = session
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.magnificationFilter = .linear
        imageLayer.minificationFilter = .linear
        layer.addSublayer(imageLayer)
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []

        let twoFinger = UITapGestureRecognizer(target: self, action: #selector(twoFingerTap(_:)))
        twoFinger.numberOfTouchesRequired = 2
        addGestureRecognizer(twoFinger)

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        addGestureRecognizer(hover)

        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.allowedTouchTypes = []
        addGestureRecognizer(scroll)

        observer = NotificationCenter.default.addObserver(forName: .swiftLinuxToggleDisplayKeyboard, object: nil, queue: .main) { [weak self] note in
            guard let self = self, let id = note.object as? UUID, id == self.session.id, self.window != nil else { return }
            self.softKeyboard.toggle()
            if !self.isFirstResponder { self.becomeFirstResponder() }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            if displayLink == nil {
                let link = CADisplayLink(target: self, selector: #selector(tick))
                link.preferredFramesPerSecond = 20
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
            becomeFirstResponder()
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    @objc private func tick() {
        let w = session.displayWidth, h = session.displayHeight
        guard w > 0, h > 0, let fb = session.framebuffer else { return }
        let data = Data(bytes: fb, count: w * h * 4)
        guard let provider = CGDataProvider(data: data as CFData) else { return }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: colorSpace, bitmapInfo: info, provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        CATransaction.commit()
    }

    /// Map a point in the view to normalized framebuffer coordinates.
    private func normalized(_ p: CGPoint) -> (Double, Double)? {
        let w = CGFloat(session.displayWidth), h = CGFloat(session.displayHeight)
        guard w > 0, h > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / w, bounds.height / h)
        let dw = w * scale, dh = h * scale
        let ox = (bounds.width - dw) / 2, oy = (bounds.height - dh) / 2
        let x = Double((p.x - ox) / dw), y = Double((p.y - oy) / dh)
        return (max(0, min(1, x)), max(0, min(1, y)))
    }

    // MARK: - Touch / pointer

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if !isFirstResponder { becomeFirstResponder() }
        guard touches.count == 1, let t = touches.first, let (x, y) = normalized(t.location(in: self)) else { return }
        session.pointer(x: x, y: y, pressed: true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first, let (x, y) = normalized(t.location(in: self)) else { return }
        session.pointer(x: x, y: y, pressed: nil)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first, let (x, y) = normalized(t.location(in: self)) else { return }
        session.pointer(x: x, y: y, pressed: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first, let (x, y) = normalized(t.location(in: self)) else { return }
        session.pointer(x: x, y: y, pressed: false)
    }

    @objc private func twoFingerTap(_ g: UITapGestureRecognizer) {
        guard let (x, y) = normalized(g.location(in: self)) else { return }
        session.rightClick(x: x, y: y)
    }

    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        guard let (x, y) = normalized(g.location(in: self)) else { return }
        session.pointer(x: x, y: y, pressed: nil)
    }

    private var scrollAccumulator: CGFloat = 0

    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        let dy = g.translation(in: self).y
        g.setTranslation(.zero, in: self)
        scrollAccumulator += dy
        let steps = Int(scrollAccumulator / 20)
        if steps != 0 {
            scrollAccumulator -= CGFloat(steps) * 20
            session.scroll(Int32(steps))
        }
    }

    // MARK: - Keyboard

    override var canBecomeFirstResponder: Bool { return true }

    var hasText: Bool { return true }

    func insertText(_ text: String) {
        session.displayType(text)
    }

    func deleteBackward() {
        session.displayBackspace()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for p in presses {
            guard let key = p.key else { unhandled.insert(p); continue }
            if session.displayKeyboardReady {
                let usage = key.keyCode.rawValue
                if usage > 0 && usage < 256 {
                    let code = KeyCodes.hidToLinux[usage]
                    if code != 0 {
                        session.displayKey(code, down: true)
                        pressed[usage] = code
                        continue
                    }
                }
            } else if ConsoleKeys.handle(key, session: session) {
                continue
            }
            unhandled.insert(p)
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for p in presses {
            if let key = p.key, let code = pressed.removeValue(forKey: key.keyCode.rawValue) {
                session.displayKey(code, down: false)
            } else {
                unhandled.insert(p)
            }
        }
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for (_, code) in pressed { session.displayKey(code, down: false) }
        pressed.removeAll()
        super.pressesCancelled(presses, with: event)
    }
}
