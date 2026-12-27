import Combine
import Network
import Observation
import WebKit

extension URL {
    var isWebAddress: Bool {
        guard let scheme = scheme?.lowercased(), scheme == "https" || scheme == "http",
              user == nil, password == nil, port.map({ (1...65535).contains($0) }) ?? true,
              let host, !host.isEmpty, !host.hasPrefix("."), !host.contains("..") else { return false }
        if host.contains(":") { return IPv6Address(host) != nil }
        return host.allSatisfy { $0.isLetter || $0.isNumber || ".-_".contains($0) }
    }

    /// `scheme://host[:port]`, the unit of website permission.
    var origin: String? {
        guard let scheme, let host else { return nil }
        return "\(scheme)://\(host)" + (port.map { ":\($0)" } ?? "")
    }
}

/// Live web content. It exists only while its tab is active or warm.
@MainActor @Observable final class WebPage: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    enum Source {
        case address(URL)
        case session(Data, URL)
        case window(WKWebViewConfiguration)
    }

    struct FindResult: Equatable {
        var count: Int?
        var current = 0
        var capped = false
        var found: Bool { count.map { $0 > 0 } ?? (current > 0) }
    }

    /// This visit's entry in history, and how long it has been on screen.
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

    let view: WKWebView
    let context: WebContext
    /// The address of what is on screen. Only a commit or a same-document change moves it.
    private var location: URL
    /// An address the user asked for that has not arrived. A page can never set this.
    private var pending: URL?
    private(set) var title = ""
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var loading = false
    private(set) var progress = 0.0
    private(set) var failure: (url: URL, message: String)?
    private(set) var prompts: [PagePrompt] = []
    /// False from the start of a load until its content has reached the screen.
    private(set) var painted = false { didSet { if painted && !oldValue { context.host?.pagePainted(self) } } }
    /// Main frame and subframes, kept apart because only the main frame can be asked again.
    @ObservationIgnored private var unsaved = (page: false, frames: false)
    var hasUnsavedText: Bool { unsaved.page || unsaved.frames }
    private(set) var finder: FindResult?
    /// Set when this page opened another or was opened by one. Script can cross that link, so both stay live.
    @ObservationIgnored var linked: [() -> Bool] = []
    @ObservationIgnored var activeDownloads = 0
    /// Set while an approved plan runs here. It decides every main-frame address.
    @ObservationIgnored var automationGate: AutomationGate?
    @ObservationIgnored private var arrival: Arrival?
    @ObservationIgnored var record: Record?
    @ObservationIgnored private(set) var place = (fraction: 0.0, anchor: "")
    @ObservationIgnored private(set) var visit = UUID()
    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var observations = Set<AnyCancellable>()
    @ObservationIgnored private var appPrompts = 0
    /// Told once when this page goes away, so whatever is using it stops.
    @ObservationIgnored var automationEnded: (() -> Void)?
    @ObservationIgnored private(set) var isClosed = false

    var url: URL { failure?.url ?? pending ?? location }
    var hasHistory: Bool { canGoBack || canGoForward }

    init(_ source: Source, context: WebContext) {
        self.source = source
        self.context = context
        let configuration: WKWebViewConfiguration
        switch source {
        case .address(let url), .session(_, let url):
            location = url
            configuration = context.configuration()
        case .window(let given):
            location = URL(string: "about:blank")!
            configuration = given
        }
        let content = WKUserContentController()
        configuration.userContentController = content
        let preferences = WKPreferences()
        preferences.isElementFullscreenEnabled = true
        preferences.javaScriptCanOpenWindowsAutomatically = false
        preferences.inactiveSchedulingPolicy = .suspend
        configuration.preferences = preferences
        view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        content.addUserScript(PageScript.userScript)
        content.add(WeakHandler(self), contentWorld: PageScript.world, name: "ichor")
        view.navigationDelegate = self
        view.uiDelegate = self
        view.isInspectable = true
        view.allowsMagnification = true
        view.allowsBackForwardNavigationGestures = true
        view.publisher(for: \.url).sink { [weak self] url in
            // WebKit also reports addresses that are only on their way. A page could use one to pose as another site.
            guard let self, let url, url.isWebAddress || url.isFileURL, self.view.backForwardList.currentItem?.url == url, url.origin == self.location.origin else { return }
            let before = self.location
            self.location = url
            self.pending = nil
            // Script changed the address without loading anything.
            if self.painted, !self.view.isLoading, before.absoluteString.prefix(while: { $0 != "#" }) != url.absoluteString.prefix(while: { $0 != "#" }) { self.moved() }
        }.store(in: &observations)
        view.publisher(for: \.title).sink { [weak self] in self?.title = $0 ?? "" }.store(in: &observations)
        view.publisher(for: \.canGoBack).sink { [weak self] in self?.canGoBack = $0 }.store(in: &observations)
        view.publisher(for: \.canGoForward).sink { [weak self] in self?.canGoForward = $0 }.store(in: &observations)
        view.publisher(for: \.isLoading).sink { [weak self] in self?.loading = $0 }.store(in: &observations)
        view.publisher(for: \.estimatedProgress).sink { [weak self] in self?.progress = $0 }.store(in: &observations)
    }

    // A content controller retains its handlers, which would keep every closed page alive.
    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var page: WebPage?
        init(_ page: WebPage) { self.page = page }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            page?.userContentController(controller, didReceive: message)
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if message.frameInfo.isMainFrame, let place = body["place"] as? [String: Any] {
            self.place = (min(1, max(0, place["fraction"] as? Double ?? 0)), String((place["anchor"] as? String ?? "").prefix(200)))
        }
        if let dirty = body["dirty"] as? Bool {
            if message.frameInfo.isMainFrame { unsaved.page = dirty } else { unsaved.frames = dirty }
        }
    }

    // MARK: Navigation

    /// Loads once. Later calls do nothing, so views can call it whenever they appear.
    func start() {
        guard let source else { return }
        self.source = nil
        switch source {
        case .address(let url): load(url)
        case .session(let state, let url):
            view.interactionState = state
            if view.backForwardList.currentItem == nil { load(url) }
        case .window: break
        }
    }

    func load(_ url: URL) {
        guard !isClosed else { return }
        source = nil
        pending = url
        if url.isFileURL {
            view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            view.load(URLRequest(url: url))
        }
    }

    func back() -> Bool {
        if let failure, let current = view.backForwardList.currentItem, current.url != failure.url {
            location = current.url
            self.failure = nil
            return true
        }
        return view.goBack() != nil
    }

    func reload() {
        if let failure {
            load(failure.url)
        } else if view.reload() == nil {
            load(url)
        }
    }

    /// Opaque WebKit state: back-forward entries and scroll positions.
    var session: Data? {
        // A page that has not started yet still owes this state to its tab.
        if case .session(let state, _) = source { return state }
        return view.backForwardList.currentItem == nil ? nil : view.interactionState as? Data
    }

    private func moved() {
        context.host?.pageLeft(self)
        visit = UUID()
        place = (0, "")
        context.host?.pageCommitted(self)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        automationEnded?()
        context.host?.pageLeft(self)
        for prompt in prompts { prompt.answer(.cancel) }
        prompts = []
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.configuration.userContentController.removeAllScriptMessageHandlers()
        view.removeFromSuperview()
    }

    // MARK: Page script

    private func call(_ body: String, _ arguments: [String: Any] = [:]) async -> Any? {
        try? await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: PageScript.world)
    }

    func find(_ text: String, step: Int = 0) async {
        guard !text.isEmpty else { return await endFind() }
        let reply = await call("return ichor.find(text, step)", ["text": text, "step": step])
        if let reply = reply as? [String: Any], let count = reply["count"] as? Int {
            finder = FindResult(count: count, current: reply["current"] as? Int ?? 0, capped: reply["capped"] as? Bool ?? false)
        } else {
            // PDFs and older systems have no script search. WebKit still finds text but cannot count it.
            let options = WKFindConfiguration()
            options.backwards = step < 0
            let result = try? await view.find(text, configuration: options)
            finder = FindResult(count: nil, current: result?.matchFound == true ? 1 : 0)
        }
    }

    func endFind() async {
        finder = nil
        _ = await call("ichor.endFind()")
    }

    func position() async -> (fraction: Double, anchor: String) {
        let reply = await call("return ichor.position()") as? [String: Any]
        return (reply?["fraction"] as? Double ?? 0, reply?["anchor"] as? String ?? "")
    }

    @discardableResult
    func reveal(_ text: String, marked: Bool = true) async -> Bool {
        await call("return ichor.reveal(text, mark)", ["text": text, "mark": marked]) as? Bool ?? false
    }

    /// Goes to a place in the page once it has been drawn.
    func arrive(at place: Arrival) {
        guard painted, !loading else { arrival = place; return }
        arrival = nil
        Task {
            switch place {
            case .passage(let text): await reveal(text)
            case .position(let fraction, let anchor):
                let found = anchor.isEmpty ? false : await reveal(anchor, marked: false)
                if !found { await scroll(to: fraction) }
            }
        }
    }

    /// Waits for the page to finish loading.
    func settle() async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while loading || view.url == nil {
            if let failure { throw Message(failure.message) }
            guard ContinuousClock.now < deadline else { throw Message("This page is still loading.") }
            try await Task.sleep(for: .milliseconds(20))
        }
        if let failure { throw Message(failure.message) }
    }

    func scroll(to fraction: Double) async {
        _ = await call("scrollTo({ top: fraction * (document.scrollingElement.scrollHeight - innerHeight), behavior: 'instant' })", ["fraction": fraction])
    }

    private struct RawCapture: Decodable {
        var readable: Bool, sensitive: Bool, pictures: [Capture.Picture], document: PageDocument
    }

    func capture() async throws -> Capture {
        guard let json = await call("return ichor.capture()") as? String else {
            throw Message("This page has no readable content.")
        }
        return try await Task.detached(priority: .utility) {
            guard json.utf8.count <= PageDocument.Limits().bytes * 2,
                  let raw = try? JSONDecoder().decode(RawCapture.self, from: Data(json.utf8))
            else { throw Message("This page is too large to read as a document.") }
            return Capture(readable: raw.readable, sensitive: raw.sensitive, pictures: raw.pictures,
                           document: try PageDocument.validated(raw.document))
        }.value
    }

    // MARK: Resources

    /// Resident memory of this page's own process, when WebKit exposes it. Recency alone decides otherwise.
    var bytes: Int {
        guard view.responds(to: NSSelectorFromString("_webProcessIdentifier")),
              let pid = view.value(forKey: "_webProcessIdentifier") as? Int32, pid > 0 else { return 0 }
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? Int(info.ri_phys_footprint) : 0
    }

    func protections() async -> Set<Protection> {
        var reasons = Set<Protection>()
        if loading { reasons.insert(.loading) }
        if automationGate != nil { reasons.insert(.automating) }
        if !prompts.isEmpty { reasons.insert(.prompting) }
        if activeDownloads > 0 { reasons.insert(.downloading) }
        if view.cameraCaptureState != .none || view.microphoneCaptureState != .none { reasons.insert(.capturing) }
        linked.removeAll { !$0() }
        if !linked.isEmpty { reasons.insert(.linked) }
        // Script may have cleared a field since the last report, as chat boxes do after sending.
        unsaved.page = await call("return ichor.dirty()") as? Bool ?? unsaved.page
        if hasUnsavedText { reasons.insert(.editing) }
        if await view.requestMediaPlaybackState() == .playing { reasons.insert(.playing) }
        return reasons
    }

    /// Asks for a password, card or one-time code right now.
    func asksForSecrets() async -> Bool { await call("return ichor.sensitive()") as? Bool ?? true }

    func picture() async -> CGImage? {
        guard view.bounds.width > 0, failure == nil else { return nil }
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = false
        configuration.snapshotWidth = NSNumber(value: min(1400, view.bounds.width))
        return try? await view.takeSnapshot(configuration: configuration).cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    // MARK: Prompts

    private func ask(_ kind: PagePrompt.Kind, origin: String) async -> PagePrompt.Answer {
        await withCheckedContinuation { continuation in
            prompts.append(PagePrompt(kind, origin: origin) { continuation.resume(returning: $0) })
        }
    }

    func answer(_ prompt: PagePrompt, _ answer: PagePrompt.Answer) {
        prompts.removeAll { $0 === prompt }
        prompt.answer(answer)
    }

    private func name(_ origin: WKSecurityOrigin) -> String {
        origin.host.isEmpty ? "This page" : "\(origin.protocol)://\(origin.host)" + (origin.port == 0 ? "" : ":\(origin.port)")
    }

    private func decide(_ permissions: [SitePermission], origin: WKSecurityOrigin, frame: WKFrameInfo) async -> WKPermissionDecision {
        let site = name(origin)
        // An embedded site asks every time. Remembering it here would grant it on every page that embeds it.
        let embedded = !frame.isMainFrame && site != view.url?.origin
        if !embedded {
            let known = permissions.map { context.answer(site, $0) }
            if known.contains(.deny) { return .deny }
            if known.allSatisfy({ $0 == .allow }) { return .grant }
        }
        switch await ask(.permission(permissions), origin: embedded ? "\(site), embedded in \(view.url?.host ?? "this page")," : site) {
        case .accept: return .grant
        case .remember(let answer):
            if !embedded { for permission in permissions { context.remember(answer, for: site, permission) } }
            return answer == .allow ? .grant : .deny
        default: return .deny
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        _ = await ask(.alert(message), origin: name(frame.securityOrigin))
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        if case .accept = await ask(.confirm(message), origin: name(frame.securityOrigin)) { return true }
        return false
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo) async -> String? {
        if case .text(let text) = await ask(.text(prompt, initial: defaultText ?? ""), origin: name(frame.securityOrigin)) { return text }
        return nil
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let wanted: [SitePermission] = switch type {
        case .camera: [.camera]
        case .microphone: [.microphone]
        default: [.camera, .microphone]
        }
        Task { decisionHandler(await decide(wanted, origin: origin, frame: frame)) }
    }

    @available(macOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        Task { decisionHandler(await decide([.location], origin: origin, frame: frame)) }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        guard let window = view.window else { return nil }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.message = "Choose what to share with \(name(frame.securityOrigin))."
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }

    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        let methods = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM]
        // Certificates always get the system's verdict.
        guard methods.contains(space.authenticationMethod) else { return (.performDefaultHandling, nil) }
        let origin = "\(space.protocol ?? "https")://\(space.host):\(space.port)"
        let answer = await ask(.signIn(realm: space.realm ?? "", failed: challenge.previousFailureCount > 0), origin: origin)
        guard case .credentials(let user, let password) = answer else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(user: user, password: password, persistence: .forSession))
    }

    // MARK: Policy

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return .cancel }
        if action.shouldPerformDownload { return automationGate == nil ? .download : .cancel }
        if action.targetFrame?.isMainFrame == false {
            return url.isWebAddress || ["about", "blob", "data"].contains(scheme) ? .allow : .cancel
        }
        if let automationGate, !automationGate.permits(url) { return .cancel }
        let clicked = action.navigationType == .linkActivated
        if url.isWebAddress {
            if clicked && action.modifierFlags.contains(.option) { return .download }
            if clicked && (action.modifierFlags.contains(.command) || action.buttonNumber == 2) {
                context.host?.page(self, opens: url, inBackground: !action.modifierFlags.contains(.shift))
                return .cancel
            }
            applyPopupPolicy(for: url)
            return .allow
        }
        switch scheme {
        case "about": return .allow
        case "blob": return action.sourceFrame.securityOrigin.host.isEmpty ? .cancel : .allow
        // Web pages can never open local files. A local page may link to another.
        case "file": return location.isFileURL && LocalPage.isLocal(url) ? .allow : .cancel
        case "data", "javascript": return .cancel
        default:
            // Without a click a page may ask once, as meeting links do.
            guard automationGate == nil, clicked || appPrompts == 0, let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return .cancel }
            appPrompts += 1
            let name = FileManager.default.displayName(atPath: app.path)
            if case .accept = await ask(.externalApp(name: name, url: url), origin: view.url?.origin ?? "This page") {
                NSWorkspace.shared.open(url)
            }
            return .cancel
        }
    }

    // WebKit allows windows only from a click or key press, unless the user trusted this site with more.
    private func applyPopupPolicy(for url: URL) {
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically =
            url.origin.map { context.answer($0, .popups) == .allow } ?? false
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let attached = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") == true
        guard attached || !response.canShowMIMEType else { return .allow }
        // A plan has no step that saves files.
        if let automationGate { automationGate.refuse(response.response.url); return .cancel }
        return .download
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        context.host?.page(self, started: download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        context.host?.page(self, started: download)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let automationGate {
            _ = automationGate.permits(action.request.url)
            return nil
        }
        if let url = action.request.url, let scheme = url.scheme, !scheme.isEmpty, !url.isWebAddress, !["about", "blob"].contains(scheme) { return nil }
        if action.navigationType == .linkActivated, action.modifierFlags.contains(.command), let url = action.request.url, url.isWebAddress {
            context.host?.page(self, opens: url, inBackground: !action.modifierFlags.contains(.shift))
            return nil
        }
        return context.host?.page(self, opensWindowWith: configuration)?.view
    }

    func webViewDidClose(_ webView: WKWebView) { context.host?.pageWantsToClose(self) }

    // MARK: Progress

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        failure = nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        context.host?.pageLeft(self)
        visit = UUID()
        place = (0, "")
        pending = nil
        appPrompts = 0
        if let shown = view.url { location = shown }
        painted = false
        unsaved = (false, false)
        finder = nil
        context.host?.pageCommitted(self)
        let current = visit
        Task {
            // A page that never finishes loading still has something to show.
            try? await Task.sleep(for: .seconds(2))
            if current == visit { painted = true }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let current = visit
        Task {
            _ = await call("await new Promise(done => { requestAnimationFrame(() => requestAnimationFrame(done)); setTimeout(done, 300) })")
            guard current == visit else { return }
            painted = true
            if let arrival { arrive(at: arrival) }
        }
        context.host?.pageFinished(self)
    }

    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        webView(view, didFail: navigation, withError: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let code = error as NSError
        pending = nil
        guard (error as? URLError)?.code != .cancelled else { return }
        // The load became a download, or a plug-in such as the PDF viewer took it over.
        if code.domain == "WebKitErrorDomain" && [102, 204].contains(code.code) { return }
        let target = (error as? URLError)?.failingURL ?? location
        failure = (target.isWebAddress ? target : location, error.localizedDescription)
        painted = true
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        unsaved = (false, false)
        context.host?.pageLostProcess(self)
    }

    func stayDown() { failure = (location, "This page stopped working twice in a row.") }
}
