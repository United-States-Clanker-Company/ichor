import Foundation
import Observation
import WebKit

/// A document open for reading, drawn by Bloodletter or, when Bloodletter cannot draw it faithfully, by WebKit with scripts off.
@MainActor @Observable final class ReaderPage: Identifiable {
    enum Origin: Equatable { case live, saved(Date) }
    enum Surface { case preparing, bloodletter(DocumentRenderer), webKit(WKWebView, reason: String), failed(String) }

    struct Match: Equatable { var block: String, range: NSRange }

    let id = UUID()
    let document: PageDocument
    let origin: Origin
    let pictures: [DocumentRenderer.Picture]
    private(set) var surface = Surface.preparing
    private(set) var layout: DocumentRenderer.Layout?
    private(set) var matches: [Match] = []
    private(set) var match = -1
    /// Where to scroll once laid out, by block id.
    var target: String?
    /// The block at the top of the view, and how far down the document it is.
    @ObservationIgnored var position = ReadingPosition(fraction: 0, passage: nil)
    @ObservationIgnored private var style: DocumentRenderer.Style?
    @ObservationIgnored var openLink: (URL) -> Void = { _ in }
    @ObservationIgnored private var guardian: Guardian?

    /// Keeps the WebKit fallback on its one document. Links open as ordinary tabs, under their own address.
    private final class Guardian: NSObject, WKNavigationDelegate {
        weak var reader: ReaderPage?
        private var loaded = false

        init(_ reader: ReaderPage) { self.reader = reader }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if !loaded, action.request.url?.absoluteString == "about:blank" { loaded = true; return .allow }
            if action.navigationType == .linkActivated, let url = action.request.url, url.isWebAddress { reader?.openLink(url) }
            return .cancel
        }
    }

    init(_ document: PageDocument, pictures: [DocumentRenderer.Picture], origin: Origin) {
        self.document = document
        self.pictures = pictures
        self.origin = origin
    }

    static let night = DocumentRenderer.Colors(paper: "#0B0E11", ink: "#DDDAD5", muted: "#96958F", link: "#FF7D8B", rule: "#2C3238",
                                               codeInk: "#DDDAD5", codePaper: "#161B20", mark: "#5A2530")

    static func fonts() throws -> DocumentRenderer.Fonts {
        try .bundled(in: Bundle.main.resourceURL!.appending(path: "Fonts"))
    }

    func lay(width: Double, scale: Double, zoom: Int) async {
        let wanted = DocumentRenderer.Style(width: width, scale: scale, size: 18 * Double(zoom) / 100, measure: 660 * max(1, Double(zoom) / 110), margin: width < 560 ? 20 : 36, colors: Self.night)
        guard width > 40 else { return }
        do {
            switch surface {
            case .preparing:
                style = wanted
                let renderer = try DocumentRenderer(helper: Bundle.main.bundleURL.appending(path: "Contents/MacOS/BloodletterReader"), fonts: Self.fonts())
                try await renderer.open(document, pictures: pictures)
                layout = try await renderer.layout(wanted)
                surface = .bloodletter(renderer)
            case .bloodletter(let renderer):
                guard wanted != style else { return }
                style = wanted
                layout = try await renderer.layout(wanted)
            case .webKit(let view, _): view.pageZoom = CGFloat(zoom) / 100
            case .failed: return
            }
        } catch DocumentRenderer.Failure.superseded {
        } catch is CancellationError {
        } catch DocumentRenderer.Failure.unsupported(let reason) {
            useWebKit(reason)
        } catch {
            useWebKit(error.localizedDescription)
        }
    }

    private func useWebKit(_ reason: String) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        var embedded: [Int: Data] = [:]
        for picture in pictures { embedded[picture.id] = PictureReader.compress(picture) }
        let guardian = Guardian(self)
        self.guardian = guardian
        view.navigationDelegate = guardian
        view.loadHTMLString(document.markup(pictures: embedded, style: PageDocument.nightStyle), baseURL: nil)
        layout = nil
        surface = .webKit(view, reason: reason)
    }

    func exportPDF() async throws -> Data {
        switch surface {
        case .bloodletter(let renderer): return try await renderer.exportPDF()
        case .webKit(let view, _): return try await view.pdf()
        default: throw Message("The page is still being prepared.")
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
        if matches.indices.contains(match) { target = matches[match].block }
    }

    func endFind() { matches = []; match = -1 }

    func close() { if case .bloodletter(let renderer) = surface { Task { await renderer.close() } } }
}

extension PageDocument {
    var blocksInOrder: [Block] {
        func walk(_ blocks: [Block]) -> [Block] { blocks.flatMap { [$0] + walk($0.blocks ?? []) } }
        return walk(blocks)
    }
}
