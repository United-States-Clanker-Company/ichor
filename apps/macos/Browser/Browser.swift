import AppKit
import BloodletterWeb
import IchorCore
import IchorReader
import IchorUI
import Observation
import UniformTypeIdentifiers

typealias Tab = Browser.Tab
typealias Workspace = Browser.Workspace

extension BrowserTab where Reader == ReaderPage {
    /// Desktop file URLs remain copyable. A saved edition has no external
    /// address until the Reader has resolved its source.
    var desktopAddress: URL? { url?.isFileURL == true ? url : publicAddress }
}

extension EvictionPolicy {
    static func forThisMac(memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> EvictionPolicy {
        EvictionPolicy(maximumBytes: Int(min(memory / 6, 4 << 30)), maximumTabs: memory > 12 << 30 ? 12 : 6, idleLimit: 30 * 60)
    }
}

extension BrowserTab where Frame == IchorReader.Frame {
    func render(width: Int, using renderer: Renderer) async {
        await render(width: width) { page, width in
            let scene = try await renderer.scene(page.bytes, width: width)
            return Frame(page: page, scene: scene)
        }
    }
}

/// One window's worth of browsing: its workspaces, what is visible, and when tabs rest.
@MainActor @Observable final class Browser: BrowserSession<WebContext, ReaderPage, Frame> {
    enum Panel: Equatable { case palette, recall, downloads, workspaces, research }

    let downloads: Downloads
    var profileDownloads: [Downloads.Item] {
        downloads.items.filter { $0.record.profile == workspace.context.profile.id }
    }
    var address = ""
    var focusRequest = 0 { didSet { notifyChange() } }
    var findRequest = 0 { didSet { notifyChange() } }
    var isFinding = false { didSet { notifyChange() } }
    var findText = "" { didSet { notifyChange() } }
    @ObservationIgnored private weak var finding: Tab?
    var panel: Panel? { didSet { notifyChange() } }
    var showsAutomation = false {
        didSet {
            if !showsAutomation { madeAutomation?.cancel() }
            notifyChange()
        }
    }
    let activity: ActivityHistory
    @ObservationIgnored let helper = ProviderHelper(executable: Bundle.main.bundleURL.appending(path: "Contents/MacOS/Bloodletter"))
    var notice: String? { didSet { notifyChange() } }
    @ObservationIgnored var savedOffers: [ContextOffer] = []
    @ObservationIgnored var onRecallChange: (() -> Void)?
    @ObservationIgnored var madeResearch: ResearchSession?
    @ObservationIgnored var madeAutomation: AutomationSession?
    @ObservationIgnored private var pictures: [UUID: Previews] = [:]
    @ObservationIgnored private var maintenance: Task<Void, Never>?
    @ObservationIgnored private var pressureSource: DispatchSourceMemoryPressure?

    init(library: Library? = nil, session: Library.Session? = nil) {
        downloads = Downloads(library: library, records: session?.downloads ?? [])
        activity = ActivityHistory(library: library)
        super.init(library: library, session: session, policy: .forThisMac(), makeContext: WebContext.init)
        downloads.settings = { [weak self] in self?.settings ?? Settings() }
        downloads.onChange = { [weak self] in self?.notifyChange() }
        startSession()
        startMaintenance()
    }

    override func connect(_ context: WebContext) {
        context.host = self
        guard !isPrivate else { return }
        let storage = previews(for: context)
        Task { await storage.prune() }
    }

    override func visibilityChanged() {
        if !shown.contains(where: { $0.url == nil }) { Etching.scheduleRelease() }
        if isFinding && finding !== selected { endFind() }
        syncAddressFromSelected()
    }

    override func profileChanged() {
        if isFinding { endFind() }
        if !findText.isEmpty { findText = "" }
        if message != nil { message = nil }
        if notice != nil { notice = nil }
        madeResearch?.cancel()
        madeResearch = nil
        madeAutomation?.cancel()
        madeAutomation = nil
    }

    override func removed(_ tabs: [UUID], from context: WebContext) {
        let pictures = previews(for: context)
        Task { await pictures.remove(tabs) }
    }

    override func removeData(for profile: Profile) async throws {
        pictures[profile.id] = nil
        invalidateResearch(in: profile)
        for item in downloads.items where item.record.profile == profile.id {
            await downloads.cancel(item)
            downloads.remove(item)
        }
    }

    func syncAddressFromSelected() {
        let tab = selected
        guard let url = tab.desktopAddress else { address = tab.url == nil ? "ichor://start" : ""; return }
        if !url.isFileURL { address = url.absoluteString; return }
        address = Sample.allCases.first { $0.url == url }?.address ?? url.path
    }

    override func wake(_ tab: Tab) {
        guard !isPrivate else { return super.wake(tab) }
        let pictures = previews(for: tab.context), address = tab.url
        if case .suspended(let state) = tab.content {
            tab.wake(at: tab.revision, state: state)
            let awake = tab.revision, navigation = tab.web?.navigationID
            Task {
                guard let picture = await pictures.take(tab.id, at: address), let page = tab.web,
                      tab.revision == awake, page.navigationID == navigation, page.url == address,
                      page.loading, !page.painted else { return }
                tab.setPreview(picture, at: awake)
                self.notifyChange()
            }
            return
        }
        let resting = tab.revision
        Task {
            let picture = await pictures.take(tab.id, at: address)
            let state = try? await archivedState(of: tab)
            guard resting == tab.revision else { return }
            tab.wake(at: resting, state: state)
            if let picture, let page = tab.web, page.url == address, page.loading, !page.painted {
                tab.setPreview(picture, at: tab.revision)
            }
            self.notifyChange()
        }
    }

    func wakeInBackground(_ tab: Tab) async throws -> WebPage {
        let resting = tab.revision
        let state: Data? = if case .suspended(let state) = tab.content { state } else { try await archivedState(of: tab) }
        await pictures[tab.context.profile.id]?.remove([tab.id])
        guard !Task.isCancelled, self.tab(tab.id) === tab, tab.revision == resting else { throw CancellationError() }
        tab.wake(at: resting, state: state, reading: true)
        guard let page = tab.web else { throw Message("This tab could not be read.") }
        page.start()
        try await page.settle()
        guard !Task.isCancelled, tab.web === page else { throw CancellationError() }
        return page
    }

    override var downloadRecords: [DownloadRecord] { downloads.items.map(\.record) }

    override func didForget(downloads ids: [UUID], previews tabs: [UUID], in context: WebContext) async {
        invalidateResearch(in: context.profile)
        if workspace.context === context {
            onRecallChange?()
            if notice != nil { notice = nil }
        }
        let forgotten = Set(ids)
        for item in downloads.items where forgotten.contains(item.id) && item.record.state != .running { downloads.drop(item) }
        await previews(for: context).remove(tabs)
    }

    // MARK: Resting

    private func previews(for context: WebContext) -> Previews {
        if let found = pictures[context.profile.id] { return found }
        var restored: [UUID: URL] = [:]
        for space in workspaces where space.context === context && !isPrivate {
            for tab in space.tabs where tab.isResting && tab.url?.isWebAddress == true { restored[tab.id] = tab.url }
        }
        let made = Previews(folder: library?.folder(for: context.profile.id).appending(path: "Previews"), restoring: restored)
        pictures[context.profile.id] = made
        return made
    }

    override func prepareForSuspension(_ tab: Tab, page: WebPage) async -> Set<Protection> {
        guard !isPrivate else { return [] }
        let visit = page.visit, revision = tab.revision, address = page.url
        let storage = previews(for: tab.context)
        func current() -> Bool {
            !Task.isCancelled && tab.revision == revision && tab.web === page && page.visit == visit
                && tab.lifecycle == .warm && !tab.keptAwake && page.painted && !page.loading && tab.canRemember
                && page.url == address && address.isWebAddress
        }
        if current(), let memory = await memory(of: tab.context), !(await memory.isExcluded(page.url)),
           current(), !(await page.asksForSecrets()), let picture = await page.picture(), current() {
            await storage.save(picture, for: tab.id, at: address)
            let protections = await page.protections()
            if !current() || !protections.isEmpty { await storage.remove([tab.id]) }
            return protections
        } else {
            await storage.remove([tab.id])
        }
        return await page.protections()
    }

    private func startMaintenance() {
        maintenance = Task { [weak self] in
            var round = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self else { return }
                for tab in self.shown {
                    guard let page = tab.web else { continue }
                    tab.stateIsStale = true
                    self.paused(page)
                    self.resumed(page)
                }
                await self.sweep()
                if round == 0 {
                    try? await self.library?.backUp()
                }
                round += 1
            }
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let source = self.pressureSource else { return }
                let level: Pressure = source.data.contains(.critical) ? .critical : .warning
                Task { await self.sweep(level) }
            }
        }
        source.activate()
        pressureSource = source
    }

    func shutDown() async {
        maintenance?.cancel()
        pressureSource?.cancel()
        cancelScheduledSave()
        for tab in workspaces.flatMap(\.tabs) where tab.web != nil { tab.stateIsStale = true }
        for tab in shown { if let page = tab.web { paused(page) } }
        for context in contexts.values { context.persistCookies() }
        await downloads.interruptAll()
        await flushPositions()
        await flush()
        try? await library?.backUp()
    }

    func dispose() async {
        guard isPrivate else { return }
        maintenance?.cancel()
        pressureSource?.cancel()
        for item in downloads.running { await downloads.cancel(item) }
        downloads.clear()
        await discardPrivateSession()
    }

    // MARK: Addresses

    func open(_ url: URL?) {
        guard let url, LocalPage.isLocal(url) || url.isWebAddress else {
            message = "Enter a web address, an absolute path or a local file URL."
            return
        }
        selected.visit(url)
        syncAddressFromSelected()
        saveLater()
        notifyChange()
    }

    func submit() {
        if let sample = Sample.allCases.first(where: { $0.address == address }), let url = sample.url {
            open(url)
            return
        }
        go(address)
    }

    func go(_ text: String, inNewTab: Bool = false) {
        let target: URL?
        switch Address(text) {
        case .start: target = nil
        case .open(let url): target = url
        case .search(let words): target = settings.searchEngine.url(for: words)
        case .invalid: return open(nil)
        }
        if inNewTab { newTab(target) } else if let target { open(target) } else { selected.visit(nil); syncAddressFromSelected(); notifyChange() }
    }

    func openExternal(_ url: URL) {
        if selected.url != nil { newTab() }
        open(url)
    }

    // MARK: Find

    func beginFind() {
        guard selected.web != nil || selected.reader != nil else { return }
        finding = selected
        isFinding = true
        findRequest += 1
    }

    func find(step: Int) {
        guard isFinding, finding === selected else { return }
        let text = findText
        if let reader = selected.reader {
            guard reader.layout != nil else { return }
            reader.find(text, step: step)
            recordPosition(of: selected)
            return
        }
        guard let web = selected.web else { return }
        let visit = web.visit
        Task {
            guard isFinding, finding?.web === web, web.visit == visit, finding?.reader == nil,
                  text == findText else { return }
            await web.find(text, step: step)
        }
    }

    func endFind() {
        // Selection can already point at a different tab by now.
        let tab = finding
        finding = nil
        isFinding = false
        tab?.reader?.endFind()
        if let web = tab?.web, web.finder != nil {
            Task { if finding?.web !== web { await web.endFind() } }
        }
    }

    // MARK: Files

    func chooseFile() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html, .plainText]
        panel.prompt = "Open"
        panel.message = "Choose a local HTML file."
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let url = panel.url { self.open(url) }
        }
    }

    func export() {
        guard let window = NSApp.keyWindow, let frame = selected.frame else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = frame.page.url.deletingPathExtension().lastPathComponent + ".png"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                guard let cg = frame.renderImage() else { throw Message("Couldn’t render the PNG image.") }
                let bitmap = NSBitmapImageRep(cgImage: cg)
                guard let png = bitmap.representation(using: .png, properties: [:]) else {
                    throw Message("Couldn’t create the PNG image.")
                }
                try png.write(to: url, options: .atomic)
            } catch { self.message = error.localizedDescription }
        }
    }
}

extension Browser: PageHost {
    func page(_ page: WebPage, opens url: URL, inBackground: Bool) {
        guard let tab = owner(of: page) else { return }
        newTab(url, after: tab, select: !inBackground)
    }

    func pageWantsToClose(_ page: WebPage) { if let tab = owner(of: page) { close(tab) } }

    func page(_ page: WebPage, startDownload url: URL, transfer: WebDownload?) {
        guard let tab = owner(of: page), contexts[page.context.profile.id] === page.context else { return }
        downloads.start(url: url, from: page, context: page.context, transfer: transfer)
        guard page.extracted == nil, !page.hasHistory, let home = home(of: tab) else { return }
        // The manager now owns the transfer. Never put an attachment URL
        // in a session that will be navigated again at next launch.
        if home.tabs.count > 1, !tab.canGoBack {
            close(tab, remembered: false)
        } else if transfer != nil {
            tab.beganDirectDownload(on: page)
            tab.finishedDirectDownload(on: page)
            if tab === selected { syncAddressFromSelected() }
            saveLater()
            notifyChange()
        }
    }

    func pageLeft(_ page: WebPage) {
        paused(page)
        owner(of: page)?.visits.end()
    }

    func pageCommitted(_ page: WebPage) {
        guard let tab = owner(of: page) else { return }
        began(page, in: tab)
        tab.stateIsStale = true
        if tab === selected { syncAddressFromSelected() }
        saveLater()
        notifyChange()
    }

    func pageFinished(_ page: WebPage) {
        guard let tab = owner(of: page) else { return }
        tab.visits.finished(page)
        if let position = tab.resumeReading(on: page) {
            let visit = page.visit, navigation = page.navigationID
            Task {
                guard tab.web === page, page.visit == visit, page.navigationID == navigation, tab.reader == nil else { return }
                await openReader(in: tab, at: position)
            }
        }
        tab.stateIsStale = true
        if tab === selected { syncAddressFromSelected() }
        saveLater()
        notifyChange()
    }

    func pagePainted(_ page: WebPage) {
        guard let tab = owner(of: page) else { return }
        tab.setPreview(nil, at: tab.revision)
        notifyChange()
    }

    func pageNeedsRender(_ page: WebPage) {
        // A cancelled first load will never signal pagePainted.
        if !page.painted, !page.loading, let tab = owner(of: page), tab.preview != nil {
            tab.setPreview(nil, at: tab.revision)
        }
        notifyChange()
    }
}
