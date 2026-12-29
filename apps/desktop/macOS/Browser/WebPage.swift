import AppKit
import CoreGraphics
import Foundation
import Metal
import Network
import Observation

extension URL {
    var isWebAddress: Bool {
        guard let scheme = scheme?.lowercased(), scheme == "https" || scheme == "http",
              user == nil, password == nil, port.map({ (1...65535).contains($0) }) ?? true,
              let host, !host.isEmpty, !host.hasPrefix("."), !host.contains("..") else { return false }
        if host.contains(":") { return IPv6Address(host) != nil }
        return host.allSatisfy { $0.isLetter || $0.isNumber || ".-_".contains($0) }
    }

    var origin: String? {
        guard let scheme, let host else { return nil }
        return "\(scheme)://\(host)" + (port.map { ":\($0)" } ?? "")
    }
}

/// Native Bloodletter + URLSession web page rendered directly through Metal. Zero WebKit.
@MainActor @Observable final class WebPage: NSObject {
    enum Source {
        case address(URL)
        case session(Data, URL)
        case blank
    }

    struct NavEntry: Codable, Equatable, Sendable {
        var url: URL
        var title: String
        var scrollY: Double
    }

    struct SavedSession: Codable, Sendable {
        var back: [NavEntry]
        var current: NavEntry
        var forward: [NavEntry]
    }

    struct FindResult: Equatable {
        var count: Int?
        var current = 0
        var capped = false
        var found: Bool { count.map { $0 > 0 } ?? (current > 0) }
    }

    struct Match: Equatable {
        var block: String
        var range: NSRange
    }

    @MainActor final class Record {
        var id: VisitID?
        var passages: [(id: String, start: String)] = []
        private var shown: Date? = .now
        private var time: TimeInterval = 0

        func takeTime() -> TimeInterval {
            if let shown { time += Date.now.timeIntervalSince(shown) }
            shown = nil
            return time
        }
        func resume() { shown = .now }
    }

    enum Arrival {
        case passage(String), position(fraction: Double, anchor: String)
    }

    struct Capture: Sendable {
        struct Picture: Decodable, Sendable { var src: String, width: Int, height: Int }
        var readable: Bool
        var sensitive: Bool
        var pictures: [Picture]
        var document: PageDocument
    }

    let id = UUID()
    let context: WebContext
    private var location: URL
    private var pending: URL?
    private(set) var title = ""
    private(set) var backStack: [NavEntry] = []
    private(set) var forwardStack: [NavEntry] = []
    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var hasHistory: Bool { canGoBack || canGoForward }
    private(set) var loading = false
    private(set) var progress = 0.0
    private(set) var failure: (url: URL, message: String)?
    private(set) var prompts: [PagePrompt] = []
    private(set) var painted = false { didSet { if painted && !oldValue { context.host?.pagePainted(self) } } }

    // Retained Bloodletter scene & interactive controls
    private(set) var extracted: ExtractedWebPage?
    private(set) var scene: BloodletterScene?
    private(set) var layout: DocumentRenderer.Layout?
    private(set) var pieces: [DocumentRenderer.Piece] = []
    private(set) var pictureTextures: [UInt32: MTLTexture] = [:]
    private(set) var unsupportedNote: String?
    private(set) var lastLayoutWidth: Double = 0
    private(set) var lastLayoutScale: Double = 2
    private(set) var lastLayoutZoom: Int = 100

    // Interactive form control state
    var controlValues: [Int: String] = [:]
    var controlChecked: [Int: Bool] = [:]
    var controlSelectedIndex: [Int: Int] = [:]
    var focusedControlID: Int?
    @ObservationIgnored var activeControlField: MetalTextField?
    private var touchedControls: Set<Int> = []
    var hasUnsavedText: Bool {
        for id in touchedControls {
            guard let ctrl = extracted?.controls.first(where: { $0.id == id }) else { continue }
            if ctrl.type == "checkbox" || ctrl.type == "radio" {
                if (controlChecked[id] ?? ctrl.checked) != ctrl.checked { return true }
            } else if ctrl.tag == "select" {
                return true
            } else {
                let v = controlValues[id] ?? ctrl.value
                if v != ctrl.value && !v.isEmpty { return true }
            }
        }
        return false
    }

    // Scroll, find & selection state
    var scrollY: Double = 0
    var viewportHeight: Double = 700
    private(set) var finder: FindResult?
    private(set) var findMatches: [Match] = []
    private(set) var findIndex = -1
    private(set) var passageHighlight: String?
    var selection: (from: (block: Int, offset: Int), to: (block: Int, offset: Int))?

    @ObservationIgnored var linked: [() -> Bool] = []
    @ObservationIgnored var activeDownloads = 0
    @ObservationIgnored var automationGate: AutomationGate?
    @ObservationIgnored private var arrival: Arrival?
    @ObservationIgnored var record: Record?
    @ObservationIgnored private(set) var place = (fraction: 0.0, anchor: "")
    @ObservationIgnored private(set) var visit = UUID()
    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var appPrompts = 0
    @ObservationIgnored var automationEnded: (() -> Void)?
    @ObservationIgnored private(set) var isClosed = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var activeFetchID = UUID()
    @ObservationIgnored private var docRenderer: DocumentRenderer?
    @ObservationIgnored private var pictureList: [DocumentRenderer.Picture] = []
    @ObservationIgnored private var pendingScrollRestore: Double?

    var url: URL {
        if let failure { return failure.url }
        if location.absoluteString == "about:blank", let pending { return pending }
        return location
    }

    static let lightColors = DocumentRenderer.Colors(
        paper: "#FFFFFF", ink: "#111519", muted: "#586069", link: "#1A56DB", rule: "#D0D7DE",
        codeInk: "#111519", codePaper: "#F3F5F7", mark: "#FFD9A0"
    )

    init(_ source: Source, context: WebContext) {
        self.source = source
        self.context = context
        switch source {
        case .address(let url):
            location = url
        case .session(let data, let fallback):
            if let saved = try? JSONDecoder().decode(SavedSession.self, from: data) {
                location = saved.current.url
                title = saved.current.title
                backStack = saved.back
                forwardStack = saved.forward
                pendingScrollRestore = saved.current.scrollY
            } else {
                location = fallback
            }
        case .blank:
            location = URL(string: "about:blank")!
        }
        super.init()
    }

    // MARK: Navigation

    func start() {
        guard let source else { return }
        self.source = nil
        switch source {
        case .address(let url): load(url, pushHistory: false)
        case .session(_, _): load(location, pushHistory: false)
        case .blank: painted = true
        }
    }

    func load(_ target: URL, method: String = "GET", body: Data? = nil, contentType: String? = nil, pushHistory: Bool = true) {
        guard !isClosed else { return }
        source = nil
        guard let scheme = target.scheme?.lowercased() else { return }
        if let automationGate, !automationGate.permits(target) { return }

        switch scheme {
        case "http", "https": break
        case "about":
            if target.absoluteString == "about:blank" {
                location = target
                title = ""
                extracted = nil
                scene = nil
                layout = nil
                pieces = []
                loading = false
                painted = true
                context.host?.pageNeedsRender(self)
            }
            return
        case "file":
            guard location.isFileURL && LocalPage.isLocal(target) else { return }
        case "javascript", "data":
            return
        default:
            guard automationGate == nil, appPrompts == 0,
                  let app = NSWorkspace.shared.urlForApplication(toOpen: target) else { return }
            appPrompts += 1
            let name = FileManager.default.displayName(atPath: app.path)
            Task {
                if case .accept = await ask(.externalApp(name: name, url: target), origin: location.origin ?? "This page") {
                    NSWorkspace.shared.open(target)
                }
            }
            return
        }

        if pushHistory && location.absoluteString != "about:blank" && location != target {
            backStack.append(NavEntry(url: location, title: title, scrollY: scrollY))
            forwardStack.removeAll()
        }

        loadTask?.cancel()
        pending = target
        failure = nil
        loading = true
        progress = 0.15
        context.host?.pageNeedsRender(self)

        let myVisit = UUID()
        activeFetchID = myVisit
        loadTask = Task { [weak self] in
            guard let self else { return }
            await self.performFetch(target, method: method, body: body, contentType: contentType, visitID: myVisit)
        }
    }

    func loadHTML(_ html: String, url: URL) {
        loadTask?.cancel()
        pending = url
        failure = nil
        loading = true
        progress = 0.4
        let myVisit = UUID()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                self.context.host?.pageLeft(self)
                self.visit = myVisit
                self.place = (0, "")
                self.pending = nil
                self.location = url
                self.painted = false
                self.context.host?.pageCommitted(self)
                let dr = try DocumentRenderer(helper: ReaderPage.helperURL, fonts: ReaderPage.fonts())
                if let old = self.docRenderer { Task { await old.close() } }
                self.docRenderer = dr
                let parsed = try await dr.extractHTML(Data(html.utf8), baseURL: url)
                guard !self.isClosed, self.visit == myVisit else { return }
                self.extracted = parsed
                self.title = parsed.page_title.isEmpty ? (url.host ?? url.lastPathComponent) : parsed.page_title
                for ctrl in parsed.controls {
                    self.controlValues[ctrl.id] = ctrl.value
                    self.controlChecked[ctrl.id] = ctrl.checked
                    if let sel = ctrl.options.firstIndex(where: \.selected) { self.controlSelectedIndex[ctrl.id] = sel }
                    else if !ctrl.options.isEmpty { self.controlSelectedIndex[ctrl.id] = 0 }
                }
                try await dr.open(parsed.full_document, pictures: [])
                try await self.relayout(width: 900, scale: 2, zoom: 100, force: true)
                self.loading = false
                self.progress = 1.0
                self.painted = true
                self.context.host?.pageFinished(self)
                self.context.host?.pageNeedsRender(self)
            } catch {
                self.loading = false
                self.failure = (url, error.localizedDescription)
                self.painted = true
            }
        }
    }

    func stopLoading() {
        loadTask?.cancel()
        loadTask = nil
        loading = false
        pending = nil
        progress = 0
        context.host?.pageNeedsRender(self)
    }

    func back() -> Bool {
        if let failure, !backStack.isEmpty || location != failure.url {
            self.failure = nil
            if let prev = backStack.popLast() {
                forwardStack.append(NavEntry(url: failure.url, title: title, scrollY: scrollY))
                pendingScrollRestore = prev.scrollY
                load(prev.url, pushHistory: false)
                return true
            }
            return true
        }
        guard let prev = backStack.popLast() else { return false }
        forwardStack.append(NavEntry(url: location, title: title, scrollY: scrollY))
        pendingScrollRestore = prev.scrollY
        load(prev.url, pushHistory: false)
        return true
    }

    func forward() -> Bool {
        guard let next = forwardStack.popLast() else { return false }
        backStack.append(NavEntry(url: location, title: title, scrollY: scrollY))
        pendingScrollRestore = next.scrollY
        load(next.url, pushHistory: false)
        return true
    }

    func reload() {
        let target = failure?.url ?? location
        pendingScrollRestore = scrollY
        load(target, pushHistory: false)
    }

    var session: Data? {
        if case .session(let state, _) = source { return state }
        guard location.absoluteString != "about:blank" else { return nil }
        let saved = SavedSession(back: backStack, current: NavEntry(url: location, title: title, scrollY: scrollY), forward: forwardStack)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try? encoder.encode(saved)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        loadTask?.cancel()
        loadTask = nil
        automationEnded?()
        context.host?.pageLeft(self)
        for prompt in prompts { prompt.answer(.cancel) }
        prompts = []
        MetalContext.shared.atlas.evict(session: id)
        if let dr = docRenderer {
            docRenderer = nil
            Task { await dr.close() }
        }
    }

    // MARK: Native URLSession Fetch + Sandboxed Bloodletter Extraction & Layout

    private final class FetchDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let onRedirect: @Sendable (URL) async -> Bool
        let onAuth: @Sendable (URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?)

        init(onRedirect: @escaping @Sendable (URL) async -> Bool,
             onAuth: @escaping @Sendable (URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?)) {
            self.onRedirect = onRedirect
            self.onAuth = onAuth
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let nextURL = request.url, await onRedirect(nextURL) else { return nil }
            return request
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            await onAuth(challenge)
        }
    }

    private func performFetch(_ target: URL, method: String, body: Data?, contentType: String?, visitID: UUID) async {
        do {
            var htmlBytes: Data
            var finalURL = target
            if target.isFileURL {
                htmlBytes = try Data(contentsOf: target)
                progress = 0.5
            } else {
                var req = URLRequest(url: target)
                req.httpMethod = method
                if let body {
                    req.httpBody = body
                    req.setValue(contentType ?? "application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                }
                let delegate = FetchDelegate(
                    onRedirect: { [weak self] nextURL in
                        await MainActor.run {
                            guard let self else { return false }
                            if let gate = self.automationGate { return gate.permits(nextURL) }
                            return nextURL.isWebAddress
                        }
                    },
                    onAuth: { [weak self] challenge in
                        let space = challenge.protectionSpace
                        let methods = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM]
                        guard methods.contains(space.authenticationMethod) else { return (.performDefaultHandling, nil) }
                        let origin = "\(space.protocol ?? "https")://\(space.host):\(space.port)"
                        let answer = await MainActor.run { [weak self] () -> Task<PagePrompt.Answer, Never> in
                            Task { @MainActor in
                                guard let self else { return .cancel }
                                return await self.ask(.signIn(realm: space.realm ?? "", failed: challenge.previousFailureCount > 0), origin: origin)
                            }
                        }.value
                        guard case .credentials(let user, let password) = answer else { return (.cancelAuthenticationChallenge, nil) }
                        return (.useCredential, URLCredential(user: user, password: password, persistence: .forSession))
                    }
                )
                let sess = context.makeSession(delegate: delegate)
                defer { sess.finishTasksAndInvalidate() }
                let (data, response) = try await sess.data(for: req)
                try Task.checkCancellation()
                context.persistCookies()

                if let http = response as? HTTPURLResponse {
                    finalURL = http.url ?? target
                    let disp = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
                    let mime = (http.mimeType ?? "text/html").lowercased()
                    let renderable = mime.contains("html") || mime.hasPrefix("text/plain") || mime.contains("xml")
                    if disp.hasPrefix("attachment") || !renderable {
                        pending = nil
                        loading = false
                        if let gate = automationGate {
                            gate.refuse(finalURL)
                        } else {
                            let suggested = Downloads.filename(from: http, fallback: finalURL.lastPathComponent)
                            context.host?.page(self, startDownload: finalURL, suggestedFilename: suggested, expectedLength: http.expectedContentLength)
                        }
                        context.host?.pageNeedsRender(self)
                        return
                    }
                }
                htmlBytes = data
                progress = 0.55
            }

            try Task.checkCancellation()
            guard !isClosed else { return }

            // Commit navigation
            context.host?.pageLeft(self)
            visit = visitID
            place = (0, "")
            pending = nil
            appPrompts = 0
            location = finalURL
            painted = false
            touchedControls.removeAll()
            controlValues.removeAll()
            controlChecked.removeAll()
            controlSelectedIndex.removeAll()
            focusedControlID = nil
            activeControlField = nil
            finder = nil
            findMatches = []
            findIndex = -1
            selection = nil
            passageHighlight = nil
            context.host?.pageCommitted(self)

            // Parse HTML inside sandboxed BloodletterReader ('H')
            let helperURL = ReaderPage.helperURL
            let fonts = try ReaderPage.fonts()
            if let old = docRenderer {
                docRenderer = nil
                Task { await old.close() }
            }
            let dr = try DocumentRenderer(helper: helperURL, fonts: fonts)
            docRenderer = dr

            let parsed = try await dr.extractHTML(htmlBytes, baseURL: finalURL)
            try Task.checkCancellation()
            guard !isClosed, visit == visitID else { return }

            extracted = parsed
            title = parsed.page_title.isEmpty ? (finalURL.host ?? finalURL.lastPathComponent) : parsed.page_title
            for ctrl in parsed.controls {
                controlValues[ctrl.id] = ctrl.value
                controlChecked[ctrl.id] = ctrl.checked
                if let sel = ctrl.options.firstIndex(where: \.selected) { controlSelectedIndex[ctrl.id] = sel }
                else if !ctrl.options.isEmpty { controlSelectedIndex[ctrl.id] = 0 }
            }

            var notes: [String] = []
            if parsed.scripts > 0 { notes.append("\(parsed.scripts) script\(parsed.scripts == 1 ? "" : "s") not executed") }
            for om in parsed.full_document.omitted where om.count > 0 {
                notes.append("\(om.count) \(om.kind)")
            }
            unsupportedNote = notes.isEmpty ? nil : "Bloodletter native view: " + notes.joined(separator: ", ")

            // Load page pictures (bounded, zero cookies)
            let picRefs = parsed.pictures.map { Capture.Picture(src: $0.src, width: $0.width, height: $0.height) }
            let picReader = PictureReader()
            let pics = picRefs.isEmpty ? [] : await picReader.read(picRefs, from: self)
            guard !isClosed, visit == visitID else { return }
            pictureList = pics
            pictureTextures.removeAll()
            for p in pics {
                if let tex = MetalContext.shared.makeTexture(rgb: p.rgb, width: p.width, height: p.height) {
                    pictureTextures[UInt32(p.id)] = tex
                }
            }

            try await dr.open(parsed.full_document, pictures: pics)
            progress = 0.85

            let layoutW = lastLayoutWidth > 80 ? lastLayoutWidth : 900
            try await relayout(width: layoutW, scale: lastLayoutScale, zoom: lastLayoutZoom, force: true)
            guard !isClosed, visit == visitID else { return }

            if let restoreY = pendingScrollRestore {
                pendingScrollRestore = nil
                scrollY = max(0, min(restoreY, max(0, (layout?.height ?? 0) - viewportHeight)))
            } else {
                scrollY = 0
            }

            loading = false
            progress = 1.0
            painted = true
            if let arrival { arrive(at: arrival) }
            context.host?.pageFinished(self)
            context.host?.pageNeedsRender(self)
        } catch is CancellationError {
            if activeFetchID == visitID {
                loading = false
                pending = nil
            }
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled || activeFetchID != visitID {
                return
            }
            pending = nil
            loading = false
            progress = 0
            let failing = (error as? URLError)?.failingURL ?? target
            failure = (failing.isWebAddress ? failing : target, error.localizedDescription)
            painted = true
            context.host?.pageNeedsRender(self)
        }
    }

    func relayout(width: Double, scale: Double, zoom: Int, force: Bool = false) async throws {
        guard let dr = docRenderer, extracted != nil, width > 80 else { return }
        if !force && abs(width - lastLayoutWidth) < 1 && scale == lastLayoutScale && zoom == lastLayoutZoom && scene != nil {
            return
        }
        lastLayoutWidth = width
        lastLayoutScale = scale
        lastLayoutZoom = zoom
        let style = DocumentRenderer.Style(
            width: width, scale: scale, size: 16 * Double(zoom) / 100,
            measure: max(300, width - 48), margin: 24, leading: 1.5, colors: Self.lightColors
        )
        do {
            let nextLayout = try await dr.layout(style)
            let nextScene = try await dr.gpuScene(of: nextLayout, top: 0, rows: 0)
            let nextGeo = try await dr.geometry(of: nextLayout, top: 0, rows: nextLayout.pixelHeight)
            layout = nextLayout
            scene = nextScene
            pieces = nextGeo
            context.host?.pageNeedsRender(self)
        } catch DocumentRenderer.Failure.superseded {
        } catch DocumentRenderer.Failure.unsupported(let reason) {
            failure = (location, "Bloodletter cannot render this page faithfully. \(reason)")
            scene = nil
            layout = nil
            context.host?.pageNeedsRender(self)
        }
    }

    // MARK: Scrolling, Find, Selection & Reading Position

    func scrollBy(_ dy: Double) {
        let maxY = max(0, (layout?.height ?? 0) - viewportHeight)
        scrollY = min(max(0, scrollY + dy), maxY)
        updatePlace()
        context.host?.pageNeedsRender(self)
    }

    func scrollTo(_ y: Double) {
        let maxY = max(0, (layout?.height ?? 0) - viewportHeight)
        scrollY = min(max(0, y), maxY)
        updatePlace()
        context.host?.pageNeedsRender(self)
    }

    private func updatePlace() {
        guard let layout else { return }
        let room = max(0, layout.height - viewportHeight)
        let frac = room > 0 ? min(1, max(0, scrollY / room)) : 0
        let topBlock = layout.blocks.last(where: { $0.y <= scrollY + 24 }) ?? layout.blocks.first
        let anchor: String
        if let id = topBlock?.id, let doc = extracted?.full_document {
            anchor = String((doc.blocksInOrder.first(where: { $0.id == id })?.ownText ?? "").prefix(160))
        } else { anchor = "" }
        place = (frac, anchor)
    }

    func find(_ text: String, step: Int = 0) async {
        guard !text.isEmpty else { await endFind(); return }
        guard let doc = extracted?.full_document else {
            finder = FindResult(count: 0, current: 0)
            return
        }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var found: [Match] = []
        for block in doc.blocksInOrder {
            let ns = block.ownText as NSString
            var from = 0
            while from < ns.length, found.count < 5000 {
                let r = ns.range(of: text, options: options, range: NSRange(location: from, length: ns.length - from))
                guard r.location != NSNotFound else { break }
                found.append(Match(block: block.id, range: r))
                from = r.location + max(1, r.length)
            }
        }
        if found != findMatches {
            findMatches = found
            findIndex = found.isEmpty ? -1 : (step < 0 ? found.count - 1 : 0)
        } else if !found.isEmpty {
            findIndex = (findIndex + step + found.count) % found.count
        }
        finder = FindResult(count: found.count, current: findIndex >= 0 ? findIndex + 1 : 0, capped: found.count >= 5000)
        if findMatches.indices.contains(findIndex), let block = layout?.blocks.first(where: { $0.id == findMatches[findIndex].block }) {
            scrollTo(max(0, block.y - viewportHeight / 3))
        }
        context.host?.pageNeedsRender(self)
    }

    func endFind() async {
        finder = nil
        findMatches = []
        findIndex = -1
        context.host?.pageNeedsRender(self)
    }

    func position() async -> (fraction: Double, anchor: String) {
        updatePlace()
        return place
    }

    @discardableResult
    func reveal(_ text: String, marked: Bool = true) async -> Bool {
        guard let doc = extracted?.full_document else { return false }
        let clean = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        for prefixLen in [clean.count, 120, 60, 30] where prefixLen <= clean.count {
            let needle = String(clean.prefix(prefixLen))
            if let matchBlock = doc.blocksInOrder.first(where: { $0.ownText.localizedCaseInsensitiveContains(needle) }),
               let b = layout?.blocks.first(where: { $0.id == matchBlock.id }) {
                scrollTo(max(0, b.y - viewportHeight / 3))
                if marked {
                    passageHighlight = matchBlock.id
                    let target = matchBlock.id
                    Task {
                        try? await Task.sleep(for: .seconds(4))
                        if self.passageHighlight == target {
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

    func arrive(at place: Arrival) {
        guard painted, !loading else { arrival = place; return }
        arrival = nil
        Task {
            switch place {
            case .passage(let text): _ = await reveal(text)
            case .position(let fraction, let anchor):
                let found = anchor.isEmpty ? false : await reveal(anchor, marked: false)
                if !found { await scroll(to: fraction) }
            }
        }
    }

    func scroll(to fraction: Double) async {
        let room = max(0, (layout?.height ?? 0) - viewportHeight)
        scrollTo(fraction * room)
    }

    func settle() async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while loading {
            if let failure { throw Message(failure.message) }
            guard ContinuousClock.now < deadline else { throw Message("This page is still loading.") }
            try await Task.sleep(for: .milliseconds(20))
        }
        if let failure { throw Message(failure.message) }
    }

    func capture() async throws -> Capture {
        guard let extracted else { throw Message("This page has no readable content.") }
        var validated = try PageDocument.validated(extracted.document)
        if validated.captured == 0 { validated.captured = Date.now.timeIntervalSince1970 }
        let pics = extracted.pictures.map { Capture.Picture(src: $0.src, width: $0.width, height: $0.height) }
        return Capture(readable: extracted.readable, sensitive: extracted.sensitive, pictures: pics, document: validated)
    }

    // MARK: Interactive Controls & Forms

    func activateLink(_ href: URL, inNewTab: Bool = false, inBackground: Bool = false, download: Bool = false) {
        if download {
            if automationGate == nil {
                context.host?.page(self, startDownload: href, suggestedFilename: href.lastPathComponent, expectedLength: 0)
            }
            return
        }
        if inNewTab {
            context.host?.page(self, opens: href, inBackground: inBackground)
            return
        }
        load(href)
    }

    func updateControlValue(_ id: Int, value: String) {
        controlValues[id] = value
        touchedControls.insert(id)
        context.host?.pageNeedsRender(self)
    }

    func toggleControlCheck(_ id: Int) {
        let cur = controlChecked[id] ?? extracted?.controls.first(where: { $0.id == id })?.checked ?? false
        controlChecked[id] = !cur
        touchedControls.insert(id)
        context.host?.pageNeedsRender(self)
    }

    func selectControlOption(_ id: Int, index: Int) {
        controlSelectedIndex[id] = index
        touchedControls.insert(id)
        context.host?.pageNeedsRender(self)
    }

    func submitForm(_ formIndex: Int, submitControl: ExtractedWebPage.Control? = nil) throws {
        guard let extracted, extracted.forms.indices.contains(formIndex) else { return }
        let form = extracted.forms[formIndex]
        let fields = extracted.controls.filter { $0.form == formIndex }

        if !form.novalidate {
            for f in fields where f.required && f.visible && !f.disabled {
                let v = controlValues[f.id] ?? f.value
                if v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw Refusal("The form still needs something the page requires.")
                }
            }
        }

        var pairs: [(String, String)] = []
        for f in fields where !f.name.isEmpty && !f.disabled {
            if f.type == "checkbox" || f.type == "radio" {
                if controlChecked[f.id] ?? f.checked { pairs.append((f.name, f.value.isEmpty ? "on" : f.value)) }
            } else if f.tag == "select" {
                let idx = controlSelectedIndex[f.id] ?? 0
                if f.options.indices.contains(idx) { pairs.append((f.name, f.options[idx].value)) }
            } else if f.isField || f.type == "hidden" {
                pairs.append((f.name, controlValues[f.id] ?? f.value))
            }
        }
        if let sub = submitControl, !sub.name.isEmpty {
            pairs.append((sub.name, sub.value))
        }

        guard let actionURL = URL(string: form.action) else { throw Message("Invalid form action URL.") }
        touchedControls.removeAll()
        if form.method == "POST" {
            let encoded = pairs.map { "\(Self.formEncode($0.0))=\(Self.formEncode($0.1))" }.joined(separator: "&")
            load(actionURL, method: "POST", body: Data(encoded.utf8), contentType: "application/x-www-form-urlencoded")
        } else {
            var comps = URLComponents(url: actionURL, resolvingAgainstBaseURL: true)
            comps?.queryItems = pairs.map { URLQueryItem(name: $0.0, value: $0.1) }
            guard let target = comps?.url else { return }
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

    var bytes: Int { 0 }

    func protections() async -> Set<Protection> {
        var reasons = Set<Protection>()
        if loading { reasons.insert(.loading) }
        if automationGate != nil { reasons.insert(.automating) }
        if !prompts.isEmpty { reasons.insert(.prompting) }
        if activeDownloads > 0 { reasons.insert(.downloading) }
        linked.removeAll { !$0() }
        if !linked.isEmpty { reasons.insert(.linked) }
        if hasUnsavedText { reasons.insert(.editing) }
        return reasons
    }

    func asksForSecrets() async -> Bool {
        extracted?.sensitive ?? false
    }

    /// Renders a tab preview snapshot directly through Metal offscreen rendering (zero WebKit!).
    func picture() async -> CGImage? {
        guard let scene, failure == nil else { return nil }
        let w = min(1400, scene.pixelWidth)
        let h = min(900, scene.pixelHeight)
        guard w > 0, h > 0 else { return nil }
        let layer = RetainedLayer(clipRect: CGRect(x: 0, y: 0, width: Double(w), height: Double(h)), scale: 1.0)
        scene.populate(layer: layer, session: id, originPx: .zero, scrollYPx: Int(scrollY * lastLayoutScale),
                       viewportHeightPx: h, pictures: pictureTextures)
        return MetalRenderer().renderOffscreen(layers: [layer], width: w, height: h, clearColor: RGBA(hex: scene.paperRGB))
    }

    // MARK: Prompts

    func ask(_ kind: PagePrompt.Kind, origin: String) async -> PagePrompt.Answer {
        context.host?.pageNeedsRender(self)
        return await withCheckedContinuation { continuation in
            prompts.append(PagePrompt(kind, origin: origin) { [weak self] answer in
                continuation.resume(returning: answer)
                self?.context.host?.pageNeedsRender(self!)
            })
            context.host?.pageNeedsRender(self)
        }
    }

    func answer(_ prompt: PagePrompt, _ answer: PagePrompt.Answer) {
        prompts.removeAll { $0 === prompt }
        prompt.answer(answer)
        context.host?.pageNeedsRender(self)
    }

    func stayDown() { failure = (location, "This page stopped working twice in a row.") }
}
