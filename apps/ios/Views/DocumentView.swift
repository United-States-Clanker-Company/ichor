import IchorCore
import IchorMetal
import IchorReader
import IchorUI
import UIKit

/// UIKit supplies scrolling dynamics. The draw list spans more than one
/// viewport, so most scroll events only translate retained Metal geometry.
final class DocumentView: MetalCanvas, UIScrollViewDelegate {
    let scroll = UIScrollView()
    var onScroll: ((CGFloat) -> Void)?
    var openLink: ((URL) -> Void)? { didSet { text.openLink = openLink } }
    var shareSelectedText: ((String, CGRect) -> Void)? {
        didSet {
            guard shareSelectedText != nil else { text.share = nil; return }
            text.share = { [weak self] value, source in
                guard let self else { return }
                shareSelectedText?(value, text.convert(source, to: self).intersection(bounds))
            }
        }
    }
    private let textArea = DocumentTextArea()
    private var text: DocumentSelection { textArea.input }
    private var lastOcclusion: CGFloat?
    private var keyboardFrame: CGRect = .null
    weak var focusedControl: UIView? {
        didSet {
            lastOcclusion = nil
            if focusedControl == nil { keyboardFrame = .null }
            setNeedsLayout()
        }
    }
    var footer: UIView? {
        didSet {
            guard footer !== oldValue else { return }
            focusedControl = nil
            oldValue?.removeFromSuperview()
            if let footer { scroll.addSubview(footer) }
            setNeedsLayout()
        }
    }
    private(set) var document: PageDocument?
    private(set) var pieces: [DocumentRenderer.Piece] = []
    private(set) var layout: DocumentRenderer.Layout?
    private var scene: BloodletterScene?
    private var session = UUID()
    private var pictures: [UInt32: MTLTexture] = [:]
    private let pageLayer = RetainedLayer(clipRect: .zero, scale: 1)
    private var origin: Int?
    private var extent = CGSize.zero
    private var tracking = false
    private var highlights: [DocumentGeometry.Highlight] = []
    var marked: String? { didSet { if marked != oldValue { updateMarker() } } }
    var match: (String, NSRange)? {
        didSet { if match?.0 != oldValue?.0 || match?.1 != oldValue?.1 { updateMarker() } }
    }
    var inset: CGFloat = 104 { didSet { if oldValue != inset { setNeedsLayout() } } }
    var top: CGFloat = 0 { didSet { if oldValue != top { setNeedsLayout() } } }
    var offset: CGFloat { max(0, min(scroll.contentOffset.y, scroll.contentSize.height - scroll.bounds.height)) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clearColor = .nightPaper
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.alwaysBounceVertical = true
        scroll.keyboardDismissMode = .interactive
        scroll.indicatorStyle = .white
        scroll.delegate = self
        scroll.accessibilityIdentifier = "document"
        addSubview(scroll)
        // All text gestures and accessibility elements belong to this subview.
        // Native form controls can be placed above it without stealing scroll.
        scroll.addSubview(textArea)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    @objc private func keyboardChanged(_ change: Notification) {
        guard focusedControl != nil, let window,
              let frame = change.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        keyboardFrame = convert(frame, from: window.screen.coordinateSpace).intersection(bounds)
        setNeedsLayout()
    }

    override var layers: [RetainedLayer] { [pageLayer] }

    func show(scene: BloodletterScene, session: UUID, layout: DocumentRenderer.Layout, document: PageDocument,
              pieces: [DocumentRenderer.Piece], pictures: [UInt32: MTLTexture], y: CGFloat) {
        let sameDocument = self.session == session
        let updated = !sameDocument || self.scene?.identity != scene.identity
        self.session = session
        self.scene = scene
        self.layout = layout
        self.document = document
        self.pieces = pieces
        self.pictures = pictures
        clearColor = RGBA(hex: scene.paperRGB)
        tracking = true
        updateSize()
        if updated || !scroll.isTracking && !scroll.isDecelerating && abs(y - offset) > 0.75 {
            let target = min(max(0, y), max(0, scroll.contentSize.height - bounds.height))
            scroll.setContentOffset(CGPoint(x: 0, y: target), animated: false)
        }
        if updated {
            if !sameDocument { marked = nil; match = nil }
            updateMarker()
            textArea.setDocument(document, geometry: DocumentGeometry(document: document, layout: layout, pieces: pieces),
                                 preserveSelection: sameDocument)
        }
        tracking = false
        setNeedsLayout()
    }

    func clearDocument() {
        tracking = true
        session = UUID()
        document = nil
        layout = nil
        pieces = []
        pictures = [:]
        scene = nil
        origin = nil
        marked = nil
        match = nil
        footer = nil
        textArea.setDocument(nil, geometry: nil, preserveSelection: false)
        scroll.setContentOffset(.zero, animated: false)
        updateSize()
        pageLayer.clear(clipRect: .zero, scale: scale)
        tracking = false
        setNeedsLayout()
    }

    private func updateMarker() {
        highlights = DocumentGeometry.highlights(in: pieces, passage: marked,
                                                matches: match.map { [$0] } ?? [], selected: 0)
        origin = nil
        setNeedsLayout()
    }

    private func updateSize() {
        if scroll.frame != bounds { scroll.frame = bounds }
        let height = layout?.height ?? 0
        let footerHeight = footer?.bounds.height ?? 0
        let keyboard = keyboardFrame.isNull ? 0 : bounds.maxY - keyboardFrame.minY
        let bottomInset = max(inset, keyboard)
        let size = CGSize(width: bounds.width, height: top + height + footerHeight + bottomInset)
        let frame = CGRect(x: 0, y: top, width: bounds.width, height: height)
        if textArea.frame != frame { textArea.frame = frame }
        let bottom = CGRect(x: 0, y: frame.maxY, width: bounds.width, height: footerHeight)
        if let footer, footer.frame != bottom { footer.frame = bottom }
        if text.bottomInset != bottomInset {
            text.bottomInset = bottomInset
            scroll.verticalScrollIndicatorInsets.bottom = bottomInset
        }
        if scroll.contentSize != size { scroll.contentSize = size }
        if let focusedControl, lastOcclusion != bottomInset {
            lastOcclusion = bottomInset
            let rect = focusedControl.convert(focusedControl.bounds, to: scroll)
            // Keep both the field and a following submit button reachable when space permits.
            let height = bounds.height - bottomInset
            let target = min(rect.minY - 10, max(offset, rect.maxY + 76 - height))
            let y = max(0, min(target, size.height - bounds.height))
            if abs(y - offset) > 0.5 {
                scroll.contentOffset.y = y
                onScroll?(y)
            }
        }
    }

    override func compose() {
        tracking = true
        updateSize()
        tracking = false
        guard let scene, bounds.width > 0 else { return }
        let actual = Int(((scroll.contentOffset.y - top) * scale).rounded())
        let margin = Int((bounds.height * scale * 0.55).rounded())
        if extent != bounds.size || pageLayer.scale != scale || origin == nil || abs(actual - (origin ?? 0)) >= max(1, margin) {
            extent = bounds.size
            origin = actual
            pageLayer.clear(clipRect: bounds, scale: scale)
            scene.populate(layer: pageLayer, session: session, originPx: .zero, scrollYPx: actual - margin,
                           viewportHeightPx: Int((bounds.height * scale).rounded()) + 2 * margin,
                           pictures: pictures, highlights: highlights)
        }
        pageLayer.scrollOffset.y = CGFloat((origin ?? 0) - margin - actual)
    }

    #if targetEnvironment(simulator)
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        Performance.recording?.mark("drag")
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        Performance.recording?.mark("stopped")
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { Performance.recording?.mark("stopped") }
    }
    #endif

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if !tracking && scene != nil { onScroll?(offset) }
        setNeedsLayout()
    }
}
