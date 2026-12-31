import IchorMetal
import IchorUI
import UIKit

/// Native host for a single Metal surface. Layout invalidations coalesce before
/// Core Animation commits, including interactive size and safe area changes.
class MetalCanvas: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var surface: CAMetalLayer { layer as! CAMetalLayer }
    let renderer = MetalRenderer()
    let content = RetainedLayer(clipRect: .zero, scale: 1)
    private var retry = 0
    #if targetEnvironment(simulator)
    private var start: Double?
    #endif
    var clearColor: RGBA = .ink
    var scale: CGFloat { max(1, traitCollection.displayScale) }

    override var isHidden: Bool {
        didSet { if oldValue && !isHidden { setNeedsLayout() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        surface.device = MetalContext.shared.device
        surface.pixelFormat = .bgra8Unorm
        surface.framebufferOnly = true
        surface.maximumDrawableCount = 3
        registerForTraitChanges([UITraitDisplayScale.self, UITraitPreferredContentSizeCategory.self, UITraitAccessibilityContrast.self]) {
            (view: MetalCanvas, _: UITraitCollection) in view.setNeedsLayout()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(wake), name: UIScene.didActivateNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc private func wake() {
        retry = 0
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { wake() }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard window != nil, bounds.width > 0, bounds.height > 0 else { return }
        #if targetEnvironment(simulator)
        start = Performance.recording?.now
        defer { start = nil }
        #endif
        surface.contentsScale = scale
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if surface.drawableSize != size { surface.drawableSize = size }
        content.clear(clipRect: bounds, scale: scale)
        compose()
        present()
    }

    func compose() {}
    var layers: [RetainedLayer] { [content] }

    func present() {
        guard let window, window.windowScene?.activationState != .background, !isHidden else { return }
        if submit() {
            retry = 0
        } else if retry < 2 {
            // A drawable can disappear during a scene transition. Give a
            // static surface another chance, then wait for activation or input.
            retry += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30) { [weak self, retry] in
                guard let self, retry == self.retry, !isHidden else { return }
                setNeedsLayout()
            }
        }
    }

    private func submit() -> Bool {
        #if targetEnvironment(simulator)
        if let report = Performance.recording {
            return report.frame(self, surface: surface, since: start ?? report.now)
        }
        #endif
        return renderer.render(layers: layers, to: surface, clearColor: clearColor)
    }
}

extension UIView {
    func typeSize(_ base: CGFloat, maximum: CGFloat) -> CGFloat {
        min(maximum, UIFontMetrics.default.scaledValue(for: base, compatibleWith: traitCollection))
    }
}

/// The same native control supplies the touch region, keyboard action,
/// VoiceOver frame, and highlighted state for the Metal drawing.
final class MetalButton: UIControl {
    var action: (() -> Void)?
    var active: Bool { isHighlighted || isFocused }

    init(_ id: String, _ label: String, in canvas: MetalCanvas, action: (() -> Void)? = nil) {
        self.action = action
        super.init(frame: .zero)
        accessibilityLabel = label
        accessibilityIdentifier = id
        accessibilityTraits = .button
        isAccessibilityElement = true
        addTarget(self, action: #selector(pressed), for: .touchUpInside)
        canvas.addSubview(self)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isHighlighted: Bool { didSet { superview?.setNeedsLayout() } }
    override var canBecomeFocused: Bool { isEnabled && !isHidden }
    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        superview?.setNeedsLayout()
    }
    override func accessibilityActivate() -> Bool {
        guard isEnabled else { return false }
        pressed()
        return true
    }
    @objc private func pressed() { action?() }
}
