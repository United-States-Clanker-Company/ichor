import IchorCore
import IchorMetal
import IchorReader
import IchorUI
import UIKit

extension UIView {
    // Freeform iPad windows can place the close, minimize and zoom
    // controls over the leading corner of the ordinary safe area.
    var browserInsets: UIEdgeInsets {
        if #available(iOS 26.0, *) {
            return edgeInsets(for: .safeArea(cornerAdaptation: .vertical))
        }
        return safeAreaInsets
    }
}

final class BrowserController: UIViewController {
    var search: SearchController? { didSet { UIMenuSystem.main.setNeedsRebuild() } }
    var finder: FindBar? { didSet { UIMenuSystem.main.setNeedsRebuild() } }
    var findJob: Task<Void, Never>?
    var sharedLinks: [ShareInbox.Link] = []
    var seenLinks: Set<UUID> = []
    var inboxRead: Task<Void, Never>?
    var gestureOrigin: (tab: UUID, visit: UUID?)?
    weak var gestureSurface: UIView?
    private var marker: (reader: UUID, block: String)?
    private var unmark: Task<Void, Never>?
    private var lastVisit: UUID?
    private var lastTabID: UUID?
    private var recent: Task<Void, Never>?
    private weak var recentContext: MobileContext?
    private(set) var regular = MobileBrowser.restore()
    var privateBrowser: MobileBrowser?
    private var usingPrivate = false
    private var sidebar: BrowserPanel?
    private var hidesSidebar = false
    private var isWide: Bool {
        traitCollection.userInterfaceIdiom == .pad && view.bounds.width >= 780 &&
            traitCollection.horizontalSizeClass == .regular
    }
    var browser: MobileBrowser { usingPrivate ? privateBrowser ?? regular : regular }
    let body = UIView()
    let start = StartPage(frame: .zero)
    let document = DocumentView(frame: .zero)
    let notice = PageNotice(frame: .zero)
    let confirmation = Confirmation(frame: .zero)
    let toolbar = Toolbar(frame: .zero)
    let loading = UIActivityIndicatorView(style: .medium)
    weak var liveView: UIView?
    var visibleLiveView: UIView? {
        guard let liveView, liveView.superview === body, !liveView.isHidden else { return nil }
        return liveView
    }
    private weak var lastPage: MobilePage?
    private weak var interactivePage: MobilePage?
    weak var pageDialog: UIAlertController?
    // Keep the displayed identity until the next refresh. A tab can drop
    // its last reference before the controller removes the Reader surface.
    private var lastReader: ReaderPage?
    private var lastScroll: CGFloat = 0
    private var pendingUpdate = false
    private var lastSize = CGSize.zero
    private var lastScale: CGFloat = 0
    private var showingStart = false
    private var readerViewport = (CGSize.zero, CGFloat.zero, 0)
    private var layingOut: Task<Void, Never>?
    var toolbarHeight: CGFloat { finder == nil ? 74 + body.safeAreaInsets.bottom : 0 }
    var contentFrame: CGRect {
        var insets = body.browserInsets
        // The toolbar floats over the page. Find, including its keyboard,
        // defines the bottom of the viewport for all three page surfaces.
        if let finder, finder.frame.minY > insets.top {
            insets.bottom = max(0, body.bounds.height - finder.frame.minY)
        } else { insets.bottom = 0 }
        return body.bounds.inset(by: insets)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.025, green: 0.034, blue: 0.046, alpha: 1)
        view.addSubview(body)
        for item in [start, document, notice, loading, toolbar, confirmation] { body.addSubview(item) }
        notice.isHidden = true
        document.isHidden = true
        start.address = { [weak self] in self?.enterAddress() }
        start.select = { [weak self] url in self?.browser.resume(url) }
        document.shareSelectedText = { [weak self] text, rect in
            guard let self else { return }
            share(text, from: document, rect: rect)
        }
        document.onScroll = { [weak self] y in
            guard let self else { return }
            let tab = browser.selected
            if let reader = tab.reader {
                reader.scrollY = y
                reader.updatePosition(viewportHeight: max(1, contentFrame.height - toolbarHeight))
                browser.recordPosition(of: tab)
            } else if let page = tab.web { scrolledDocument(y, page: page) }
            if document.scroll.isDragging || document.scroll.isDecelerating { scrollChanged(y) }
        }
        toolbar.address.action = { [weak self] in
            guard let self else { return }
            if toolbar.collapsed { collapse(false) } else { enterAddress() }
        }
        toolbar.back.action = { [weak self] in self?.goBack() }
        toolbar.reader.action = { [weak self] in self?.readerAction() }
        toolbar.actions.action = { [weak self] in self?.showPanel(.actions) }
        toolbar.library.action = { [weak self] in self?.showPanel(.saved) }
        toolbar.tabs.action = { [weak self] in self?.showTabs() }
        toolbar.add.action = { [weak self] in self?.browser.newTab() }
        notice.retry.action = { [weak self] in
            guard let self else { return }
            if browser.selected.reader != nil, browser.selected.web != nil { browser.toggleReader() }
            else { navigate { $0.reload() } }
        }
        installGestures()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (host: BrowserController, _: UITraitCollection) in host.scheduleUpdate()
        }
        regular.acceptedLink = { [weak self] link in await self?.removeLink(link) }
        attach()
    }

    override var keyCommands: [UIKeyCommand]? { browserCommands }
    override var canBecomeFirstResponder: Bool { search == nil && finder == nil && presentedViewController == nil }

    // iPadOS owns Command-W in the File menu. Handle the standard
    // action so a hardware shortcut and the menu close the same tab.
    @available(iOS 26.0, *)
    override func performClose(_ sender: Any?) {
        guard presentedViewController == nil else { return }
        if let search { search.close(); return }
        if let finder { finder.end?(); return }
        browser.closeTab(browser.selected)
    }

    override func validate(_ command: UICommand) {
        super.validate(command)
        if #available(iOS 26.0, *), command.action == #selector(performClose(_:)) {
            command.repeatBehavior = .nonRepeatable
            command.title = search != nil ? "Close Search" : finder != nil ? "Close Find" : "Close Tab"
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        if let search { search.close(); return true }
        if let finder { finder.end?(); return true }
        guard browser.selected.canGoBack else { return false }
        goBack()
        return true
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        Etching.releaseIfHidden()
        Task {
            await regular.sweep(.critical)
            await privateBrowser?.sweep(.critical)
        }
    }

    func goBack() {
        if browser.selected.reader != nil, browser.selected.web != nil { browser.toggleReader() }
        else { navigate { $0.back() } }
    }

    func readerAction() {
        let tab = browser.selected
        if let reader = tab.reader {
            if case .saved = reader.origin { browser.openLivePage() }
            else { showPanel(.reading) }
        } else if !tab.isDownloadOnly, tab.web?.supportsArticleCapture == true { browser.toggleReader() }
    }

    func attach() {
        if browser.isPrivate {
            browser.onLastPrivateTab = { [weak self, weak session = browser] in
                guard let self, let session, session === privateBrowser || session === regular else { return }
                if browser === session, let panel = presentedViewController as? BrowserPanel {
                    panel.finish { [weak self, weak session] in
                        guard let self, let session, self.browser === session else { return }
                        endPrivateSession()
                    }
                } else { endPrivateSession() }
            }
        }
        browser.offerSaved = { [weak self] copy, passage in
            guard let self, canPrompt else { return }
            let context = browser.workspace.context
            let alert = UIAlertController(title: "Passage unavailable", message: "The live page has changed or couldn’t load. A saved copy contains this passage.", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Stay here", style: .cancel))
            alert.addAction(UIAlertAction(title: "Read saved copy", style: .default) { [weak self] _ in
                guard let self, browser.workspace.context === context else { return }
                browser.openSnapshot(copy, passage: passage)
            })
            present(alert, animated: true)
        }
        browser.markPassage = { [weak self] reader, id in
            self?.marker = (reader.id, id)
            self?.scheduleUpdate()
        }
        browser.onChange = { [weak self] in self?.scheduleUpdate() }
        browser.confirmation = { [weak self] in self?.confirmation.show($0) }
        browser.didScroll = { [weak self] in self?.scrollChanged($0) }
        scheduleUpdate()
    }

    func navigate(_ change: (Tab) -> Void) {
        change(browser.selected)
        browser.saveLater()
        scheduleUpdate()
        // Going back to Start detaches the live surface immediately. Submit
        // its replacement before UIKit commits the empty content area.
        if !showingStart && browser.selected.url == nil {
            applyUpdate()
            start.layoutIfNeeded()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = layoutSidebar()
        body.frame = CGRect(x: width, y: 0, width: view.bounds.width - width, height: view.bounds.height)
        if contentFrame.size != lastSize { cancelPageSwipe() }
        if start.transform.isIdentity { start.frame = body.bounds }
        if document.transform.isIdentity { document.frame = contentFrame }
        if notice.transform.isIdentity { notice.frame = contentFrame }
        loading.center = CGPoint(x: body.bounds.midX, y: body.bounds.midY)
        document.inset = toolbarHeight
        layoutToolbar()
        confirmation.frame = CGRect(x: contentFrame.minX + 18, y: contentFrame.minY + 12,
                                    width: contentFrame.width - 36, height: 49)
        if contentFrame.size != lastSize || lastScale != document.scale {
            lastSize = contentFrame.size
            lastScale = document.scale
            scheduleUpdate()
        }
    }

    private func layoutToolbar() {
        let width = min(580, max(0, contentFrame.width - 24))
        let height: CGFloat = 60
        toolbar.frame = CGRect(x: contentFrame.midX - width / 2, y: body.bounds.height - body.safeAreaInsets.bottom - height - 5,
                               width: width, height: height)
    }

    private func scrollChanged(_ y: CGFloat) {
        let change = y - lastScroll
        if abs(change) > 6 || y < 20 {
            lastScroll = y
            if y < 20 || change < -6 { collapse(false) }
            else if y > 55 && change > 6 { collapse(true) }
        }
    }

    func collapse(_ value: Bool) {
        guard toolbar.collapsed != value, !value || !UIAccessibility.isVoiceOverRunning else { return }
        #if targetEnvironment(simulator)
        Performance.recording?.mark(value ? "contract" : "expand")
        #endif
        toolbar.setCollapsed(value, animated: true)
    }

    func scheduleUpdate() {
        guard !pendingUpdate else { return }
        pendingUpdate = true
        Task { [weak self] in self?.applyUpdate() }
    }

    private func applyUpdate() {
        guard pendingUpdate else { return }
        pendingUpdate = false
        refresh()
    }

    private var foreground: Bool {
        viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive && search == nil && finder == nil
    }

    var canPrompt: Bool { foreground && presentedViewController == nil }

    /// A web view may still be in a window behind the address editor or a
    /// sheet. Only the unobstructed foreground surface may interrupt the user.
    func updateInteraction(covered: Bool = false) {
        let tab = browser.selected
        let active = !covered && foreground && !(presentedViewController is BrowserPanel)
            && !(presentedViewController is UIActivityViewController)
            && tab.reader == nil && tab.web?.failure == nil
        let next = active ? tab.web : nil
        if next !== interactivePage {
            if let previous = interactivePage { setInteraction(on: previous, active: false) }
            interactivePage = next
        }
        if let next { setInteraction(on: next, active: true) }
        browser.revealPassage(on: canPrompt ? next : nil)
    }

    private func refresh() {
        let tab = browser.selected
        sidebar?.updateTabs()
        (presentedViewController as? BrowserPanel)?.updateTabs()
        (presentedViewController as? BrowserPanel)?.refreshInbox()
        let home = tab.url == nil
        let reader = tab.reader
        let page = tab.web
        let surfaceChanged = page !== lastPage || reader !== lastReader || home != showingStart || tab.id != lastTabID
        #if targetEnvironment(simulator)
        // A commit can replace the visit on the existing surface. A second
        // surface event here would cancel the idle sample scheduled by finish.
        if surfaceChanged {
            Performance.recording?.mark(home ? "start" : reader != nil ? "reader" : "live")
        }
        #endif
        let switched = surfaceChanged || page?.visit != lastVisit
        if switched {
            cancelPageSwipe()
            finder?.end?()
            // A direct download returns this tab to Start as it completes.
            // Keep its confirmation visible until timeout or a tab switch.
            if tab.id != lastTabID { confirmation.isHidden = true }
            unmark?.cancel()
            lastTabID = tab.id
            lastVisit = page?.visit
            lastScroll = 0
            toolbar.setCollapsed(false, animated: false)
            layingOut?.cancel()
            readerViewport = (.zero, 0, 0)
            lastReader?.onChange = nil
            document.clearDocument()
            if page == nil || page !== lastPage {
                liveView?.removeFromSuperview()
                liveView = nil
            } else if reader != nil {
                liveView?.endEditing(true)
                liveView?.isHidden = true
            }
            lastPage = page
            lastReader = reader
            showingStart = home
        }
        start.isHidden = !home
        start.motion = browser.settings.animatesStartPage
        start.privateMode = browser.isPrivate
        start.allowsPlayback = home && search == nil && presentedViewController == nil
        if home && (switched || recentContext !== tab.context) { refreshRecent() }
        var domain = tab.url?.host ?? ""
        var saved = false
        if let reader {
            if case .saved = reader.origin {
                saved = true
                domain = URL(string: reader.document.source)?.host ?? ""
            } else if page == nil { domain = reader.document.title }
        }
        toolbar.state = .init(home: home, domain: domain, count: browser.tabs.count, reading: reader != nil,
                              canRead: reader != nil || (!tab.isDownloadOnly && page?.supportsArticleCapture == true),
                              saved: saved, privateMode: browser.isPrivate, back: tab.canGoBack,
                              loading: page?.loading == true ? page?.progress : nil)
        layoutToolbar()
        if reader == nil && (switched || page == nil) { document.isHidden = true }
        notice.isHidden = true
        loading.stopAnimating()
        if let reader {
            showReader(reader, tab: tab)
        } else {
            switch tab.content {
            case .start: break
            case .web(let page):
                if tab.isDownloadOnly {
                    liveView?.removeFromSuperview()
                    loading.startAnimating()
                    break
                }
                // A committed document can fail to fit one viewport and
                // become renderable again on the next resize.
                showLive(page)
                if let failure = page.failure {
                    liveView?.removeFromSuperview()
                    if canPrompt { browser.failedArrival(page) }
                    showError(failure.message)
                }
            case .loading: browser.resolve(tab); loading.startAnimating()
            case .failed(let message): showError(message)
            case .archived, .suspended: loading.startAnimating()
            case .ready: break
            }
        }
        updateInteraction()
        if let message = browser.message, canPrompt {
            browser.message = nil
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
        } else { offerSharedLinks() }
    }

    private func showReader(_ reader: ReaderPage, tab: Tab) {
        document.openLink = { [weak self, weak reader] url in
            guard let self, let reader, browser.selected.reader === reader, url.isWebAddress else { return }
            browser.navigate(url)
        }
        reader.onChange = { [weak self] in self?.scheduleUpdate() }
        if contentFrame.width > 80 {
            let width = contentFrame.width, scale = document.scale
            let size = UIFontMetrics(forTextStyle: .body).scaledValue(for: 18, compatibleWith: traitCollection)
            let zoom = max(75, min(260, Int((size * Double(tab.zoom) / 18).rounded())))
            let height = max(1, contentFrame.height - toolbarHeight)
            let viewport = (CGSize(width: width, height: height), scale, zoom)
            if readerViewport != viewport {
                readerViewport = viewport
                layingOut?.cancel()
                layingOut = Task {
                    #if targetEnvironment(simulator)
                    let start = Performance.recording?.now
                    let revision = reader.layout?.revision
                    #endif
                    await reader.lay(width: width, scale: scale, zoom: zoom, viewportHeight: height)
                    #if targetEnvironment(simulator)
                    if !Task.isCancelled, let start, revision != reader.layout?.revision {
                        Performance.recording?.laidOut(since: start)
                        Performance.recording?.mark("layout")
                    }
                    #endif
                }
            }
        }
        switch reader.surface {
        case .preparing: loading.startAnimating()
        case .failed(let error): showError(error)
        case .bloodletter(_, let scene):
            guard let layout = reader.layout else { return }
            document.isHidden = false
            document.show(scene: scene, session: reader.id, layout: layout, document: reader.document,
                          pieces: reader.pieces, pictures: reader.pictureTextures, y: reader.scrollY)
            document.match = reader.matches.indices.contains(reader.match) ?
                (reader.matches[reader.match].block, reader.matches[reader.match].range) : nil
            if marker?.reader == reader.id {
                document.marked = marker?.block
                marker = nil
                unmark = Task { [weak self, weak reader] in
                    try? await Task.sleep(for: .seconds(4))
                    guard !Task.isCancelled, let self, let reader, browser.selected.reader === reader else { return }
                    document.marked = nil
                }
            }
        }
    }

    private func showError(_ message: String) {
        if !document.isHidden {
            document.clearDocument()
            document.isHidden = true
        }
        notice.retry.accessibilityLabel = browser.selected.reader != nil && browser.selected.web != nil
            ? "Return to website" : "Try again"
        notice.message = message
        notice.isHidden = false
    }

    func enterAddress() {
        guard search == nil, presentedViewController == nil else { return }
        #if targetEnvironment(simulator)
        Performance.recording?.mark("address")
        #endif
        finder?.end?()
        let origin = showingStart ? start.convert(start.entryFrame, to: view) : toolbar.convert(toolbar.address.frame, to: view)
        let search = SearchController(browser: browser)
        self.search = search
        updateInteraction(covered: true)
        body.accessibilityElementsHidden = true
        sidebar?.view.accessibilityElementsHidden = true
        start.allowsPlayback = false
        start.editingAddress = true
        search.onClose = { [weak self] in
            self?.search = nil
            self?.start.editingAddress = false
            self?.body.accessibilityElementsHidden = false
            self?.sidebar?.view.accessibilityElementsHidden = false
            self?.becomeFirstResponder()
            self?.scheduleUpdate()
        }
        search.open(in: self, from: origin)
    }

    func refreshRecent() {
        recent?.cancel()
        let current = browser, context = current.workspace.context
        recentContext = context
        guard !current.isPrivate else { start.recent = []; return }
        start.recent = nil
        recent = Task { [weak self] in
            let entries = (try? await current.memory(of: context)?.recentlyRead()) ?? []
            guard let self, !Task.isCancelled, current === browser, current.workspace.context === context else { return }
            start.recent = entries
        }
    }
}

extension BrowserController {
    func showPanel(_ route: BrowserPanel.Route) {
        guard presentedViewController == nil, search == nil else { return }
        #if targetEnvironment(simulator)
        Performance.recording?.mark("panel")
        #endif
        finder?.end?()
        start.allowsPlayback = false
        body.accessibilityElementsHidden = true
        sidebar?.view.accessibilityElementsHidden = true
        let sheet = BrowserPanel(host: self, route: route)
        updateInteraction(covered: true)
        present(sheet, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    func panelDidClose() {
        body.accessibilityElementsHidden = search != nil
        sidebar?.view.accessibilityElementsHidden = search != nil
        if presentedViewController == nil {
            UIMenuSystem.main.setNeedsRebuild()
            if visibleLiveView == nil { becomeFirstResponder() }
        }
        scheduleUpdate()
    }

    func showTabs() {
        if isWide {
            hidesSidebar.toggle()
            view.setNeedsLayout()
        } else { showPanel(.tabs) }
    }

    private func layoutSidebar() -> CGFloat {
        guard isWide && !hidesSidebar else {
            sidebar?.willMove(toParent: nil)
            sidebar?.view.removeFromSuperview()
            sidebar?.removeFromParent()
            sidebar = nil
            return 0
        }
        let width = min(344, max(284, view.bounds.width * 0.3))
        if sidebar == nil {
            let panel = BrowserPanel(host: self, route: .tabs, embedded: true)
            addChild(panel)
            view.insertSubview(panel.view, belowSubview: body)
            panel.view.accessibilityElementsHidden = search != nil || presentedViewController is BrowserPanel
            panel.didMove(toParent: self)
            sidebar = panel
        }
        sidebar?.view.frame = CGRect(x: 0, y: 0, width: width, height: view.bounds.height)
        return width + 1 / max(1, traitCollection.displayScale)
    }

    private func detach() {
        updateInteraction(covered: true)
        search?.close(animated: false)
        finder?.end?()
        browser.onChange = nil
        browser.didScroll = nil
        browser.confirmation = nil
        browser.offerSaved = nil
        browser.markPassage = nil
        for tab in browser.shown {
            tab.visits.pause(position: tab.reader?.position)
            tab.hide()
        }
        recent?.cancel()
        recentContext = nil
        start.recent = nil
    }

    func switchPrivacy() {
        guard !regular.isPrivate else {
            browser.message = "Your library is unavailable. Reopen Ichor to try again. This session is private."
            return
        }
        detach()
        if !usingPrivate && privateBrowser == nil {
            let session = MobileBrowser()
            session.settings.searchEngine = regular.settings.searchEngine
            session.settings.animatesStartPage = regular.settings.animatesStartPage
            privateBrowser = session
        }
        usingPrivate.toggle()
        browser.refreshVisibility()
        sidebar?.reset()
        attach()
        if !usingPrivate { checkInbox() }
        UIAccessibility.post(notification: .announcement, argument: usingPrivate ? "Private browsing" : "Personal browsing")
    }

    func endPrivateSession() {
        let session: MobileBrowser
        if regular.isPrivate {
            // If the library failed to open, keep the replacement private too.
            session = regular
            detach()
            regular = MobileBrowser()
            sidebar?.reset()
            attach()
            UIAccessibility.post(notification: .announcement, argument: "New private session")
        } else {
            guard let privateBrowser else { return }
            session = privateBrowser
            if usingPrivate { switchPrivacy() }
            self.privateBrowser = nil
        }
        Task { await session.finishPrivateBrowsing() }
    }
}
