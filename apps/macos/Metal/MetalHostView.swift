import AppKit
import Foundation
import IchorMetal
import IchorReader
import IchorUI
import Metal
import QuartzCore

/// Protocol implemented by each window controller that builds retained layers and handles input
/// for a single `MetalHostView`.
@MainActor protocol MetalWindowDelegate: AnyObject {
    func buildScene(size: CGSize, scale: CGFloat) -> [DesktopLayer]
    func needsAnimation() -> Bool
    func advanceAnimation() -> Bool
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
    private var dirty = false
    private(set) var layers: [DesktopLayer] = []
    private var submissionFailures = 0
    private var targets: [HitTarget] = []
    private var nodes: [A11yNode] = []
    private(set) var paneRects: [UUID: CGRect] = [:]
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
        syncAnimationState()
        // Coalesce input on the main run loop independently of the video clock.
        guard !dirty else { return }
        dirty = true
        DispatchQueue.main.async { [weak self] in self?.renderIfNeeded() }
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
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else if !shouldAnimate, let link = displayLink {
            link.invalidate()
            displayLink = nil
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let delegate else { syncAnimationState(); return }
        if dirty {
            renderIfNeeded()
        } else if !delegate.needsAnimation() {
            syncAnimationState()
        } else if submissionFailures == 0, delegate.advanceAnimation() {
            submit(rebuilt: false)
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

        layers = delegate.buildScene(size: bounds.size, scale: scale)
        let animating = displayLink != nil
        if metalLayer.displaySyncEnabled != animating { metalLayer.displaySyncEnabled = animating }
        submit(rebuilt: true)

        if capturing {
            MetalContext.shared.stopCapture()
        }
        syncAnimationState()
    }

    private func submit(rebuilt: Bool) {
        guard metalLayer.device != nil, renderer.render(layers: layers, to: metalLayer, clearColor: .ink) else {
            // An occluded or resizing surface can temporarily run out of drawables.
            // Keep the last submitted interaction geometry and bound the retries.
            submissionFailures += 1
            guard submissionFailures <= 3 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                guard let self, submissionFailures > 0, window?.occlusionState.contains(.visible) == true else { return }
                renderNow()
            }
            return
        }
        submissionFailures = 0
        guard rebuilt else { return }
        // Layers are mutable and reused during the next build. Snapshot only
        // their input data and apply the same clip as the Metal scissor.
        targets.removeAll(keepingCapacity: true)
        nodes.removeAll(keepingCapacity: true)
        paneRects.removeAll(keepingCapacity: true)
        cachedA11y = nil
        for layer in layers {
            if layer.modal {
                targets.removeAll(keepingCapacity: true)
                nodes.removeAll(keepingCapacity: true)
            }
            if let pane = layer.pane { paneRects[pane] = layer.clipRect }
            for var hit in layer.hitTargets {
                hit.frame = hit.frame.intersection(layer.clipRect)
                if !hit.frame.isEmpty { targets.append(hit) }
            }
            for var node in layer.a11yNodes {
                node.frame = node.frame.intersection(layer.clipRect)
                if !node.frame.isEmpty { nodes.append(node) }
            }
        }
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
        targets.last { $0.frame.contains(point) }
    }

    func presentedHitTargets() -> [HitTarget] {
        targets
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
        return DesktopLayer.charIndex(in: field.displayText, atX: local.x - field.lastFrame.minX + field.scrollX,
                                       role: field.fontRole, size: field.fontSize)
    }

    // MARK: NSAccessibility Synchronized With Presented Frame

    private final class ProxyElement: NSAccessibilityElement {
        var pressHandler: (@MainActor () -> Bool)?
        override func accessibilityPerformPress() -> Bool {
            guard let pressHandler else { return false }
            return MainActor.assumeIsolated { pressHandler() }
        }
    }

    override func accessibilityChildren() -> [Any]? {
        if let cachedA11y { return cachedA11y }
        var elements: [NSAccessibilityElement] = []
        for node in nodes {
            let el = ProxyElement()
            el.setAccessibilityParent(self)
            el.setAccessibilityRole(node.role)
            if let sub = node.subrole { el.setAccessibilitySubrole(sub) }
            el.setAccessibilityLabel(node.label)
            if !node.value.isEmpty { el.setAccessibilityValue(node.value) }
            el.setAccessibilitySelected(node.selected)
            el.setAccessibilityEnabled(node.enabled)
            el.setAccessibilityIdentifier(node.id)
            el.setAccessibilityFrameInParentSpace(node.frame)
            // Accessibility clients can keep a proxy after a sheet covers
            // it or a row is removed. Resolve against the presented frame.
            if node.onPress != nil {
                el.pressHandler = { [weak self, id = node.id, role = node.role] in
                    guard let current = self?.nodes.first(where: { $0.id == id && $0.role == role }),
                          current.enabled, let action = current.onPress else { return false }
                    action()
                    return true
                }
            }
            elements.append(el)
        }
        cachedA11y = elements
        return elements
    }
}
