import Observation
import UniformTypeIdentifiers
import WebKit

/// One window's worth of browsing: its workspaces, what is visible, and when tabs rest.
@MainActor @Observable final class Browser {
    enum Panel: Equatable { case palette, recall, downloads, workspaces, research }

    let isPrivate: Bool
    private(set) var profiles: [Profile]
    private(set) var workspaces: [Workspace]
    private(set) var workspace: Workspace
    private(set) var closed: [ClosedTab]
    let downloads: Downloads
    var settings: Settings { didSet { if settings != oldValue { settingsChanged() } } }
    var address = ""
    var focusRequest = 0
    var findRequest = 0
    var isFinding = false
    var findText = ""
    @ObservationIgnored private weak var finding: Tab?
    var panel: Panel?
    var message: String?
    var showsAutomation = false
    let chatGPT = ChatGPTSession()
    let activity: ActivityHistory
    @ObservationIgnored let helper = ProviderHelper(executable: Bundle.main.bundleURL.appending(path: "Contents/MacOS/Bloodletter"))
    /// A short confirmation that fades by itself.
    var notice: String?
    @ObservationIgnored var memories: [UUID: Task<Recall?, Never>] = [:]
    @ObservationIgnored lazy var pictureReader = PictureReader()
    @ObservationIgnored var savedOffers: [ContextOffer] = []
    @ObservationIgnored var madeResearch: ResearchSession?
    @ObservationIgnored var madeAutomation: AutomationSession?

    @ObservationIgnored let library: Library?
    @ObservationIgnored private var contexts: [UUID: WebContext] = [:]
    @ObservationIgnored private var pictures: [UUID: Previews] = [:]
    @ObservationIgnored private var shown: [Tab] = []
    @ObservationIgnored private weak var focusedTab: Tab?
    @ObservationIgnored var policy = EvictionPolicy.forThisMac()
    @ObservationIgnored private var savedTabs: [UUID: (record: TabRecord, position: Int)] = [:]
    @ObservationIgnored private var savedWorkspaces: [UUID: (record: WorkspaceRecord, position: Int)] = [:]
    @ObservationIgnored private var savedCurrent: UUID?
    @ObservationIgnored private var closing: [(record: TabRecord, position: Int, state: Library.SavedState)] = []
    @ObservationIgnored private var removedTabs: [UUID] = []
    @ObservationIgnored private var removedWorkspaces: [UUID] = []
    /// Bytes of addresses the user deleted in this session. Saved page state that mentions one is not written again.
    @ObservationIgnored private var forgotten: [Data] = []
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var saveSoon: Task<Void, Never>?
    @ObservationIgnored private var maintenance: Task<Void, Never>?
    @ObservationIgnored private var pressureSource: DispatchSourceMemoryPressure?
    @ObservationIgnored private(set) var sweeping = false

    /// A window that keeps nothing. Its cookies and history live in memory and go with it.
    init() {
        isPrivate = true
        library = nil
        let profile = Profile(name: "Private")
        let context = WebContext(profile: profile, library: nil)
        let only = Workspace(name: "Private", context: context)
        profiles = [profile]
        closed = []
        settings = Settings()
        downloads = Downloads(library: nil)
        activity = ActivityHistory(library: nil)
        contexts = [profile.id: context]
        workspaces = [only]
        workspace = only
        finishSetup()
        startMaintenance()
    }

    init(library: Library, session: Library.Session) {
        let people = session.profiles.isEmpty ? [Profile(name: "Personal")] : session.profiles
        let made = Dictionary(uniqueKeysWithValues: people.map { profile in
            (profile.id, WebContext(profile: profile, library: library, decisions: session.decisions.filter { $0.profile == profile.id }))
        })
        let tabs = Dictionary(grouping: session.tabs.filter { session.settings.reopensTabs || $0.pinned }, by: \.workspace)
        let restored = session.workspaces.compactMap { record in
            made[record.profile].map { Workspace(record, tabs: tabs[record.id] ?? [], context: $0) }
        }
        let places = restored.isEmpty ? [Workspace(name: "Home", context: made[people[0].id]!)] : restored
        isPrivate = false
        self.library = library
        profiles = people
        contexts = made
        closed = session.closed
        settings = session.settings
        downloads = Downloads(library: library, records: session.downloads)
        activity = ActivityHistory(library: library)
        workspaces = places
        workspace = places.first { $0.id == session.current } ?? places[0]
        switch session.recovery {
        case .restoredBackup: message = "Ichor’s saved tabs were damaged, so it restored the most recent good copy. The damaged file is kept in \(library.folder.path)."
        case .startedEmpty: message = "Ichor’s saved tabs were damaged and there was no good copy, so it starts empty. The damaged file is kept in \(library.folder.path)."
        case nil: break
        }
        finishSetup()
        // Rows for tabs that no longer load, or that the user chose not to reopen, become closed tabs.
        let live = Set(workspaces.flatMap { $0.tabs.map(\.id) })
        for record in session.tabs {
            if live.contains(record.id) { savedTabs[record.id] = (record, -1) }
            else {
                closing.append((record, 0, .unchanged))
                if record.url != nil { closed.insert(ClosedTab(tab: record, closed: .now), at: 0) }
            }
        }
        if session.profiles.isEmpty { Task { try? await library.save(profiles[0], position: 0) } }
        startMaintenance()
    }

    private func finishSetup() {
        chatGPT.store = workspace.context.store
        for context in contexts.values { context.host = self }
        downloads.settings = { [weak self] in self?.settings ?? Settings() }
        refreshVisibility()
    }

    // MARK: Tabs

    var tabs: [Tab] { workspace.tabs }
    var selected: Tab {
        get { workspace.focused }
        set { select(newValue) }
    }

    private func home(of tab: Tab) -> Workspace? { workspaces.first { $0.tabs.contains { $0 === tab } } }

    func select(_ tab: Tab) {
        guard let home = home(of: tab) else { return }
        home.layout.show(tab.id)
        if home !== workspace { open(home) }
        refreshVisibility()
    }

    /// Brings the visible panes in line with the layout. The only place tabs become active or warm.
    private func refreshVisibility() {
        let visible = workspace.visible
        for tab in shown where !visible.contains(where: { $0 === tab }) {
            if let page = tab.web { paused(page) }
            tab.hide()
        }
        for tab in visible where !tab.isVisible {
            tab.show()
            if let page = tab.web { resumed(page) }
            if tab.isResting { wake(tab) }
        }
        shown = visible
        let next = workspace.focused
        if next !== focusedTab {
            focusedTab?.isFocused = false
            next.isFocused = true
            focusedTab = next
        }
        if !visible.contains(where: { $0.url == nil }) { Etching.scheduleRelease() }
        if isFinding && finding !== selected { endFind() }
        saveLater()
    }

    private func wake(_ tab: Tab) {
        let pictures = previews(for: tab.context)
        if case .suspended(let state) = tab.content {
            tab.wake(at: tab.revision, state: state)
            let awake = tab.revision
            Task {
                let picture = await pictures.load(tab.id)
                if tab.web?.painted == false { tab.setPreview(picture, at: awake) }
            }
            return
        }
        let resting = tab.revision
        Task {
            tab.setPreview(await pictures.load(tab.id), at: resting)
            let state = try? await library?.state(of: tab.id)
            tab.wake(at: resting, state: state)
        }
    }

    /// Loads a resting tab without showing it. The next sweep puts it back to rest.
    func wakeInBackground(_ tab: Tab) async throws -> WebPage {
        let resting = tab.revision
        let state: Data? = if case .suspended(let state) = tab.content { state } else { try await library?.state(of: tab.id) }
        tab.wake(at: resting, state: state, reading: true)
        guard let page = tab.web else { throw Message("This tab could not be read.") }
        page.start()
        try await page.settle()
        return page
    }

    func tab(_ id: UUID) -> Tab? {
        for workspace in workspaces { if let tab = workspace[id] { return tab } }
        return nil
    }

    func insert(_ tab: Tab) {
        workspace.insert(tab, after: selected)
        select(tab)
    }

    @discardableResult
    func newTab(_ url: URL? = nil, after other: Tab? = nil, select: Bool = true) -> Tab {
        let tab = Tab(context: workspace.context)
        let home = other.flatMap(home(of:)) ?? workspace
        home.insert(tab, after: other)
        if let url { tab.visit(url) }
        if select { self.select(tab) } else { tab.web?.start(); saveLater() }
        return tab
    }

    /// Closes a tab. One that never showed anything is not worth remembering.
    func close(_ tab: Tab, remembered: Bool = true) {
        guard let home = home(of: tab) else { return }
        let position = home.tabs.firstIndex { $0 === tab } ?? 0
        if !isPrivate && remembered && tab.url != nil {
            tab.stateIsStale = !(tab.lifecycle == .archived)
            let record = tab.record(in: home.id)
            closing.append((record, position, kept(tab.takeState())))
            closed.insert(ClosedTab(tab: record, closed: .now), at: 0)
            if closed.count > Library.closedLimit { closed.removeLast() }
        } else {
            removedTabs.append(tab.id)
        }
        savedTabs[tab.id] = nil
        tab.hide()
        home.remove(tab)
        tab.close()
        let pictures = previews(for: home.context)
        Task { await pictures.remove([tab.id]) }
        refreshVisibility()
    }

    func closeOthers() {
        for tab in workspace.tabs where !tab.pinned && !workspace.layout.tabs.contains(tab.id) { close(tab) }
    }

    func reopenClosed(_ choice: ClosedTab? = nil) async {
        await flush()
        guard let library, let item = choice ?? closed.first, let index = closed.firstIndex(where: { $0.id == item.id }) else { return }
        closed.remove(at: index)
        let home = workspaces.first { $0.id == item.tab.workspace } ?? workspace
        let tab = Tab(context: home.context, record: item.tab)
        home.insert(tab)
        var changes = Library.Changes()
        changes.tabs = [(tab.record(in: home.id), home.tabs.count, .unchanged)]
        changes.reopenedTabs = [tab.id]
        try? await library.apply(changes)
        select(tab)
    }

    /// Reopens everything closed in the same minute as the last tab, such as a finished session.
    func reopenLastSession() async {
        guard let last = closed.first?.closed else { return }
        for item in closed.filter({ last.timeIntervalSince($0.closed) < 60 }).reversed() { await reopenClosed(item) }
    }

    func home(ofClosed item: ClosedTab) -> WebContext? { workspaces.first { $0.id == item.tab.workspace }?.context }

    /// Removes closed tabs, page state, downloads and pictures that mention something deleted from history.
    /// Open tabs stay open. Those at rest lose back entries that mention it.
    func forgetTraces(of needles: [String], in context: WebContext, closedTabs matches: (ClosedTab) -> Bool, downloads wanted: (DownloadRecord) -> Bool,
                      pictures matching: (Tab) -> Bool) async {
        forgotten += needles.map { Data($0.utf8) }
        await flush()
        let owned = Set(workspaces.filter { $0.context === context }.map(\.id))
        let gone = closed.filter { owned.contains($0.tab.workspace) && matches($0) }.map(\.id)
        let saved = downloads.items.filter { item in
            item.record.state != .running && item.record.profile == context.profile.id && wanted(item.record)
        }
        let removed = (try? await library?.forget(needles, closedTabs: gone, downloads: saved.map(\.id), profile: context.profile.id)) ?? []
        closed.removeAll { gone.contains($0.id) || removed.contains($0.id) }
        for item in saved { downloads.drop(item) }
        await previews(for: context).remove(workspaces.filter { $0.context === context }.flatMap(\.tabs).filter(matching).map(\.id))
    }

    private func kept(_ state: Library.SavedState) -> Library.SavedState {
        if case .replaced(let data?) = state, forgotten.contains(where: { data.range(of: $0) != nil }) { return .replaced(nil) }
        return state
    }

    func cycle(_ step: Int) {
        guard let index = tabs.firstIndex(where: { $0 === selected }) else { return }
        select(tabs[(index + step + tabs.count) % tabs.count])
    }

    func select(number: Int) {
        guard let tab = number == 9 ? tabs.last : tabs.indices.contains(number - 1) ? tabs[number - 1] : nil else { return }
        select(tab)
    }

    func togglePin(_ tab: Tab) { workspace.move(tab, to: tab.pinned ? .loose : .pinned); saveLater() }
    func move(_ tab: Tab, to destination: Workspace.Destination, before other: Tab? = nil) {
        workspace.move(tab, to: destination, before: other)
        saveLater()
    }
    func nudge(_ step: Int) { workspace.nudge(selected, by: step); saveLater() }
    func groupSelected(named name: String = "New Group") { workspace.group([selected], named: name); saveLater() }
    func update(_ group: UUID, _ change: (inout TabGroup) -> Void) { workspace.update(group, change); saveLater() }
    func ungroup(_ group: UUID) { workspace.ungroup(group); saveLater() }

    // MARK: Panes

    /// Opens another pane, using the most recent hidden tab or a new one.
    func split(_ axis: Layout.Axis, with tab: Tab? = nil) {
        guard workspace.layout.tabs.count < Layout.maximumPanes else { return }
        let other = tab ?? Tab(context: workspace.context)
        if tab == nil { workspace.insert(other, after: selected) }
        if workspace.layout.split(axis, showing: other.id) { refreshVisibility() }
    }

    func closePane() {
        guard workspace.layout.isSplit else { return }
        workspace.layout.remove(selected.id, fallback: selected.id)
        refreshVisibility()
    }

    func focusPane(_ step: Int) { workspace.layout.focusNext(step); refreshVisibility() }
    func resize(_ split: UUID, to fraction: Double) { workspace.layout.resize(split, to: fraction); saveLater() }

    // MARK: Workspaces and profiles

    func open(_ next: Workspace) {
        guard next !== workspace else { return }
        // Research defaults to the profile it was opened in.
        if next.context !== workspace.context { madeResearch?.cancel(); madeResearch = nil }
        workspace = next
        chatGPT.store = next.context.store
        refreshVisibility()
    }

    @discardableResult
    func newWorkspace(named name: String, profile: Profile? = nil) -> Workspace {
        let context = context(for: profile ?? workspace.context.profile)
        let made = Workspace(name: name, context: context)
        workspaces.append(made)
        open(made)
        return made
    }

    func rename(_ target: Workspace, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty { target.name = String(clean.prefix(60)); saveLater() }
    }

    func delete(_ target: Workspace) {
        guard workspaces.count > 1, let index = workspaces.firstIndex(where: { $0 === target }) else { return }
        for tab in target.tabs { tab.hide(); tab.close(); savedTabs[tab.id] = nil }
        workspaces.remove(at: index)
        closed.removeAll { $0.tab.workspace == target.id }
        savedWorkspaces[target.id] = nil
        removedWorkspaces.append(target.id)
        let pictures = previews(for: target.context), ids = target.tabs.map(\.id)
        Task { await pictures.remove(ids) }
        if target === workspace { open(workspaces[min(index, workspaces.count - 1)]) }
        refreshVisibility()
    }

    func cycleWorkspace(_ step: Int) {
        guard let index = workspaces.firstIndex(where: { $0 === workspace }) else { return }
        open(workspaces[(index + step + workspaces.count) % workspaces.count])
    }

    func context(for profile: Profile) -> WebContext {
        if let context = contexts[profile.id] { return context }
        let context = WebContext(profile: profile, library: library)
        context.host = self
        contexts[profile.id] = context
        return context
    }

    func newProfile(named name: String) async -> Profile {
        let profile = Profile(name: name)
        profiles.append(profile)
        do { try await library?.save(profile, position: profiles.count - 1) } catch { report(error) }
        return profile
    }

    func rename(_ profile: Profile, to name: String) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }), !name.isEmpty else { return }
        profiles[index].name = name
        let changed = profiles[index]
        Task { try? await library?.save(changed, position: index) }
    }

    /// Deletes a profile's workspaces, website data, history and pictures. The last profile stays.
    func delete(_ profile: Profile) async {
        guard profiles.count > 1 else { return }
        let owned = workspaces.filter { $0.context.profile.id == profile.id }
        if owned.count == workspaces.count { newWorkspace(named: "Home", profile: profiles.first { $0.id != profile.id }) }
        for workspace in owned { delete(workspace) }
        await flush()
        profiles.removeAll { $0.id == profile.id }
        contexts[profile.id] = nil
        memories[profile.id] = nil
        pictures[profile.id] = nil
        for item in downloads.items where item.record.profile == profile.id { await downloads.cancel(item); downloads.remove(item) }
        do {
            try await library?.delete(profile: profile.id)
            // WebKit refuses while a closing page still holds the store.
            for _ in 0..<20 {
                if await removeStore(profile.id) { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            message = "Website data for \(profile.name) is still in use. Ichor will delete it the next time it starts."
        } catch { report(error) }
    }

    /// The library remembers a store until WebKit has really removed it.
    private func removeStore(_ id: UUID) async -> Bool {
        guard (try? await WKWebsiteDataStore.remove(forIdentifier: id)) != nil else { return false }
        try? await library?.finishedRemoving(store: id)
        return true
    }

    // MARK: Resting

    private func previews(for context: WebContext) -> Previews {
        if let found = pictures[context.profile.id] { return found }
        let made = Previews(folder: library?.folder(for: context.profile.id).appending(path: "Previews"))
        pictures[context.profile.id] = made
        return made
    }

    /// Suspends one hidden tab, or says why it must stay live.
    func suspend(_ tab: Tab) async -> Set<Protection> {
        guard tab.lifecycle == .warm, tab.url != nil else { return [] }
        if tab.keptAwake { return [.kept] }
        let revision = tab.revision
        if let web = tab.web {
            let visit = web.visit
            let reasons = await web.protections()
            guard reasons.isEmpty else { return reasons }
            // A picture is a copy of the page, so it follows the same rules as history.
            let memory = await memory(of: tab.context)
            let excluded = await memory?.isExcluded(web.url) ?? false
            if !excluded, !(await web.asksForSecrets()), let picture = await web.picture() { await previews(for: tab.context).save(picture, for: tab.id) }
            else { await previews(for: tab.context).remove([tab.id]) }
            // The page kept running during those awaits.
            guard web.visit == visit, !web.loading, web.prompts.isEmpty, !web.hasUnsavedText else { return [.loading] }
        }
        tab.suspend(at: revision)
        return []
    }

    func sweep(_ pressure: Pressure = .normal, now: Date = .now) async {
        guard !sweeping else { return }
        sweeping = true
        defer { sweeping = false }
        if settings.suspendsIdleTabs || pressure > .normal {
            var protected = Set<UUID>()
            for _ in 0..<2 {
                let warm = workspaces.flatMap(\.tabs).filter { $0.lifecycle == .warm && $0.url != nil }
                let candidates = warm.map {
                    EvictionPolicy.Candidate(id: $0.id, lastActive: $0.lastActive, bytes: $0.web?.bytes ?? 0, pinned: $0.pinned,
                                             protected: $0.keptAwake || protected.contains($0.id))
                }
                let chosen = Set(policy.evictions(from: candidates, pressure: pressure, now: now))
                guard !chosen.isEmpty else { break }
                for tab in warm where chosen.contains(tab.id) {
                    if !(await suspend(tab)).isEmpty { protected.insert(tab.id) }
                }
            }
        }
        guard !isPrivate else { return }
        await flush()
        for tab in workspaces.flatMap(\.tabs) where tab.lifecycle == .suspended && (pressure > .normal || now.timeIntervalSince(tab.lastActive) > 120) {
            tab.archive()
        }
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
                    for store in (try? await self.library?.storesToRemove()) ?? [] { _ = await self.removeStore(store) }
                    try? await self.library?.backUp()
                    for context in self.contexts.values {
                        await self.previews(for: context).prune(keeping: Set(self.workspaces.flatMap { $0.tabs.map(\.id) }))
                    }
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

    // MARK: Saving

    func saveLater() {
        guard library != nil, saveSoon == nil else { return }
        saveSoon = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self else { return }
            self.saveSoon = nil
            await self.flush()
        }
    }

    /// Told when the user changes settings, so open private windows follow.
    @ObservationIgnored var onSettings: ((Settings) -> Void)?

    private func settingsChanged() {
        onSettings?(settings)
        guard let library else { return }
        let settings = settings
        Task { try? await library.save(settings) }
    }

    /// Everything that differs from what is on disk. Comparing whole values means no edit can be forgotten.
    private func changes() -> Library.Changes {
        var changes = Library.Changes()
        for (position, workspace) in workspaces.enumerated() {
            let record = workspace.record
            if savedWorkspaces[workspace.id].map({ $0.record != record || $0.position != position }) ?? true {
                changes.workspaces.append((record, position))
            }
            for (position, tab) in workspace.tabs.enumerated() {
                let record = tab.record(in: workspace.id)
                let state = kept(tab.takeState())
                if case .unchanged = state, let saved = savedTabs[tab.id], saved.record == record, saved.position == position { continue }
                changes.tabs.append((record, position, state))
            }
        }
        changes.tabs += closing
        changes.closedTabs = closing.map(\.record.id)
        changes.removedTabs = removedTabs
        changes.removedWorkspaces = removedWorkspaces
        if savedCurrent != workspace.id { changes.current = workspace.id }
        closing = []
        removedTabs = []
        removedWorkspaces = []
        return changes
    }

    /// Writes pending changes in order. Returns once they are committed.
    func flush() async {
        guard let library else { return }
        let previous = saving
        let task = Task {
            await previous?.value
            let changes = changes()
            do {
                try await library.apply(changes)
                for item in changes.workspaces { savedWorkspaces[item.record.id] = (item.record, item.position) }
                let gone = Set(changes.closedTabs)
                for item in changes.tabs where !gone.contains(item.record.id) { savedTabs[item.record.id] = (item.record, item.position) }
                if let current = changes.current { savedCurrent = current }
            } catch {
                // Nothing was committed, so all of it is pending again.
                let gone = Set(changes.closedTabs)
                closing = changes.tabs.filter { gone.contains($0.record.id) } + closing
                removedTabs = changes.removedTabs + removedTabs
                removedWorkspaces = changes.removedWorkspaces + removedWorkspaces
                for tab in workspaces.flatMap(\.tabs) where tab.lifecycle != .archived { tab.stateIsStale = true }
                if message == nil { message = "Ichor couldn’t save your tabs. \(error.localizedDescription)" }
            }
        }
        saving = task
        await task.value
    }

    /// Runs before the app quits.
    func shutDown() async {
        maintenance?.cancel()
        pressureSource?.cancel()
        saveSoon?.cancel()
        // WebKit records a scroll position up to half a second after the scroll.
        if shown.contains(where: { $0.web != nil }) { try? await Task.sleep(for: .milliseconds(500)) }
        for tab in workspaces.flatMap(\.tabs) where tab.web != nil { tab.stateIsStale = true }
        for tab in shown { if let page = tab.web { paused(page) } }
        await downloads.interruptAll()
        await flush()
        try? await library?.backUp()
    }

    /// Ends a private window. Nothing it loaded outlives this call.
    func dispose() async {
        guard isPrivate else { return }
        maintenance?.cancel()
        pressureSource?.cancel()
        for item in downloads.running { await downloads.cancel(item) }
        downloads.clear()
        let contexts = contexts.values
        for tab in workspaces.flatMap(\.tabs) { tab.close() }
        for context in contexts { await context.clearWebsiteData() }
        self.contexts = [:]
        shown = []
    }

    private func report(_ error: Error) { message = error.localizedDescription }

    // MARK: Addresses

    func open(_ url: URL?) {
        guard let url, LocalPage.isLocal(url) || url.isWebAddress else {
            message = "Enter a web address, an absolute path or a local file URL."
            return
        }
        selected.visit(url)
        saveLater()
    }

    func submit() { go(address) }

    func go(_ text: String, inNewTab: Bool = false) {
        let target: URL?
        switch Address(text) {
        case .start: target = nil
        case .open(let url): target = url
        case .search(let words): target = settings.searchEngine.url(for: words)
        case .invalid: return open(nil)
        }
        if inNewTab { newTab(target) } else if let target { open(target) } else { selected.visit(nil) }
    }

    func openExternal(_ url: URL) {
        if selected.url != nil { newTab() }
        open(url)
    }

    // MARK: Find

    func beginFind() {
        guard selected.web != nil else { return }
        isFinding = true
        finding = selected
        findRequest += 1
    }

    func find(step: Int) {
        let text = findText
        if let reader = selected.reader { return reader.find(text, step: step) }
        guard let web = selected.web else { return }
        Task { await web.find(text, step: step) }
    }

    func endFind() {
        isFinding = false
        for tab in shown { tab.reader?.endFind() }
        for tab in shown { if let web = tab.web, web.finder != nil { Task { await web.endFind() } } }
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
                let bitmap = NSBitmapImageRep(cgImage: frame.image)
                guard let png = bitmap.representation(using: .png, properties: [:]) else {
                    throw Message("Couldn’t create the PNG image.")
                }
                try png.write(to: url, options: .atomic)
            } catch { self.message = error.localizedDescription }
        }
    }
}

extension Browser: PageHost {
    private func tab(of page: WebPage) -> Tab? {
        for workspace in workspaces { if let tab = workspace.tabs.first(where: { $0.web === page }) { return tab } }
        return nil
    }

    func page(_ page: WebPage, opens url: URL, inBackground: Bool) {
        newTab(url, after: tab(of: page), select: !inBackground)
    }

    func page(_ page: WebPage, opensWindowWith configuration: WKWebViewConfiguration) -> WebPage? {
        guard let opener = tab(of: page), let home = home(of: opener) else { return nil }
        let tab = Tab(context: opener.context, window: configuration)
        guard let made = tab.web else { return nil }
        page.linked.append { [weak made] in made != nil }
        made.linked.append { [weak page] in page != nil }
        home.insert(tab, after: opener)
        select(tab)
        return made
    }

    func pageWantsToClose(_ page: WebPage) { if let tab = tab(of: page) { close(tab) } }

    func page(_ page: WebPage, started download: WKDownload) {
        downloads.adopt(download, from: page)
        // A tab opened only to start a download has nothing to show.
        if let tab = tab(of: page), page.view.url == nil, page.view.backForwardList.currentItem == nil, tabs.count > 1, !tab.canGoBack { close(tab, remembered: false) }
    }

    func pageLeft(_ page: WebPage) {
        paused(page)
        page.record = nil
    }

    func pageCommitted(_ page: WebPage) {
        began(page)
        tab(of: page)?.stateIsStale = true
        saveLater()
    }

    func pageFinished(_ page: WebPage) {
        named(page)
        tab(of: page)?.stateIsStale = true
        saveLater()
    }

    func pagePainted(_ page: WebPage) {
        guard let tab = tab(of: page) else { return }
        tab.setPreview(nil, at: tab.revision)
    }

    func pageLostProcess(_ page: WebPage) {
        guard let tab = tab(of: page) else { return }
        tab.recover()
    }
}
