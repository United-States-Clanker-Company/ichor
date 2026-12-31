import IchorCore
import IchorMetal
import IchorUI
import Metal
import UIKit

final class StartPage: MetalCanvas {
    var select: ((URL) -> Void)?
    var address: (() -> Void)?
    // A lookup in flight is distinct from a profile with no reading history.
    var recent: [HistoryEntry]? { didSet { setNeedsLayout() } }
    var editingAddress = false { didSet { setNeedsLayout() } }
    var motion = true { didSet { if motion != oldValue { updatePlayback() } } }
    var privateMode = false { didSet { if privateMode != oldValue { setNeedsLayout() } } }
    var allowsPlayback = false { didSet { if allowsPlayback != oldValue { updatePlayback() } } }
    private let background = RetainedLayer(clipRect: .zero, scale: 1)
    private var link: CADisplayLink?
    private var texture: MTLTexture?
    private var artwork = CGRect.zero
    private lazy var search = MetalButton("start.entry", "Search or enter an address", in: self) { [weak self] in self?.address?() }
    private lazy var rows = (0..<3).map { index in
        MetalButton("start.row.\(index)", "", in: self) { [weak self] in
            guard let self, let recent else { return }
            if recent.isEmpty {
                if let url = URL(string: Sample.allCases[index].address) { select?(url) }
            } else if recent.indices.contains(index) {
                select?(recent[index].url)
            }
        }
    }
    private lazy var heading = UIAccessibilityElement(accessibilityContainer: self)

    var entryFrame: CGRect { search.frame }
    var toolbarHeight: CGFloat = 62 { didSet { if toolbarHeight != oldValue { setNeedsLayout() } } }
    override var layers: [RetainedLayer] { [background, content] }
    private var still: Bool { !motion || UIAccessibility.isReduceMotionEnabled || ProcessInfo.processInfo.isLowPowerModeEnabled }

    override init(frame: CGRect) {
        super.init(frame: frame)
        for notification in [UIAccessibility.reduceMotionStatusDidChangeNotification, .NSProcessInfoPowerStateDidChange,
                             UIScene.didActivateNotification, UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: notification, object: nil)
        }
        heading.accessibilityLabel = "Ichor"
        heading.accessibilityTraits = .header
    }

    @objc private func changed(_ note: Notification) {
        if note.name == UIScene.willDeactivateNotification || note.name == UIScene.didEnterBackgroundNotification {
            stop()
        } else { updatePlayback() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updatePlayback()
    }

    override var isHidden: Bool {
        didSet {
            // The address sheet can pause playback before navigation hides
            // Start. Release the last composed still even on that path.
            if isHidden != oldValue { updatePlayback() }
        }
    }

    private func stop() {
        link?.invalidate()
        link = nil
        Etching.removeViewer(ObjectIdentifier(self))
        texture = nil
        background.clear(clipRect: bounds, scale: scale)
        if isHidden || window?.windowScene?.activationState != .foregroundActive { Etching.releaseIfHidden() }
    }

    func updatePlayback() {
        guard allowsPlayback, !isHidden, window?.windowScene?.activationState == .foregroundActive else { stop(); return }
        Etching.setViewer(ObjectIdentifier(self), viewer: .init(visible: true, reduceMotion: still)) { [weak self] in
            self?.setNeedsLayout()
        }
        if still {
            link?.invalidate()
            link = nil
        } else if link == nil {
            let display = CADisplayLink(target: self, selector: #selector(advance(_:)))
            display.preferredFrameRateRange = .init(minimum: 20, maximum: 60, preferred: 20)
            display.add(to: .main, forMode: .common)
            link = display
        }
        setNeedsLayout()
    }

    @objc private func advance(_ display: CADisplayLink) {
        // The next refresh can belong to the next AVPlayerItem. Sampling
        // the current item at that future time skips a frame at every loop.
        guard allowsPlayback, !isHidden, updateBackdrop(force: false, at: display.timestamp) else { return }
        present()
    }

    @discardableResult private func updateBackdrop(force: Bool, at time: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        let next = Etching.currentFrame(reduceMotion: still || !allowsPlayback, at: time)
        guard force || texture !== next?.texture else { return false }
        texture = next?.texture
        background.clear(clipRect: bounds, scale: scale)
        guard let next else { return true }
        #if targetEnvironment(simulator)
        Performance.recording?.artwork(next.texture)
        #endif
        background.drawImage(next, in: artwork)
        if artwork.minY > 0 {
            background.fillGradient(CGRect(x: artwork.minX, y: artwork.minY, width: artwork.width, height: 28), top: .ink, bottom: .clear)
        }
        return true
    }

    // In a wide window the valley can extend behind the list. Bring the
    // darker part of the fade up to the heading while keeping the skyline.
    private func shadeArtwork(above headingY: CGFloat) {
        let start = artwork.minY + artwork.height * 0.48
        let shade = RGBA.ink.opacity(0.72)
        let threshold = start + (artwork.maxY - start) * CGFloat(shade.a)
        guard headingY > artwork.minY, headingY < threshold else {
            content.fillGradient(CGRect(x: artwork.minX, y: start, width: artwork.width, height: artwork.maxY - start),
                                 top: .clear, bottom: .ink)
            return
        }
        let ratio = (headingY - artwork.minY) / (threshold - artwork.minY)
        let top = artwork.minY + (start - artwork.minY) * ratio
        content.fillGradient(CGRect(x: artwork.minX, y: top, width: artwork.width, height: headingY - top),
                             top: .clear, bottom: shade)
        content.fillGradient(CGRect(x: artwork.minX, y: headingY, width: artwork.width, height: artwork.maxY - headingY),
                             top: shade, bottom: .ink)
    }

    override func compose() {
        // A sheet pauses the film but can leave part of Start on screen.
        // Profile changes and forgotten pages must still replace those pixels.
        guard !isHidden, window?.windowScene?.activationState != .background else { return }
        let compact = bounds.height < 740
        let landscape = bounds.width > bounds.height * 1.35 && bounds.height < 590
        let edge = max(22, max(safeAreaInsets.left, safeAreaInsets.right) + 12)
        let left = landscape ? bounds.width * 0.43 : 0
        let width = min(490, bounds.width - left - 2 * edge)
        let x = left + (bounds.width - left - width) / 2
        let top = safeAreaInsets.top
        let bottom = bounds.maxY - safeAreaInsets.bottom - toolbarHeight - (compact ? 8 : 20)
        let rowHeight: CGFloat = landscape ? 52 : compact ? 56 : min(78, max(66, bounds.height * 0.081))
        let searchHeight: CGFloat = compact ? 50 : 56
        let entry = CGRect(x: x, y: bottom - searchHeight, width: width, height: searchHeight)
        let firstY = entry.minY - (compact ? 15 : 33) - 3 * rowHeight
        let titleY = firstY - (compact ? 23 : 31)
        let heroBottom = titleY - (compact ? 12 : 25)
        let heroWidth = landscape ? left : bounds.width
        let heroCenter = landscape ? bounds.midY : max(top + 38, heroBottom - max(46, (heroBottom - top) * 0.18))
        let size = min(100, min(heroWidth * 0.215, compact ? 68 : 88))
        let hero = CGRect(x: 0, y: heroCenter - size * 0.55, width: heroWidth, height: size * 1.1)
        let imageWidth = max(heroWidth * 1.16, min(heroWidth * 1.28, hero.maxY * 4 / 3))
        artwork = CGRect(x: (heroWidth - imageWidth) / 2, y: max(0, top - 14),
                         width: imageWidth, height: imageWidth * 0.75)
        _ = updateBackdrop(force: true)
        shadeArtwork(above: landscape ? artwork.maxY : titleY)
        if landscape {
            content.fillGradient(CGRect(x: left * 0.67, y: 0, width: left * 0.48, height: bounds.height),
                                 top: .clear, bottom: .ink, horizontal: true)
        }
        heading.accessibilityLabel = privateMode ? "Ichor, Private browsing" : "Ichor"
        heading.accessibilityFrameInContainerSpace = content.wordmark(in: hero, size: size, dropHeight: size * 0.74, gap: 5)
        let accent: RGBA = privateMode ? RGBA(hex: 0xD5AAFF) : .garnet
        if privateMode {
            let size = typeSize(15, maximum: 19)
            let label = "Private"
            let tx = entry.maxX - RetainedLayer.measureText(label, role: .semibold, size: size).width - 1
            content.drawIcon("eyeglasses", in: CGRect(x: tx - 29, y: titleY - 2, width: 22, height: 22), color: accent)
            content.drawText(label, at: CGPoint(x: tx, y: titleY), role: .semibold, size: size, color: accent)
        }
        if let recent {
            let headingText = recent.isEmpty ? "Sample pages" : "Recently read"
            content.drawText(headingText, at: CGPoint(x: x + 1, y: titleY), role: .semibold,
                             size: typeSize(15, maximum: 19), color: .bone)
        }
        for (index, button) in rows.enumerated() {
            guard let recent else { button.isHidden = true; continue }
            button.isHidden = !recent.isEmpty && !recent.indices.contains(index)
            if button.isHidden { continue }
            let rect = CGRect(x: x, y: firstY + CGFloat(index) * rowHeight, width: width, height: rowHeight)
            button.frame = rect
            if button.active { content.fillRect(rect.insetBy(dx: -6, dy: 1), color: .raised, radius: 12) }
            let fontSize = typeSize(17, maximum: compact ? 20 : 24)
            if recent.isEmpty {
                let sample = Sample.allCases[index]
                button.accessibilityLabel = sample.title
                let h = min(50, rowHeight - 12)
                let art = CGRect(x: x, y: rect.midY - h / 2, width: h * 1.96, height: h)
                if let texture = MetalArtwork.texture(named: sample.rawValue) {
                    content.drawImage(texture, in: art, cornerRadius: 8)
                    content.fillRect(art, color: .clear, radius: 8, borderWidth: 1 / scale, borderColor: RGBA.bone.opacity(0.76))
                }
                content.drawText(sample.title, at: CGPoint(x: art.maxX + 15, y: rect.midY - fontSize * 0.58),
                                 role: .medium, size: fontSize, color: .bone, maxWidth: rect.maxX - art.maxX - 44)
            } else {
                let item = recent[index]
                let detail = item.site + " · " + item.date.formatted(.relative(presentation: .named))
                button.accessibilityLabel = item.title + ", " + detail
                let badge = CGRect(x: x, y: rect.midY - 19, width: 38, height: 38)
                content.siteBadge(item.url, in: badge)
                content.drawText(item.title, at: CGPoint(x: badge.maxX + 13, y: rect.midY - fontSize - 2),
                                 role: .medium, size: fontSize, color: .bone, maxWidth: width - 76)
                content.drawText(detail, at: CGPoint(x: badge.maxX + 13, y: rect.midY + 4),
                                 size: typeSize(13, maximum: 17), color: .muted, maxWidth: width - 76)
            }
            content.drawIcon("arrow.up.right", in: CGRect(x: rect.maxX - 19, y: rect.midY - 9, width: 18, height: 18),
                             color: RGBA.bone.opacity(0.78))
        }
        search.frame = entry
        search.isHidden = editingAddress
        accessibilityElements = [heading] + (rows + [search]).filter { !$0.isHidden }
        guard !editingAddress else { return }
        content.addressBackground(entry, focused: search.active, radius: 17)
        content.drawIcon("magnifyingglass", in: CGRect(x: x + 17, y: entry.midY - 12, width: 24, height: 24), color: accent)
        let sizeEntry = typeSize(17, maximum: 22)
        content.drawText("Search or enter an address", at: CGPoint(x: x + 51, y: entry.midY - sizeEntry * 0.58),
                         role: .medium, size: sizeEntry, color: .bone, maxWidth: width - 64)
    }
}
