import IchorCore
import IchorMetal
import IchorUI
import UIKit

final class Toolbar: MetalCanvas {
    struct State: Equatable {
        var home = true
        var domain = ""
        var count = 1
        var reading = false
        var canRead = false
        var saved = false
        var privateMode = false
        var back = false
        var loading: Double?
    }

    var state = State() { didSet { if state != oldValue { setNeedsLayout() } } }
    private(set) var collapsed = false
    private var progress: CGFloat = 0
    private var start: CGFloat = 0
    private var began: CFTimeInterval = 0
    private var link: CADisplayLink?
    private var touchArea = CGRect.zero
    lazy var back = MetalButton("toolbar.back", "Back", in: self)
    lazy var address = MetalButton("toolbar.address", "Address", in: self)
    lazy var reader = MetalButton("toolbar.reader", "Reader", in: self)
    lazy var tabs = MetalButton("toolbar.tabs", "Tabs", in: self)
    lazy var actions = MetalButton("toolbar.actions", "More actions", in: self)
    lazy var add = MetalButton("toolbar.new", "New tab", in: self)
    lazy var library = MetalButton("toolbar.library", "Saved pages", in: self)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        clearColor = .clear
        layer.shadowRadius = 9
        layer.shadowOffset = CGSize(width: 0, height: 3)
        NotificationCenter.default.addObserver(self, selector: #selector(settle),
                                               name: UIScene.willDeactivateNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(settle),
                                               name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { settle() }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        touchArea.contains(point)
    }

    // Keep the drawable at its full width. Resizing it with a Core Animation
    // bounds animation stretches the type and moves it away from its controls.
    func setCollapsed(_ value: Bool, animated: Bool) {
        guard value != collapsed || link != nil && !animated else { return }
        collapsed = value
        guard animated, !UIAccessibility.isReduceMotionEnabled, window?.windowScene?.activationState == .foregroundActive else {
            settle()
            return
        }
        began = CACurrentMediaTime()
        start = progress
        if link == nil {
            let display = CADisplayLink(target: self, selector: #selector(advance))
            display.preferredFrameRateRange = .init(minimum: 30, maximum: 120, preferred: 120)
            display.add(to: .main, forMode: .common)
            link = display
        }
    }

    @objc private func settle() {
        link?.invalidate()
        link = nil
        if UIAccessibility.isVoiceOverRunning { collapsed = false }
        let end: CGFloat = collapsed ? 1 : 0
        guard progress != end else { return }
        progress = end
        setNeedsLayout()
    }

    @objc private func advance(_ display: CADisplayLink) {
        let distance = (collapsed ? 1 : 0) - start
        let duration = 0.22 * max(0.35, abs(distance))
        let t = max(0, (display.targetTimestamp - began) / duration)
        guard t < 1, !UIAccessibility.isReduceMotionEnabled else { settle(); return }
        progress = start + distance * (t * t * (3 - 2 * t))
        setNeedsLayout()
    }

    override func compose() {
        let home = state.home
        let fade = min(1, progress * 4)
        let fold = max(0, (progress - 0.25) / 0.75)
        let opacity = Float(1 - fade)
        let full = !home && fade < 0.5
        let accent: RGBA = state.privateMode ? RGBA(hex: 0xD5AAFF) : .garnet
        let dim = UIAccessibility.isReduceTransparencyEnabled || traitCollection.accessibilityContrast == .high
        let surface = RGBA.chrome.opacity(dim ? 1 : 0.97)
        let width = bounds.width - max(0, bounds.width - 238) * fold
        let bar = CGRect(x: (bounds.width - width) / 2, y: 2 + 18 * fold, width: width, height: 56 - 20 * fold)
        touchArea = home ? bounds : bar.insetBy(dx: 0, dy: min(0, (bar.height - 44) / 2))
        layer.shadowOpacity = home ? 0 : 0.3
        if !home {
            let radius = 24 - 6 * fold
            layer.shadowPath = UIBezierPath(roundedRect: bar.insetBy(dx: 1, dy: 1), cornerRadius: radius).cgPath
            content.fillRect(bar, color: surface, radius: radius, borderWidth: 1,
                             borderColor: state.privateMode ? accent.opacity(0.65) : .borderSubtle)
        }
        add.isHidden = !home
        library.isHidden = !home || state.privateMode
        reader.isHidden = !full
        address.isHidden = home
        back.isHidden = !home && !full
        actions.isHidden = !home && !full
        tabs.isHidden = !home && !full
        back.isEnabled = state.back
        back.accessibilityTraits = state.back ? .button : [.button, .notEnabled]
        reader.accessibilityLabel = state.saved ? "Open live page" : state.reading ? "Reader settings" : "Show Reader"
        reader.isEnabled = state.canRead
        reader.accessibilityTraits = state.reading ? [.button, .selected] : state.canRead ? .button : [.button, .notEnabled]
        address.accessibilityValue = (state.privateMode ? "Private, " : state.saved ? "Saved copy, " : "") + state.domain
        tabs.accessibilityValue = "\(state.count)" + (state.privateMode ? ", private" : "")
        let button: CGFloat = min(49, max(44, bounds.width / 8))
        func draw(_ control: MetalButton, _ icon: String, at x: CGFloat, size: CGFloat = 22, tint: RGBA = .bone) {
            let r = CGRect(x: x - button / 2, y: bounds.midY - button / 2, width: button, height: button)
            control.frame = r
            content.toolButton(icon, in: r, inset: (button - size) / 2, highlighted: control.active, enabled: control.isEnabled,
                               tint: tint, opacity: opacity)
        }
        if home {
            let icons = state.privateMode ? [back, add, tabs, actions] : [back, library, add, tabs, actions]
            for (i, control) in icons.enumerated() {
                let x = 28 + (bounds.width - 56) * CGFloat(i) / CGFloat(icons.count - 1)
                if control === tabs { drawCount(at: x, tint: state.privateMode ? accent : .bone) }
                else if control === add { draw(add, "plus", at: x, size: 25, tint: state.privateMode ? accent : .bone) }
                else if control === library { draw(library, "bookmark", at: x) }
                else if control === back { draw(back, "chevron.left", at: x) }
                else { draw(actions, "ellipsis", at: x) }
            }
            accessibilityElements = icons
            return
        }
        if opacity > 0 {
            draw(back, "chevron.left", at: button / 2 + 3, size: 20)
            draw(actions, "ellipsis", at: bounds.maxX - button / 2 - 3)
            drawCount(at: actions.frame.minX - button / 2, tint: (state.privateMode ? accent : .bone).opacity(opacity))
            draw(reader, state.saved ? "globe" : state.reading ? "textformat.size" : "book",
                 at: tabs.frame.minX - button / 2, tint: state.reading ? accent : .bone)
        }
        let left = (button + 3) * (1 - fold)
        let right = (3 * button + 3) * (1 - fold)
        address.frame = CGRect(x: bar.minX + left, y: bar.midY - 22, width: max(0, bar.width - left - right), height: 44)
        if opacity > 0 {
            content.addressBackground(address.frame, focused: address.active, radius: 17, progress: state.loading,
                                      fill: RGBA.ink.opacity(opacity), border: RGBA.divider.opacity(opacity))
        }
        accessibilityElements = full ? [back, address, reader, tabs, actions] : [address]
        let size = typeSize(15, maximum: 20)
        let label = state.saved ? "Saved · " + state.domain : state.domain
        if state.privateMode {
            content.drawIcon("eyeglasses", in: CGRect(x: address.frame.minX + 10, y: bar.midY - 9, width: 18, height: 18), color: accent)
        }
        let gap: CGFloat = state.privateMode ? 24 : 0
        // Move the whole line by device pixels so each glyph keeps its
        // original subpixel phase throughout contraction and expansion.
        let center = ((address.frame.midX + gap / 2) * scale).rounded() / scale
        content.drawText(label, at: CGPoint(x: center, y: bar.midY - size * 0.59), role: .medium,
                         size: size, color: state.saved || state.privateMode ? accent : .bone,
                         maxWidth: address.frame.width - 16 - gap, centered: true, truncation: state.saved ? .middle : .start)
    }

    private func drawCount(at x: CGFloat, tint: RGBA) {
        tabs.frame = CGRect(x: x - 22, y: bounds.midY - 22, width: 44, height: 44)
        if tabs.active { content.fillRect(tabs.frame, color: .raised, radius: 12) }
        let box = CGRect(x: x - 11, y: bounds.midY - 11, width: 22, height: 22)
        content.fillRect(box, color: .clear, radius: 6, borderWidth: 1.65, borderColor: tint)
        let digits = state.count > 99 ? "99+" : String(state.count)
        let size: CGFloat = digits.count > 2 ? 9 : 12
        content.drawText(digits, at: CGPoint(x: x, y: bounds.midY - size * 0.6), role: .semibold, size: size, color: tint, centered: true)
    }
}
