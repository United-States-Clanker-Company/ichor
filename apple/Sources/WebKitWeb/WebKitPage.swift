#if os(iOS)
import Combine
import IchorCore
import UIKit
import WebKit

@MainActor public protocol WebKitHost: AnyObject {
    func pageChanged(_ page: WebKitPage)
    func pageLeft(_ page: WebKitPage)
    func pageCommitted(_ page: WebKitPage)
    func pageFinished(_ page: WebKitPage)
    func pageLostProcess(_ page: WebKitPage)
    /// A main-frame navigation ended at a download, even if policy refuses
    /// the file. The host must retain the page until the transfer settles.
    func pageBecameDownload(_ page: WebKitPage, empty: Bool)
    /// Return a fresh blank tab in the opener's context. WebKit supplies its view configuration.
    func openWindow(from page: WebKitPage) -> WebKitPage?
    func pageWantsToClose(_ page: WebKitPage)
    func page(_ page: WebKitPage, scrolledTo y: CGFloat)
    /// Move the file into the receiving profile before returning. The temporary folder is then removed.
    func page(_ page: WebKitPage, downloaded file: URL)
    func page(_ page: WebKitPage, downloadFailed message: String)
}

public extension WebKitHost {
    func pageLeft(_ page: WebKitPage) {}
    func pageBecameDownload(_ page: WebKitPage, empty: Bool) {}
}

@MainActor public final class WebKitContext: PageContext {
    public private(set) var profile: Profile
    public let isPrivate: Bool
    fileprivate let nativeHistoryGestures: Bool
    let staging: DownloadStaging?
    public weak var host: (any WebKitHost)?
    // A removed workspace can briefly keep its context alive. Only open views
    // must retain persistent stores or WebKit will refuse to delete a profile.
    private let ephemeralStore: WKWebsiteDataStore?
    private var store: WKWebsiteDataStore { ephemeralStore ?? WKWebsiteDataStore(forIdentifier: profile.id) }
    private static let invalidID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    public init(profile: Profile, profileFolder: URL?, nativeHistoryGestures: Bool = true) {
        self.profile = profile
        self.nativeHistoryGestures = nativeHistoryGestures
        isPrivate = profileFolder == nil
        staging = DownloadStaging(in: profileFolder)
        // WebKit raises an Objective-C exception for the all-zero UUID.
        ephemeralStore = isPrivate || profile.id == Self.invalidID ? .nonPersistent() : nil
    }

    public func renameProfile(to name: String) { profile.name = name }

    public func makePage(_ source: PageSource) -> WebKitPage {
        WebKitPage(source, context: self)
    }

    fileprivate func configuration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.allowsInlineMediaPlayback = true
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.inactiveSchedulingPolicy = .suspend
        return configuration
    }

    public func clearWebsiteData(since date: Date = .distantPast) async {
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: date)
    }

    /// Release all views first. WebKit rejects deleting a store still in use.
    public static func deleteWebsiteData(for profileID: UUID) async throws {
        // WebKit's network process can briefly retain a store after its last view goes away.
        guard profileID != invalidID else { return }
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            try Task.checkCancellation()
            guard await WKWebsiteDataStore.allDataStoreIdentifiers.contains(profileID) else { return }
            do {
                try await WKWebsiteDataStore.remove(forIdentifier: profileID)
                return
            } catch {
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(150))
            }
        }
    }
}

@MainActor public final class WebKitPage: NSObject, LivePage {
    public let id = UUID()
    public let context: WebKitContext
    private var surface: WKWebView?
    public var usesNativeHistoryGestures: Bool { context.nativeHistoryGestures && forgotten.isEmpty }

    public var webView: WKWebView { surface ?? attach(context.configuration()) }
    public var view: UIView { webView }
    public var scrollView: UIScrollView { webView.scrollView }

    /// Starts with a request and outlives redirects and its eventual commit.
    /// A visit, by contrast, belongs to the document that actually committed.
    public private(set) var navigationID = UUID()
    public private(set) var visit = UUID()
    /// The committed document's main HTTP response. Nil while provisional,
    /// on failure, or if WebKit restored an entry without a known response.
    public private(set) var responseStatus: Int?
    // A provisional error can cover a different document. Keep that
    // document's title for Back without attributing it to the failed URL.
    public var title: String { url == location ? documentTitle : "" }
    private var documentTitle = ""
    public var supportsArticleCapture: Bool {
        switch contentType {
        case "text/html", "application/xhtml+xml", "text/plain": true
        default: false
        }
    }
    public var isPDF: Bool { contentType == "application/pdf" }
    public var canDownloadPDF: Bool {
        guard isPDF, !context.isPrivate, committedResponse?.directGET == true, responseStatus == 200,
              location.isWebAddress, !webView.isLoading, webView.url == location,
              let item = webView.backForwardList.currentItem, item.url == location else { return false }
        return Self.resource(item.initialURL) == Self.resource(location)
    }
    public func downloadPDF() {
        guard !isClosed else { return }
        guard canDownloadPDF else {
            context.host?.page(self, downloadFailed: "This PDF can’t be downloaded from the current page.")
            return
        }
        downloads.startPDF(at: location)
    }
    private var contentType: String? {
        guard committedVisit, !loading, failure == nil, !isClosed else { return nil }
        return committedResponse?.mimeType
    }
    public private(set) var loading = false
    public private(set) var progress = 0.0
    public private(set) var failure: (url: URL, message: String)?
    public internal(set) var finder: PageFindResult?
    public private(set) var isClosed = false
    /// The host knows when an editor, sheet, Reader or another tab covers
    /// this view, even if it remains attached to a foreground window.
    public var isInteractive = false {
        didSet { if oldValue && !isInteractive { dialogs.cancel() } }
    }
    public var url: URL { failure?.url ?? location }
    public var canGoBack: Bool { canDismissFailure || (forgotten.isEmpty ? webView.canGoBack : backItem != nil) }
    public var canGoForward: Bool { forgotten.isEmpty ? webView.canGoForward : forwardItem != nil }
    public var backURLs: [URL] {
        var urls = webView.backForwardList.backList.filter(keeps).map(\.url)
        if canDismissFailure { urls.append(location) }
        return urls
    }
    public var forwardURLs: [URL] { webView.backForwardList.forwardList.filter(keeps).map(\.url) }
    private var canDismissFailure: Bool {
        failure != nil && webView.backForwardList.currentItem != nil && failure?.url != location && !forgotten.contains(location)
    }

    private var source: PageSource?
    private var location: URL
    private var pending: URL?
    private var navigation: WKNavigation?
    private final class Response {
        let status: Int?
        let mimeType: String?
        let directGET: Bool

        init(status: Int?, mimeType: String?, directGET: Bool) {
            self.status = status
            self.mimeType = mimeType?.lowercased()
            self.directGET = directGET
        }
    }
    private var pendingGET: (url: URL, navigation: WKNavigation?)?
    private var pendingResponse: (url: URL, value: Response)?
    private var committedResponse: Response?
    // A cache hit need not receive a new response. Visits to the same URL
    // can have different statuses and positions. Let WebKit own their lifetime.
    private final class HistoryEntry {
        var response: Response?
        var pendingFraction: Double?
    }
    private let entries = NSMapTable<WKBackForwardListItem, HistoryEntry>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
    private var restoring = false
    private var forgotten = Set<URL>()
    private var displayedItem: WKBackForwardListItem?
    private weak var chosenItem: WKBackForwardListItem?
    private var traversing: URL?
    private let superseded = NSHashTable<WKNavigation>.weakObjects()
    private var committedState: Session?
    public private(set) var committedVisit = false
    private var departingFraction: Double?
    private var containsFormData = false
    var readingPosition: (address: URL, fraction: Double, applying: Bool)?
    private var observations = Set<AnyCancellable>()
    private let edits = PageEdits()
    let downloads = WebDownloads()
    let dialogs = WebDialogs()
    var findRevision = 0
    private(set) var isWindow = false

    fileprivate init(_ source: PageSource, context: WebKitContext) {
        self.source = source
        self.context = context
        switch source {
        case .address(let url), .session(_, let url): location = url
        case .blank: location = URL(string: "about:blank")!
        }
        super.init()
        downloads.page = self
        dialogs.page = self
    }

    // A targeted form or window.open must keep WebKit's original request and
    // window relationship. Reissuing a URL would lose the body and opener.
    func openWindow(with configuration: WKWebViewConfiguration, request: URLRequest) -> WKWebView? {
        guard isInteractive, !isClosed, failure == nil, webView.window?.rootViewController?.presentedViewController == nil,
              let child = context.host?.openWindow(from: self),
              child.context === context, child.surface == nil, case .blank? = child.source else { return nil }
        child.source = nil
        child.isWindow = true
        child.noteRequest(request)
        return child.attach(configuration)
    }

    private func attach(_ configuration: WKWebViewConfiguration) -> WKWebView {
        // The inherited controller belongs to the opener. Each tab must own
        // its own edit handler, including when either tab closes first.
        let content = WKUserContentController()
        configuration.userContentController = content
        content.addUserScript(PageScript.tracker)
        content.add(edits, contentWorld: PageScript.world, name: "edits")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        surface = webView
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = usesNativeHistoryGestures
        scrollView.keyboardDismissMode = .interactive
        observe()
        return webView
    }

    private func nextVisit(committed: Bool = false) {
        dialogs.cancel()
        if committedVisit {
            committedVisit = false
            context.host?.pageLeft(self)
        }
        departingFraction = nil
        visit = UUID()
        committedVisit = committed
    }

    private func observe() {
        // WebKit also reports provisional addresses. Never show an uncommitted
        // domain over a page belonging to a different origin.
        // During same-document Back and Forward, the URL can change before
        // the history entry. Reconcile again when WebKit finishes loading.
        let addresses = webView.publisher(for: \.url, options: [.new]).merge(
            with: webView.publisher(for: \.isLoading, options: [.new]).filter { !$0 }.map { [weak webView] _ in webView?.url }
        ).receive(on: RunLoop.main)
        addresses.sink { [weak self] url in
            guard let self, !isClosed, !loading, let url, url != location, webView.url == url,
                  url.isWebAddress, url.origin == location.origin,
                  webView.backForwardList.currentItem?.url == url else { return }
            guard acceptCurrentItem() else { return }
            let previous = location
            readingPosition = nil
            let samePage = previous.absoluteString.prefix(while: { $0 != "#" }) == url.absoluteString.prefix(while: { $0 != "#" })
            if !samePage {
                navigationID = UUID()
                nextVisit(committed: true)
            }
            location = url
            rememberResponse()
            committedState = interactionState()
            if samePage {
                context.host?.pageChanged(self)
            } else {
                finder = nil
                context.host?.pageCommitted(self)
                context.host?.pageFinished(self)
            }
        }.store(in: &observations)
        webView.publisher(for: \.title, options: [.new]).sink { [weak self] title in
            guard let self, !isClosed, webView.url == location else { return }
            documentTitle = String((title ?? "").prefix(1000))
            context.host?.pageChanged(self)
        }.store(in: &observations)
        webView.publisher(for: \.estimatedProgress, options: [.new]).sink { [weak self] progress in
            guard let self, loading, !isClosed else { return }
            self.progress = progress
            context.host?.pageChanged(self)
        }.store(in: &observations)
        // WebKit owns the scroll view's delegate. Observe it instead of replacing that delegate.
        scrollView.publisher(for: \.contentOffset, options: [.new]).sink { [weak self] offset in
            guard let self, !isClosed, scrollView.window != nil,
                  scrollView.isDragging || scrollView.isDecelerating else { return }
            readingPosition = nil
            // Rubber-band motion at either edge is not a reversal of the user's scroll.
            let y = min(scrollRange, max(0, offset.y + scrollView.adjustedContentInset.top))
            context.host?.page(self, scrolledTo: y)
        }.store(in: &observations)
        scrollView.publisher(for: \.contentSize, options: [.new]).sink { [weak self] _ in
            self?.restorePosition()
        }.store(in: &observations)
    }

    public func scroll(to fraction: Double) {
        guard !isClosed, fraction.isFinite else { return }
        let value = min(1, max(0, fraction))
        // Leaving Reader can immediately navigate away. Set the offset now
        // for Back, but also handle a live article whose layout arrives later.
        readingPosition = value > 0 && committedVisit && !loading && failure == nil
            ? (location, value, false) : nil
        setReadingFraction(value)
        restorePosition()
    }

    // Even if interactionState was withheld (e.g. a form submission),
    // a fresh address load can restore a position without any form data.
    public func prepareScrollRestore(_ fraction: Double, at address: URL) -> Bool {
        guard case .address(let initial) = source, address == initial, address.isWebAddress,
              fraction > 0, fraction <= 1, !isClosed else { return false }
        readingPosition = (address, fraction, false)
        return true
    }

    // Wait for the destination's first scrollable layout.
    private func restorePosition() {
        guard let position = readingPosition, !position.applying, committedVisit, !loading,
              location == position.address, scrollRange > 0,
              scrollView.contentSize.height > scrollView.bounds.height else { return }
        readingPosition?.applying = true
        let visit = self.visit, request = navigationID
        // A restored interactionState can reset a native-only offset. Align
        // the DOM too, using the actual unobscured viewport in CSS pixels.
        // innerHeight varies near the toolbar as the page scrolls.
        let initialSize = scrollView.contentSize
        let height = scrollView.bounds.inset(by: scrollView.adjustedContentInset).height
        webView.callAsyncJavaScript("""
            const root = document.scrollingElement
            if (root && document.URL === address) {
                const scale = visualViewport.scale
                const extent = Math.max(0, root.scrollHeight - height / scale)
                scrollTo({top: fraction * extent, behavior: 'instant'})
                return root.scrollHeight * scale
            }
            """, arguments: ["fraction": position.fraction, "address": position.address.absoluteString, "height": height],
            in: nil, in: PageScript.world) { [weak self] result in
            guard let self, !isClosed, self.visit == visit, navigationID == request,
                  readingPosition?.address == position.address, readingPosition?.fraction == position.fraction else { return }
            // didFinish can precede the first scaled layout. Never consume
            // the request on a temporary size or on the toolbar inset alone.
            if case .success(let value) = result, let measured = value as? Double,
               measured <= scrollView.bounds.height + 1 || abs(measured - scrollView.contentSize.height) > 1 {
                readingPosition?.applying = false
                if initialSize != scrollView.contentSize { restorePosition() }
                return
            }
            setReadingFraction(position.fraction)
            readingPosition = nil
        }
    }

    // Only WebKit interprets interactionState. Bind it to the profile and address
    // so a mismatched record falls back to a normal load.
    private struct Session: Codable {
        let profile: UUID
        let address: URL
        let state: Data
        var fraction: Double?
        let urls: [URL]?
        let redirectSources: [URL]?

        static func decode(_ data: Data) -> Session? {
            guard data.count <= 5 << 20,
                  let saved = try? PropertyListDecoder().decode(Self.self, from: data),
                  saved.address.isWebAddress, !saved.state.isEmpty, saved.state.count <= 4 << 20,
                  saved.fraction.map({ (0...1).contains($0) }) ?? true else { return nil }
            if let urls = saved.urls, !urls.contains(saved.address) || !urls.allSatisfy(\.isWebAddress) { return nil }
            if let sources = saved.redirectSources, !sources.allSatisfy(\.isWebAddress) { return nil }
            return saved
        }
    }

    public nonisolated static func sessionURLs(_ state: Data) -> [URL]? {
        // Older sessions only listed final addresses. They can open in an
        // unrestricted profile but cannot prove that a deleted origin is absent.
        guard let saved = Session.decode(state), let urls = saved.urls, let sources = saved.redirectSources else { return nil }
        return urls + sources
    }

    public nonisolated static func sessionScroll(_ state: Data, at address: URL, in profile: UUID) -> Double? {
        guard let saved = Session.decode(state), saved.profile == profile, saved.address == address else { return nil }
        return saved.fraction
    }

    private func savedSession(_ data: Data) -> Session? {
        guard forgotten.isEmpty, !context.isPrivate, let saved = Session.decode(data),
              saved.profile == context.profile.id, saved.address == location else { return nil }
        return saved
    }

    // WebKit's opaque interactionState can contain form values and POST
    // bodies anywhere in the back-forward list. Leave URL history to the tab
    // instead of persisting a session that may replay a submission.
    func noteRequest(_ request: URLRequest, action: WKNavigationAction? = nil) {
        pendingGET = nil
        if request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
           let url = request.url, url.isWebAddress {
            #if compiler(>=6.4)
            if #available(iOS 27.0, *), let action {
                if let owner = action.mainFrameNavigation { pendingGET = (url, owner) }
                return
            }
            #endif
            // Older WebKit cannot tie the action to a specific navigation.
            if !containsFormData { pendingGET = (url, nil) }
            return
        }
        guard let method = request.httpMethod, !["GET", "HEAD"].contains(method.uppercased()) else { return }
        containsFormData = true
        committedState = nil
    }

    private static func resource(_ url: URL) -> Substring {
        url.absoluteString.prefix { $0 != "#" }
    }

    private func owns(_ response: WKNavigationResponse) -> Bool {
        guard response.isForMainFrame, let navigation, loading, let url = response.response.url else { return false }
        #if compiler(>=6.4)
        if #available(iOS 27.0, *), let request = response.mainFrameNavigation { return request === navigation }
        #endif
        // Older delegates provide no navigation object. Reject an obsolete
        // response when a newer programmatic load or redirect has a known URL.
        guard let pending else { return true }
        return Self.resource(url) == Self.resource(pending)
    }

    func noteResponse(_ response: WKNavigationResponse) {
        guard owns(response), let http = response.response as? HTTPURLResponse, let address = http.url else { return }
        let direct = pendingGET.map {
            ($0.navigation == nil || $0.navigation === navigation) && Self.resource($0.url) == Self.resource(address)
        } ?? false
        pendingGET = nil
        pendingResponse = (address, Response(status: http.statusCode, mimeType: http.mimeType, directGET: direct))
    }

    func decideDownload(for response: WKNavigationResponse) -> Bool {
        guard owns(response) else { return false }
        return handOffDownload()
    }

    func decideDownload(for action: WKNavigationAction) -> Bool {
        // A download attribute can start a separate transfer without loading
        // this frame. It must not consume the pending navigation's arrival.
        guard action.targetFrame?.isMainFrame == true, !loading else { return downloads.allowDownload() }
        return handOffDownload()
    }

    private func handOffDownload() -> Bool {
        let request = navigationID
        context.host?.pageBecameDownload(self, empty: !committedVisit)
        return !isClosed && request == navigationID && downloads.allowDownload()
    }

    private func commitResponse() {
        if let response = pendingResponse {
            // The fragment is local to the browser, absent from HTTP requests.
            committedResponse = Self.resource(location) == Self.resource(response.url) ? response.value : nil
        } else if let item = webView.backForwardList.currentItem, item.url == location {
            committedResponse = entries.object(forKey: item)?.response
        } else {
            committedResponse = nil
        }
        pendingResponse = nil
        responseStatus = committedResponse?.status
        rememberResponse()
    }

    private func entry(for item: WKBackForwardListItem) -> HistoryEntry {
        if let existing = entries.object(forKey: item) { return existing }
        let entry = HistoryEntry()
        entries.setObject(entry, forKey: item)
        return entry
    }

    private func rememberResponse() {
        guard let item = webView.backForwardList.currentItem, item.url == location else { return }
        displayedItem = item
        if let committedResponse { entry(for: item).response = committedResponse }
    }

    public var bytes: Int {
        if case .session(let data, _) = source { return data.count }
        return committedState?.state.count ?? 0
    }

    public var lastPosition: (fraction: Double, anchor: String)? {
        (departingFraction ?? readingPosition?.fraction ?? readingFraction, "")
    }

    private func interactionState() -> Session? {
        guard forgotten.isEmpty, !context.isPrivate, !containsFormData, !edits.dirty,
              location.isWebAddress, webView.url == location, webView.backForwardList.currentItem?.url == location,
              let data = webView.interactionState as? Data, !data.isEmpty, data.count <= 4 << 20 else { return nil }
        // Store the list from the same instant as the interaction state. Its
        // private binary representation cannot be searched for forgotten URLs.
        return Session(profile: context.profile.id, address: location, state: data, fraction: nil,
                       urls: backURLs + [location] + forwardURLs, redirectSources: redirectSources)
    }

    public var session: Data? {
        guard forgotten.isEmpty, !context.isPrivate, !isClosed, !containsFormData, !edits.dirty else { return nil }
        if case .session(let data, _) = source {
            return savedSession(data) == nil ? nil : data
        }
        // A download can finish while interactionState still points at the attachment.
        // Restoring those provisional bytes repeats the transfer on the next launch.
        let current = loading || webView.isLoading ? nil : interactionState()
        guard location.isWebAddress, failure == nil, var saved = current ?? committedState, saved.address == location else { return nil }
        saved.fraction = lastPosition?.fraction
        guard let data = try? PropertyListEncoder().encode(saved), data.count <= 5 << 20 else { return nil }
        return data
    }

    public func start() {
        guard let source, !isClosed else { return }
        self.source = nil
        switch source {
        case .blank: return
        case .address(let url):
            guard url.isWebAddress else { return }
            begin(webView.load(URLRequest(url: url)), pending: url, preservingPosition: true)
        case .session(let data, let url):
            if let restored = savedSession(data) {
                webView.interactionState = restored.state
                if webView.backForwardList.currentItem?.url == url {
                    restoring = true
                    navigationID = UUID()
                    committedState = restored
                    if let fraction = restored.fraction, fraction > 0 { readingPosition = (url, fraction, false) }
                    loading = true
                    return
                }
            }
            load(url)
        }
    }

    public func load(_ target: URL) {
        guard !isClosed, target.isWebAddress else { return }
        source = nil
        if webView.backForwardList.currentItem == nil { location = target }
        begin(webView.load(URLRequest(url: target)), pending: target)
    }

    @discardableResult public func back() -> Bool {
        guard !isClosed else { return false }
        if canDismissFailure {
            failure = nil
            responseStatus = committedResponse?.status
            context.host?.pageChanged(self)
            return true
        }
        // Same-document history changes publish a URL without necessarily
        // starting a provisional navigation. Only the delegate starts loading.
        guard canGoBack else { return false }
        dialogs.cancel()
        if forgotten.isEmpty { webView.goBack() }
        else if let backItem { traverse(to: backItem) }
        return true
    }

    @discardableResult public func forward() -> Bool {
        guard !isClosed, canGoForward else { return false }
        dialogs.cancel()
        if forgotten.isEmpty { webView.goForward() }
        else if let forwardItem { traverse(to: forwardItem) }
        return true
    }

    public func reload() {
        guard !isClosed else { return }
        if let failure { load(failure.url) }
        else if !begin(webView.reload(), pending: location) { load(location) }
    }

    @discardableResult private func begin(_ next: WKNavigation?, pending: URL? = nil, preservingPosition: Bool = false) -> Bool {
        guard let next, !superseded.contains(next) else { return false }
        if let navigation, navigation !== next { superseded.add(navigation) }
        chosenItem = nil
        if !restoring || pending != nil { navigationID = UUID() }
        restoring = false
        if edits.dirty {
            containsFormData = true
            committedState = nil
        }
        // The old page remains visible while a request is provisional. A
        // stop, attachment or provisional failure can return to it without
        // another commit. Keep its recorder and capture the outgoing position
        // before WebKit resets the scroll view for a successful replacement.
        if committedVisit, departingFraction == nil {
            departingFraction = readingPosition?.fraction ?? readingFraction
            // A link in Reader can leave before the web process has recorded
            // the scroll. Keep only that unfinished handoff for a later Back.
            if let displayedItem, displayedItem.url == location {
                entry(for: displayedItem).pendingFraction = readingPosition?.fraction
            }
        }
        dialogs.cancel()
        findRevision &+= 1
        self.pending = pending
        pendingResponse = nil
        responseStatus = nil
        navigation = next
        if !preservingPosition && (pending != nil || !loading) { readingPosition = nil }
        failure = nil
        loading = true
        progress = 0
        finder = nil
        context.host?.pageChanged(self)
        return true
    }

    private func finish() {
        restoring = false
        departingFraction = nil
        pendingGET = nil
        traversing = nil
        pending = nil
        pendingResponse = nil
        responseStatus = failure == nil ? committedResponse?.status : nil
        navigation = nil
        loading = false
        progress = failure == nil ? 1 : 0
        if failure != nil { readingPosition = nil }
        restorePosition()
        context.host?.pageChanged(self)
    }

    public func stopLoading() {
        guard !isClosed else { return }
        dialogs.cancel()
        guard loading || webView.isLoading else { return }
        if let navigation { superseded.add(navigation) }
        navigation = nil
        readingPosition = nil
        webView.stopLoading()
        finish()
    }

    public func stayDown() {
        failure = (location, "This page stopped working twice in a row.")
        finish()
    }

    public func close() {
        guard !isClosed else { return }
        isClosed = true
        isInteractive = false
        nextVisit()
        committedState = nil
        pendingGET = nil
        readingPosition = nil
        pendingResponse = nil
        responseStatus = nil
        committedResponse = nil
        entries.removeAllObjects()
        source = nil
        navigation = nil
        observations.removeAll()
        displayedItem = nil
        chosenItem = nil
        forgotten.removeAll()
        downloads.cancelAll()
        guard let webView = surface else { return }
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.stopLoading()
        webView.removeFromSuperview()
    }

    private var immediateProtections: Set<Protection> {
        var result = Set<Protection>()
        if loading { result.insert(.loading) }
        if edits.dirty { result.insert(.editing) }
        if dialogs.presenting { result.insert(.prompting) }
        if downloads.active { result.insert(.downloading) }
        if webView.cameraCaptureState != .none || webView.microphoneCaptureState != .none {
            result.insert(.capturing)
        }
        return result
    }

    public func protections() async -> Set<Protection> {
        guard !isClosed else { return [] }
        // A pending JS dialog may block a media query. Other protections
        // already rule out suspension and can change while WebKit answers.
        let current = immediateProtections
        guard current.isEmpty else { return current }
        let playing = await webView.requestMediaPlaybackState() == .playing
        guard !isClosed else { return [] }
        var result = immediateProtections
        if playing { result.insert(.playing) }
        return result
    }
}

extension WebKitPage {
    private var historyItems: [WKBackForwardListItem] {
        let list = webView.backForwardList
        return list.backList + [list.currentItem].compactMap { $0 } + list.forwardList
    }

    private var redirectSources: [URL] {
        historyItems.compactMap { item in
            guard item.initialURL != item.url, keeps(item) else { return nil }
            return item.initialURL
        }
    }

    public var historyURLs: Set<URL> {
        Set(backURLs + [url] + forwardURLs + redirectSources)
    }

    /// WKBackForwardList is read-only. Keep the current document and unsent
    /// edits, but stop WebKit from previewing or serializing the old branch.
    /// BrowserTab can rebuild the remaining URL history on suspension.
    public func forgetHistory(containing urls: Set<URL>) {
        guard !isClosed, !urls.isEmpty else { return }
        forgotten.formUnion(urls)
        committedState = nil
        if case .session(_, let address) = source { source = .address(address) }
        guard let surface else { return }
        surface.allowsBackForwardNavigationGestures = false
        if let traversing, blocksTraversal(to: traversing) { stopLoading() }
        displayedItem = surface.backForwardList.currentItem
    }

    private func keeps(_ item: WKBackForwardListItem) -> Bool {
        !forgotten.contains(item.url) && !forgotten.contains(item.initialURL)
    }

    private var backItem: WKBackForwardListItem? {
        webView.backForwardList.backList.last(where: keeps)
    }

    private var forwardItem: WKBackForwardListItem? {
        webView.backForwardList.forwardList.first(where: keeps)
    }

    private func traverse(to item: WKBackForwardListItem) {
        chosenItem = item
        webView.go(to: item)
    }

    private func blocksTraversal(to url: URL) -> Bool {
        guard !forgotten.isEmpty else { return false }
        if forgotten.contains(url) { return true }
        // The delegate can report the final URL instead of its forgotten
        // redirect source. Distinguish a direct visit to the same destination.
        if let chosenItem, chosenItem.url == url, keeps(chosenItem) { return false }
        // WebKit may already have moved the requested item to currentItem
        // before asking its navigation delegate about a script traversal.
        if let current = webView.backForwardList.currentItem, current !== displayedItem, current.url == url {
            return !keeps(current)
        }
        return historyItems.contains { $0.url == url && !keeps($0) }
    }

    /// Native actions include JavaScript traversal, even with gestures off.
    func permitsTraversal(to url: URL) -> Bool {
        defer { chosenItem = nil }
        guard !blocksTraversal(to: url) else { return false }
        traversing = url
        return true
    }

    /// A same-document pop can change the URL without a policy callback.
    /// Return to the displayed item without publishing a forgotten visit.
    private func acceptCurrentItem() -> Bool {
        traversing = nil
        chosenItem = nil
        guard !forgotten.isEmpty, let item = webView.backForwardList.currentItem else { return true }
        if !keeps(item), let displayedItem, displayedItem !== item {
            webView.go(to: displayedItem)
            return false
        }
        displayedItem = item
        return true
    }
}

extension WebKitPage: WKNavigationDelegate {
    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard !isClosed, let navigation, !superseded.contains(navigation) else { return }
        if navigation !== self.navigation { begin(navigation) }
    }

    public func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard !isClosed, let navigation, navigation === self.navigation,
              let target = webView.url, target.isWebAddress else { return }
        pending = target
        pendingGET = nil
        readingPosition = nil
        pendingResponse = nil
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !isClosed, let navigation, navigation === self.navigation, let url = webView.url, url.isWebAddress else { return }
        traversing = nil
        if let item = webView.backForwardList.currentItem, item !== displayedItem, item.url == url,
           let entry = entries.object(forKey: item), let fraction = entry.pendingFraction {
            readingPosition = (url, fraction, false)
            entry.pendingFraction = nil
        }
        displayedItem = webView.backForwardList.currentItem
        nextVisit(committed: true)
        pending = nil
        location = url
        commitResponse()
        if readingPosition?.address != url { readingPosition = nil }
        committedState = nil
        documentTitle = ""
        edits.reset()
        finder = nil
        context.host?.pageCommitted(self)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !isClosed, let navigation, navigation === self.navigation else { return }
        if let url = webView.url, url.isWebAddress, webView.backForwardList.currentItem?.url == url { location = url }
        if readingPosition?.address != location { readingPosition = nil }
        rememberResponse()
        documentTitle = String((webView.title ?? "").prefix(1000))
        committedState = interactionState()
        let completed = visit, request = navigationID
        finish()
        // WebKit can publish the title immediately after didFinish.
        Task { [weak self] in
            guard let self, !isClosed, !loading, visit == completed, navigationID == request else { return }
            context.host?.pageFinished(self)
            // A history restoration need not have a response callback.
            // Ask only for the live document's type. Never infer its HTTP
            // method or status from DOM content or the filename.
            guard committedResponse?.mimeType == nil, committedVisit, !isClosed,
                  let type = try? await webView.callAsyncJavaScript("return document.contentType",
                      arguments: [:], in: nil, contentWorld: PageScript.world) as? String,
                  !isClosed, !loading, visit == completed, navigationID == request,
                  webView.url == location, failure == nil else { return }
            committedResponse = Response(status: responseStatus, mimeType: type, directGET: false)
            rememberResponse()
            context.host?.pageChanged(self)
        }
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !isClosed, let navigation, navigation === self.navigation else { return }
        let code = error as NSError
        let cancelled = (error as? URLError)?.code == .cancelled
        let handled = code.domain == "WebKitErrorDomain" && [102, 204].contains(code.code)
        if !cancelled && !handled {
            let target = (error as? URLError)?.failingURL ?? pending ?? location
            failure = (target.isWebAddress ? target : location, error.localizedDescription)
        }
        finish()
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !isClosed else { return }
        if let navigation { superseded.add(navigation) }
        navigation = nil
        nextVisit()
        pendingGET = nil
        pendingResponse = nil
        responseStatus = nil
        committedResponse = nil
        context.host?.pageLostProcess(self)
    }
}
#endif
