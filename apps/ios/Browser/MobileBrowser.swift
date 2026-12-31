import Foundation
import IchorCore
import IchorReader
import IchorUI

typealias Tab = MobileBrowser.Tab
typealias Workspace = MobileBrowser.Workspace

@MainActor final class MobileBrowser: BrowserSession<MobileContext, ReaderPage, Frame> {
    var didScroll: ((CGFloat) -> Void)?
    var confirmation: ((String) -> Void)?
    var onLastPrivateTab: (() -> Void)?
    enum Arrival {
        case resume
        case reader(fraction: Double, anchor: String?)
        case passage(RecallResult)
        case save(ShareInbox.Link, revision: UUID?)
    }
    private var arrivals: [UUID: (navigation: UUID, intent: Arrival)] = [:]
    private var revealing: Task<Void, Never>?
    private weak var revealingOn: MobilePage?
    private var passages: [UUID: String] = [:]
    var offerSaved: ((SnapshotID, String?) -> Void)?
    var acceptedLink: ((ShareInbox.Link) async -> Void)?
    private var savingLinks: Set<UUID> = []
    var markPassage: ((ReaderPage, String) -> Void)?
    private var pending: [UUID: Task<Void, Never>] = [:]
    private var saves: [UUID: Task<Void, Never>] = [:]

    init(library: Library? = nil, session: Library.Session? = nil) {
        let memory = Int(ProcessInfo.processInfo.physicalMemory)
        let policy = EvictionPolicy(maximumBytes: min(memory / 10, 384 << 20),
                                    maximumTabs: memory >= 6 << 30 ? 6 : 3, idleLimit: 15 * 60)
        super.init(library: library, session: session, policy: policy, makeContext: Self.makeContext)
        startSession()
    }

    static func restore() -> MobileBrowser {
        #if targetEnvironment(simulator)
        Performance.recording?.stage("openingLibrary")
        defer { Performance.recording?.stage("restored") }
        #endif
        do {
            let folder = URL.applicationSupportDirectory.appending(path: "Ichor", directoryHint: .isDirectory)
            let (library, session) = try Library.open(folder)
            for profile in session.profiles {
                DownloadStaging(in: library.folder(for: profile.id))?.discardInterrupted()
            }
            return MobileBrowser(library: library, session: session)
        } catch {
            let temporary = MobileBrowser()
            temporary.message = "Couldn’t open your library. This session is private. \(error.localizedDescription)"
            return temporary
        }
    }

    override func connect(_ context: MobileContext) { context.host = self }
    override func removeData(for profile: Profile) async throws { try await Self.deleteStore(for: profile.id) }

    override func visibilityChanged() {
        if workspaces.reduce(0, { $0 + $1.tabs.count }) > policy.maximumTabs {
            Task { [weak self] in await self?.sweep() }
        }
    }

    override func removed(_ tabs: [UUID], from context: MobileContext) {
        for id in tabs {
            pending.removeValue(forKey: id)?.cancel()
            saves.removeValue(forKey: id)?.cancel()
            arrivals[id] = nil
            passages[id] = nil
        }
    }

    override func prepareForSuspension(_ tab: Tab, page: MobilePage) async -> Set<Protection> {
        if saves[tab.id] != nil { return [.saving] }
        if let arrival = arrivals[tab.id], arrival.navigation == page.navigationID,
           case .passage = arrival.intent { return [.loading] }
        return []
    }

    func pageCommitted(_ page: MobilePage) {
        guard let tab = owner(of: page) else { return }
        if arrivals[tab.id]?.navigation != page.navigationID { arrivals[tab.id] = nil }
        pending.removeValue(forKey: tab.id)?.cancel()
        saves.removeValue(forKey: tab.id)?.cancel()
        tab.reader = nil
        began(page, in: tab)
        tab.stateIsStale = true
        saveLater()
        notifyChange()
    }

    func pageLeft(_ page: MobilePage) {
        paused(page)
        owner(of: page)?.visits.end()
        notifyChange()
    }

    func pageFinished(_ page: MobilePage) {
        guard let tab = owner(of: page) else { return }
        #if targetEnvironment(simulator)
        Performance.recording?.mark("finished")
        #endif
        tab.visits.finished(page)
        if let arrival = arrivals[tab.id], arrival.navigation == page.navigationID {
            arrive(arrival.intent, in: tab, at: page)
        } else if let position = tab.resumeReading(on: page) {
            openReader(in: tab, at: position)
        }
        tab.stateIsStale = true
        saveLater()
        notifyChange()
    }

    func navigate(_ url: URL?) {
        let tab = selected
        pending.removeValue(forKey: tab.id)?.cancel()
        saves.removeValue(forKey: tab.id)?.cancel()
        arrivals[tab.id] = nil
        passages[tab.id] = nil
        tab.visit(url)
        saveLater()
        notifyChange()
    }

    func open(_ text: String) {
        switch Address(text) {
        case .open(let url) where url.isWebAddress: navigate(url)
        case .start: navigate(nil)
        case .search(let query): if let url = settings.searchEngine.url(for: query) { navigate(url) }
        default: message = "Enter a web address or a search."
        }
    }

    func resolve(_ tab: Tab) {
        guard case .loading = tab.content, let address = tab.url, tab.reader == nil, pending[tab.id] == nil else { return }
        let passage = passages.removeValue(forKey: tab.id)
        let revision = tab.revision
        pending[tab.id] = Task {
            defer { if !Task.isCancelled { pending[tab.id] = nil; notifyChange() } }
            do {
                let reader: ReaderPage
                if let sample = Sample.allCases.first(where: { $0.address == address.absoluteString }),
                   let file = sample.url {
                    reader = try await sample.open(file)
                } else if address.host == "saved", let value = Int64(address.lastPathComponent),
                          let recall = await memory(of: tab.context) {
                    reader = try await ReaderPage.saved(SnapshotID(value: value), in: recall)
                } else { throw Message("This document is no longer available.") }
                guard !Task.isCancelled, revision == tab.revision else { reader.close(); return }
                if let passage {
                    reader.target = passage
                } else if case .saved = reader.origin, let source = URL(string: reader.document.source),
                          let position = try? await memory(of: tab.context)?.readingPosition(for: source) {
                    reader.position = position
                }
                guard !Task.isCancelled, revision == tab.revision else { reader.close(); return }
                tab.reader = reader
                if let passage { markPassage?(reader, passage) }
                saveLater()
            } catch {
                if !Task.isCancelled { tab.failDocument(error.localizedDescription, at: revision) }
            }
        }
    }

    func toggleReader() {
        let tab = selected
        guard tab.web != nil else { return }
        if tab.reader != nil {
            tab.back()
            saveLater()
            notifyChange()
            return
        }
        openReader(in: tab)
    }

    private func openReader(in tab: Tab, at restored: ReadingPosition? = nil) {
        guard let page = tab.web else { return }
        let visit = page.visit, navigation = page.navigationID
        let start = page.lastPosition?.fraction
        pending.removeValue(forKey: tab.id)?.cancel()
        pending[tab.id] = Task {
            defer { if !Task.isCancelled { pending[tab.id] = nil; notifyChange() } }
            do {
                let reader = try await ReaderPage.reading(page, requireArticle: true)
                let place = await page.position()
                guard !Task.isCancelled, page === tab.web, visit == page.visit,
                      navigation == page.navigationID, tab.reader == nil else { reader.close(); return }
                if restored != nil, let start, abs(place.fraction - start) > 0.02 {
                    tab.cancelReaderRestore(on: page)
                    saveLater()
                    reader.close()
                    return
                }
                reader.position = restored ?? ReadingPosition(fraction: place.fraction)
                tab.reader = reader
                saveLater()
            } catch {
                guard !Task.isCancelled, page === tab.web, visit == page.visit, navigation == page.navigationID else { return }
                tab.cancelReaderRestore(on: page)
                saveLater()
                if tab === selected { message = error.localizedDescription }
            }
        }
    }

    func downloadFolder(for context: MobileContext) -> URL? {
        guard contexts[context.profile.id] === context else { return nil }
        return library?.folder(for: context.profile.id).appending(path: "Downloads", directoryHint: .isDirectory)
    }

    func pageBecameDownload(_ page: MobilePage, empty: Bool) {
        guard let tab = owner(of: page) else { return }
        if empty { tab.beganDirectDownload(on: page) }
        if let arrival = arrivals[tab.id], arrival.navigation == page.navigationID {
            arrivals[tab.id] = nil
            if case .save = arrival.intent, tab === selected {
                message = "This link downloads a file. It’s still in Shared links and hasn’t been saved as an article."
            }
        }
        saveLater()
        notifyChange()
    }

    func finishedDownload(_ page: MobilePage) {
        guard let tab = owner(of: page), tab.isDownloadOnly else { return }
        // A policy refusal can arrive from inside WebKit's decision handler.
        // Leave that callback before detaching the surface.
        Task {
            guard owner(of: page) === tab else { return }
            tab.finishedDirectDownload(on: page)
            saveLater()
            notifyChange()
        }
    }

    func downloaded(_ file: URL, from page: MobilePage, named name: String) {
        defer {
            try? FileManager.default.removeItem(at: file)
            finishedDownload(page)
        }
        guard let folder = downloadFolder(for: page.context) else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = DownloadName.unused(folder.appending(component: DownloadName.safe(name)))
            try FileManager.default.moveItem(at: file, to: destination)
            guard workspace.context === page.context else { return }
            confirmation?("Downloaded \(destination.lastPathComponent)")
        } catch {
            if workspace.context === page.context { message = error.localizedDescription }
        }
    }

    // Core replaces the last tab with Start. A private store must instead
    // expire when its last owner goes away, including a page closing itself.
    func closeTab(_ tab: Tab, remembered: Bool = true) {
        if isPrivate, workspaces.count == 1, tabs.count == 1, selected === tab, let onLastPrivateTab {
            onLastPrivateTab()
        } else {
            close(tab, remembered: remembered)
        }
    }

    func finishPrivateBrowsing() async {
        onLastPrivateTab = nil
        guard isPrivate else { return }
        for job in pending.values { job.cancel() }
        pending.removeAll()
        await discardPrivateSession()
    }
}

extension MobileBrowser {
    var canFind: Bool {
        if let reader = selected.reader {
            if case .bloodletter = reader.surface { return true }
            return false
        }
        return !selected.isDownloadOnly && selected.web != nil && selected.web?.failure == nil
    }

    func resume(_ url: URL) {
        guard url.isWebAddress else { navigate(url); return }
        // Recall drops trackers, ordinary anchors and credentials. Never pick
        // between distinct live addresses that reduced to the same record.
        let key = KeptAddress(url)
        var candidate: Tab?
        var ambiguous = false
        for space in workspaces where space.context === workspace.context {
            for tab in space.tabs where !tab.isPassage {
                guard let address = tab.url, address.isWebAddress else { continue }
                if address == url { select(tab); return }
                guard let key, KeptAddress(address) == key else { continue }
                if let candidate, candidate.url != address { ambiguous = true }
                else { candidate = tab }
            }
        }
        if let candidate, !ambiguous { select(candidate); return }
        navigate(url)
        if let page = selected.web { arrivals[selected.id] = (page.navigationID, .resume) }
    }

    func openLivePage() {
        let tab = selected
        guard let reader = tab.reader, case .saved = reader.origin, let source = tab.publicAddress else { return }
        let passage = tab.isPassage
        let position = reader.position
        let text = position.passage.flatMap { id in reader.document.passages.first { $0.id == id }?.text }
        navigate(source)
        if passage { tab.protectPassagePosition() }
        if let page = tab.web {
            arrivals[tab.id] = (page.navigationID, .reader(fraction: position.fraction, anchor: text))
        }
    }

    func openSnapshot(_ id: SnapshotID, passage: String? = nil) {
        guard !isPrivate, let url = URL(string: "ichor://saved/\(id.value)") else { return }
        if selected.url != nil { newTab() }
        navigate(url)
        if passage != nil { selected.protectPassagePosition() }
        passages[selected.id] = passage
    }

    func openRecall(_ result: RecallResult) {
        guard result.excerpt != nil else { resume(result.url); return }
        // A passage gets its own tab so the original position stays intact.
        if selected.url != nil { newTab() }
        navigate(result.url)
        selected.protectPassagePosition()
        if let page = selected.web { arrivals[selected.id] = (page.navigationID, .passage(result)) }
    }

    func isImporting(_ link: ShareInbox.Link) -> Bool {
        if savingLinks.contains(link.id) { return true }
        return arrivals.contains { id, arrival in
            guard case .save(let pending, _) = arrival.intent, pending == link, let page = tab(id)?.web else { return false }
            return page.navigationID == arrival.navigation && page.failure == nil
        }
    }

    func importLink(_ link: ShareInbox.Link, in space: Workspace) {
        guard link.url.isWebAddress, !isPrivate, !isImporting(link), workspaces.contains(where: { $0 === space }) else { return }
        open(space)
        let tab = newTab(link.url)
        if let page = tab.web {
            arrivals[tab.id] = (page.navigationID, .save(link, revision: historyRevision[tab.context.profile.id]))
        }
    }

    func stopLoading(_ tab: Tab) {
        arrivals[tab.id] = nil
        tab.web?.stopLoading()
        notifyChange()
    }

    func failedArrival(_ page: MobilePage) {
        let tab = selected
        guard tab.web === page, let arrival = arrivals[tab.id], arrival.navigation == page.navigationID else { return }
        arrivals[tab.id] = nil
        if case .passage(let result) = arrival.intent, let copy = result.matchingSnapshot {
            offerSaved?(copy, result.excerpt?.passage)
        } else if case .save = arrival.intent { message = "Couldn’t load this article. It hasn’t been saved offline." }
    }

    private func arrive(_ intent: Arrival, in tab: Tab, at page: MobilePage) {
        let visit = page.visit, navigation = page.navigationID
        switch intent {
        case .save(let link, let revision):
            arrivals[tab.id] = nil
            guard historyRevision[tab.context.profile.id] == revision else { return }
            guard let status = page.responseStatus, (200..<300).contains(status) else {
                if tab === selected {
                    message = "The site didn’t return the article. Your link is still in Shared links."
                }
                return
            }
            saveOffline(tab, importing: link)
        case .passage:
            // updateInteraction delivers this when the page is on screen.
            break
        case .reader(let fraction, let anchor):
            arrivals[tab.id] = nil
            Task {
                guard tab.web === page, visit == page.visit, navigation == page.navigationID else { return }
                if fraction > 0, fraction < 1, let anchor, await page.reveal(anchor, marked: false) { return }
                guard tab.web === page, visit == page.visit, navigation == page.navigationID else { return }
                page.scroll(to: fraction)
            }
        case .resume:
            arrivals[tab.id] = nil
            Task {
                guard let position = try? await memory(of: tab.context)?.readingPosition(for: page.url),
                      tab.web === page, visit == page.visit, navigation == page.navigationID,
                      position.fraction > 0 else { return }
                page.scroll(to: position.fraction)
            }
        }
    }

    func revealPassage(on page: MobilePage?) {
        if page !== revealingOn {
            revealing?.cancel()
            revealing = nil
            revealingOn = nil
        }
        let tab = selected
        guard let page, !page.loading, page.failure == nil, tab.web === page,
              let arrival = arrivals[tab.id], arrival.navigation == page.navigationID,
              case .passage(let result) = arrival.intent, let excerpt = result.excerpt,
              revealing == nil else { return }
        let visit = page.visit
        revealingOn = page
        revealing = Task {
            @MainActor func current() -> Bool {
                !Task.isCancelled && tab === selected && tab.web === page && page.visit == visit
                    && page.navigationID == arrival.navigation && arrivals[tab.id]?.navigation == arrival.navigation
            }
            defer { if !Task.isCancelled { revealing = nil } }
            guard current() else { return }
            let found = await page.reveal(excerpt.anchor, marked: true)
            guard current() else { return }
            arrivals[tab.id] = nil
            if found { return }
            if let copy = result.matchingSnapshot { offerSaved?(copy, excerpt.passage) }
            else { message = "This passage is no longer on the live page." }
        }
    }

    func saveOffline(_ tab: Tab, importing link: ShareInbox.Link? = nil) {
        guard !isPrivate, !tab.isDownloadOnly, let page = tab.web, saves[tab.id] == nil else { return }
        guard tab.reader != nil || page.supportsArticleCapture else {
            if tab === selected {
                message = link == nil ? "This page can’t be saved as an article."
                    : "This page can’t be saved as an article. Your link is still in Shared links."
            }
            return
        }
        if let link, !savingLinks.insert(link.id).inserted { return }
        let visit = page.visit, navigation = page.navigationID, reader = tab.reader
        let profile = tab.context.profile.id, revision = historyRevision[profile]
        func current() -> Bool {
            !Task.isCancelled && tab.web === page && page.visit == visit && page.navigationID == navigation
                && contexts[profile] === tab.context
                && historyRevision[profile] == revision
        }
        saves[tab.id] = Task {
            defer {
                if let link { savingLinks.remove(link.id) }
                if !Task.isCancelled { saves[tab.id] = nil }
                notifyChange()
            }
            do {
                guard let recall = await memory(of: tab.context), current() else { return }
                if let reader, link == nil { try await reader.save(to: recall) }
                else { try await ReaderPage.save(page, to: recall, requireArticle: link != nil) }
                guard current() else { return }
                if let link { await acceptedLink?(link) }
                if current(), tab === selected { confirmation?("Saved for offline reading") }
            } catch {
                if current(), tab === selected { message = error.localizedDescription }
            }
        }
    }
}
