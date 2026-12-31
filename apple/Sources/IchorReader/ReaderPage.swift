import IchorCore
import IchorMetal
import Foundation
import Metal
import Observation

public extension BrowserTab where Reader == ReaderPage {
    /// The address for sharing, copying and citing a page. Local snapshot
    /// identifiers, file paths and sample addresses stay inside Ichor.
    var publicAddress: URL? {
        if let url, url.isWebAddress { return url }
        guard let reader, case .saved = reader.origin,
              let url = URL(string: reader.document.source), url.isWebAddress else { return nil }
        return url
    }

    /// Local documents can be listed before a saved edition has opened.
    /// Never display the storage URL as a site's name.
    var sourceLabel: String? {
        guard let url else { return nil }
        if url.snapshotID != nil, let host = publicAddress?.host { return "Saved copy · " + host }
        return url.sourceLabel
    }
}

public extension URL {
    var sourceLabel: String {
        if snapshotID != nil { return "Saved copy" }
        if scheme == "ichor" { return "Sample document" }
        return host ?? path
    }
}

/// A document open for reading, laid out by Bloodletter and rendered directly through
/// Metal via the shared `BloodletterScene` + `GlyphAtlas`. Zero WebKit fallback: unsupported
/// documents fail explicitly and safely.
@MainActor @Observable public final class ReaderPage: Identifiable {
    public enum Origin: Equatable { case live, saved(Date) }
    public enum Surface {
        case preparing
        case bloodletter(DocumentRenderer, BloodletterScene)
        case failed(String)
    }

    public let id = UUID()
    public let document: PageDocument
    public let origin: Origin
    public let sensitive: Bool
    public private(set) var pictures: [DocumentRenderer.Picture]
    public private(set) var surface = Surface.preparing
    public private(set) var layout: DocumentRenderer.Layout?
    public private(set) var pieces: [DocumentRenderer.Piece] = []
    public private(set) var pictureTextures: [UInt32: MTLTexture] = [:]
    public private(set) var matches: [DocumentMatch] = []
    public private(set) var match = -1
    public private(set) var lastZoom = 100
    public var scrollY: Double = 0
    /// Where to scroll once laid out, by block id.
    public var target: String? {
        didSet {
            // A background tab may rest before its first layout. Its
            // position must still point to the requested saved passage.
            if let target, layout == nil { position = ReadingPosition(fraction: 0, passage: target) }
        }
    }
    @ObservationIgnored public var position = ReadingPosition(fraction: 0, passage: nil)
    @ObservationIgnored private var style: DocumentRenderer.Style?
    @ObservationIgnored public var openLink: (URL) -> Void = { _ in }
    @ObservationIgnored public var onChange: (() -> Void)?
    private let sourceBytes: Int
    private let pictureBytes: Int
    @ObservationIgnored private var drawingBytes = 0

    /// Charge per-document resources once when they change. A memory sweep
    /// must not walk text or geometry, create textures or count the shared atlas.
    public var bytes: Int { closed ? 0 : sourceBytes + drawingBytes + matches.storageBytes }

    public init(_ document: PageDocument, pictures: [DocumentRenderer.Picture], origin: Origin, sensitive: Bool = false) {
        self.sensitive = sensitive
        self.document = document
        self.pictures = pictures
        self.origin = origin
        pictureBytes = pictures.reduce(0) { $0 + $1.rgb.count }
        sourceBytes = document.storageBytes + pictures.storageBytes + pictureBytes
    }

    public static let night = DocumentRenderer.Colors(
        paper: "#0B0E11", ink: "#DDDAD5", muted: "#96958F", link: "#FF7D8B", rule: "#2C3238",
        codeInk: "#DDDAD5", codePaper: "#161B20", mark: "#5A2530"
    )

    #if os(macOS)
    public static var overrideBundleURL: URL?

    public static var appBundleURL: URL {
        if let overrideBundleURL { return overrideBundleURL }
        if let env = ProcessInfo.processInfo.environment["ICHOR_APP_BUNDLE"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return Bundle.main.bundleURL
    }

    public static var helperURL: URL {
        appBundleURL.appending(path: "Contents/MacOS/BloodletterReader")
    }

    public static func fonts() throws -> DocumentRenderer.Fonts {
        try .bundled(in: appBundleURL.appending(path: "Contents/Resources/Fonts"))
    }

    public static func makeRenderer() throws -> DocumentRenderer {
        try DocumentRenderer(helper: helperURL, fonts: fonts())
    }
    #else
    public static func fonts() throws -> DocumentRenderer.Fonts {
        try .bundled(in: Bundle.main.bundleURL.appending(path: "Fonts"))
    }

    public static func makeRenderer() throws -> DocumentRenderer {
        try DocumentRenderer(fonts: fonts())
    }
    #endif

    @ObservationIgnored private var request: (id: UUID, style: DocumentRenderer.Style, zoom: Int)?
    @ObservationIgnored private var preparing: Task<Void, Never>?
    @ObservationIgnored private var exporting: DocumentRenderer?
    @ObservationIgnored private var closed = false

    @ObservationIgnored private var viewport = 600.0
    @ObservationIgnored private var query = ""
    // A line can start earlier after each change of measure. Keep the
    // original character and vertical offset until the reader moves.
    private enum Anchor {
        case top, bottom
        case find(DocumentMatch)
        case block(String, Double)
        case piece(String, Int, Int?, Double)
    }
    @ObservationIgnored private var anchor: Anchor?

    public func lay(width: Double, scale: Double, zoom: Int, viewportHeight: Double? = nil) async {
        guard width.isFinite, width > 80, scale.isFinite, scale > 0, zoom > 0, !closed, !Task.isCancelled else { return }
        let wanted = DocumentRenderer.Style(
            width: width, scale: scale, size: 18 * Double(zoom) / 100,
            measure: 660 * max(1, Double(zoom) / 110), margin: width < 560 ? 20 : 36, colors: Self.night
        )
        if let viewportHeight, viewportHeight.isFinite, viewportHeight > 0, viewportHeight != viewport {
            viewport = viewportHeight
            if let layout, style == wanted {
                let previous = scrollY
                scrollY = restoredOffset(in: layout, pieces: pieces)
                recordPosition()
                if scrollY != previous { onChange?() }
            }
        }
        guard wanted != style || preparing != nil else { return }
        let mine = UUID()
        request = (mine, wanted, zoom)
        if preparing == nil {
            preparing = Task { await prepare() }
        }
        await withTaskCancellationHandler {
            await preparing?.value
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.request?.id == mine { self?.request = nil }
            }
        }
    }

    // One worker per document opens the fonts and pictures once. Interactive
    // resizes replace the desired style without queueing intermediate layouts.
    private func prepare() async {
        defer { preparing = nil; request = nil }
        guard let initial = request, initial.style != style, !closed else { return }
        let renderer: DocumentRenderer
        do {
            switch surface {
            case .preparing, .failed:
                renderer = try Self.makeRenderer()
                try await renderer.open(document, pictures: pictures)
            case .bloodletter(let existing, _):
                renderer = existing
            }
        } catch {
            fail(error)
            return
        }
        while let desired = request, desired.style != style, !closed {
            do {
                let next = try await renderer.layout(desired.style)
                guard request?.style == desired.style else { continue }
                let scene = try await renderer.gpuScene(of: next)
                guard request?.style == desired.style else { continue }
                let geo = try await renderer.geometry(of: next, top: 0, rows: next.pixelHeight)
                guard request?.style == desired.style else { continue }
                style = desired.style
                lastZoom = desired.zoom
                display(renderer, scene, next, geo)
            } catch {
                guard request?.style == desired.style else { continue }
                fail(error)
                return
            }
        }
    }

    private func fail(_ error: Error) {
        guard let request, !closed else { return }
        style = request.style
        clearDrawing()
        if case DocumentRenderer.Failure.unsupported(let reason) = error {
            surface = .failed("Bloodletter cannot render this document faithfully. \(reason)")
        } else {
            surface = .failed(error.localizedDescription)
        }
        onChange?()
    }

    private func display(_ renderer: DocumentRenderer, _ scene: BloodletterScene, _ next: DocumentRenderer.Layout,
                         _ geo: [DocumentRenderer.Piece]) {
        // Include gestures made while the new layout was being prepared.
        let restored = restoredOffset(in: next, pieces: geo)
        if pictureTextures.isEmpty {
            for p in pictures {
                if let id = UInt32(exactly: p.id), let tex = MetalContext.shared.makeTexture(rgb: p.rgb, width: p.width, height: p.height) {
                    pictureTextures[id] = tex
                }
            }
        }
        // The session owns its own RGB copy in addition to the Swift originals
        // needed for saving and the textures used for presentation.
        drawingBytes = pictureBytes + scene.storageBytes + next.blocks.storageBytes + geo.storageBytes
        for piece in geo { drawingBytes += piece.carets.storageBytes + (piece.link?.utf8.count ?? 0) }
        for texture in pictureTextures.values {
            drawingBytes += max(texture.allocatedSize, texture.width * texture.height * 4)
        }
        layout = next
        pieces = geo
        surface = .bloodletter(renderer, scene)
        scrollY = restored
        target = nil
        recordPosition()
        onChange?()
    }

    private func currentAnchor(_ layout: DocumentRenderer.Layout) -> Anchor? {
        guard scrollY > 0 else { return .top }
        if position.fraction >= 1 { return .bottom }
        let probe = scrollY + 24
        guard let block = layout.block(at: probe) else { return nil }
        guard let piece = pieces.last(where: { $0.block == block.id && $0.frame.minY <= probe }) else {
            return .block(block.id, (probe - block.y) / max(1, block.height))
        }
        return .piece(block.id, piece.range.location, piece.picture,
                      (probe - piece.frame.minY) / max(1, piece.frame.height))
    }

    private func restoredOffset(in next: DocumentRenderer.Layout, pieces new: [DocumentRenderer.Piece]) -> Double {
        let span = max(0, next.height - viewport)
        if let target, let block = next.blocks.first(where: { $0.id == target }) { return block.y - 24 }
        let estimate = position.fraction * span
        if anchor == nil, let layout { anchor = currentAnchor(layout) }
        switch anchor {
        case .find(let hit):
            // Clamping a near-end result to the bottom doesn't mean the
            // reader scrolled there. Keep the line when the keyboard rises.
            guard let y = hit.firstLine(in: next, pieces: new) else { return estimate }
            return y - min(96, viewport / 4)
        case nil:
            if position.fraction >= 1 { return span }
            // A saved fraction remains exact for the same layout. A passage
            // protects against large changes in measure or content above it.
            if let name = position.passage, next.block(at: estimate + 24)?.id != name,
               let block = next.blocks.first(where: { $0.id == name }) { return block.y - 24 }
            return estimate
        case .top: return 0
        case .bottom: return span
        case .block(let id, let ratio):
            guard let block = next.blocks.first(where: { $0.id == id }) else { return estimate }
            return block.y + ratio * block.height - 24
        case .piece(let id, let character, let picture, let ratio):
            guard let piece = new.first(where: {
                $0.block == id && $0.picture == picture &&
                    (picture != nil || NSLocationInRange(character, $0.range))
            }) else { return estimate }
            return piece.frame.minY + ratio * piece.frame.height - 24
        }
    }

    public func reveal(_ blockID: String) {
        guard let layout else { target = blockID; return }
        guard let block = layout.blocks.first(where: { $0.id == blockID }) else { return }
        scrollY = block.y - 24
        updatePosition(viewportHeight: viewport)
        onChange?()
    }

    public func updatePosition(viewportHeight: Double) {
        guard viewportHeight.isFinite, viewportHeight > 0 else { return }
        anchor = nil
        viewport = viewportHeight
        recordPosition()
    }

    private func recordPosition() {
        guard let layout else { return }
        let maxScroll = max(0, layout.height - viewport)
        scrollY = min(max(0, scrollY), maxScroll)
        let top = layout.block(at: scrollY + 24)
        position = ReadingPosition(fraction: maxScroll > 0 ? scrollY / maxScroll : 0, passage: top?.id)
    }

    public func exportPDF() async throws -> Data {
        let renderer: DocumentRenderer
        switch surface {
        case .bloodletter(let live, _): renderer = live
        case .failed(let reason): throw Message(reason)
        case .preparing: throw Message("The page is still being prepared.")
        }
        guard exporting == nil else { throw Message("A PDF is already being prepared.") }
        exporting = renderer
        defer { exporting = nil }

        // PDF annotations include the whole destination, even when the
        // visible label is only "Notes". Do not replace the open document
        // or invalidate its layout and interactive links during export.
        let data: Data
        if let cleaned = try await Self.documentForExport(document) {
            guard !closed else { throw CancellationError() }
            let temporary = try Self.makeRenderer()
            exporting = temporary
            do {
                try await temporary.open(cleaned, pictures: pictures)
                data = try await temporary.exportPDF()
            } catch {
                await temporary.close()
                throw error
            }
            await temporary.close()
        } else {
            data = try await renderer.exportPDF()
        }
        guard !closed, !Task.isCancelled else { throw CancellationError() }
        return data
    }

    private nonisolated static func documentForExport(_ document: PageDocument) async throws -> PageDocument? {
        try Task.checkCancellation()
        guard let source = URL(string: document.source), let address = KeptAddress(source) else {
            throw Message("This document has no valid source address.")
        }
        let cleaned = document.keepingNoSecrets(at: address)
        try Task.checkCancellation()
        return cleaned == document ? nil : cleaned
    }

    public func find(_ text: String, step: Int) {
        guard !text.isEmpty else { endFind(); return }
        if text != query {
            query = text
            matches = DocumentMatch.find(text, in: document, layout: layout)
            match = matches.isEmpty ? -1 : 0
        } else if !matches.isEmpty {
            match = (match + step % matches.count + matches.count) % matches.count
        }
        if matches.indices.contains(match) {
            target = nil
            anchor = .find(matches[match])
            if let layout {
                scrollY = restoredOffset(in: layout, pieces: pieces)
                recordPosition()
            }
        } else if case .find = anchor { anchor = nil }
        onChange?()
    }

    public func endFind() {
        if case .find = anchor { anchor = nil }
        query = ""
        matches = []
        match = -1
        onChange?()
    }

    private func clearDrawing() {
        if layout != nil { MetalContext.shared.atlas.evict(session: id) }
        layout = nil
        pieces = []
        pictureTextures = [:]
        drawingBytes = 0
        anchor = nil
    }

    public func close() {
        guard !closed else { return }
        closed = true
        request = nil
        preparing?.cancel()
        onChange = nil
        if case .bloodletter(let renderer, _) = surface {
            Task { await renderer.close() }
            if let exporting, exporting !== renderer { Task { await exporting.close() } }
        } else if let exporting {
            Task { await exporting.close() }
        }
        surface = .preparing
        clearDrawing()
        pictures = []
        matches = []
    }
}

private extension Array {
    var storageBytes: Int { capacity * MemoryLayout<Element>.stride }
}

private extension PageDocument {
    var storageBytes: Int {
        var size = MemoryLayout<Self>.stride + title.utf8.count + source.utf8.count
        func add(_ spans: [Span]) {
            size += spans.storageBytes
            for span in spans { size += span.t.utf8.count + (span.h?.utf8.count ?? 0) }
        }
        func visit(_ blocks: [Block]) {
            size += blocks.storageBytes
            for block in blocks {
                size += (block.text?.utf8.count ?? 0) + (block.image?.alt.utf8.count ?? 0)
                if let spans = block.spans { add(spans) }
                for row in block.rows ?? [] {
                    size += row.storageBytes
                    for cell in row { add(cell.spans) }
                }
                if let nested = block.blocks { visit(nested) }
            }
        }
        visit(blocks)
        return size
    }
}

private extension BloodletterScene {
    var storageBytes: Int {
        let shapes = bgRects.storageBytes + plates.storageBytes + inlineBgRects.storageBytes + fgRects.storageBytes
        let text = glyphs.storageBytes + runs.storageBytes + newMasks.storageBytes
        return shapes + text + newMasks.reduce(0) { $0 + $1.coverage.count }
    }
}
