import Foundation

/// A window's browser state. Native applications supply a profile factory,
/// a memory budget and the small set of actions that touch platform resources.
@MainActor open class BrowserSession<Context: PageContext, Reader: ReadingSession, Frame: LocalFrame>
where Context: SendableMetatype, Reader: SendableMetatype, Frame: SendableMetatype {
    public typealias Tab = BrowserTab<Context, Reader, Frame>
    public typealias Workspace = BrowserWorkspace<Context, Reader, Frame>
    public typealias Factory = (Profile, Library?, [SiteDecision]) -> Context

    public let library: Library?
    public var isPrivate: Bool { library == nil }
    public private(set) var profiles: [Profile]
    public private(set) var workspaces: [Workspace]
    public private(set) var workspace: Workspace
    public private(set) var closed: [ClosedTab]
    public private(set) var contexts: [UUID: Context]
    public private(set) var shown: [Tab] = []
    public private(set) var sweeping = false
    private var requestedPressure = Pressure.normal
    public var policy: EvictionPolicy
    public var settings: Settings { didSet { if settings != oldValue { settingsChanged(); notifyChange() } } }
    public var message: String? { didSet { notifyChange() } }
    public var onChange: (() -> Void)?
    public var onSettings: ((Settings) -> Void)?
    private let factory: Factory
    private weak var focusedTab: Tab?
    public private(set) var memories: [UUID: Task<Recall?, Never>] = [:]
    /// Capture the profile's revision before opening Recall or starting a shared-link import.
    /// Check it again before handing an asynchronous result to storage.
    public private(set) var historyRevision: [UUID: UUID] = [:]
    private var erasing: [UUID: Int] = [:]
    private var exclusions: [UUID: Set<String>] = [:]
    private var pendingRemovals: [UUID] = []
    private var pruning: [UUID: Task<Void, Never>] = [:]
    private var savedProfiles: [Profile] = []
    private var savedSettings = Settings()
    private var savedTabs: [UUID: (record: TabRecord, position: Int)] = [:]
    private var savedWorkspaces: [UUID: (record: WorkspaceRecord, position: Int)] = [:]
    private var savedCurrent: UUID?
    private var closing: [(record: TabRecord, position: Int, state: Library.SavedState)] = []
    private var removedTabs: [UUID] = []
    private var removedWorkspaces: [UUID] = []
    private var saving: Task<Bool, Never>?
    private struct SavedCopy: Hashable {
        let profile: UUID
        let id: SnapshotID
    }
    private var savePosition: Task<Void, Never>?
    private var positions: [SavedCopy: (position: ReadingPosition, date: Date)] = [:]
    private var saveSoon: Task<Void, Never>?

    public init(library: Library?, session: Library.Session?, policy: EvictionPolicy, makeContext: @escaping Factory) {
        self.policy = policy
        self.factory = makeContext
        self.library = session == nil ? nil : library
        guard let library, let session else {
            let profile = Profile(name: "Private")
            let context = makeContext(profile, nil, [])
            let only = Workspace(name: "Private", context: context)
            profiles = [profile]
            closed = []
            settings = Settings()
            contexts = [profile.id: context]
            workspaces = [only]
            workspace = only
            return
        }
        var profileIDs = Set<UUID>(), workspaceIDs = Set<UUID>(), tabIDs = Set<UUID>()
        let people = session.profiles.isEmpty ? [Profile(name: "Personal")] : session.profiles.filter { profileIDs.insert($0.id).inserted }
        let made = Dictionary(uniqueKeysWithValues: people.map { profile in
            (profile.id, makeContext(profile, library, session.decisions.filter { $0.profile == profile.id }))
        })
        let spaces = session.workspaces.filter { made[$0.profile] != nil && workspaceIDs.insert($0.id).inserted }
        let records = session.tabs.filter { workspaceIDs.contains($0.workspace) && tabIDs.insert($0.id).inserted }
        let tabs = Dictionary(grouping: records.filter { session.settings.reopensTabs || $0.pinned }, by: \.workspace)
        let restored = spaces.map { record in
            Workspace(record, tabs: tabs[record.id] ?? [], context: made[record.profile]!)
        }
        let places = restored.isEmpty ? [Workspace(name: "Home", context: made[people[0].id]!)] : restored
        profiles = people
        contexts = made
        exclusions = session.exclusions
        pendingRemovals = session.pendingRemovals
        closed = Array(session.closed.filter {
            workspaceIDs.contains($0.tab.workspace) && $0.tab.url != nil && tabIDs.insert($0.id).inserted
        }.prefix(Library.closedLimit))
        settings = session.settings
        savedSettings = session.settings
        savedProfiles = session.profiles
        workspaces = places
        workspace = places.first { $0.id == session.current } ?? places[0]
        switch session.recovery {
        case .restoredBackup: message = "Ichor’s saved tabs were damaged, so it restored the most recent good copy. The damaged file is kept in \(library.folder.path)."
        case .startedEmpty: message = "Ichor’s saved tabs were damaged and there was no good copy, so it starts empty. The damaged file is kept in \(library.folder.path)."
        case nil: break
        }
        for record in records {
            if session.settings.reopensTabs || record.pinned { savedTabs[record.id] = (record, -1) }
            else if record.url != nil { remember(record, position: 0, state: .unchanged) }
            else { removedTabs.append(record.id) }
        }
        let firstLaunch = session.profiles.isEmpty
        let review = session.archiveChecks
        if firstLaunch || !review.isEmpty {
            saving = Task {
                do {
                    if firstLaunch { try await savePreferences(in: library) }
                    if !review.isEmpty {
                        let gone = try await library.repairArchives(review, sessionURLs: { Tab.sessionURLs($0) },
                                                                    scroll: { Context.Page.sessionScroll($0, at: $1, in: $2) })
                        if !gone.isEmpty { closed.removeAll { gone.contains($0.id) }; notifyChange() }
                    }
                    return true
                }
                catch { report(error); return false }
            }
        }
    }

    deinit { for task in pruning.values { task.cancel() } }

    public func startSession() {
        for context in contexts.values { connect(context) }
        refreshVisibility()
        guard !pendingRemovals.isEmpty else { return }
        let pending = pendingRemovals
        pendingRemovals = []
        Task { [weak self] in
            for id in pending {
                guard let self else { return }
                await finishRemoving(Profile(id: id, name: ""))
            }
        }
    }

    public func memory(of context: Context) async -> Recall? {
        let id = context.profile.id
        guard let library, !context.isPrivate, contexts[id] === context else { return nil }
        if let opening = memories[id] {
            let result = await opening.value
            return contexts[id] === context ? result : nil
        }
        let folder = library.folder(for: id)
        let opening = Task { [weak self] () -> Recall? in
            guard !Task.isCancelled, self?.contexts[id] === context else { return nil }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let memory = try await Recall.open(folder)
                let excluded = await memory.excludedSites
                guard !Task.isCancelled, self?.contexts[id] === context else { return nil }
                self?.exclusions[id] = Set(excluded)
                if let damage = memory.damage {
                    self?.message = "The history of \(context.profile.name) was damaged, so it starts again empty. The damaged file is kept until you delete any history."
                        + (damage.lostPolicy ? " Your excluded sites could not be read, so Ichor is not remembering pages until you turn that on again in Settings." : "")
                }
                self?.pruning[id] = Task.detached(priority: .background) { [weak memory] in
                    while !Task.isCancelled && memory != nil {
                        try? await memory?.prune()
                        try? await Task.sleep(for: .seconds(86400))
                    }
                }
                return memory
            } catch {
                guard !Task.isCancelled, self?.contexts[id] === context else { return nil }
                self?.message = "Ichor can’t open the history of \(context.profile.name), so nothing new will be remembered. \(error.localizedDescription)"
                return nil
            }
        }
        memories[id] = opening
        let result = await opening.value
        return contexts[id] === context ? result : nil
    }

    public func notifyChange() { onChange?() }
    open func connect(_ context: Context) {}
    public func paused(_ page: Context.Page) {
        if let tab = owner(of: page) { tab.visits.pause(position: tab.reader?.position) }
    }
    public func resumed(_ page: Context.Page) { owner(of: page)?.visits.resume() }

    public func pageLostProcess(_ page: Context.Page) {
        guard let tab = owner(of: page) else { return }
        let interrupted = tab.isDownloadOnly
        tab.recover(excluding: exclusions[tab.context.profile.id] ?? [])
        if interrupted { saveLater() }
        if interrupted && tab === selected { message = "The download was interrupted. Open the link to try again." }
        else { notifyChange() }
    }

    open func visibilityChanged() {}
    open func profileChanged() {}
    open func removed(_ tabs: [UUID], from context: Context) {}
    open func removeData(for profile: Profile) async throws {}

    public func owner(of page: Context.Page) -> Tab? {
        if selected.web === page { return selected }
        for space in workspaces {
            if let tab = space.tabs.first(where: { $0.web === page }) { return tab }
        }
        return nil
    }

    public func began(_ page: Context.Page, in tab: Tab) {
        guard !isPrivate, tab.web === page, tab.canRemember, owner(of: page) === tab else { return }
        let context = tab.context, date = Date.now
        let profile = context.profile.id, revision = historyRevision[context.profile.id]
        // Decide before scheduling the visit. A later Allow can precede
        // the database write for a page opened during an exclusion.
        if !page.url.isExcluded(from: exclusions[profile] ?? []) {
            tab.visits.begin(page, visible: tab.isVisible, at: date) { [weak self] in
                guard let self, let memory = await memory(of: context), historyRevision[profile] == revision else { return nil }
                return memory
            }
        }
        tab.committed(on: page, at: date)
    }

    /// A restored backup may hold excluded URLs solely in an engine's private
    /// back list. Check before handing any bytes to the foreground or background page.
    public func archivedState(of tab: Tab) async throws -> Data? {
        let revision = tab.revision
        guard let state = try await library?.state(of: tab.id), revision == tab.revision, home(of: tab) != nil else { return nil }
        if let sites = exclusions[tab.context.profile.id], !tab.permits(state, excluding: sites) {
            tab.stateIsStale = true
            guard tab.canRemember, tab.url?.isExcluded(from: sites) == false else { return nil }
            return TabRestore.withoutEngine(state, at: tab.url, in: tab.context.profile.id, scroll: Context.Page.sessionScroll)
        }
        return state
    }

    open func wake(_ tab: Tab) {
        let revision = tab.revision
        if case .suspended(let state) = tab.content {
            tab.wake(at: revision, state: state)
            return
        }
        Task {
            let state = try? await archivedState(of: tab)
            tab.wake(at: revision, state: state)
            notifyChange()
        }
    }

    // MARK: Tabs

    public var tabs: [Tab] { workspace.tabs }
    public var selected: Tab {
        get { workspace.focused }
        set { select(newValue) }
    }

    public func home(of tab: Tab) -> Workspace? {
        guard !tab.isClosed, let owner = tab.owner, workspaces.contains(where: { $0 === owner }) else { return nil }
        return owner
    }

    public func select(_ tab: Tab) {
        guard let home = home(of: tab) else { return }
        if let group = tab.group { home.update(group) { $0.collapsed = false } }
        home.layout.show(tab.id)
        if home !== workspace { open(home) } else { refreshVisibility() }
    }

    public func refreshVisibility() {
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
        visibilityChanged()
        saveLater()
        notifyChange()
    }

    public func tab(_ id: UUID) -> Tab? {
        for workspace in workspaces { if let tab = workspace[id] { return tab } }
        return nil
    }

    public func insert(_ tab: Tab) {
        guard tab.context === workspace.context, tab.owner == nil, self.tab(tab.id) == nil,
              !closed.contains(where: { $0.id == tab.id }), !removedTabs.contains(tab.id) else { return }
        workspace.insert(tab, after: selected)
        select(tab)
    }

    @discardableResult
    public func newTab(_ url: URL? = nil, after other: Tab? = nil, select: Bool = true) -> Tab {
        let home = other.flatMap(home(of:)) ?? workspace
        let tab = Tab(context: home.context)
        guard contexts[home.context.profile.id] === home.context else { return tab }
        if let other, other.owner !== home || other.isClosed { return tab }
        home.insert(tab, after: other)
        if let url { tab.visit(url) }
        if select { self.select(tab) } else { saveLater(); notifyChange() }
        return tab
    }

    private func remember(_ record: TabRecord, position: Int, state: Library.SavedState) {
        closing.append((record, position, state))
        closed.insert(ClosedTab(tab: record, closed: .now), at: 0)
        if closed.count > Library.closedLimit {
            let expired = closed.removeLast()
            closing.removeAll { $0.record.id == expired.id }
            removedTabs.append(expired.id)
        }
    }

    public func close(_ tab: Tab, remembered: Bool = true) {
        guard let home = home(of: tab) else { return }
        retire(tab, in: home, remembered: remembered)
        removed([tab.id], from: home.context)
        refreshVisibility()
    }

    private func retire(_ tab: Tab, in home: Workspace, remembered: Bool) {
        let position = home.tabs.firstIndex { $0 === tab } ?? 0
        let excluded = exclusions[home.context.profile.id] ?? []
        if !isPrivate && remembered && tab.canRemember && tab.url?.isExcluded(from: excluded) != true {
            tab.stateIsStale = tab.lifecycle != .archived
            let snapshot = tab.snapshot(in: home.id, excluding: excluded)
            remember(snapshot.record, position: position, state: snapshot.state)
        } else if !isPrivate {
            removedTabs.append(tab.id)
        }
        savedTabs[tab.id] = nil
        tab.visits.pause(position: tab.reader?.position)
        home.remove(tab)
        tab.close()
    }

    public func closeOthers() {
        let home = workspace, visible = Set(workspace.layout.tabs)
        let hidden = home.tabs.filter { !$0.pinned && !visible.contains($0.id) }
        guard !hidden.isEmpty else { return }
        for tab in hidden { retire(tab, in: home, remembered: true) }
        removed(hidden.map(\.id), from: home.context)
        refreshVisibility()
    }

    public var recentlyClosed: [ClosedTab] {
        guard !closed.isEmpty else { return [] }
        let spaces = Set(workspaces.lazy.filter { $0.context === self.workspace.context }.map(\.id))
        return closed.filter { spaces.contains($0.tab.workspace) }
    }

    public func reopenClosed(_ choice: ClosedTab? = nil) async {
        let context = workspace.context, focus = selected
        let revision = historyRevision[context.profile.id]
        func current() -> Bool {
            !Task.isCancelled && workspace.context === context && selected === focus
                && historyRevision[context.profile.id] == revision && erasing[context.profile.id] == nil
        }
        guard let library, let requested = choice ?? recentlyClosed.first,
              home(ofClosed: requested) === context, current(), await saveChanges(), current(),
              let index = closed.firstIndex(where: { $0.id == requested.id && $0.closed == requested.closed }),
              tab(requested.id) == nil,
              let home = workspaces.first(where: { $0.id == closed[index].tab.workspace && $0.context === context }) else { return }
        let item = closed.remove(at: index)
        let tab = Tab(context: home.context, record: item.tab)
        home.insert(tab)
        var changes = Library.Changes()
        changes.tabs = [(tab.record(in: home.id), home.tabs.firstIndex(where: { $0 === tab }) ?? 0, .unchanged)]
        changes.reopenedTabs = [tab.id]
        do {
            try await library.apply(changes)
            if current(), tab.owner === home { select(tab) } else { saveLater(); notifyChange() }
        } catch {
            if self.home(of: tab) === home {
                let unchanged = historyRevision[home.context.profile.id] == revision && tab.record(in: home.id).history == item.tab.history
                home.remove(tab)
                tab.close()
                if unchanged {
                    closed.insert(item, at: min(index, closed.count))
                }
                refreshVisibility()
            }
            report(error)
        }
    }

    public func reopenLastSession() async {
        let context = workspace.context, items = recentlyClosed
        guard let last = items.first?.closed else { return }
        let revision = historyRevision[context.profile.id]
        for item in items.prefix(while: { last.timeIntervalSince($0.closed) < 60 }).reversed() {
            guard !Task.isCancelled, workspace.context === context, historyRevision[context.profile.id] == revision else { return }
            await reopenClosed(item)
            guard selected.id == item.id else { return }
        }
    }

    public func home(ofClosed item: ClosedTab) -> Context? {
        guard let saved = closed.first(where: { $0.id == item.id }) else { return nil }
        return workspaces.first { $0.id == saved.tab.workspace }?.context
    }

    // MARK: History and saved copies

    /// Keep the last visible place even if the tab closes before the next
    /// write. A passage opened from search never moves the original position.
    public func recordPosition(of tab: Tab) {
        guard !isPrivate, tab.canRemember, home(of: tab) != nil else { return }
        tab.stateIsStale = true
        saveLater()
        guard !tab.visits.preservesPosition, !tab.isPassage,
              let id = tab.url?.snapshotID, let reader = tab.reader else { return }
        positions[SavedCopy(profile: tab.context.profile.id, id: id)] = (reader.position, .now)
        if savePosition == nil {
            savePosition = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled else { return }
                self?.savePosition = nil
                await self?.flushPositions()
            }
        }
    }

    public func flushPositions() async {
        savePosition?.cancel()
        savePosition = nil
        let updates = positions.sorted { $0.value.date < $1.value.date }
        positions = [:]
        for (copy, update) in updates {
            guard let context = contexts[copy.profile] else { continue }
            try? await memory(of: context)?.updatePosition(update.position, for: copy.id, at: update.date)
        }
    }

    open var downloadRecords: [DownloadRecord] { [] }
    open func didForget(downloads: [UUID], previews: [UUID], in context: Context) async {}

    /// Report success only for the profile that owned the completed deletion.
    @discardableResult
    public func forget(_ scope: RecallScope, in context: Context) async -> Bool {
        guard !isPrivate, contexts[context.profile.id] === context else { return false }
        do {
            try await erase(scope, in: context)
            return contexts[context.profile.id] === context
        } catch {
            if contexts[context.profile.id] === context { report(error) }
            return false
        }
    }

    /// Remove one offline edition and its local tab references. The live
    /// address and any other editions of the article remain independent.
    public func deleteSavedCopy(_ id: SnapshotID, from context: Context) async throws {
        guard contexts[context.profile.id] === context else { return }
        guard !isPrivate else { throw SnapshotRefused.privateWindow }
        historyRevision[context.profile.id] = UUID()
        guard let memory = await memory(of: context) else { throw Message("This profile’s saved pages are unavailable.") }
        try await memory.deleteSnapshot(id)
        try await removeReferences(HistoryDeletion(scope: nil, snapshots: [id]), in: context)
    }

    public func exclude(_ site: String, in context: Context) async throws {
        guard let host = Recall.host(from: site) else { throw Message("“\(site)” is not a site address.") }
        try await erase(.site(host), in: context, excluding: host)
    }

    public func include(_ site: String, in context: Context) async throws {
        let profile = context.profile.id
        guard let host = Recall.host(from: site), let memory = await memory(of: context),
              exclusions[profile]?.contains(host) == true else { return }
        // A live page can go Back while excluded. Before permitting new
        // visits, remove its old branch from the engine and any opaque
        // archives left behind by an interrupted exclusion.
        historyRevision[profile] = UUID()
        let deletion = HistoryDeletion(scope: .site(host))
        try await removeReferences(deletion, in: context)
        guard contexts[profile] === context, exclusions[profile]?.contains(host) == true else { return }
        try await memory.include(host)
        let sites = await memory.excludedSites
        guard contexts[profile] === context, exclusions[profile]?.contains(host) == true, !sites.contains(host) else { return }
        // Cover navigations during the writes above. All new archives have
        // been filtered against the old policy until this main-actor turn.
        for space in workspaces where space.context === context {
            for tab in space.tabs { tab.forget(deletion) }
        }
        exclusions[profile]?.remove(host)
        notifyChange()
    }

    private func erase(_ scope: RecallScope, in context: Context, excluding site: String? = nil) async throws {
        let profile = context.profile.id
        guard !isPrivate, contexts[profile] === context else { return }
        historyRevision[profile] = UUID()
        let memory = await memory(of: context)
        guard contexts[profile] === context else { return }
        guard let memory else { throw Message("Ichor couldn’t open Recall for this profile. No history was deleted.") }
        let spaces = workspaces.filter { $0.context === context }
        let ids = Set(spaces.map(\.id))
        var copies = Set(spaces.flatMap(\.tabs).flatMap(\.savedCopies))
        for item in closed where ids.contains(item.tab.workspace) {
            copies.formUnion(item.tab.history.compactMap { $0?.snapshotID })
        }
        copies.formUnion(positions.keys.filter { $0.profile == profile }.map(\.id))
        let removedCopies = try await memory.matchingCopies(copies, in: scope)
        let deletion = HistoryDeletion(scope: scope, snapshots: removedCopies)
        try await removeReferences(deletion, in: context) {
            if let site {
                exclusions[profile, default: []].insert(site)
                try await memory.exclude(site)
            } else { try await memory.forget(scope) }
        }
    }

    private func removeReferences(_ deletion: HistoryDeletion, in context: Context,
                                  eraseHistory: () async throws -> Void = {}) async throws {
        let profile = context.profile.id
        guard let library, contexts[profile] === context else { return }
        erasing[profile, default: 0] += 1
        defer {
            erasing[profile, default: 0] -= 1
            if erasing[profile] == 0 { erasing[profile] = nil }
        }
        let request = UUID()
        let places = workspaces.filter { $0.context === context }
        let tabs = places.flatMap(\.tabs)
        positions = positions.filter {
            $0.key.profile != profile || !deletion.snapshots.contains($0.key.id)
        }
        let pictures = tabs.filter { deletion.contains($0.url, at: $0.lastActive) }.map(\.id)
        let downloads = downloadRecords.filter { $0.profile == profile && deletion.contains($0) }.map(\.id)
        var saved = false
        defer {
            for tab in tabs where tab.finishedForgetting(request, saved: saved) { wake(tab) }
        }
        var retired: [UUID] = []
        for tab in tabs {
            tab.forget(deletion, request: request)
            if let id = tab.url?.snapshotID, deletion.snapshots.contains(id), let owner = tab.owner {
                retire(tab, in: owner, remembered: false)
                retired.append(tab.id)
            }
        }
        if !retired.isEmpty {
            removed(retired, from: context)
            refreshVisibility()
        }

        // A queued close still has an open row on disk. Discard it before a
        // retry can transfer its old state to the recently closed list.
        let owned = Set(places.map(\.id))
        var gone = Set(closed.filter { owned.contains($0.tab.workspace) && deletion.contains($0) }.map(\.id))
        for (record, _, state) in closing where owned.contains(record.workspace) {
            if case .replaced(let data?) = state,
               deletion.contains(data, at: record.lastActive, using: { Tab.sessionURLs($0) }) {
                gone.insert(record.id)
            }
        }
        closed.removeAll { gone.contains($0.id) }
        closing.removeAll { gone.contains($0.record.id) }
        removedTabs += gone

        try await eraseHistory()
        guard contexts[profile] === context else { return }
        if !(await saveChanges()), !gone.isEmpty {
            var deletion = Library.Changes()
            deletion.removedTabs = Array(gone)
            try await library.apply(deletion)
        }
        let removed = try await library.forget(deletion.scope, closedTabs: Array(gone), downloads: downloads, profile: profile,
                                               snapshots: deletion.snapshots, sessionURLs: { Tab.sessionURLs($0) },
                                               scroll: { Context.Page.sessionScroll($0, at: $1, in: $2) })
        saved = true
        closed.removeAll { removed.contains($0.id) }
        guard contexts[profile] === context else { return }
        let previews = Set(pictures).union(gone).union(removed)
        await didForget(downloads: downloads, previews: Array(previews), in: context)
        notifyChange()
    }

    public func cycle(_ step: Int) {
        let current = selected
        guard let index = tabs.firstIndex(where: { $0 === current }) else { return }
        select(tabs[(index + step % tabs.count + tabs.count) % tabs.count])
    }

    public func select(number: Int) {
        guard number > 0, let tab = number == 9 ? tabs.last : tabs.indices.contains(number - 1) ? tabs[number - 1] : nil else { return }
        select(tab)
    }

    public func togglePin(_ tab: Tab) { workspace.move(tab, to: tab.pinned ? .loose : .pinned); saveLater(); notifyChange() }
    public func move(_ tab: Tab, to destination: Workspace.Destination, before other: Tab? = nil) {
        workspace.move(tab, to: destination, before: other)
        saveLater()
        notifyChange()
    }
    public func nudge(_ step: Int) { workspace.nudge(selected, by: step); saveLater(); notifyChange() }
    public func groupSelected(named name: String = "New Group") { workspace.group([selected], named: name); saveLater(); notifyChange() }
    public func update(_ group: UUID, _ change: (inout TabGroup) -> Void) { workspace.update(group, change); saveLater(); notifyChange() }
    public func ungroup(_ group: UUID) { workspace.ungroup(group); saveLater(); notifyChange() }

    // MARK: Panes

    public func split(_ axis: Layout.Axis, with tab: Tab? = nil) {
        guard workspace.layout.tabs.count < Layout.maximumPanes else { return }
        if let tab, home(of: tab) !== workspace { return }
        let other = tab ?? Tab(context: workspace.context)
        if tab == nil { workspace.insert(other, after: selected) }
        if workspace.layout.split(axis, showing: other.id) { refreshVisibility() }
    }

    public func closePane() {
        guard workspace.layout.isSplit else { return }
        workspace.layout.remove(selected.id, fallback: selected.id)
        refreshVisibility()
    }

    public func focusPane(_ step: Int) { workspace.layout.focusNext(step % workspace.layout.tabs.count); refreshVisibility() }
    public func resize(_ split: UUID, to fraction: Double) { workspace.layout.resize(split, to: fraction); saveLater(); notifyChange() }

    // MARK: Workspaces and profiles

    public func open(_ next: Workspace) {
        guard next !== workspace, workspaces.contains(where: { $0 === next }) else { return }
        if next.context !== workspace.context { profileChanged() }
        workspace = next
        refreshVisibility()
    }

    @discardableResult
    public func newWorkspace(named name: String, profile: Profile? = nil) -> Workspace {
        let profile = profile ?? workspace.context.profile
        guard profiles.contains(where: { $0.id == profile.id }) else { return workspace }
        let context = context(for: profile)
        let made = Workspace(name: name, context: context)
        workspaces.append(made)
        open(made)
        return made
    }

    public func rename(_ target: Workspace, to name: String) {
        guard workspaces.contains(where: { $0 === target }) else { return }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty { target.name = String(clean.prefix(60)); saveLater(); notifyChange() }
    }

    public func delete(_ target: Workspace) {
        guard workspaces.count > 1, let index = workspaces.firstIndex(where: { $0 === target }) else { return }
        for tab in target.tabs { tab.hide(); tab.close(); savedTabs[tab.id] = nil }
        workspaces.remove(at: index)
        closed.removeAll { $0.tab.workspace == target.id }
        closing.removeAll { $0.record.workspace == target.id }
        savedWorkspaces[target.id] = nil
        if !isPrivate { removedWorkspaces.append(target.id) }
        removed(target.tabs.map(\.id), from: target.context)
        if target === workspace { open(workspaces[min(index, workspaces.count - 1)]) } else { refreshVisibility() }
    }

    public func cycleWorkspace(_ step: Int) {
        guard let index = workspaces.firstIndex(where: { $0 === workspace }) else { return }
        open(workspaces[(index + step % workspaces.count + workspaces.count) % workspaces.count])
    }

    public func context(for profile: Profile) -> Context {
        if let context = contexts[profile.id] { return context }
        // A stale menu action must never re-open a deleted persistent store.
        guard let current = profiles.first(where: { $0.id == profile.id }) else { return factory(profile, nil, []) }
        let context = factory(current, library, [])
        contexts[profile.id] = context
        connect(context)
        return context
    }

    public func newProfile(named name: String) async -> Profile {
        let profile = Profile(name: name)
        profiles.append(profile)
        await flush()
        notifyChange()
        return profile
    }

    public func rename(_ profile: Profile, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }), !clean.isEmpty else { return }
        profiles[index].name = clean
        contexts[profile.id]?.renameProfile(to: clean)
        saveLater()
        notifyChange()
    }

    public func delete(_ profile: Profile) async {
        guard profiles.count > 1, let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        let profile = profiles.remove(at: index)
        let context = contexts.removeValue(forKey: profile.id)
        positions = positions.filter { $0.key.profile != profile.id }
        let opening = memories.removeValue(forKey: profile.id)
        let maintenance = pruning.removeValue(forKey: profile.id)
        historyRevision[profile.id] = nil
        exclusions[profile.id] = nil
        opening?.cancel()
        maintenance?.cancel()
        let owned = workspaces.filter { $0.context.profile.id == profile.id }
        // Switch once before removing the group. Opening each next workspace
        // in turn would restart pages in the profile being deleted.
        if workspace.context.profile.id == profile.id {
            if let next = workspaces.first(where: { $0.context.profile.id != profile.id }) { open(next) }
            else { newWorkspace(named: "Home", profile: profiles[0]) }
        }
        for workspace in owned { delete(workspace) }
        if let memory = await opening?.value { await memory.cancelSnapshotPreparations() }
        await flush()
        do { try await context?.clearWebsiteData(since: .distantPast) }
        catch { report(error) }
        await maintenance?.value
        guard let library else { notifyChange(); return }
        do { try await library.delete(profile: profile.id) }
        catch { report(error) }
        await finishRemoving(profile)
        notifyChange()
    }

    private func finishRemoving(_ profile: Profile) async {
        guard let library, !profiles.contains(where: { $0.id == profile.id }) else { return }
        do {
            // Even if folder deletion failed, a committed marker authorizes
            // removing the engine store. A failed transaction does not.
            guard try await library.storesToRemove().contains(profile.id) else { return }
            do { try await removeData(for: profile) }
            catch {
                try await library.removeRetiredFolder(profile.id)
                throw error
            }
            try await library.finishedRemoving(store: profile.id)
        } catch { report(error) }
    }

    /// Hosts may need to save a picture before a live page is released.
    /// Return protections that appeared during that work.
    open func prepareForSuspension(_ tab: Tab, page: Context.Page) async -> Set<Protection> { [] }

    public func suspend(_ tab: Tab) async -> Set<Protection> {
        guard !Task.isCancelled, home(of: tab) != nil, tab.lifecycle == .warm, tab.url != nil else { return [] }
        if tab.keptAwake { return [.kept] }
        if tab.isDownloadOnly { return [.downloading] }
        if tab.awaitingSavedPassage { return [.loading] }
        let revision = tab.revision
        if let web = tab.web {
            let visit = web.visit, activity = tab.lastActive
            func eligible() -> Bool {
                !Task.isCancelled && tab.revision == revision && tab.lastActive == activity
                    && tab.lifecycle == .warm && home(of: tab) != nil
            }
            let reasons = await web.protections()
            guard eligible() else { return [] }
            guard reasons.isEmpty else { return reasons }
            if tab.keptAwake { return [.kept] }
            guard tab.web === web, visit == web.visit, !web.loading else { return [.loading] }
            let newReasons = await prepareForSuspension(tab, page: web)
            guard eligible() else { return [] }
            guard newReasons.isEmpty else { return newReasons }
            if tab.keptAwake { return [.kept] }
            guard tab.web === web, visit == web.visit, !web.loading else { return [.loading] }
        }
        if tab.suspend(at: revision, excluding: exclusions[tab.context.profile.id] ?? []) { notifyChange() }
        return []
    }

    public func sweep(_ pressure: Pressure = .normal, now: Date = .now) async {
        guard !sweeping else {
            requestedPressure = max(requestedPressure, pressure)
            return
        }
        sweeping = true
        defer { sweeping = false }
        requestedPressure = pressure
        repeat {
            let level = requestedPressure
            await evict(at: level, now: now)
            if requestedPressure == level { break }
        } while !Task.isCancelled
    }

    private func evict(at pressure: Pressure, now: Date) async {
        if settings.suspendsIdleTabs || pressure > .normal {
            let initial = workspaces.flatMap(\.tabs).filter { $0.lifecycle == .warm && $0.url != nil }
            var checked = Set<UUID>()
            while !Task.isCancelled {
                let warm = initial.filter { $0.lifecycle == .warm && $0.url != nil }
                let candidates = warm.map {
                    EvictionPolicy.Candidate(id: $0.id, lastActive: $0.lastActive, bytes: $0.warmBytes, pinned: $0.pinned,
                                             protected: $0.keptAwake || checked.contains($0.id))
                }
                let chosen = Set(policy.evictions(from: candidates, pressure: pressure, now: now))
                guard !chosen.isEmpty else { break }
                for tab in warm where chosen.contains(tab.id) {
                    guard !Task.isCancelled else { return }
                    checked.insert(tab.id)
                    _ = await suspend(tab)
                }
            }
        }
        guard !isPrivate, !Task.isCancelled else { return }
        let pending = workspaces.flatMap(\.tabs).filter {
            $0.lifecycle == .suspended && (pressure > .normal || now.timeIntervalSince($0.lastActive) > 120)
        }.map { ($0, $0.revision) }
        guard await saveChanges() else { return }
        for (tab, revision) in pending where tab.revision == revision { tab.archive() }
        if !pending.isEmpty { notifyChange() }
    }

    // MARK: Saving

    public func saveLater() {
        guard library != nil, saveSoon == nil else { return }
        saveSoon = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            self.saveSoon = nil
            await self.flush()
        }
    }

    private func settingsChanged() {
        onSettings?(settings)
        saveLater()
    }

    private func savePreferences(in library: Library) async throws {
        let people = profiles, options = settings
        if savedProfiles != people {
            for (position, profile) in people.enumerated() where !savedProfiles.indices.contains(position) || savedProfiles[position] != profile {
                try await library.save(profile, position: position)
            }
            savedProfiles = people
        }
        if savedSettings != options {
            try await library.save(options)
            savedSettings = options
        }
    }

    private func changes() -> Library.Changes {
        var changes = Library.Changes()
        for (position, workspace) in workspaces.enumerated() {
            let record = workspace.record
            if savedWorkspaces[workspace.id].map({ $0.record != record || $0.position != position }) ?? true {
                changes.workspaces.append((record, position))
            }
            let excluded = exclusions[workspace.context.profile.id] ?? []
            for (position, tab) in workspace.tabs.enumerated() {
                let (record, state) = tab.snapshot(in: workspace.id, excluding: excluded)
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

    public func flush() async {
        _ = await saveChanges()
    }

    private func saveChanges() async -> Bool {
        guard let library else { return false }
        cancelScheduledSave()
        let previous = saving
        let task = Task {
            _ = await previous?.value
            let changes = changes()
            do {
                try await savePreferences(in: library)
                try await library.apply(changes)
                for item in changes.workspaces { savedWorkspaces[item.record.id] = (item.record, item.position) }
                let gone = Set(changes.closedTabs)
                for item in changes.tabs where !gone.contains(item.record.id) { savedTabs[item.record.id] = (item.record, item.position) }
                for id in changes.closedTabs + changes.removedTabs { savedTabs[id] = nil }
                if !changes.removedWorkspaces.isEmpty {
                    // A previous save may have finished after delete() ran.
                    let deleted = Set(changes.removedWorkspaces)
                    for id in deleted { savedWorkspaces[id] = nil }
                    savedTabs = savedTabs.filter { !deleted.contains($0.value.record.workspace) }
                }
                if let current = changes.current { savedCurrent = current }
                return true
            } catch {
                let pending = Set(closed.map(\.id)).intersection(changes.closedTabs)
                closing = changes.tabs.filter { pending.contains($0.record.id) } + closing
                removedTabs = changes.removedTabs + removedTabs
                removedWorkspaces = changes.removedWorkspaces + removedWorkspaces
                for tab in workspaces.flatMap(\.tabs) where tab.lifecycle != .archived { tab.stateIsStale = true }
                if message == nil { message = "Ichor couldn’t save your tabs. \(error.localizedDescription)" }
                return false
            }
        }
        saving = task
        return await task.value
    }

    public func cancelScheduledSave() {
        saveSoon?.cancel()
        saveSoon = nil
    }

    public func discardPrivateSession() async {
        guard isPrivate else { return }
        let privateContexts = contexts.values
        contexts = [:]
        profiles = []
        for tab in workspaces.flatMap(\.tabs) { tab.close() }
        focusedTab = nil
        shown = []
        for context in privateContexts {
            do { try await context.clearWebsiteData(since: .distantPast) }
            catch { report(error) }
        }
    }

    private func report(_ error: Error) { message = error.localizedDescription }
}
