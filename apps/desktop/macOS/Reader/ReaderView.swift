import SwiftUI
import WebKit

struct ReaderView: View {
    let reader: ReaderPage
    let zoom: Int
    let isFocused: Bool
    let openLink: (URL) -> Void
    let leave: () -> Void
    @Environment(\.displayScale) private var scale

    var body: some View {
        VStack(spacing: 0) {
            bar
            GeometryReader { area in
                Group {
                    switch reader.surface {
                    case .preparing: ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .bloodletter(let renderer):
                        if let layout = reader.layout { ReaderScroll(reader: reader, renderer: renderer, layout: layout, scale: scale, isFocused: isFocused, openLink: openLink) }
                    case .webKit(let view, _): WebContent(view: view, zoom: zoom)
                    case .failed(let reason): ContentUnavailableView("Couldn’t show this page", systemImage: "doc.badge.ellipsis", description: Text(reason))
                    }
                }
                .task(id: [area.size.width, scale, CGFloat(zoom)]) {
                    // A window drag changes the width many times a second.
                    if reader.layout != nil { guard (try? await Task.sleep(for: .milliseconds(60))) != nil else { return } }
                    reader.openLink = openLink
                    await reader.lay(width: area.size.width, scale: scale, zoom: zoom)
                }
            }
        }
        .background(Color(hex: 0x0B0E11))
    }

    private var note: String {
        var parts: [String] = []
        if case .saved(let date) = reader.origin { parts.append("Saved \(date.formatted(date: .abbreviated, time: .shortened))") } else { parts.append("Reader") }
        if case .webKit(_, let reason) = reader.surface { parts.append("Drawn by WebKit. \(reason)") }
        let left = reader.document.omitted.filter { $0.count > 0 }.map { "\($0.count) \($0.kind)" }
        let missing = reader.document.blocksInOrder.filter { $0.kind == .figure }.count - reader.pictures.count
        let all = left + (missing > 0 ? ["\(missing) picture\(missing == 1 ? "" : "s")"] : [])
        if !all.isEmpty { parts.append("Not shown: " + all.joined(separator: ", ")) }
        return parts.joined(separator: "  ·  ")
    }

    private var bar: some View {
        HStack(spacing: 10) {
            Image(systemName: "text.book.closed").foregroundStyle(Color.garnet).accessibilityHidden(true)
            Text(note).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).help(note)
            Spacer()
            Button(reader.origin == .live ? "Show Original" : "Open Live Page", action: leave).buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(Color.bone)
        }
        .padding(.horizontal, 14).frame(height: 30).background(Color.chrome)
        .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.08)).frame(height: 1) }
    }
}

private struct ReaderScroll: NSViewRepresentable {
    let reader: ReaderPage
    let renderer: DocumentRenderer
    let layout: DocumentRenderer.Layout
    let scale: CGFloat
    let isFocused: Bool
    let openLink: (URL) -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(red: 0.043, green: 0.055, blue: 0.067, alpha: 1)
        scroll.hasVerticalScroller = true
        scroll.scrollerKnobStyle = .light
        let canvas = ReaderCanvas(reader: reader, renderer: renderer)
        scroll.documentView = canvas
        scroll.contentView.postsBoundsChangedNotifications = true
        canvas.watch(scroll.contentView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let canvas = scroll.documentView as? ReaderCanvas else { return }
        canvas.openLink = openLink
        canvas.show(layout, scale: scale)
        canvas.mark(reader.matches, current: reader.match)
        if let target = reader.target { DispatchQueue.main.async { canvas.reveal(target); reader.target = nil } }
        if isFocused && !context.coordinator.focused { context.coordinator.focused = true; DispatchQueue.main.async { scroll.window?.makeFirstResponder(canvas) } }
    }

    @MainActor final class Coordinator { var focused = false }
    func makeCoordinator() -> Coordinator { Coordinator() }
}

/// Draws bands of the document as they come into view, and maps text back to them for selection, find and assistive technology.
final class ReaderCanvas: NSView {
    private struct Band { var image: CGImage?; var pieces: [DocumentRenderer.Piece] = [] }

    private let reader: ReaderPage
    private let renderer: DocumentRenderer
    private var layout: DocumentRenderer.Layout?
    private var scale: CGFloat = 2
    private var bands: [Int: Band] = [:]
    private var loading: Set<Int> = []
    private var marks: [ReaderPage.Match] = []
    private var current = -1
    private var selection: (from: Point, to: Point)?
    var openLink: (URL) -> Void = { _ in }
    private let ids: [String]
    private let order: [String: Int]
    private let blocks: [String: PageDocument.Block]
    private static let rows = 640

    struct Point: Comparable {
        var block: Int, offset: Int
        static func < (a: Point, b: Point) -> Bool { (a.block, a.offset) < (b.block, b.offset) }
    }

    init(reader: ReaderPage, renderer: DocumentRenderer) {
        self.reader = reader
        self.renderer = renderer
        let all = reader.document.blocksInOrder
        ids = ["title", "byline"] + all.map(\.id)
        order = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        blocks = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(reader.document.title)
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func watch(_ clip: NSClipView) {
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: clip)
    }

    func show(_ next: DocumentRenderer.Layout, scale: CGFloat) {
        guard next != layout else { return }
        let anchor = layout == nil ? nil : reader.position.passage
        layout = next
        self.scale = scale
        bands = [:]
        loading = []
        setFrameSize(NSSize(width: CGFloat(next.pixelWidth) / scale, height: max(next.height, enclosingScrollView?.contentSize.height ?? 0)))
        accessible = nil
        if let anchor { reveal(anchor, exact: true) }
        scrolled()
        needsDisplay = true
    }

    @objc private func scrolled() {
        guard let layout else { return }
        let seen = visibleRect
        if let top = layout.blocks.last(where: { $0.y <= seen.minY + 24 }) ?? layout.blocks.first {
            let room = layout.height - seen.height
            reader.position = ReadingPosition(fraction: room > 0 ? min(1, max(0, seen.minY / room)) : 0, passage: top.id)
        }
        let step = CGFloat(Self.rows) / scale
        let near = seen.insetBy(dx: 0, dy: -seen.height * 0.8)
        let wanted = max(0, Int(near.minY / step))...max(0, Int(min(near.maxY, layout.height - 1) / step))
        let far = wanted.lowerBound - 6...wanted.upperBound + 6
        for index in bands.keys where !far.contains(index) { bands[index] = nil }
        // What is on screen first.
        let middle = Int(seen.midY / step)
        for index in wanted.sorted(by: { abs($0 - middle) < abs($1 - middle) }) where bands[index] == nil && !loading.contains(index) { load(index, layout) }
    }

    /// The view has no size when its document first arrives, so check again whenever it is about to appear.
    override func viewWillDraw() {
        super.viewWillDraw()
        scrolled()
    }

    private func load(_ index: Int, _ layout: DocumentRenderer.Layout) {
        let top = index * Self.rows, rows = min(Self.rows, layout.pixelHeight - top)
        guard rows > 0 else { return }
        loading.insert(index)
        Task {
            guard let image = try? await renderer.band(of: layout, top: top, rows: rows), let pieces = try? await renderer.geometry(of: layout, top: top, rows: rows),
                  layout == self.layout else { return }
            loading.remove(index)
            bands[index] = Band(image: image, pieces: pieces)
            setNeedsDisplay(rect(of: index))
        }
    }

    private func rect(of index: Int) -> CGRect { CGRect(x: 0, y: CGFloat(index * Self.rows) / scale, width: bounds.width, height: CGFloat(Self.rows) / scale) }

    override func draw(_ dirty: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for (index, band) in bands {
            guard let image = band.image, rect(of: index).intersects(dirty) else { continue }
            let frame = CGRect(x: 0, y: CGFloat(index * Self.rows) / scale, width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
            context.saveGState()
            context.translateBy(x: 0, y: frame.maxY)
            context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(origin: .zero, size: frame.size))
            context.restoreGState()
        }
        context.setBlendMode(.screen)
        for (index, mark) in marks.enumerated() {
            NSColor(red: 1, green: 0.21, blue: 0.3, alpha: index == current ? 0.95 : 0.4).setFill()
            for box in boxes(Point(block: order[mark.block] ?? 0, offset: mark.range.location), Point(block: order[mark.block] ?? 0, offset: NSMaxRange(mark.range))) where box.intersects(dirty) { box.fill(using: .screen) }
        }
        if let selection {
            NSColor.selectedTextBackgroundColor.setFill()
            for box in boxes(min(selection.from, selection.to), max(selection.from, selection.to)) where box.intersects(dirty) { box.fill(using: .screen) }
        }
    }

    // MARK: Text

    private var pieces: [DocumentRenderer.Piece] { bands.sorted { $0.key < $1.key }.flatMap(\.value.pieces) }

    private func boxes(_ from: Point, _ to: Point) -> [CGRect] {
        var seen = Set<String>()
        return pieces.compactMap { piece in
            guard let block = order[piece.block], piece.range.length > 0 else { return nil }
            let start = max(piece.range.location, from.block == block ? from.offset : from.block < block ? 0 : .max)
            let end = min(NSMaxRange(piece.range), to.block == block ? to.offset : to.block > block ? .max : 0)
            // A line that crosses two bands is listed in both.
            guard start < end, seen.insert("\(piece.block) \(start) \(piece.frame.minY)").inserted else { return nil }
            let left = piece.carets[start - piece.range.location], right = piece.carets[end - piece.range.location]
            return CGRect(x: piece.frame.minX + min(left, right), y: piece.frame.minY, width: abs(right - left), height: piece.frame.height)
        }
    }

    private func point(at place: CGPoint) -> Point? {
        let lines = pieces.filter { $0.range.length > 0 }
        guard let nearest = lines.min(by: { distance($0.frame, place) < distance($1.frame, place) }), let block = order[nearest.block] else { return nil }
        let x = place.x - nearest.frame.minX
        let offset = nearest.carets.enumerated().min { abs($0.element - x) < abs($1.element - x) }?.offset ?? 0
        return Point(block: block, offset: nearest.range.location + offset)
    }

    private func distance(_ frame: CGRect, _ place: CGPoint) -> CGFloat {
        let dx = max(frame.minX - place.x, 0, place.x - frame.maxX), dy = max(frame.minY - place.y, 0, place.y - frame.maxY)
        return dy * 1000 + dx
    }

    private func link(at place: CGPoint) -> URL? {
        pieces.first { $0.frame.contains(place) && $0.link != nil }?.link.flatMap { URL(string: $0) }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let start = convert(event.locationInWindow, from: nil)
        let pressed = link(at: start)
        guard let origin = point(at: start) else { return }
        selection = nil
        needsDisplay = true
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let place = convert(next.locationInWindow, from: nil)
            if next.type == .leftMouseUp {
                if selection == nil, let pressed, link(at: place) == pressed { openLink(pressed) }
                break
            }
            if abs(place.x - start.x) + abs(place.y - start.y) > 3, let end = point(at: place) {
                selection = (origin, end)
                autoscroll(with: next)
                needsDisplay = true
            }
        }
    }

    override func resetCursorRects() {
        for piece in pieces { addCursorRect(piece.frame, cursor: piece.link == nil ? .iBeam : .pointingHand) }
    }

    private func text(_ block: Int) -> String {
        guard ids.indices.contains(block) else { return "" }
        let id = ids[block]
        return id == "title" ? reader.document.title : id == "byline" ? reader.document.byline ?? "" : blocks[id]?.ownText ?? ""
    }

    var selectedText: String {
        guard let selection else { return "" }
        let from = min(selection.from, selection.to), to = max(selection.from, selection.to)
        return (from.block...to.block).map { block in
            let words = text(block) as NSString
            let start = block == from.block ? min(from.offset, words.length) : 0, end = block == to.block ? min(to.offset, words.length) : words.length
            return words.substring(with: NSRange(location: start, length: max(0, end - start)))
        }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    @objc func copy(_ sender: Any?) {
        guard !selectedText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selectedText, forType: .string)
    }

    override func selectAll(_ sender: Any?) {
        selection = (Point(block: 0, offset: 0), Point(block: order.count - 1, offset: .max))
        needsDisplay = true
    }

    func mark(_ next: [ReaderPage.Match], current: Int) {
        guard next != marks || current != self.current else { return }
        marks = next
        self.current = current
        needsDisplay = true
    }

    func reveal(_ id: String, exact: Bool = false) {
        guard let block = layout?.blocks.first(where: { $0.id == id }) else { return }
        let seen = visibleRect
        if !exact && seen.minY + 20 <= block.y && block.y + block.height <= seen.maxY - 20 { return }
        scroll(NSPoint(x: 0, y: max(0, min(block.y - (exact ? 24 : seen.height / 4), bounds.height - seen.height))))
    }

    // MARK: Keys and assistive technology

    override func keyDown(with event: NSEvent) {
        let page = visibleRect.height * 0.88
        switch event.keyCode {
        case 125: move(44)
        case 126: move(-44)
        case 49: move(event.modifierFlags.contains(.shift) ? -page : page)
        case 121: move(page)
        case 116: move(-page)
        case 115: move(-bounds.height)
        case 119: move(bounds.height)
        default: super.keyDown(with: event)
        }
    }

    private func move(_ distance: CGFloat) {
        scroll(NSPoint(x: 0, y: min(max(0, visibleRect.minY + distance), max(0, bounds.height - visibleRect.height))))
    }

    private var accessible: [NSAccessibilityElement]?

    override func accessibilityChildren() -> [Any]? {
        if let accessible { return accessible }
        let made = (layout?.blocks ?? []).compactMap { block -> NSAccessibilityElement? in
            let words = text(order[block.id] ?? -1)
            guard !words.isEmpty else { return nil }
            let element = NSAccessibilityElement()
            element.setAccessibilityParent(self)
            element.setAccessibilityRole(.staticText)
            element.setAccessibilityValue(words)
            if block.id == "title" || blocks[block.id]?.kind == .heading { element.setAccessibilitySubrole(NSAccessibility.Subrole(rawValue: "AXHeading")) }
            element.setAccessibilityFrameInParentSpace(NSRect(x: 0, y: block.y, width: bounds.width, height: block.height))
            return element
        }
        accessible = made
        return made
    }
}
