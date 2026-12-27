import Observation
import WebKit

@MainActor @Observable final class Tab: Identifiable {
    /// Web content exists only in `.web`, so a resting tab cannot hold a page and a live one cannot lack it.
    enum Content {
        case start, loading, ready(Frame), web(WebPage), failed(String)
        case suspended(Data?)
        case archived
    }

    let id: UUID
    let context: WebContext
    private var history: [URL?] = [nil]
    private var position = 0
    private var page: LocalPage?
    private var savedTitle = ""
    /// Changes whenever content is replaced. Work started for an older value must be dropped.
    private(set) var revision = UUID()
    private(set) var content: Content = .start
    /// Shown while a resting tab's page comes back. It is a picture, not the page.
    private(set) var preview: CGImage?
    private(set) var isVisible = false
    /// Kept per tab, so moving focus redraws two rows instead of the whole list. `Browser` alone sets it.
    var isFocused = false
    /// Shown instead of the page. The page stays behind it.
    var reader: ReaderPage? { didSet { if reader !== oldValue { oldValue?.close() } } }
    private(set) var lastActive = Date.now
    var zoom = 100
    var pinned = false
    var group: UUID?
    var keptAwake = false
    /// Local files the user chose to open with WebKit.
    @ObservationIgnored private var webFiles = Set<URL>()
    @ObservationIgnored var stateIsStale = true
    @ObservationIgnored private var lastCrash = Date.distantPast

    init(context: WebContext) {
        id = UUID()
        self.context = context
    }

    init(context: WebContext, window configuration: WKWebViewConfiguration) {
        id = UUID()
        self.context = context
        let page = WebPage(.window(configuration), context: context)
        history = [page.url]
        content = .web(page)
    }

    init(context: WebContext, record: TabRecord) {
        id = record.id
        self.context = context
        history = record.history
        position = record.cursor
        savedTitle = record.title
        zoom = record.zoom
        pinned = record.pinned
        group = record.group
        keptAwake = record.keptAwake
        lastActive = record.lastActive
        stateIsStale = false
        if let url = record.url, url.isWebAddress || url.isFileURL { content = .archived } else { history[position] = nil }
    }

    func record(in workspace: UUID) -> TabRecord {
        var saved = history
        saved[position] = url
        return TabRecord(id: id, workspace: workspace, title: title, history: saved, cursor: position, pinned: pinned, group: group,
                         zoom: zoom, keptAwake: keptAwake, lastActive: lastActive)
    }

    var web: WebPage? {
        if case .web(let page) = content { return page }
        return nil
    }
    var url: URL? { web?.url ?? history[position] }
    var isResting: Bool {
        switch content {
        case .suspended, .archived: true
        default: false
        }
    }
    var lifecycle: Lifecycle {
        switch content {
        case .suspended: .suspended
        case .archived: .archived
        default: isVisible ? .active : .warm
        }
    }
    var title: String {
        if let reader, !reader.document.title.isEmpty { return reader.document.title }
        if let web {
            if web.failure == nil && !web.title.isEmpty { return web.title }
            return web.url.host ?? web.url.absoluteString
        }
        if isResting && !savedTitle.isEmpty { return savedTitle }
        guard let url else { return "Start Page" }
        return url.isFileURL ? url.lastPathComponent : url.host ?? url.absoluteString
    }
    var canGoBack: Bool { reader != nil || position > 0 || web?.canGoBack == true }
    var canGoForward: Bool {
        if let web, web.hasHistory { return web.canGoForward }
        return position + 1 < history.count
    }
    var frame: Frame? {
        if case .ready(let frame) = content { return frame }
        return nil
    }

    // MARK: Lifecycle

    func show() {
        isVisible = true
        lastActive = .now
    }

    func hide() {
        guard isVisible else { return }
        isVisible = false
        preview = nil
        lastActive = .now
        stateIsStale = true
    }

    /// The state to save when it changed since the last call.
    func takeState() -> Library.SavedState {
        guard stateIsStale else { return .unchanged }
        stateIsStale = false
        switch content {
        case .web(let web): return .replaced(web.session)
        case .suspended(let state): return .replaced(state)
        case .archived: return .unchanged
        default: return .replaced(nil)
        }
    }

    /// Releases live content if nothing happened since `revision` was read.
    @discardableResult
    func suspend(at revision: UUID) -> Bool {
        guard revision == self.revision, lifecycle.canBecome(.suspended), url != nil else { return false }
        let state = web?.session
        savedTitle = title
        history[position] = url
        web?.close()
        page = nil
        replace(.suspended(state))
        stateIsStale = true
        return true
    }

    /// Drops the in-memory state once it is on disk.
    func archive() {
        guard lifecycle.canBecome(.archived), !stateIsStale else { return }
        replace(.archived)
    }

    /// Hidden tabs wake only for `reading`. A tab hidden again before its state arrived stays at rest.
    func wake(at revision: UUID, state: Data?, reading: Bool = false) {
        guard revision == self.revision, isResting, isVisible || reading else { return }
        guard let url = history[position] else { return replace(.start) }
        if url.isFileURL && !webFiles.contains(url) {
            replace(.loading)
        } else {
            replace(.web(WebPage(state.map { .session($0, url) } ?? .address(url), context: context)))
        }
    }

    func setPreview(_ image: CGImage?, at revision: UUID) {
        if revision == self.revision && isVisible || image == nil { preview = image }
    }

    /// After its process died, a visible page reloads at the same place and a hidden one rests until it is shown.
    /// A page that dies again right away stays down until the user asks for it.
    func recover() {
        guard let web else { return }
        let again = Date.now.timeIntervalSince(lastCrash) < 60
        lastCrash = .now
        if isVisible && again { return web.stayDown() }
        let state = web.session, url = web.url
        savedTitle = title
        history[position] = url
        web.close()
        replace(isVisible ? .web(WebPage(state.map { .session($0, url) } ?? .address(url), context: context)) : .suspended(state))
        stateIsStale = true
    }

    func close() {
        web?.close()
        replace(.start)
    }

    private func replace(_ next: Content) {
        reader = nil
        revision = UUID()
        content = next
    }

    // MARK: Navigation

    // Keep WebKit's live history while browsing, then save its URLs when leaving the view.
    private func saveWebHistory() {
        guard let web else { return }
        let list = web.view.backForwardList
        let back = list.backList.map(\.url)
        let forward = list.forwardList.map(\.url)
        // Following a link branches away from any previously saved forward entries.
        let end = web.hasHistory ? history.count : position + 1
        history.replaceSubrange(position..<end, with: back + [list.currentItem?.url ?? web.url] + forward)
        position += back.count
    }

    func visit(_ target: URL?) {
        if url == target { reload(); return }
        if let web, let target, target.isWebAddress, !web.loading,
           web.failure == nil, web.view.backForwardList.currentItem != nil {
            reader = nil
            web.load(target)
            return
        }
        saveWebHistory()
        history.removeSubrange((position + 1)...)
        history.append(target)
        position += 1
        showCurrent()
    }

    func back() {
        if reader != nil { reader = nil; return }
        if web?.back() == true { return }
        guard position > 0 else { return }
        saveWebHistory()
        position -= 1
        showCurrent()
    }

    func forward() {
        if let web, web.canGoForward { web.view.goForward(); return }
        guard canGoForward else { return }
        saveWebHistory()
        position += 1
        showCurrent()
    }

    func reload() {
        if let web { web.reload() } else { showCurrent() }
    }

    func openWithWebKit() {
        guard let url = history[position], url.isFileURL else { return }
        webFiles.insert(url)
        showCurrent()
    }

    private func showCurrent() {
        web?.close()
        page = nil
        preview = nil
        stateIsStale = true
        guard let target = history[position] else { return replace(.start) }
        replace(target.isFileURL && !webFiles.contains(target) ? .loading : .web(WebPage(.address(target), context: context)))
    }

    func render(width: Int, using renderer: Renderer) async {
        guard let url, url.isFileURL, web == nil, !isResting else { return }
        let current = revision
        do {
            if frame?.image.width == width { return }
            if page != nil { try await Task.sleep(for: .milliseconds(90)) }
            let snapshot: LocalPage
            if let page { snapshot = page } else { snapshot = try await LocalPage.read(url) }
            guard !Task.isCancelled, current == revision else { return }
            page = snapshot
            let image = try await renderer.render(snapshot.bytes, width: width)
            guard !Task.isCancelled, current == revision else { return }
            content = .ready(Frame(page: snapshot, image: image))
        } catch {
            guard !Task.isCancelled, current == revision else { return }
            content = .failed(error.localizedDescription)
        }
    }
}
