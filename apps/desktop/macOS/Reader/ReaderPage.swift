import Foundation
import Metal
import Observation

/// A document open for reading, laid out by sandboxed Bloodletter and rendered directly through
/// Metal via the shared `BloodletterScene` + `GlyphAtlas`. Zero WebKit fallback: unsupported
/// documents fail explicitly and safely.
@MainActor @Observable final class ReaderPage: Identifiable {
    enum Origin: Equatable { case live, saved(Date) }
    enum Surface {
        case preparing
        case bloodletter(DocumentRenderer, BloodletterScene)
        case failed(String)
    }

    struct Match: Equatable { var block: String, range: NSRange }

    let id = UUID()
    let document: PageDocument
    let origin: Origin
    let pictures: [DocumentRenderer.Picture]
    private(set) var surface = Surface.preparing
    private(set) var layout: DocumentRenderer.Layout?
    private(set) var pieces: [DocumentRenderer.Piece] = []
    private(set) var pictureTextures: [UInt32: MTLTexture] = [:]
    private(set) var matches: [Match] = []
    private(set) var match = -1
    private(set) var lastZoom = 100
    var scrollY: Double = 0
    /// Where to scroll once laid out, by block id.
    var target: String?
    @ObservationIgnored var position = ReadingPosition(fraction: 0, passage: nil)
    @ObservationIgnored private var style: DocumentRenderer.Style?
    @ObservationIgnored var openLink: (URL) -> Void = { _ in }
    @ObservationIgnored var onChange: (() -> Void)?

    init(_ document: PageDocument, pictures: [DocumentRenderer.Picture], origin: Origin) {
        self.document = document
        self.pictures = pictures
        self.origin = origin
        for p in pictures {
            if let tex = MetalContext.shared.makeTexture(rgb: p.rgb, width: p.width, height: p.height) {
                pictureTextures[UInt32(p.id)] = tex
            }
        }
    }

    static let night = DocumentRenderer.Colors(
        paper: "#0B0E11", ink: "#DDDAD5", muted: "#96958F", link: "#FF7D8B", rule: "#2C3238",
        codeInk: "#DDDAD5", codePaper: "#161B20", mark: "#5A2530"
    )

    static var overrideBundleURL: URL?

    static var appBundleURL: URL {
        if let overrideBundleURL { return overrideBundleURL }
        if let env = ProcessInfo.processInfo.environment["ICHOR_APP_BUNDLE"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return Bundle.main.bundleURL
    }

    static var helperURL: URL {
        appBundleURL.appending(path: "Contents/MacOS/BloodletterReader")
    }

    static func fonts() throws -> DocumentRenderer.Fonts {
        try .bundled(in: appBundleURL.appending(path: "Contents/Resources/Fonts"))
    }

    func lay(width: Double, scale: Double, zoom: Int) async {
        let wanted = DocumentRenderer.Style(
            width: width, scale: scale, size: 18 * Double(zoom) / 100,
            measure: 660 * max(1, Double(zoom) / 110), margin: width < 560 ? 20 : 36, colors: Self.night
        )
        guard width > 40 else { return }
        do {
            let renderer: DocumentRenderer
            switch surface {
            case .preparing:
                style = wanted
                renderer = try DocumentRenderer(helper: Self.helperURL, fonts: Self.fonts())
                try await renderer.open(document, pictures: pictures)
            case .bloodletter(let existing, _):
                guard wanted != style else { return }
                style = wanted
                renderer = existing
            case .failed:
                return
            }
            let nextLayout = try await renderer.layout(wanted)
            let scene = try await renderer.gpuScene(of: nextLayout, top: 0, rows: 0)
            let geo = try await renderer.geometry(of: nextLayout, top: 0, rows: nextLayout.pixelHeight)
            lastZoom = zoom
            layout = nextLayout
            pieces = geo
            surface = .bloodletter(renderer, scene)
            if let target { reveal(target); self.target = nil }
            onChange?()
        } catch DocumentRenderer.Failure.superseded {
        } catch is CancellationError {
        } catch DocumentRenderer.Failure.unsupported(let reason) {
            surface = .failed("Bloodletter cannot render this document faithfully. \(reason)")
            onChange?()
        } catch {
            surface = .failed(error.localizedDescription)
            onChange?()
        }
    }

    func reveal(_ blockID: String) {
        guard let block = layout?.blocks.first(where: { $0.id == blockID }) else { return }
        scrollY = max(0, block.y - 36)
        updatePosition(viewportHeight: 600)
        onChange?()
    }

    func updatePosition(viewportHeight: Double) {
        guard let layout else { return }
        let maxScroll = max(0, layout.height - viewportHeight)
        scrollY = min(max(0, scrollY), maxScroll)
        let top = layout.blocks.last(where: { $0.y <= scrollY + 24 }) ?? layout.blocks.first
        position = ReadingPosition(fraction: maxScroll > 0 ? min(1, max(0, scrollY / maxScroll)) : 0, passage: top?.id)
    }

    func exportPDF() async throws -> Data {
        switch surface {
        case .bloodletter(let renderer, _): return try await renderer.exportPDF()
        case .failed(let reason): throw Message(reason)
        case .preparing: throw Message("The page is still being prepared.")
        }
    }

    func find(_ text: String, step: Int) {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var found: [Match] = []
        if !text.isEmpty {
            for passage in document.blocksInOrder {
                let words = passage.ownText as NSString
                var from = 0
                while from < words.length, found.count < 5000 {
                    let range = words.range(of: text, options: options, range: NSRange(location: from, length: words.length - from))
                    guard range.location != NSNotFound else { break }
                    found.append(Match(block: passage.id, range: range))
                    from = range.location + max(1, range.length)
                }
            }
        }
        if found != matches { matches = found; match = found.isEmpty ? -1 : 0 }
        else if !found.isEmpty { match = (match + step + found.count) % found.count }
        if matches.indices.contains(match) { reveal(matches[match].block) }
        onChange?()
    }

    func endFind() {
        matches = []
        match = -1
        onChange?()
    }

    func close() {
        MetalContext.shared.atlas.evict(session: id)
        if case .bloodletter(let renderer, _) = surface {
            Task { await renderer.close() }
        }
    }
}

extension PageDocument {
    var blocksInOrder: [Block] {
        func walk(_ blocks: [Block]) -> [Block] { blocks.flatMap { [$0] + walk($0.blocks ?? []) } }
        return walk(blocks)
    }
}
