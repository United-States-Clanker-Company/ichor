import AppKit
import Foundation
import Metal
import QuartzCore

/// Protocol implemented by each window controller that builds retained layers and handles input
/// for a single `MetalHostView`.
@MainActor protocol MetalWindowDelegate: AnyObject {
    func buildScene(size: CGSize, scale: CGFloat) -> [RetainedLayer]
    func needsAnimation() -> Bool
    func activeTextField() -> MetalTextField?
    func handleMouseDown(_ point: CGPoint, event: NSEvent)
    func handleMouseDragged(_ point: CGPoint, event: NSEvent)
    func handleMouseUp(_ point: CGPoint, event: NSEvent)
    func handleMouseMoved(_ point: CGPoint)
    func handleRightMouseDown(_ point: CGPoint, event: NSEvent)
    func handleScroll(_ event: NSEvent, at point: CGPoint)
    func handleKeyDown(_ event: NSEvent) -> Bool
    func handleDrop(urls: [URL], at point: CGPoint) -> Bool
    func handleWindowVisibilityChanged()
}

/// Single NSView per window owning one CAMetalLayer, on-demand + CADisplayLink presentation,
/// NSTextInputClient (macOS IME), and NSAccessibility synchronized to the presented frame.
@MainActor final class MetalHostView: NSView, @preconcurrency NSTextInputClient {
    weak var delegate: MetalWindowDelegate?
    let metalLayer = CAMetalLayer()
    let renderer = MetalRenderer()

    private var displayLink: CADisplayLink?
    private var dirty = true
    private var presentedLayers: [RetainedLayer] = []
    private var trackingArea: NSTrackingArea?
    private var cachedA11y: [NSAccessibilityElement]?
    private var pendingCaptureURL: URL?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        metalLayer.device = MetalContext.shared.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.presentsWithTransaction = false
        metalLayer.maximumDrawableCount = 3
        metalLayer.backgroundColor = CGColor(red: 0.024, green: 0.035, blue: 0.047, alpha: 1)
        layer = metalLayer
        registerForDraggedTypes([.fileURL, .URL])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Ichor")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    deinit {
        // displayLink is invalidated in viewWillMove(toWindow: nil)
    }

    func setNeedsRender() {
        dirty = true
        if displayLink == nil {
            DispatchQueue.main.async { [weak self] in self?.renderIfNeeded() }
        }
        syncAnimationState()
    }

    /// Captures the very next rendered frame to a `.gputrace` bundle (when MTL_CAPTURE_ENABLED=1).
    func requestGPUCapture(to url: URL) {
        pendingCaptureURL = url
        setNeedsRender()
    }

    func syncAnimationState() {
        let shouldAnimate = window != nil && (delegate?.needsAnimation() ?? false)
        if shouldAnimate && displayLink == nil {
            let link = displayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else if !shouldAnimate, let link = displayLink {
            link.invalidate()
            displayLink = nil
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let delegate else { syncAnimationState(); return }
        if delegate.needsAnimation() {
            dirty = true
            renderIfNeeded()
        } else {
            syncAnimationState()
            if dirty { renderIfNeeded() }
        }
    }

    func renderNow() {
        dirty = true
        renderIfNeeded()
    }

    private func renderIfNeeded() {
        guard dirty, bounds.width > 0, bounds.height > 0, let delegate else { return }
        dirty = false
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        let dw = max(1, (bounds.width * scale).rounded())
        let dh = max(1, (bounds.height * scale).rounded())
        if metalLayer.drawableSize.width != dw || metalLayer.drawableSize.height != dh {
            metalLayer.drawableSize = CGSize(width: dw, height: dh)
        }

        let capturing: Bool
        if let captureURL = pendingCaptureURL {
            pendingCaptureURL = nil
            capturing = MetalContext.shared.startCapture(to: captureURL)
        } else {
            capturing = false
        }

        let layers = delegate.buildScene(size: bounds.size, scale: scale)
        presentedLayers = layers
        cachedA11y = nil
        renderer.render(layers: layers, to: metalLayer, clearColor: .ink, synchronous: displayLink == nil)

        if capturing {
            MetalContext.shared.stopCapture()
        }
        syncAnimationState()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        metalLayer.frame = bounds
        renderNow()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        renderNow()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        delegate?.handleWindowVisibilityChanged()
        if window != nil { renderNow() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: Presented Frame Hit Testing

    func hitTestTarget(at point: CGPoint) -> HitTarget? {
        for layer in presentedLayers.reversed() {
            guard layer.clipRect.contains(point) else { continue }
            for target in layer.hitTargets.reversed() {
                if target.frame.contains(point) { return target }
            }
        }
        return nil
    }

    func presentedHitTargets() -> [HitTarget] {
        presentedLayers.flatMap(\.hitTargets)
    }

    // MARK: Mouse, Scroll & Drag Events

    private func localPoint(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        delegate?.handleMouseDown(localPoint(event), event: event)
    }

    override func mouseDragged(with event: NSEvent) {
        delegate?.handleMouseDragged(localPoint(event), event: event)
    }

    override func mouseUp(with event: NSEvent) {
        delegate?.handleMouseUp(localPoint(event), event: event)
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = localPoint(event)
        if let target = hitTestTarget(at: pt) {
            target.cursor.set()
        } else {
            NSCursor.arrow.set()
        }
        delegate?.handleMouseMoved(pt)
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        delegate?.handleRightMouseDown(localPoint(event), event: event)
    }

    override func scrollWheel(with event: NSEvent) {
        delegate?.handleScroll(event, at: localPoint(event))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? []
        let pt = convert(sender.draggingLocation, from: nil)
        return delegate?.handleDrop(urls: urls, at: pt) ?? false
    }

    // MARK: Keyboard & NSTextInputClient (macOS IME Composition)

    override func keyDown(with event: NSEvent) {
        if delegate?.handleKeyDown(event) == true { return }
        if delegate?.activeTextField() != nil {
            interpretKeyEvents([event])
            setNeedsRender()
            return
        }
        super.keyDown(with: event)
    }

    override func doCommand(by selector: Selector) {
        guard let field = delegate?.activeTextField() else { return }
        switch selector {
        case #selector(insertNewline(_:)): field.onSubmit?()
        case #selector(cancelOperation(_:)): field.onCancel?()
        case #selector(deleteBackward(_:)): field.deleteBackward()
        case #selector(deleteForward(_:)): field.deleteForward()
        case #selector(moveLeft(_:)): field.moveLeft(extending: false)
        case #selector(moveLeftAndModifySelection(_:)): field.moveLeft(extending: true)
        case #selector(moveRight(_:)): field.moveRight(extending: false)
        case #selector(moveRightAndModifySelection(_:)): field.moveRight(extending: true)
        case #selector(moveToBeginningOfLine(_:)), #selector(moveToBeginningOfDocument(_:)): field.moveToBeginning(extending: false)
        case #selector(moveToBeginningOfLineAndModifySelection(_:)): field.moveToBeginning(extending: true)
        case #selector(moveToEndOfLine(_:)), #selector(moveToEndOfDocument(_:)): field.moveToEnd(extending: false)
        case #selector(moveToEndOfLineAndModifySelection(_:)): field.moveToEnd(extending: true)
        case #selector(moveDown(_:)): _ = field.onArrow?(1)
        case #selector(moveUp(_:)): _ = field.onArrow?(-1)
        case #selector(insertTab(_:)): _ = field.onTab?(false)
        case #selector(insertBacktab(_:)): _ = field.onTab?(true)
        case #selector(selectAll(_:)): field.selectAll()
        default: break
        }
        setNeedsRender()
    }

    @objc func copy(_ sender: Any?) {
        delegate?.activeTextField()?.copyToPasteboard()
    }

    @objc func cut(_ sender: Any?) {
        delegate?.activeTextField()?.cutToPasteboard()
        setNeedsRender()
    }

    @objc func paste(_ sender: Any?) {
        delegate?.activeTextField()?.pasteFromPasteboard()
        setNeedsRender()
    }

    override func selectAll(_ sender: Any?) {
        delegate?.activeTextField()?.selectAll()
        setNeedsRender()
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard let field = delegate?.activeTextField() else { return }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        field.insertText(text, replacementRange: replacementRange)
        setNeedsRender()
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard let field = delegate?.activeTextField() else { return }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        field.setMarkedText(text, selectedRange: selectedRange, replacementRange: replacementRange)
        setNeedsRender()
    }

    func unmarkText() {
        delegate?.activeTextField()?.unmarkText()
        setNeedsRender()
    }

    func selectedRange() -> NSRange {
        delegate?.activeTextField()?.selectionRange ?? NSRange(location: NSNotFound, length: 0)
    }

    func markedRange() -> NSRange {
        delegate?.activeTextField()?.markedRange ?? NSRange(location: NSNotFound, length: 0)
    }

    func hasMarkedText() -> Bool {
        guard let r = delegate?.activeTextField()?.markedRange else { return false }
        return r.location != NSNotFound && r.length > 0
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let field = delegate?.activeTextField() else { return nil }
        let ns = field.text as NSString
        let loc = min(max(0, range.location), ns.length)
        let len = min(max(0, range.length), ns.length - loc)
        let clamped = NSRange(location: loc, length: len)
        actualRange?.pointee = clamped
        return NSAttributedString(string: ns.substring(with: clamped))
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = range
        guard let field = delegate?.activeTextField() else { return .zero }
        return field.caretScreenRect(in: self)
    }

    func characterIndex(for point: NSPoint) -> Int {
        guard let field = delegate?.activeTextField(), let window else { return 0 }
        let winPt = window.convertPoint(fromScreen: point)
        let local = convert(winPt, from: nil)
        return RetainedLayer.charIndex(in: field.displayText, atX: local.x - field.lastFrame.minX + field.scrollX,
                                       role: field.fontRole, size: field.fontSize)
    }

    // MARK: NSAccessibility Synchronized With Presented Frame

    private final class ProxyElement: NSAccessibilityElement {
        var pressHandler: (@MainActor () -> Void)?
        override func accessibilityPerformPress() -> Bool {
            guard let pressHandler else { return false }
            MainActor.assumeIsolated { pressHandler() }
            return true
        }
    }

    override func accessibilityChildren() -> [Any]? {
        if let cachedA11y { return cachedA11y }
        var elements: [NSAccessibilityElement] = []
        for layer in presentedLayers {
            for node in layer.a11yNodes {
                let el = ProxyElement()
                el.setAccessibilityParent(self)
                el.setAccessibilityRole(node.role)
                if let sub = node.subrole { el.setAccessibilitySubrole(sub) }
                el.setAccessibilityLabel(node.label)
                if !node.value.isEmpty { el.setAccessibilityValue(node.value) }
                el.setAccessibilitySelected(node.selected)
                el.setAccessibilityIdentifier(node.id)
                el.setAccessibilityFrameInParentSpace(node.frame)
                el.pressHandler = node.onPress
                elements.append(el)
            }
        }
        cachedA11y = elements
        return elements
    }
}
