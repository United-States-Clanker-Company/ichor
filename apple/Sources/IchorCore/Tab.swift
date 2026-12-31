import CoreGraphics
import Foundation

@MainActor public protocol ReadingSession: AnyObject {
    var document: PageDocument { get }
    var position: ReadingPosition { get set }
    var sensitive: Bool { get }
    /// Approximate storage released when this Reader closes, excluding the underlying page.
    var bytes: Int { get }
    func close()
}

private extension URL {
    var isIchorDocument: Bool {
        LocalPage.isLocal(self) || snapshotID != nil || (scheme == "ichor" && host == "examples" &&
                                                       user == nil && password == nil && port == nil)
    }
}

/// Preserve the Reader envelope and raw engine bytes used by earlier builds.
/// A live scroll fallback has a separate tag and never holds page content.
struct TabRestore: Codable {
    private static let readerPrefix = Data("ICHOR-READER-1\n".utf8)
    private static let livePrefix = Data("ICHOR-SCROLL-1\n".utf8)
    let url: URL
    let position: ReadingPosition
    let engine: Data?
    var fileOffset: Double?
    var scrollProfile: UUID?

    func matches(_ url: URL, in profile: UUID) -> Bool {
        self.url == url && (scrollProfile == nil || scrollProfile == profile)
    }

    private var valid: Bool {
        guard (0...1).contains(position.fraction), (position.passage?.utf8.count ?? 0) <= 512 else { return false }
        if scrollProfile != nil { return url.isWebAddress && position.passage == nil && fileOffset == nil && engine == nil }
        if url.isWebAddress { return fileOffset == nil }
        guard url.isIchorDocument, engine == nil else { return false }
        if let fileOffset { return url.isFileURL && (0...Double(Int32.max)).contains(fileOffset) }
        return !url.isFileURL
    }

    var encoded: Data? {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let prefix = scrollProfile != nil ? Self.livePrefix : Self.readerPrefix
        guard valid, let bytes = try? encoder.encode(self), bytes.count + prefix.count < 8 << 20 else { return nil }
        return prefix + bytes
    }

    /// Untagged data belongs to the page. Never pass a broken envelope
    /// into the engine or use a position for a different location.
    static func unpack(_ data: Data?) -> (engine: Data?, position: TabRestore?) {
        guard let data else { return (nil, nil) }
        let live = data.starts(with: livePrefix)
        guard live || data.starts(with: readerPrefix) else { return (data, nil) }
        let prefix = live ? livePrefix : readerPrefix
        guard data.count < 8 << 20,
              let restored = try? PropertyListDecoder().decode(Self.self, from: data.dropFirst(prefix.count)),
              (restored.scrollProfile != nil) == live, restored.valid else { return (nil, nil) }
        return (restored.engine, restored)
    }

    /// When a different address in the opaque branch was excluded or
    /// forgotten, keep only the validated position for this allowed article.
    static func withoutEngine(_ data: Data, at url: URL?, in profile: UUID,
                              scroll: (Data, URL, UUID) -> Double?) -> Data? {
        guard let url, url.isWebAddress else { return nil }
        let (engine, saved) = unpack(data)
        if let saved {
            guard saved.matches(url, in: profile) else { return nil }
            return TabRestore(url: url, position: saved.position, engine: nil, scrollProfile: saved.scrollProfile).encoded
        }
        guard let engine, let fraction = scroll(engine, url, profile), fraction > 0, fraction <= 1 else { return nil }
        return TabRestore(url: url, position: .init(fraction: fraction), engine: nil, scrollProfile: profile).encoded
    }
}

@MainActor public protocol LocalFrame {
    var width: Int { get }
    func close()
}

/// Only a live tab owns a page. Replacing its content invalidates outstanding
/// local work. A live page additionally has its own visit identity.
@MainActor public final class BrowserTab<Context: PageContext, Reader: ReadingSession, Frame: LocalFrame>: Identifiable {
    /// Web content exists only in `.web`, so a resting tab cannot hold a page and a live one cannot lack it.
    public enum Content {
        case start, loading, ready(Frame), web(Context.Page), failed(String)
        case suspended(Data?)
        case archived
    }

    public let id: UUID
    public let context: Context
    public let visits = VisitRecorder()
    private enum Passage {
        case requested(UUID), committed(UUID), stored
    }
    private var passage: Passage?

    /// A passage has its own scroll position. Reusing this tab to continue
    /// reading the original article would take the user to the excerpt.
    public var isPassage: Bool {
        switch passage {
        case .requested(let id): web?.navigationID == id
        case .committed(let id): web?.visit == id
        case .stored: true
        case nil: false
        }
    }

    // Only an explicitly marked tab can restore its own excerpt position.
    // Other temporary visits must continue to omit Reader state entirely.
    private var keepsOwnPosition: Bool { isPassage || !visits.preservesPosition }

    var awaitingSavedPassage: Bool {
        if case .loading = content { return isPassage && reader == nil && documentPosition == nil }
        return false
    }

    /// A temporary passage visit must not take over the article's saved
    /// reading position. A tab can hide and return during the same request.
    public func protectPassagePosition() {
        guard !context.isPrivate, canRemember else { return }
        if let web { passage = .requested(web.navigationID) }
        else if url?.snapshotID != nil {
            passage = .stored
            visits.preservesPosition = true
        }
        stateIsStale = true
    }

    /// A provisional load can fail, be cancelled or become a download.
    /// The old document keeps its protection until a different one commits.
    func committed(on page: Context.Page, at date: Date) {
        // Time-limited deletion dates a tab's history by its last activity.
        // A document can change many times without a visibility transition.
        lastActive = date
        passage = isPassage ? .committed(page.visit) : nil
        visits.preservesPosition = isPassage
    }

    private var history: [URL?] = [nil]
    private var position = 0
    // Unchanged state writes must keep the branch chosen at the last save.
    private var savesWebURLs = false
    private var downloadOnly: UUID?
    private var page: LocalPage?
    private var savedTitle = ""
    public private(set) var revision = UUID()
    public private(set) var content: Content = .start
    public private(set) var preview: CGImage?
    public private(set) var isVisible = false
    public var isFocused = false
    public var reader: Reader? {
        didSet {
            if reader !== oldValue {
                oldValue?.close()
                if let reader {
                    if let documentPosition, keepsOwnPosition { reader.position = documentPosition }
                    documentPosition = nil
                    resume = nil
                }
                stateIsStale = true
            }
            if let reader, isClosed || isResting {
                reader.close()
                self.reader = nil
            }
        }
    }
    public private(set) var lastActive = Date.now
    public var zoom = 100
    public var pinned = false
    public var group: UUID?
    public var keptAwake = false
    public var localScrollY: Double = 0
    private var documentPosition: ReadingPosition?
    public var stateIsStale = true
    private var lastCrash = Date.distantPast
    private(set) var isClosed = false
    weak var owner: BrowserWorkspace<Context, Reader, Frame>?
    private var rendering: UUID?
    private var forgotten: Set<URL> = []
    private var pendingDeletions: [UUID: (HistoryDeletion, Date)] = [:]
    private var privatePlace: TabRestore?
    private struct Resume {
        enum Method { case reader, scroll, nativeScroll }
        let navigation: UUID
        let url: URL
        let position: ReadingPosition
        let method: Method
        var opening = false
    }
    private var resume: Resume?

    public init(context: Context) {
        id = UUID()
        self.context = context
    }

    public init(context: Context, blankPage: Bool) {
        id = UUID()
        self.context = context
        if blankPage {
            let page = context.makePage(.blank)
            history = [page.url]
            content = .web(page)
        }
    }

    public init(context: Context, record: TabRecord) {
        id = record.id
        self.context = context
        if record.history.indices.contains(record.cursor) {
            history = record.history.map { url in
                guard let url, url.isWebAddress || url.isIchorDocument else { return nil }
                return url
            }
            position = record.cursor
        }
        savedTitle = record.title
        zoom = min(300, max(50, record.zoom))
        pinned = record.pinned
        group = record.group
        keptAwake = record.keptAwake
        lastActive = record.lastActive
        stateIsStale = false
        if history[position] != nil {
            content = .archived
            if record.isPassage && !context.isPrivate { passage = .stored }
        }
    }

    // When a link starts a new branch, the page owns that branch's forward
    // list. Restoring an old local forward list would resurrect the prior one.
    private var currentHistory: [URL?] {
        var saved = history
        if web?.hasHistory == true { saved.removeSubrange((position + 1)...) }
        saved[position] = url
        return saved
    }

    public func record(in workspace: UUID, excluding sites: Set<String> = []) -> TabRecord {
        var (addresses, cursor) = savesWebURLs ? urlHistory : (currentHistory, position)
        let hidden = isDownloadOnly || !keeps(url) || url?.isExcluded(from: sites) == true
        if !sites.isEmpty {
            let before = addresses.prefix(cursor).filter { $0?.isExcluded(from: sites) != true }
            let after = addresses.dropFirst(cursor + 1).filter { $0?.isExcluded(from: sites) != true }
            addresses = before + [url] + after
            cursor = before.count
        }
        if hidden {
            addresses[cursor] = nil
            if cursor > 0, addresses[cursor - 1] == nil {
                addresses.remove(at: cursor)
                cursor -= 1
            }
        }
        return TabRecord(id: id, workspace: workspace, title: hidden ? "Start Page" : title, history: addresses, cursor: cursor,
                         pinned: pinned, group: group, zoom: zoom, keptAwake: keptAwake, lastActive: lastActive,
                         isPassage: !hidden && isPassage)
    }

    var savedCopies: [SnapshotID] { currentHistory.compactMap { $0?.snapshotID } }

    public var web: Context.Page? {
        if case .web(let page) = content { return page }
        return nil
    }

    var warmBytes: Int {
        let live = max(0, web?.bytes ?? 0)
        let reading = max(0, reader?.bytes ?? 0)
        return live + min(Int.max - live, reading)
    }

    public var url: URL? { web?.url ?? history[position] }
    public var isResting: Bool {
        switch content {
        case .suspended, .archived: true
        default: false
        }
    }
    public var lifecycle: Lifecycle {
        switch content {
        case .suspended: .suspended
        case .archived: .archived
        default: isVisible ? .active : .warm
        }
    }
    public var title: String {
        if let reader, !reader.document.title.isEmpty { return reader.document.title }
        if let web {
            if !web.title.isEmpty { return web.title }
            return web.url.host ?? web.url.absoluteString
        }
        if isResting && !savedTitle.isEmpty { return savedTitle }
        guard let url else { return "Start Page" }
        return url.isFileURL ? url.lastPathComponent : url.host ?? url.absoluteString
    }
    public var canGoBack: Bool {
        if reader != nil && web != nil || position > 0 { return true }
        guard let web, web.canGoBack else { return false }
        return forgotten.isEmpty || web.backURLs.isEmpty || web.backURLs.contains(where: keeps)
    }
    public var canGoForward: Bool {
        if let web, web.hasHistory {
            return web.canGoForward && (forgotten.isEmpty || web.forwardURLs.contains(where: keeps))
        }
        return position + 1 < history.count
    }
    public var frame: Frame? {
        if case .ready(let frame) = content { return frame }
        return nil
    }

    // MARK: Lifecycle

    public func show() {
        guard !isClosed, !isVisible else { return }
        if web != nil { revision = UUID() }
        isVisible = true
        lastActive = .now
    }

    public func hide() {
        guard isVisible else { return }
        isVisible = false
        preview = nil
        lastActive = .now
        stateIsStale = true
    }

    /// Resolve the engine payload once before choosing how to serialize
    /// history. A Reader position alone cannot restore Back and Forward.
    func snapshot(in workspace: UUID, excluding sites: Set<String>) -> (record: TabRecord, state: Library.SavedState) {
        var state = takeState(excluding: sites)
        if case .replaced(let data) = state {
            savesWebURLs = web != nil && TabRestore.unpack(data).engine == nil
            // When the engine's entire branch is refused, the filtered URL
            // fallback can still reopen an allowed article at its position.
            if data == nil { state = .replaced(positionOnly(excluding: sites)) }
        }
        return (record(in: workspace, excluding: sites), state)
    }

    public func takeState(excluding sites: Set<String> = []) -> Library.SavedState {
        guard stateIsStale else { return .unchanged }
        stateIsStale = false
        let data: Data?
        switch content {
        case .web, .loading, .ready: data = restorableSession
        case .suspended(let state): data = state
        case .archived: return canRemember && url?.isExcluded(from: sites) != true ? .unchanged : .replaced(nil)
        default: return .replaced(nil)
        }
        if let data, !permits(data, excluding: sites) { return .replaced(nil) }
        return .replaced(data)
    }

    func permits(_ data: Data, excluding sites: Set<String>) -> Bool {
        guard !sites.isEmpty else { return true }
        guard let urls = Self.sessionURLs(data) else { return false }
        return !urls.contains(where: { $0.isExcluded(from: sites) })
    }

    nonisolated static func sessionURLs(_ data: Data) -> [URL]? {
        let (engine, place) = TabRestore.unpack(data)
        guard let engine else { return place.map { [$0.url] } }
        guard var urls = Context.Page.sessionURLs(engine) else { return nil }
        if let place { urls.append(place.url) }
        return urls
    }

    /// Keep the displayed page and the unaffected part of the branch. The
    /// engine may still hold the previous stack until navigation replaces it.
    func forget(_ deletion: HistoryDeletion, request: UUID? = nil) {
        let matches = { [lastActive] (url: URL?) in deletion.contains(url, at: lastActive) }
        if !deletion.checksLivePages && !history.contains(where: matches) { return }
        if let url, matches(url) {
            visits.end(discard: true)
            passage = nil
            preview = nil
            forgotten.insert(url)
            resume = nil
            documentPosition = nil
            privatePlace = nil
        }
        if deletion.checksLivePages, let web {
            for address in web.historyURLs where matches(address) { forgotten.insert(address) }
            if !forgotten.isEmpty { web.forgetHistory(containing: forgotten) }
        }
        let before = history.prefix(position).filter { !matches($0) }
        let after = history.dropFirst(position + 1).filter { !matches($0) }
        history = before + [url] + after
        position = before.count
        // A wake may already be reading the old bytes when deletion starts.
        if let request, isResting, deletion.checksLivePages { pendingDeletions[request] = (deletion, lastActive) }
        if case .suspended(let data?) = content {
            let retained = allowed(data)
            if retained != data {
                content = .suspended(retained)
                stateIsStale = true
            }
        }
        if !forgotten.isEmpty { stateIsStale = true }
    }

    /// Invalidate any outstanding pre-deletion read before dropping the filter.
    /// A visible resting tab needs a new read from the scrubbed store.
    func finishedForgetting(_ request: UUID, saved: Bool) -> Bool {
        guard pendingDeletions.removeValue(forKey: request) != nil, isResting else { return false }
        if !saved, case .archived = content {
            content = .suspended(nil)
            stateIsStale = true
        }
        revision = UUID()
        return isVisible
    }

    private func keeps(_ address: URL?) -> Bool {
        guard let address else { return true }
        return !forgotten.contains(address)
    }

    public var canRemember: Bool { url != nil && keeps(url) && !isDownloadOnly }

    /// A new tab can receive an attachment before it has a document.
    /// Keep the page alive for its transfer, never replay the request.
    public var isDownloadOnly: Bool {
        guard let downloadOnly, let web else { return false }
        return downloadOnly == web.navigationID
    }

    public func beganDirectDownload(on page: Context.Page) {
        guard web === page else { return }
        downloadOnly = page.navigationID
        stateIsStale = true
    }

    public func finishedDirectDownload(on page: Context.Page) {
        guard web === page, isDownloadOnly else { return }
        history[position] = nil
        if position > 0, history[position - 1] == nil {
            history.remove(at: position)
            position -= 1
        }
        showCurrent()
    }

    private var pendingRestore: Resume? {
        guard let resume, let web, web.navigationID == resume.navigation,
              web.url == resume.url, web.failure == nil else { return nil }
        return resume
    }

    private var restorableSession: Data? {
        guard canRemember else { return nil }
        guard let web else {
            guard let url, url.isIchorDocument, keepsOwnPosition, reader?.sensitive != true else { return nil }
            if url.isFileURL {
                guard localScrollY > 0 else { return nil }
                return TabRestore(url: url, position: .init(fraction: 0), engine: nil, fileOffset: localScrollY).encoded
            }
            guard let place = reader?.position ?? documentPosition else { return nil }
            return TabRestore(url: url, position: place, engine: nil).encoded
        }
        let data = forgotten.isEmpty || web.historyURLs.isDisjoint(with: forgotten) ? web.session : nil
        return readingSession(on: web, engine: data)
    }

    private func readingSession(on web: Context.Page, engine: Data?) -> Data? {
        guard !context.isPrivate else { return engine }
        return restorePoint(on: web, engine: engine)?.encoded ?? engine
    }

    private func restorePoint(on web: Context.Page, engine: Data?) -> TabRestore? {
        guard keepsOwnPosition, web.failure == nil else { return nil }
        let pending = pendingRestore
        if let reader {
            guard !web.loading, !reader.sensitive || context.isPrivate else { return nil }
            return TabRestore(url: web.url, position: reader.position, engine: engine)
        }
        if let pending, pending.method == .reader {
            return TabRestore(url: web.url, position: pending.position, engine: engine)
        }
        // Form edits can make the whole engine history unsafe to save.
        // Keep only the fraction of the current article, never its anchor
        // text or the previous document's position during a provisional load.
        guard pending != nil || (engine == nil && !web.loading) else { return nil }
        var fraction = web.lastPosition?.fraction ?? 0
        if let pending, pending.method == .scroll, fraction == 0 { fraction = pending.position.fraction }
        guard fraction > 0, fraction <= 1 else { return nil }
        return TabRestore(url: web.url, position: .init(fraction: fraction), engine: nil, scrollProfile: context.profile.id)
    }

    private func positionOnly(excluding sites: Set<String>) -> Data? {
        guard let web, canRemember, !web.url.isExcluded(from: sites) else { return nil }
        return readingSession(on: web, engine: nil)
    }

    /// Decide whether the engine is safe before closing it. If it is not,
    /// preserveHistory needs the still-live page's Back and Forward lists.
    private func stateBeforeClosing(excluding sites: Set<String>) -> Data? {
        guard let state = restorableSession else { return nil }
        return permits(state, excluding: sites) ? state : positionOnly(excluding: sites)
    }

    private func allowed(_ state: Data?) -> Data? {
        guard let state, keeps(url) else { return nil }
        for (deletion, date) in pendingDeletions.values where deletion.contains(state, at: date, using: { Self.sessionURLs($0) }) {
            return TabRestore.withoutEngine(state, at: url, in: context.profile.id, scroll: Context.Page.sessionScroll)
        }
        return state
    }

    // Private positions stay in this tab and never enter the serialized state.
    private func preserveHistory(for state: Data?) {
        passage = isPassage ? .stored : nil
        if context.isPrivate, let web, !visits.preservesPosition {
            privatePlace = restorePoint(on: web, engine: nil)
        }
        if TabRestore.unpack(state).engine == nil { saveWebHistory() }
        else { history = currentHistory }
    }

    @discardableResult
    public func suspend(at revision: UUID, excluding sites: Set<String> = []) -> Bool {
        guard !Task.isCancelled, revision == self.revision, lifecycle.canBecome(.suspended),
              !keptAwake, web?.loading != true, !isDownloadOnly, !awaitingSavedPassage, url != nil else { return false }
        let state = stateBeforeClosing(excluding: sites)
        savedTitle = title
        preserveHistory(for: state)
        web?.close()
        page = nil
        replace(.suspended(state))
        stateIsStale = true
        return true
    }

    public func archive() {
        guard !isVisible, lifecycle.canBecome(.archived), !stateIsStale else { return }
        replace(.archived)
    }

    public func wake(at revision: UUID, state: Data?, reading: Bool = false) {
        guard !Task.isCancelled, revision == self.revision, isResting, isVisible || reading else { return }
        guard let url = history[position] else { return replace(.start) }
        if url.isIchorDocument {
            replace(.loading)
            visits.preservesPosition = isPassage
            let place = TabRestore.unpack(allowed(state)).position
            if let place, place.url == url {
                if let offset = place.fileOffset { localScrollY = offset }
                else { documentPosition = place.position }
            }
        } else {
            restorePage(url, state: allowed(state))
        }
    }

    private func restorePage(_ url: URL, state: Data?) {
        let (engine, saved) = TabRestore.unpack(state)
        let bytes = saved?.matches(url, in: context.profile.id) == false ? nil : engine
        let page = context.makePage(bytes.map { .session($0, url) } ?? .address(url))
        replace(.web(page))
        let place = (context.isPrivate ? privatePlace : saved).flatMap { $0.matches(url, in: context.profile.id) ? $0 : nil }
        privatePlace = nil
        var method = Resume.Method.reader
        if let place, place.scrollProfile != nil {
            let prepared = bytes == nil && page.prepareScrollRestore(place.position.fraction, at: url)
            method = prepared ? .nativeScroll : .scroll
        }
        page.start()
        if isPassage { protectPassagePosition() }
        if let place {
            resume = Resume(navigation: page.navigationID, url: url, position: place.position, method: method)
        }
    }

    /// Called once on a matching finish. A different page, navigation or
    /// destination must never inherit another document's position.
    public func resumeReading(on page: Context.Page) -> ReadingPosition? {
        guard web === page, let place = resume, !place.opening else { return nil }
        guard place.navigation == page.navigationID, place.url == page.url, page.failure == nil,
              reader == nil, keepsOwnPosition else {
            resume = nil
            return nil
        }
        // Capture may still be fetching images when another suspension or
        // quit occurs. Keep the position until a Reader is installed.
        if place.method == .reader {
            resume?.opening = true
            return place.position
        }
        guard place.method == .scroll, place.position.fraction > 0 else { resume = nil; return nil }
        resume?.opening = true
        Task { [weak self, weak page] in
            guard let self, let page, web === page, pendingRestore?.navigation == place.navigation else { return }
            resume = nil
            guard reader == nil, keepsOwnPosition, !page.loading, (page.lastPosition?.fraction ?? 0) == 0 else { return }
            page.scroll(to: place.position.fraction)
        }
        return nil
    }

    public func cancelReaderRestore(on page: Context.Page) {
        guard web === page, resume?.navigation == page.navigationID else { return }
        resume = nil
        stateIsStale = true
    }

    public func setPreview(_ image: CGImage?, at revision: UUID) {
        if revision == self.revision && (image == nil || isVisible && canRemember) { preview = image }
    }

    public func recover(excluding sites: Set<String> = []) {
        guard let web else { return }
        // An attachment has no committed document to restart. Settle it
        // before the crash throttle or the address fallback can replay it.
        if isDownloadOnly { return finishedDirectDownload(on: web) }
        let again = Date.now.timeIntervalSince(lastCrash) < 60
        lastCrash = .now
        if isVisible && again { return web.stayDown() }
        let state = stateBeforeClosing(excluding: sites), url = web.url
        savedTitle = title
        preserveHistory(for: state)
        web.close()
        if isVisible {
            restorePage(url, state: state)
        } else {
            replace(.suspended(state))
        }
        stateIsStale = true
    }

    public func close() {
        guard !isClosed else { return }
        isClosed = true
        hide()
        isFocused = false
        page = nil
        preview = nil
        web?.close()
        history = [nil]
        position = 0
        localScrollY = 0
        savedTitle = ""
        forgotten = []
        privatePlace = nil
        passage = nil
        replace(.start)
    }

    private func replace(_ next: Content) {
        downloadOnly = nil
        resume = nil
        documentPosition = nil
        visits.end()
        rendering = nil
        frame?.close()
        reader = nil
        revision = UUID()
        content = next
        if !isResting { pendingDeletions.removeAll() }
    }

    // MARK: Navigation

    /// Local resources are resolved by the application, never by a web engine.
    public func failDocument(_ message: String, at revision: UUID) {
        guard revision == self.revision, case .loading = content else { return }
        replace(.failed(message))
    }

    private var urlHistory: ([URL?], Int) {
        guard let web else { return (history, position) }
        if isDownloadOnly {
            var saved = history
            saved[position] = nil
            return (saved, position)
        }
        let back = web.backURLs.filter { $0.isWebAddress && keeps($0) }
        let forward = web.forwardURLs.filter { $0.isWebAddress && keeps($0) }
        var saved = currentHistory
        saved.replaceSubrange(position...position, with: back + [web.url] + forward)
        return (saved, position + back.count)
    }

    private func saveWebHistory() {
        (history, position) = urlHistory
    }

    /// The host's departure callback runs only when the new document
    /// commits. Put the underlying page at the Reader's place now, before
    /// either engine captures its Back entry or a stop uncovers the page.
    private func leaveLiveReader() {
        guard let reader, let web else { return }
        let position = reader.position
        if (0...1).contains(position.fraction) {
            web.scroll(to: position.fraction)
            visits.leftReader(at: position, on: web)
        }
        self.reader = nil
    }

    private func navigating() {
        resume = nil
        leaveLiveReader()
        preview = nil
        revision = UUID()
        stateIsStale = true
    }

    public func visit(_ target: URL?) {
        guard !isClosed else { return }
        if let target, !target.isWebAddress && !target.isIchorDocument { return }
        if isDownloadOnly, let web { finishedDirectDownload(on: web) }
        // A deliberate revisit is a new entry. Flatten the allowed URLs
        // before discarding the engine that still knows the deleted visit.
        if url == target, keeps(target) { reload(); return }
        if let web, let target, target.isWebAddress, keeps(target), !web.loading, web.failure == nil {
            navigating()
            history.removeSubrange((position + 1)...)
            web.load(target)
            return
        }
        saveWebHistory()
        history.removeSubrange((position + 1)...)
        history.append(target)
        position += 1
        showCurrent()
    }

    public func back() {
        if reader != nil, web != nil { leaveLiveReader(); return }
        if let web, forgotten.isEmpty || keeps(web.backURLs.last), web.back() { navigating(); return }
        guard canGoBack else { return }
        saveWebHistory()
        guard position > 0 else { return }
        position -= 1
        showCurrent()
    }

    public func forward() {
        if let web, web.canGoForward, forgotten.isEmpty || keeps(web.forwardURLs.first) {
            leaveLiveReader()
            if web.forward() { navigating() }
            return
        }
        guard canGoForward else { return }
        saveWebHistory()
        guard position + 1 < history.count else { return }
        position += 1
        showCurrent()
    }

    public func reload() {
        guard !isClosed, !isDownloadOnly else { return }
        if let web { navigating(); web.reload() } else { showCurrent() }
    }

    private func showCurrent() {
        web?.close()
        passage = nil
        if !forgotten.isEmpty {
            let before = history.prefix(position).filter(keeps)
            let after = history.dropFirst(position + 1).filter(keeps)
            history = before + [history[position]] + after
            position = before.count
            forgotten.removeAll()
        }
        page = nil
        localScrollY = 0
        preview = nil
        stateIsStale = true
        guard let target = history[position] else { return replace(.start) }
        if target.isIchorDocument {
            replace(.loading)
        } else {
            let page = context.makePage(.address(target))
            replace(.web(page))
            page.start()
        }
    }

    public func render(width: Int, makeFrame: (LocalPage, Int) async throws -> Frame) async {
        guard !Task.isCancelled, let url, url.isFileURL, web == nil, !isResting else { return }
        let request = UUID()
        rendering = request
        defer { if rendering == request { rendering = nil } }
        do {
            if frame?.width == width { return }
            if page != nil { try await Task.sleep(for: .milliseconds(60)) }
            guard !Task.isCancelled, rendering == request else { return }
            let snapshot: LocalPage
            if let page { snapshot = page } else { snapshot = try await LocalPage.read(url) }
            guard !Task.isCancelled, rendering == request else { return }
            page = snapshot
            let next = try await makeFrame(snapshot, width)
            guard !Task.isCancelled, rendering == request else { next.close(); return }
            frame?.close()
            content = .ready(next)
        } catch {
            guard !Task.isCancelled, rendering == request else { return }
            frame?.close()
            content = .failed(error.localizedDescription)
        }
    }
}
