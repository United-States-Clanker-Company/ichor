import IchorCore
#if os(macOS)
import AppKit
#endif
import IchorMetal
import IchorReader
import CoreGraphics
import Foundation
import Metal
import Observation

/// A temporary restriction on main-frame navigation installed by the host.
@MainActor public protocol NavigationGate: AnyObject {
    func permits(_ url: URL?) -> Bool
    func refuse(_ url: URL?)
}

@MainActor @Observable public final class WebPage: NSObject, LivePage {
    public typealias Source = PageSource
    public typealias Capture = PageCapture
    public typealias FindResult = PageFindResult

    public struct NavEntry: Codable, Equatable, Sendable {
        public var url: URL
        public var title: String
        public var scrollY: Double
    }

    private struct SavedSession: Codable, Sendable {
        static let limit = 4 << 20
        // Older desktop sessions predate per-record profile identifiers.
        var profile: UUID?
        var back: [NavEntry]
        var current: NavEntry
        var forward: [NavEntry]

        static func decode(_ data: Data) -> SavedSession? {
            func valid(_ entry: NavEntry) -> Bool {
                entry.url.isWebAddress && entry.scrollY.isFinite && entry.scrollY >= 0
            }
            guard data.count <= limit, let state = try? JSONDecoder().decode(Self.self, from: data),
                  valid(state.current), state.back.allSatisfy(valid), state.forward.allSatisfy(valid)
            else { return nil }
            return state
        }
    }

    public enum Arrival {
        case passage(String), position(fraction: Double, anchor: String)
    }

    public let id = UUID()
    public let context: WebContext
    private var location: URL
    private var pending: URL?
    public private(set) var title = ""
    public private(set) var backStack: [NavEntry] = []
    public private(set) var forwardStack: [NavEntry] = []
    public var canGoBack: Bool { !backStack.isEmpty }
    public var canGoForward: Bool { !forwardStack.isEmpty }
    public var backURLs: [URL] { backStack.map(\.url) }
    public var forwardURLs: [URL] { forwardStack.reversed().map(\.url) }
    public private(set) var loading = false
    public private(set) var progress = 0.0
    private var committedFailure: (url: URL, message: String)?
    public var failure: (url: URL, message: String)? { pending == nil ? committedFailure : nil }
    private var committedStatus: Int?
    /// Never attribute the previous document’s status to a provisional load.
    /// Stopping or downloading exposes the displayed document's status again.
    public private(set) var responseStatus: Int? {
        get { pending == nil && failure == nil && !isClosed ? committedStatus : nil }
        set { committedStatus = newValue }
    }
    public private(set) var prompts: [PagePrompt] = []
    public private(set) var painted = false { didSet { if painted && !oldValue { context.host?.pagePainted(self) } } }

    // Retained Bloodletter scene & interactive controls
    public private(set) var extracted: ExtractedWebPage?
    public private(set) var scene: BloodletterScene?
    public private(set) var layout: DocumentRenderer.Layout?
    public private(set) var pieces: [DocumentRenderer.Piece] = []
    public private(set) var pictureTextures: [UInt32: MTLTexture] = [:]
    @ObservationIgnored private var pictureBytes = 0
    @ObservationIgnored private var pendingPictures: [DocumentRenderer.Picture] = []
    public private(set) var unsupportedNote: String?
    /// A new renderer can reuse the same revision, atlas epoch and mask IDs.
    /// Hosts must key their retained surface by this ID and the layout revision.
    public private(set) var sceneSession = UUID()
    @ObservationIgnored private var viewport = Viewport(width: 900, scale: 2, zoom: 100)
    private var displayed: Viewport?
    private var pendingLayout: (id: UUID, viewport: Viewport)?
    public var lastLayoutWidth: Double { (pendingLayout?.viewport ?? displayed)?.width ?? 0 }
    public var lastLayoutScale: Double { (pendingLayout?.viewport ?? displayed)?.scale ?? 2 }
    public var lastLayoutZoom: Int { (pendingLayout?.viewport ?? displayed)?.zoom ?? 100 }
    /// Check after setViewport, including on an error surface. A committed
    /// document can fit again at another width. A failed fetch has no renderer.
    /// An in-flight reflow picks up the newest viewport before it publishes.
    public var needsLayout: Bool {
        !isClosed && !loading && docRenderer != nil && pendingLayout == nil && displayed != viewport
    }

    // Interactive form control state
    public var controlValues: [Int: String] = [:]
    public var controlChecked: [Int: Bool] = [:]
    public var controlSelectedIndex: [Int: Int] = [:]
    public var focusedControlID: Int?
    private var touchedControls: Set<Int> = []
    public var hasUnsavedText: Bool {
        for id in touchedControls {
            guard let ctrl = extracted?.controls.first(where: { $0.id == id }) else { continue }
            if ctrl.type == "checkbox" || ctrl.type == "radio" {
                if (controlChecked[id] ?? ctrl.checked) != ctrl.checked { return true }
            } else if ctrl.tag == "select" {
                if controlSelectedIndex[id] != (ctrl.options.firstIndex(where: \.selected) ?? 0) { return true }
            } else if (controlValues[id] ?? ctrl.value) != ctrl.value {
                return true
            }
        }
        return false
    }

    // Scroll, find & selection state
    // A search position follows its text through reflow until the user scrolls.
    @ObservationIgnored private var textAnchor: DocumentMatch?
    public var scrollY: Double = 0 {
        didSet { if scrollY != oldValue { textAnchor = nil } }
    }
    public var viewportHeight: Double = 700 {
        didSet {
            guard viewportHeight != oldValue, layout != nil else { return }
            if let textAnchor, scrollToMatch(textAnchor) { return }
            guard measureFooter != nil else { return }
            // The compatibility notice can change height on history traversal.
            // A restored reader at the bottom should still see the submit row.
            let pinned = scrollY > 0 && scrollY >= contentHeight - oldValue
            scrollY = pinned ? scrollLimit : min(scrollY, scrollLimit)
        }
    }
    /// UIKit owns the entire scroll view. A host that scrolls this page
    /// directly measures its own controls below the Bloodletter document.
    @ObservationIgnored public var measureFooter: (@MainActor ([ExtractedWebPage.Control]) -> Double)?
    public var contentHeight: Double {
        guard let layout else { return 0 }
        return layout.height + (measureFooter?(extracted?.controls ?? []) ?? 0)
    }
    private var scrollLimit: Double { max(0, contentHeight - viewportHeight) }
    public private(set) var finder: FindResult?
    public private(set) var findMatches: [DocumentMatch] = []
    public private(set) var findIndex = -1
    public private(set) var passageHighlight: String?
    public var selection: (from: (block: Int, offset: Int), to: (block: Int, offset: Int))?

    @ObservationIgnored public var linked: [() -> Bool] = []
    @ObservationIgnored public var activeDownloads = 0
    @ObservationIgnored let requests = NSHashTable<URLSession>.weakObjects()
    @ObservationIgnored let downloads = NSHashTable<WebDownload>.weakObjects()
    @ObservationIgnored public var navigationGate: (any NavigationGate)?
    @ObservationIgnored private var arrival: Arrival?
    @ObservationIgnored private var positionBeforeFailure: (fraction: Double, anchor: String)?
    @ObservationIgnored public private(set) var visit = UUID()
    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var askedExternalApp = false
    @ObservationIgnored public var automationEnded: (() -> Void)?
    @ObservationIgnored public private(set) var isClosed = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var activeFetchID = UUID()
    public var navigationID: UUID { activeFetchID }
    @ObservationIgnored private var docRenderer: DocumentRenderer?
    @ObservationIgnored private var fade: Task<Void, Never>?

    public var url: URL {
        if let failure { return failure.url }
        if location.absoluteString == "about:blank", let pending { return pending }
        return location
    }

    public nonisolated static let lightColors = DocumentRenderer.Colors(
        paper: "#FFFFFF", ink: "#111519", muted: "#586069", link: "#1A56DB", rule: "#D0D7DE",
        codeInk: "#111519", codePaper: "#F3F5F7", mark: "#FFD9A0"
    )

    public init(_ source: Source, context: WebContext) {
        self.source = source
        self.context = context
        switch source {
        case .address(let url):
            location = url
        case .session(let data, let fallback):
            if !context.isPrivate, let saved = SavedSession.decode(data), saved.current.url == fallback,
               saved.profile == nil || saved.profile == context.profile.id {
                location = saved.current.url
                title = saved.current.title
                backStack = saved.back
                forwardStack = saved.forward
                scrollY = saved.current.scrollY
            } else {
                location = fallback
            }
        case .blank:
            location = URL(string: "about:blank")!
        }
        super.init()
        context.register(self)
    }

    // MARK: Navigation

    /// Do not change history for a provisional load. A stop, blocked redirect or
    /// download leaves the currently displayed document and its history intact.
    private enum Move {
        case append, replace(Double?), back, forward
    }

    private var entry: NavEntry {
        NavEntry(url: location, title: title, scrollY: scrollY.isFinite ? max(0, scrollY) : 0)
    }

    public func start() {
        guard let source, !isClosed else { return }
        self.source = nil
        switch source {
        case .address(let url): navigate(url, move: .replace(nil))
        case .session: navigate(location, move: .replace(scrollY))
        case .blank: painted = true
        }
    }

    public func load(_ target: URL) { navigate(target, move: .append) }

    public func load(_ target: URL, method: String = "GET", body: Data? = nil, contentType: String? = nil, pushHistory: Bool = true) {
        navigate(target, move: pushHistory ? .append : .replace(nil), method: method, body: body, contentType: contentType)
    }

    public func loadHTML(_ html: String, url: URL) {
        navigate(url, move: .replace(nil), html: html)
    }

    private func navigate(_ target: URL, move: Move, method: String = "GET", body: Data? = nil,
                          contentType: String? = nil, html: String? = nil) {
        guard !isClosed, let scheme = target.scheme?.lowercased() else { return }
        if let navigationGate, !navigationGate.permits(target) { return }
        switch scheme {
        case "http", "https":
            guard target.isWebAddress else {
                navigationGate?.refuse(target)
                return
            }
        case "about":
            guard target.absoluteString == "about:blank", html == nil else { return }
            cancelPending()
            source = nil
            guard commit(target, move: .replace(nil), request: activeFetchID) != nil else { return }
            finish()
            return
        case "file":
            guard location.isFileURL && LocalPage.isLocal(target) else { return }
        case "javascript", "data":
            return
        default:
            #if os(macOS)
            guard navigationGate == nil, !askedExternalApp,
                  let app = NSWorkspace.shared.urlForApplication(toOpen: target) else { return }
            askedExternalApp = true
            let request = activeFetchID
            let name = FileManager.default.displayName(atPath: app.path)
            Task {
                guard current(request) else { return }
                let answer = await ask(.externalApp(name: name, url: target), origin: location.origin ?? "This page")
                guard current(request) else { return }
                if case .accept = answer { NSWorkspace.shared.open(target) }
            }
            #endif
            return
        }

        cancelPending()
        source = nil
        pending = target
        loading = true
        progress = 0.15
        let request = activeFetchID
        let gate = navigationGate
        loadTask = Task { [weak self] in
            guard let self, current(request) else { return }
            defer { if request == activeFetchID { loadTask = nil } }
            do {
                let result: PageFetch.Payload
                if let html {
                    guard html.utf8.count <= PageFetch.limit else { throw Message("This page exceeds the 4 MiB HTML limit.") }
                    result = .page(Data(html.utf8), target, status: nil)
                } else if target.isFileURL {
                    result = .page(try await LocalPage.read(target).bytes, target, status: nil)
                } else {
                    var outgoing = URLRequest(url: target)
                    outgoing.httpMethod = method
                    if let body {
                        outgoing.httpBody = body
                        outgoing.setValue(contentType ?? "application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                    }
                    result = try await fetch(outgoing, request: request, gate: gate)
                    guard current(request) else { return }
                    context.persistCookies()
                }
                guard current(request) else { return }
                switch result {
                case .download(let transfer):
                    let destination = transfer.response.url ?? target
                    stopped()
                    if let gate = gate ?? navigationGate {
                        transfer.cancel()
                        gate.refuse(destination)
                    } else if current(request) {
                        context.host?.page(self, startDownload: destination, transfer: transfer)
                    }
                case .page(let data, let url, let status):
                    try await present(data, url: url, status: status, move: move, request: request,
                                      pictures: html == nil && !url.isFileURL)
                }
            } catch is CancellationError {
                if current(request) { stopped() }
            } catch {
                guard current(request) else { return }
                if (error as? URLError)?.code == .cancelled { return stopped() }
                let failing = (error as? URLError)?.failingURL ?? target
                let url = failing.isWebAddress ? failing : target
                guard commit(url, move: move, request: request) != nil else { return }
                committedFailure = (url, error.localizedDescription)
                finish()
            }
        }
        context.host?.pageNeedsRender(self)
    }

    private func fetch(_ outgoing: URLRequest, request: UUID, gate: (any NavigationGate)?) async throws -> PageFetch.Payload {
        try await PageFetch.load(outgoing, in: context, from: self, permits: { [weak self] target in
            guard let self, self.current(request) else { return false }
            guard target.isWebAddress else {
                (gate ?? self.navigationGate)?.refuse(target)
                return false
            }
            if let gate, !gate.permits(target) { return false }
            if let active = self.navigationGate, active !== gate { return active.permits(target) }
            return true
        }, signIn: { [weak self] origin, realm, failed in
            guard let self, self.current(request) else { return nil }
            let answer = await self.ask(.signIn(realm: realm, failed: failed), origin: origin)
            guard self.current(request), case .credentials(let user, let password) = answer else { return nil }
            return URLCredential(user: user, password: password, persistence: .none)
        })
    }

    private func current(_ request: UUID) -> Bool {
        !isClosed && activeFetchID == request && !Task.isCancelled
    }

    private func cancelPending() {
        activeFetchID = UUID()
        pendingLayout = nil
        loadTask?.cancel()
        loadTask = nil
        arrival = nil
        pending = nil
        for prompt in prompts { prompt.answer(.cancel) }
        prompts = []
    }

    private func stopped() {
        pending = nil
        loading = false
        progress = 0
        arrival = nil
        context.host?.pageNeedsRender(self)
    }

    public func stopLoading() {
        guard !isClosed else { return }
        cancelPending()
        stopped()
    }

    public func back() -> Bool {
        guard !isClosed, let previous = backStack.last else { return false }
        navigate(previous.url, move: .back)
        return true
    }

    public func forward() -> Bool {
        guard !isClosed, let next = forwardStack.last else { return false }
        navigate(next.url, move: .forward)
        return true
    }

    public func reload() { navigate(url, move: .replace(scrollY)) }

    public var session: Data? {
        guard !isClosed, !context.isPrivate, location.isWebAddress else { return nil }
        let saved = SavedSession(profile: context.profile.id, back: backStack, current: entry, forward: forwardStack)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let data = try? encoder.encode(saved), data.count <= SavedSession.limit else { return nil }
        return data
    }

    public nonisolated static func sessionURLs(_ state: Data) -> [URL]? {
        guard let saved = SavedSession.decode(state) else { return nil }
        return saved.back.map(\.url) + [saved.current.url] + saved.forward.reversed().map(\.url)
    }

    public func close() {
        guard !isClosed else { return }
        isClosed = true
        cancelPending()
        for transfer in downloads.allObjects { transfer.cancel() }
        for request in requests.allObjects { request.invalidateAndCancel() }
        source = nil
        loading = false
        automationEnded?()
        automationEnded = nil
        navigationGate = nil
        linked.removeAll()
        context.host?.pageLeft(self)
        visit = UUID()
        responseStatus = nil
        releaseDocument()
    }

    /// Commit only a fully prepared revision. While fetching or laying out its
    /// successor the previous document is still coherent and can survive a stop.
    private func commit(_ target: URL, status: Int? = nil, move: Move, request: UUID) -> Double? {
        context.host?.pageLeft(self)
        guard !isClosed, activeFetchID == request else { return nil }
        var position = 0.0
        switch move {
        case .append:
            if location != target, location.isWebAddress {
                backStack.append(entry)
                forwardStack.removeAll()
            }
        case .replace(let y):
            position = y ?? 0
        case .back:
            forwardStack.append(entry)
            position = backStack.removeLast().scrollY
        case .forward:
            backStack.append(entry)
            position = forwardStack.removeLast().scrollY
        }
        releaseDocument()
        visit = request
        // A refusal lasts for this visit, including stopped loads and downloads.
        askedExternalApp = false
        location = target
        responseStatus = status
        pending = nil
        committedFailure = nil
        painted = false
        title = ""
        scrollY = 0
        positionBeforeFailure = nil
        return position
    }

    private func clearDrawing() {
        if scene != nil { MetalContext.shared.atlas.evict(session: sceneSession) }
        scene = nil
        layout = nil
        pieces = []
    }

    private func releaseDocument() {
        clearDrawing()
        if let dr = docRenderer {
            docRenderer = nil
            Task { await dr.close() }
        }
        sceneSession = UUID()
        pendingLayout = nil
        displayed = nil
        extracted = nil
        pendingPictures = []
        pictureBytes = 0
        pictureTextures.removeAll()
        unsupportedNote = nil
        touchedControls.removeAll()
        controlValues.removeAll()
        controlChecked.removeAll()
        controlSelectedIndex.removeAll()
        focusedControlID = nil
        finder = nil
        findMatches = []
        findIndex = -1
        textAnchor = nil
        selection = nil
        fade?.cancel()
        fade = nil
        passageHighlight = nil
    }

    private func finish() {
        let request = activeFetchID
        loading = false
        progress = failure == nil ? 1 : 0
        painted = true
        guard !isClosed, activeFetchID == request else { return }
        if let arrival, failure == nil { arrive(at: arrival) }
        arrival = nil
        context.host?.pageNeedsRender(self)
    }

    // MARK: Bloodletter extraction and layout

    private struct Viewport: Equatable {
        let width: Double
        let scale: Double
        let zoom: Int

        var style: DocumentRenderer.Style {
            let size = 16 * Double(zoom) / 100
            // Bloodletter needs a six-em line. At narrow desktop split
            // widths, give up the margins before giving up the text.
            let margin = min(24, max(0, (width - 6 * size) / 2))
            return DocumentRenderer.Style(width: width, scale: scale, size: size,
                                          measure: max(300, width - 48), margin: margin, leading: 1.5, colors: WebPage.lightColors)
        }
    }

    private struct Presentation {
        let viewport: Viewport
        let layout: DocumentRenderer.Layout
        let scene: BloodletterScene
        let pieces: [DocumentRenderer.Piece]
    }

    /// Called synchronously by the host, even before the first response. It
    /// records the next layout size without claiming a scene for it exists.
    public func setViewport(width: Double, scale: Double, zoom: Int) {
        // Ignore transient sizes outside Bloodletter's decode_settings limits.
        guard (100...4096).contains(width), (0.5...4).contains(scale), (50...400).contains(zoom) else { return }
        viewport = Viewport(width: width, scale: scale, zoom: zoom)
    }

    private func present(_ data: Data, url: URL, status: Int?, move: Move, request: UUID, pictures: Bool) async throws {
        progress = 0.55
        let renderer = try ReaderPage.makeRenderer()
        defer { if docRenderer !== renderer { Task { await renderer.close() } } }
        let parsed = try await renderer.extractHTML(data, baseURL: url)
        guard current(request) else { return }

        let images = pictures && !parsed.full_pictures.isEmpty ? await PictureReader.read(parsed.full_pictures) : []
        guard current(request) else { return }
        try await renderer.open(parsed.full_document, pictures: images)
        guard current(request) else { return }
        progress = 0.85

        var ready: Presentation?
        var unsupported: String?
        repeat {
            let wanted = viewport
            do {
                ready = try await render(renderer, for: wanted)
            } catch DocumentRenderer.Failure.unsupported(let reason) {
                unsupported = "Bloodletter cannot render this page faithfully. \(reason)"
            }
            guard current(request) else { return }
            if wanted == viewport, ready != nil || unsupported != nil { break }
            ready = nil
            unsupported = nil
        } while true

        guard let restore = commit(url, status: status, move: move, request: request) else { return }
        docRenderer = renderer
        pictureBytes = images.reduce(0) { $0 + $1.rgb.count }
        pendingPictures = images
        extracted = parsed
        title = String((parsed.page_title.isEmpty ? (url.host ?? url.lastPathComponent) : parsed.page_title).prefix(1000))
        for control in parsed.controls { restoreDefault(control) }
        var notes: [String] = []
        if parsed.scripts > 0 { notes.append("\(parsed.scripts) script\(parsed.scripts == 1 ? "" : "s") not executed") }
        for item in parsed.full_document.omitted where item.count > 0 {
            notes.append("\(item.count) \(item.kind)")
        }
        unsupportedNote = notes.isEmpty ? nil : "Bloodletter native view: " + notes.joined(separator: ", ")

        if let ready {
            install(ready, scrollTo: restore)
        } else if let unsupported {
            displayed = viewport
            scrollY = restore
            committedFailure = (url, unsupported)
        }
        context.host?.pageCommitted(self)
        guard current(request) else { return }
        finish()
        if current(request) { context.host?.pageFinished(self) }
    }

    // Stop between requests when a resize supersedes the current pass. The
    // caller will lay out the latest viewport on the same document and fonts.
    private func render(_ renderer: DocumentRenderer, for viewport: Viewport) async throws -> Presentation? {
        let layout = try await renderer.layout(viewport.style)
        guard viewport == self.viewport else { return nil }
        let scene = try await renderer.gpuScene(of: layout)
        guard viewport == self.viewport else { return nil }
        let pieces = try await renderer.geometry(of: layout, top: 0, rows: layout.pixelHeight)
        return Presentation(viewport: viewport, layout: layout, scene: scene, pieces: pieces)
    }

    private func install(_ ready: Presentation, scrollTo y: Double) {
        // Initial layout may have been declined on a narrow screen. Keep the
        // decoded pictures until the first successful display, without refetching.
        for image in pendingPictures {
            if let texture = MetalContext.shared.makeTexture(rgb: image.rgb, width: image.width, height: image.height) {
                pictureTextures[UInt32(image.id)] = texture
            }
        }
        pendingPictures = []
        committedFailure = nil
        displayed = ready.viewport
        layout = ready.layout
        scene = ready.scene
        pieces = ready.pieces
        if let textAnchor, scrollToMatch(textAnchor) { return }
        scrollY = max(0, min(y, scrollLimit))
    }

    public func relayout(width: Double, scale: Double, zoom: Int, force: Bool = false) async throws {
        guard !isClosed, !Task.isCancelled, width > 80, scale > 0, zoom > 0 else { return }
        setViewport(width: width, scale: scale, zoom: zoom)
        guard !loading, let renderer = docRenderer else { return }
        if !force, (pendingLayout?.viewport ?? displayed) == viewport { return }
        let navigation = activeFetchID
        let mine = UUID()
        defer { if pendingLayout?.id == mine { pendingLayout = nil } }
        while true {
            let wanted = viewport
            pendingLayout = (mine, wanted)
            let ready: Presentation?
            do {
                ready = try await render(renderer, for: wanted)
            } catch DocumentRenderer.Failure.superseded {
                return
            } catch DocumentRenderer.Failure.unsupported(let reason) {
                guard current(navigation), pendingLayout?.id == mine else { return }
                if viewport != wanted { continue }
                positionBeforeFailure = lastPosition ?? positionBeforeFailure
                clearDrawing()
                displayed = wanted
                committedFailure = (location, "Bloodletter cannot render this page faithfully. \(reason)")
                break
            } catch {
                guard current(navigation), pendingLayout?.id == mine else { return }
                positionBeforeFailure = lastPosition ?? positionBeforeFailure
                releaseDocument()
                committedFailure = (location, error.localizedDescription)
                progress = 0
                context.host?.pageNeedsRender(self)
                throw error
            }
            guard current(navigation), pendingLayout?.id == mine else { return }
            guard let ready, viewport == wanted else { continue }
            var y = scrollY
            if y > 0, let previous = layout?.blocks.last(where: { $0.y <= scrollY + 24 }),
               let same = ready.layout.blocks.first(where: { $0.id == previous.id }) {
                y += same.y - previous.y
            }
            install(ready, scrollTo: y)
            break
        }
        pendingLayout = nil
        progress = failure == nil ? 1 : 0
        context.host?.pageNeedsRender(self)
    }

    // MARK: Scrolling, Find, Selection & Reading Position

    public func scrollBy(_ dy: Double) {
        scrollTo(scrollY + dy)
    }

    public func scrollTo(_ y: Double) {
        scrollY = min(max(0, y), scrollLimit)
        context.host?.pageNeedsRender(self)
    }

    @discardableResult private func scrollToMatch(_ match: DocumentMatch) -> Bool {
        guard let layout, let y = match.firstLine(in: layout, pieces: pieces) else { return false }
        scrollY = min(max(0, y - viewportHeight / 3), scrollLimit)
        textAnchor = match
        return true
    }

    public func find(_ text: String, step: Int = 0) async {
        guard !text.isEmpty else { await endFind(); return }
        guard let doc = extracted?.full_document else {
            finder = FindResult(count: 0, current: 0)
            return
        }
        let found = DocumentMatch.find(text, in: doc)
        if found != findMatches {
            findMatches = found
            findIndex = found.isEmpty ? -1 : (step < 0 ? found.count - 1 : 0)
        } else if !found.isEmpty {
            findIndex = (findIndex + step % found.count + found.count) % found.count
        }
        finder = FindResult(count: found.count, current: findIndex >= 0 ? findIndex + 1 : 0, capped: found.count >= DocumentMatch.limit)
        if findMatches.indices.contains(findIndex) { scrollToMatch(findMatches[findIndex]) }
        context.host?.pageNeedsRender(self)
    }

    public func endFind() async {
        finder = nil
        findMatches = []
        findIndex = -1
        context.host?.pageNeedsRender(self)
    }

    // Resolve the top line on demand. A scroll event needs only the offset.
    public var lastPosition: (fraction: Double, anchor: String)? {
        guard let layout else { return nil }
        let room = scrollLimit
        let frac = room > 0 ? min(1, max(0, scrollY / room)) : 0
        let topBlock = layout.blocks.last(where: { $0.y <= scrollY + 24 }) ?? layout.blocks.first
        let anchor: String
        if let id = topBlock?.id, let doc = extracted?.full_document {
            anchor = String((doc.blocksInOrder.first(where: { $0.id == id })?.ownText ?? "").prefix(160))
        } else { anchor = "" }
        return (frac, anchor)
    }

    public func position() async -> (fraction: Double, anchor: String) {
        lastPosition ?? positionBeforeFailure ?? (0, "")
    }

    @discardableResult
    public func reveal(_ text: String, marked: Bool = true) async -> Bool {
        guard let doc = extracted?.full_document else { return false }
        let clean = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        let blocks = doc.blocksInOrder
        for prefixLen in [clean.count, 120, 60, 30] where prefixLen <= clean.count {
            let needle = String(clean.prefix(prefixLen))
            for block in blocks {
                let words = block.ownText
                guard let range = words.range(of: needle, options: .caseInsensitive, locale: .current),
                      scrollToMatch(DocumentMatch(block: block.id, range: NSRange(range, in: words))) else { continue }
                if marked {
                    passageHighlight = block.id
                    let target = block.id
                    fade?.cancel()
                    fade = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(4))
                        if let self, !Task.isCancelled, self.passageHighlight == target {
                            self.passageHighlight = nil
                            self.context.host?.pageNeedsRender(self)
                        }
                    }
                }
                context.host?.pageNeedsRender(self)
                return true
            }
        }
        return false
    }

    public func arrive(at place: Arrival) {
        guard painted, !loading else { arrival = place; return }
        arrival = nil
        let request = activeFetchID
        Task { [weak self] in
            guard let self, current(request) else { return }
            switch place {
            case .passage(let text): _ = await reveal(text)
            case .position(let fraction, let anchor):
                let found = anchor.isEmpty ? false : await reveal(anchor, marked: false)
                if !found { scroll(to: fraction) }
            }
        }
    }

    public func scroll(to fraction: Double) {
        scrollTo(fraction * scrollLimit)
    }

    public func settle() async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while loading {
            if let failure { throw Message(failure.message) }
            guard ContinuousClock.now < deadline else { throw Message("This page is still loading.") }
            try await Task.sleep(for: .milliseconds(20))
        }
        if let failure { throw Message(failure.message) }
    }

    public func capture() async throws -> Capture {
        try Task.checkCancellation()
        guard !isClosed, !loading, let extracted else { throw Message("This page has no readable content.") }
        let request = activeFetchID, visit = self.visit
        let capture = try await Capture(extracted, at: location)
        guard current(request), self.visit == visit, self.extracted != nil else { throw CancellationError() }
        return capture
    }

    // MARK: Downloads

    /// An empty Mac tab created just for an attachment can close immediately.
    /// The desktop download manager and the profile still own the transfer.
    public func detachDownload(_ transfer: WebDownload) { downloads.remove(transfer) }

    /// The mobile host must move the file synchronously during completion.
    /// The staging directory is removed on success, error and cancellation.
    /// A cancellation on a still-open page can release a download-only tab
    /// without presenting a failure or recording a download.
    public func temporaryDownload(_ target: URL, transfer pending: WebDownload?,
                                  in directory: URL? = nil, onCancel: (() -> Void)? = nil,
                                  completion: @escaping (Result<(file: URL, name: String), Error>) -> Void) {
        guard !isClosed, target.isWebAddress else { pending?.cancel(); return }
        if let pending, !downloads.contains(pending) { return }
        guard !context.isPrivate, activeDownloads < 4 else {
            pending?.cancel()
            let problem = context.isPrivate ? "Downloads are unavailable in private browsing."
                : "Wait for a download to finish before starting another."
            completion(.failure(Message(problem)))
            return
        }
        let revision = context.dataRevision
        activeDownloads += 1
        Task {
            defer { activeDownloads -= 1 }
            do {
                guard !isClosed, revision == context.dataRevision else { pending?.cancel(); throw CancellationError() }
                let transfer: WebDownload
                if let pending { transfer = pending }
                else { transfer = try await context.download(target, from: self) }
                guard !isClosed, !transfer.isCancelled, revision == context.dataRevision else { throw CancellationError() }
                let directory = try directory ?? context.downloadStaging()
                let folder = directory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: folder) }
                let file = folder.appending(component: "payload")
                try Data().write(to: file, options: .withoutOverwriting)
                let handle = try FileHandle(forWritingTo: file)
                do { _ = try await transfer.write(to: handle, maximumBytes: 256 << 20) }
                catch { try? handle.close(); throw error }
                try handle.close()
                guard !isClosed, revision == context.dataRevision else { throw CancellationError() }
                completion(.success((file, transfer.filename)))
            } catch {
                guard !isClosed else { return }
                if revision != context.dataRevision || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    onCancel?()
                } else { completion(.failure(error)) }
            }
        }
    }

    // MARK: Interactive Controls & Forms

    public func activateLink(_ href: URL, inNewTab: Bool = false, inBackground: Bool = false, download: Bool = false) {
        guard !isClosed else { return }
        // Document links become URL values before hit testing. The extracted
        // attribute can still contain the unescaped spelling of the same URL.
        let anchor = extracted?.controls.first {
            $0.tag == "a" && $0.visible && URL(string: $0.href) == href
        }
        if download || anchor?.download == true {
            if let navigationGate { return navigationGate.refuse(href) }
            guard href.isWebAddress else { return }
            context.host?.page(self, startDownload: href, transfer: nil)
            return
        }
        if inNewTab || anchor?.target.lowercased() == "_blank" {
            guard navigationGate?.permits(href) != false, href.isWebAddress else { return }
            context.host?.page(self, opens: href, inBackground: inBackground)
            return
        }
        load(href)
    }

    private func restoreDefault(_ control: ExtractedWebPage.Control) {
        controlValues[control.id] = control.value
        controlChecked[control.id] = control.checked
        if !control.options.isEmpty { controlSelectedIndex[control.id] = control.options.firstIndex(where: \.selected) ?? 0 }
        touchedControls.remove(control.id)
    }

    public func resetForm(_ index: Int) {
        guard !isClosed, !loading, let extracted, extracted.forms.indices.contains(index) else { return }
        for control in extracted.controls where control.form == index {
            if focusedControlID == control.id { focusedControlID = nil }
            restoreDefault(control)
        }
        context.host?.pageNeedsRender(self)
    }

    public func updateControlValue(_ id: Int, value: String) {
        guard !isClosed, !loading, let field = extracted?.controls.first(where: { $0.id == id }),
              field.isTextField, !field.disabled, !field.readonly else { return }
        controlValues[id] = value
        touchedControls.insert(id)
        context.host?.pageNeedsRender(self)
    }

    public func toggleControlCheck(_ id: Int) {
        guard !isClosed, !loading, let controls = extracted?.controls,
              let field = controls.first(where: { $0.id == id }), !field.disabled else { return }
        if field.type == "radio" {
            for peer in controls where peer.type == "radio" && peer.id != id && peer.form == field.form &&
                !field.name.isEmpty && peer.name == field.name && (controlChecked[peer.id] ?? peer.checked) {
                controlChecked[peer.id] = false
                touchedControls.insert(peer.id)
            }
            controlChecked[id] = true
        } else if field.type == "checkbox" {
            controlChecked[id] = !(controlChecked[id] ?? field.checked)
        } else { return }
        touchedControls.insert(id)
        context.host?.pageNeedsRender(self)
    }

    public func selectControlOption(_ id: Int, index: Int) {
        guard !isClosed, !loading, let field = extracted?.controls.first(where: { $0.id == id }),
              field.tag == "select", !field.disabled, field.options.indices.contains(index),
              !field.options[index].disabled else { return }
        controlSelectedIndex[id] = index
        touchedControls.insert(id)
        context.host?.pageNeedsRender(self)
    }

    public func submitForm(_ formIndex: Int, submitControl: ExtractedWebPage.Control? = nil) throws {
        guard !isClosed, !loading, let extracted, extracted.forms.indices.contains(formIndex) else { return }
        let fields = extracted.controls.filter { $0.form == formIndex }
        let submitter = submitControl ?? fields.first(where: \.submitsForm)
        if let sub = submitter, !sub.submitsForm || sub.disabled || !sub.visible || !fields.contains(sub) {
            throw Message("This control cannot submit the form.")
        }
        if submitter == nil {
            // Without a default button, Return can only submit a single input.
            let inputs = fields.filter {
                $0.tag == "input" && ["", "text", "search", "tel", "url", "email", "password", "number"].contains($0.type)
            }
            guard inputs.count == 1, inputs[0].visible, !inputs[0].disabled,
                  focusedControlID == nil || focusedControlID == inputs[0].id else { return }
        }
        let form = try extracted.forms[formIndex].submission(by: submitter)

        func selected(_ field: ExtractedWebPage.Control) -> String? {
            let index = controlSelectedIndex[field.id] ?? 0
            guard field.options.indices.contains(index), !field.options[index].disabled else { return nil }
            return field.options[index].value
        }

        if !form.novalidate {
            for f in fields where f.required && f.visible && !f.disabled && !f.readonly {
                let filled: Bool
                if f.type == "checkbox" {
                    filled = controlChecked[f.id] ?? f.checked
                } else if f.type == "radio" {
                    filled = fields.contains {
                        $0.type == "radio" && !$0.disabled && ($0.id == f.id || (!f.name.isEmpty && f.name == $0.name))
                            && (controlChecked[$0.id] ?? $0.checked)
                    }
                } else if f.tag == "select" {
                    filled = selected(f)?.isEmpty == false
                } else {
                    filled = !(controlValues[f.id] ?? f.value).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                guard filled else { throw Message("The form still needs something the page requires.") }
            }
        }

        var pairs: [(String, String)] = []
        for f in fields where !f.name.isEmpty && !f.disabled {
            if f.id == submitter?.id {
                pairs.append((f.name, f.value))
            } else if f.type == "checkbox" || f.type == "radio" {
                if controlChecked[f.id] ?? f.checked { pairs.append((f.name, f.value.isEmpty ? "on" : f.value)) }
            } else if f.tag == "select" {
                if let value = selected(f) { pairs.append((f.name, value)) }
            } else if f.isField || f.type == "hidden" {
                pairs.append((f.name, controlValues[f.id] ?? f.value))
            }
        }
        let encoded = pairs.map { "\(Self.formEncode($0.0))=\(Self.formEncode($0.1))" }.joined(separator: "&")
        if form.method == "POST" {
            load(form.url, method: "POST", body: Data(encoded.utf8), contentType: "application/x-www-form-urlencoded")
        } else {
            var comps = URLComponents(url: form.url, resolvingAgainstBaseURL: true)
            comps?.percentEncodedQuery = encoded.isEmpty ? nil : encoded
            guard let target = comps?.url else { throw Message("This form has an invalid destination.") }
            load(target)
        }
    }

    private static func formEncode(_ value: String) -> String {
        var out = ""
        for byte in value.utf8 {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2A, 0x2D, 0x2E, 0x5F:
                out.append(Character(UnicodeScalar(byte)))
            case 0x20:
                out.append("+")
            default:
                out.append(String(format: "%%%02X", byte))
            }
        }
        return out
    }

    // MARK: Resources & Previews

    public var bytes: Int {
        let sceneBytes = (scene?.glyphs.count ?? 0) * MemoryLayout<BloodletterScene.Glyph>.stride
        let masks = scene?.newMasks.reduce(0) { $0 + $1.coverage.count } ?? 0
        // Blood retains packed RGB. Until first display Swift retains a second
        // copy, replaced by Metal textures once layout succeeds.
        let pictures = pictureBytes + (pendingPictures.isEmpty ? 0 : pictureBytes)
            + pictureTextures.values.reduce(0) { $0 + $1.allocatedSize }
        return sceneBytes + masks + pictures + pieces.count * MemoryLayout<DocumentRenderer.Piece>.stride
    }

    public func protections() async -> Set<Protection> {
        guard !isClosed else { return [] }
        var reasons = Set<Protection>()
        if loading { reasons.insert(.loading) }
        if navigationGate != nil { reasons.insert(.automating) }
        if !prompts.isEmpty { reasons.insert(.prompting) }
        if activeDownloads > 0 { reasons.insert(.downloading) }
        linked.removeAll { !$0() }
        if !linked.isEmpty { reasons.insert(.linked) }
        if hasUnsavedText { reasons.insert(.editing) }
        return reasons
    }

    public func asksForSecrets() async -> Bool {
        extracted?.sensitive ?? false
    }

    /// Renders a tab preview snapshot directly through Metal offscreen rendering (zero WebKit!).
    public func picture() async -> CGImage? {
        guard let scene, failure == nil else { return nil }
        let w = min(1400, scene.pixelWidth)
        let h = min(900, scene.pixelHeight)
        guard w > 0, h > 0 else { return nil }
        let layer = RetainedLayer(clipRect: CGRect(x: 0, y: 0, width: Double(w), height: Double(h)), scale: 1.0)
        scene.populate(layer: layer, session: sceneSession, originPx: .zero, scrollYPx: Int(scrollY * (displayed?.scale ?? 1)),
                       viewportHeightPx: h, pictures: pictureTextures)
        return MetalRenderer().renderOffscreen(layers: [layer], width: w, height: h, clearColor: RGBA(hex: scene.paperRGB))
    }

    // MARK: Prompts

    public func ask(_ kind: PagePrompt.Kind, origin: String) async -> PagePrompt.Answer {
        guard !isClosed, !Task.isCancelled else { return .cancel }
        return await withCheckedContinuation { continuation in
            prompts.append(PagePrompt(kind, origin: origin) { answer in
                continuation.resume(returning: answer)
            })
            context.host?.pageNeedsRender(self)
        }
    }

    public func answer(_ prompt: PagePrompt, _ answer: PagePrompt.Answer) {
        guard !isClosed, prompts.contains(where: { $0 === prompt }) else { return }
        prompts.removeAll { $0 === prompt }
        prompt.answer(answer)
        context.host?.pageNeedsRender(self)
    }

    public func stayDown() {
        positionBeforeFailure = lastPosition ?? positionBeforeFailure
        releaseDocument()
        committedFailure = (location, "This page stopped working twice in a row.")
    }
}
