import Foundation
import IchorCore
import SQLite3
import Testing

@MainActor final class BrowserSessionTests {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let a = URL(string: "https://session.example/a")!
    let b = URL(string: "https://session.example/b")!
    let policy = EvictionPolicy(maximumBytes: 256 << 20, maximumTabs: 1, idleLimit: 600)

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func session(private ephemeral: Bool = false) throws -> TestSession {
        let store = ephemeral ? nil : try Library.open(folder)
        let session = TestSession(library: store?.0, session: store?.1, policy: policy, makeContext: TestContext.init)
        session.startSession()
        return session
    }

    @Test func processLossSettlesADirectAttachmentOnceWithoutReloadOrReplay() async throws {
        let browser = try session()
        let tab = browser.selected
        let context = tab.context
        let hidden = browser.newTab(b, select: false)
        tab.visit(a)
        let foreground = try #require(tab.web)
        let background = try #require(hidden.web)
        for (item, page) in [(tab, foreground), (hidden, background)] {
            item.beganDirectDownload(on: page)
            let navigation = page.navigationID
            item.reload()
            #expect(page.navigationID == navigation && item.isDownloadOnly)
            #expect(!item.suspend(at: item.revision))
        }
        await browser.flush()
        browser.pageLostProcess(background)
        #expect(browser.message == nil && hidden.url == nil && hidden.web == nil)
        browser.pageLostProcess(foreground)
        #expect(browser.message?.contains("interrupted") == true)
        #expect(tab.web == nil && tab.url == nil && !tab.canGoBack)
        #expect(foreground.closes == 1 && background.closes == 1 && context.pages == 2)
        await browser.flush()
        let restored = try session()
        #expect(restored.tabs.count == 2 && restored.tabs.allSatisfy { $0.url == nil })
        #expect(restored.selected.context.pages == 0 && restored.recentlyClosed.isEmpty)

        // A deliberate new visit can use the same URL. Late notifications
        // and the attachment's failure must not poison its first recovery.
        tab.visit(a)
        let article = try #require(tab.web)
        browser.pageLostProcess(foreground)
        tab.finishedDirectDownload(on: foreground)
        #expect(tab.web === article && context.pages == 3)
        browser.pageLostProcess(article)
        #expect(tab.url == a && article.closes == 1 && context.pages == 4)
        #expect(tab.web?.failure == nil)
    }

    @Test func selectingATabRevealsOnlyItsOwnGroupAcrossWorkspaces() async throws {
        let browser = try session()
        let home = browser.workspace
        let target = browser.newTab(a)
        let group = home.group([target], named: "Reading")
        let other = home.group([browser.newTab(b, select: false)], named: "Unrelated")
        for id in [group.id, other.id] { browser.update(id) { $0.collapsed = true } }
        browser.refreshVisibility()
        #expect(browser.selected === target && home.groups.allSatisfy(\.collapsed))

        _ = browser.newWorkspace(named: "Research")
        browser.select(target)
        #expect(browser.workspace === home && browser.selected === target)
        #expect(home.groups.map(\.collapsed) == [false, true])
        browser.update(group.id) { $0.collapsed = true }
        #expect(home.groups.map(\.collapsed) == [true, true])
        browser.select(target)
        await browser.flush()
        let restored = try session()
        #expect(restored.selected.id == target.id)
        #expect(restored.workspace.groups.map(\.collapsed) == [false, true])
    }

    @Test func suspensionRechecksNavigationVisibilityProtectionAndCancellation() async throws {
        let browser = try session(private: true)
        let first = browser.selected
        let tab = browser.newTab(a, select: false)
        let page = try #require(tab.web)
        #expect(page.starts == 1)
        for step in 0..<5 {
            let pause = Pause()
            page.checking = pause
            let suspending = Task { await browser.suspend(tab) }
            try await waitFor { pause.waiting }
            switch step {
            case 0: tab.visit(b)
            case 1: browser.select(tab)
            case 2: tab.keptAwake = true
            case 3: suspending.cancel()
            default: browser.select(tab); browser.select(first)
            }
            pause.resume()
            _ = await suspending.value
            try #require(tab.web === page && page.closes == 0)
            browser.select(first)
            tab.keptAwake = false
        }
        page.reasons = [.editing]
        #expect(await browser.suspend(tab) == [.editing])
        #expect(tab.web === page)
        page.reasons = []
        await browser.sweep(.critical)
        #expect(tab.lifecycle == .suspended && page.closes == 1 && first.lifecycle == .active)
        browser.select(tab)
        #expect(tab.lifecycle == .active && tab.web !== page && tab.url == b)
    }

    @Test func criticalPressureDuringANormalSweepReachesAllUnprotectedPages() async throws {
        let browser = try session(private: true)
        let old = browser.newTab(a, select: false)
        let recent = browser.newTab(b, select: false)
        let pause = Pause()
        old.web?.checking = pause
        let normal = Task { await browser.sweep() }
        try await waitFor { pause.waiting }
        await browser.sweep(.critical)
        pause.resume()
        await normal.value
        #expect(old.lifecycle == .suspended && recent.lifecycle == .suspended)
        #expect(browser.selected.lifecycle == .active && !browser.sweeping)
    }

    @Test func protectionChecksKeepLookingUntilTheBudgetIsMet() async throws {
        let browser = try session(private: true)
        browser.policy.maximumTabs = 2
        let playing = browser.newTab(a, select: false)
        let editing = browser.newTab(a, select: false)
        let eligible = browser.newTab(b, select: false)
        playing.web?.reasons = [.playing]
        editing.web?.reasons = [.editing]
        browser.togglePin(eligible)
        await browser.sweep()
        #expect(playing.lifecycle == .warm && editing.lifecycle == .warm && eligible.lifecycle == .suspended)
        browser.select(eligible)
        browser.settings.suspendsIdleTabs = false
        browser.select(playing)
        await browser.sweep(.normal, now: Date.distantFuture)
        #expect(eligible.lifecycle == .warm)
        await browser.sweep(.warning)
        #expect(eligible.lifecycle == .suspended && editing.lifecycle == .warm && playing.lifecycle == .active)
    }

    @Test func anExpiredPageFreesItsShareBeforeOtherPagesAreEvicted() {
        let now = Date.now
        let policy = EvictionPolicy(maximumBytes: 250 << 20, maximumTabs: 2, idleLimit: 100)
        let recent = EvictionPolicy.Candidate(id: UUID(), lastActive: now - 99, bytes: 240 << 20)
        let expired = EvictionPolicy.Candidate(id: UUID(), lastActive: now - 101, bytes: 20 << 20)
        #expect(policy.evictions(from: [recent, expired], pressure: .normal, now: now) == [expired.id])
        let large = EvictionPolicy.Candidate(id: UUID(), lastActive: now, bytes: .max)
        #expect(policy.evictions(from: [recent, large], pressure: .normal, now: now) == [large.id])
    }

    @Test func readerAndLivePageShareOneWarmTabBudget() async throws {
        let browser = try session()
        browser.policy.maximumBytes = 512
        let tab = browser.selected
        tab.visit(a)
        let live = try #require(tab.web)
        live.bytes = 400
        let reader = TestReader()
        reader.bytes = 112
        tab.reader = reader
        browser.newTab()
        await browser.sweep()
        #expect(tab.lifecycle == .warm)
        reader.bytes += 1
        await browser.sweep()
        #expect(tab.lifecycle == .suspended && reader.closes == 1 && live.closes == 1)

        let large = browser.selected
        large.visit(b)
        large.web?.bytes = .max
        large.reader = TestReader()
        large.reader?.bytes = .max
        large.keptAwake = true
        browser.newTab()
        await browser.sweep(.critical)
        #expect(large.lifecycle == .warm)
        large.keptAwake = false
        await browser.sweep()
        #expect(large.lifecycle == .suspended)
    }

    @Test func bundledDocumentsResumeAfterArchivalAndRelaunchWithoutOpeningALivePage() async throws {
        let browser = try session()
        let sample = browser.selected
        sample.visit(URL(string: "ichor://examples/orbit.html"))
        let place = ReadingPosition(fraction: 0.63, passage: "p7")
        sample.reader = TestReader()
        sample.reader?.position = place
        browser.recordPosition(of: sample)
        let file = browser.newTab(folder.appending(path: "Examples/field.html"))
        file.localScrollY = 172
        browser.recordPosition(of: file)
        browser.newTab()
        await browser.sweep(.critical)
        #expect(sample.lifecycle == .archived && file.lifecycle == .archived)

        let restored = try session()
        let copy = try #require(restored.tab(sample.id))
        restored.select(copy)
        try await waitFor { !copy.isResting }
        // The first load can be interrupted before the host attaches the Reader.
        let local = try #require(restored.tab(file.id))
        restored.select(local)
        try await waitFor { !local.isResting }
        #expect(local.localScrollY == 172)
        await restored.sweep(.critical)
        restored.select(copy)
        try await waitFor { !copy.isResting }
        copy.reader = TestReader()
        #expect(copy.reader?.position == place)
        #expect(copy.context.pages == 0)

        await restored.forget(.everything, in: copy.context)
        restored.recordPosition(of: copy)
        await restored.flush()
        #expect(try await restored.library?.state(of: copy.id) == nil)
        #expect(try await restored.library?.state(of: local.id) == nil)
        let clean = try session()
        #expect(clean.tabs.allSatisfy { $0.url == nil })
    }

    @Test func archivedPanesPreserveIdentityPositionAndSettingsAcrossLaunches() async throws {
        let browser = try session()
        let left = browser.selected
        left.visit(a)
        left.visit(b)
        let live = try #require(left.web)
        live.scroll(to: 0.625)
        browser.groupSelected(named: "Research")
        browser.split(.row)
        let right = browser.selected
        right.visit(URL(string: "ichor://saved/100"))
        browser.togglePin(right)
        browser.settings.searchEngine = .brave
        browser.rename(left.context.profile, to: "Renamed")
        let other = browser.newWorkspace(named: "Mail")
        #expect(left.context.profile.name == "Renamed" && other.context === left.context)
        await browser.sweep(.critical)
        #expect(browser.message == nil && live.closes == 1)
        #expect(left.lifecycle == .archived && right.lifecycle == .archived)
        #expect(try await browser.library?.state(of: left.id) == live.session)
        let restored = try session()
        #expect(restored.workspace.id == other.id && restored.workspace.context.pages == 0)
        #expect(restored.profiles.first?.name == "Renamed" && restored.settings.searchEngine == .brave)
        let tab = try #require(restored.tab(left.id))
        restored.select(tab)
        try await waitFor { !tab.isResting && !restored.shown.contains(where: \.isResting) }
        #expect(restored.selected === tab && tab.isFocused && !left.isFocused)
        #expect(restored.shown.map(\.id) == [left.id, right.id])
        #expect(restored.workspace.groups.first?.id == left.group && restored.tabs.first?.pinned == true)
        #expect(restored.tab(right.id)?.web == nil && tab.context.pages == 1)
        #expect(await tab.web?.position().fraction == 0.625)
        tab.back()
        #expect(tab.url == a && tab.canGoForward)
        restored.closePane()
        #expect(!tab.isVisible && !tab.isFocused && restored.selected.id == right.id)
    }

    @Test func switchingProfilesRecordsTheReadersPositionInItsOwnMemory() async throws {
        let browser = try session()
        let tab = browser.selected
        let personal = await browser.memory(of: tab.context)
        let memory = try #require(personal)
        tab.visit(a)
        let page = try #require(tab.web)
        browser.began(page, in: tab)
        browser.began(page, in: tab)
        let reader = TestReader()
        reader.position = ReadingPosition(fraction: 0.7, passage: "heading")
        tab.reader = reader
        let work = await browser.newProfile(named: "Work")
        let workspace = browser.newWorkspace(named: "Office", profile: work)
        try await waitFor { try await memory.readingPosition(for: self.a) == reader.position }
        let separate = await browser.memory(of: workspace.context)
        #expect(try await separate?.history().days.isEmpty == true)
        #expect(try await memory.history().days.flatMap(\.entries).count == 1)
        browser.select(tab)
        #expect(tab.reader === reader && tab.web === page)
        browser.close(tab)
        #expect(browser.owner(of: page) == nil && reader.closes == 1)
    }

    @Test func staleTabAndWorkspaceHandlesCannotCrossProfiles() async throws {
        let browser = try session()
        let home = browser.workspace
        let original = browser.selected
        original.visit(a)
        let second = browser.newWorkspace(named: "Same profile")
        browser.insert(original)
        #expect(second[original.id] == nil && home[original.id] === original)
        let profile = await browser.newProfile(named: "Work")
        let office = browser.newWorkspace(named: "Office", profile: profile)
        let selected = browser.selected
        browser.split(.row, with: original)
        #expect(office.layout.tabs == [selected.id] && browser.selected === selected)
        browser.insert(original)
        #expect(browser.workspace === office && !original.isVisible)
        let next = browser.newTab(b, after: original, select: false)
        #expect(next.context === original.context && home[next.id] === next)
        browser.close(next)
        let item = try #require(browser.closed.first)
        var stale = item
        stale.tab.workspace = office.id
        stale.tab.history = [a]
        stale.tab.cursor = 0
        await browser.reopenClosed(stale)
        #expect(browser.workspace === office && browser.selected === selected && browser.tab(item.id) == nil)
        #expect(browser.recentlyClosed.isEmpty)
        browser.open(home)
        await browser.reopenClosed(stale)
        #expect(home[next.id]?.url == b && office[next.id] == nil)
        browser.delete(second)
        browser.open(second)
        #expect(browser.workspace !== second)
    }

    @Test func closedSessionsAreScopedToTheirProfileAcrossRelaunchAndReclosing() async throws {
        let browser = try session()
        let personal = browser.workspace
        let office = browser.newWorkspace(named: "Work", profile: await browser.newProfile(named: "Work"))
        let work = browser.newTab(a)
        browser.close(work)
        browser.open(personal)
        let first = browser.newTab(b)
        browser.close(first)
        browser.open(office)
        let second = browser.newTab(b)
        browser.close(second)
        browser.open(personal)
        await browser.flush()

        let restored = try session()
        try #require(restored.closed.count == 3)
        #expect(restored.recentlyClosed.map(\.id) == [first.id])
        let stale = try #require(restored.recentlyClosed.first)
        await restored.reopenClosed()
        #expect(restored.selected.id == first.id)
        await restored.reopenLastSession()
        #expect(restored.selected.id == first.id && restored.recentlyClosed.isEmpty)
        restored.close(restored.selected)
        await restored.reopenClosed(stale)
        #expect(restored.tab(first.id) == nil)
        let destination = try #require(restored.workspaces.first { $0.id == office.id })
        restored.open(destination)
        #expect(restored.recentlyClosed.map(\.id) == [second.id, work.id])
        await restored.reopenLastSession()
        #expect(restored.message == nil)
        #expect(restored.selected.id == second.id)
        #expect(destination[work.id]?.url == a)
        #expect(restored.closed.map(\.id) == [first.id])
        #expect(restored.recentlyClosed.isEmpty)
        await restored.flush()
    }

    @Test func forgettingReportsInaccessibleOrStaleMemoryAndSuccessfulRetry() async throws {
        let browser = try session()
        let library = try #require(browser.library)
        let context = browser.workspace.context
        let directory = library.folder(for: context.profile.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let memory = directory.appending(path: "Memory.sqlite")
        try FileManager.default.createDirectory(at: memory, withIntermediateDirectories: false)
        browser.close(browser.newTab(a))
        #expect(await browser.forget(.everything, in: context) == false)
        #expect(browser.message != nil && browser.closed.count == 1)
        await browser.flush()
        try FileManager.default.removeItem(at: memory)

        let restored = try session()
        #expect(await restored.forget(.everything, in: context) == false)
        #expect(restored.closed.count == 1)
        #expect(await restored.forget(.everything, in: restored.workspace.context))
        #expect(restored.closed.isEmpty)
        #expect(try Library.open(folder).1.closed.isEmpty)
    }

    @Test func deletedProfilesRefuseLateMemoryRequestsAndDiscardPendingClosures() async throws {
        let browser = try session()
        let old = browser.workspace.context
        let other = await browser.newProfile(named: "Lab")
        let destination = browser.newWorkspace(named: "Other", profile: other)
        let stored = await browser.memory(of: old)
        let memory = try #require(stored)
        _ = try await memory.recordVisit(a, title: "Discard")
        let lab = await browser.memory(of: destination.context)
        #expect(try await lab?.history().days.isEmpty == true)
        let pending = browser.newWorkspace(named: "Transient", profile: old.profile)
        browser.close(browser.newTab(a))
        browser.rename(old.profile, to: "Pending")
        let pause = Pause()
        old.clearing = pause
        let deleting = Task { await browser.delete(old.profile) }
        try await waitFor { pause.waiting }
        #expect(browser.contexts[old.profile.id] == nil)
        #expect(await browser.memory(of: old) == nil)
        browser.open(pending)
        browser.newWorkspace(named: "Late callback", profile: old.profile)
        #expect(browser.workspace === destination)
        pause.resume()
        await deleting.value
        #expect(await browser.memory(of: old) == nil)
        browser.selected.visit(b)
        await browser.flush()
        let (library, saved) = try Library.open(folder)
        #expect(browser.message == nil && saved.profiles == [other])
        #expect(saved.tabs.map(\.url) == [b] && saved.closed.isEmpty)
        #expect(saved.workspaces.map(\.id) == [destination.id] && old.cleared == [.distantPast])
        #expect(!FileManager.default.fileExists(atPath: library.folder(for: old.profile.id).path))
        #expect(try await library.storesToRemove().isEmpty)
    }

    @Test func deletingAProfileDoesNotWakeItsOtherWorkspaces() async throws {
        let browser = try session()
        let first = browser.workspace
        let second = browser.newWorkspace(named: "Hidden")
        second.focused.visit(a)
        let replacement = await browser.newProfile(named: "Work")
        let survivor = browser.newWorkspace(named: "Office", profile: replacement)
        browser.open(first)
        _ = await browser.suspend(second.focused)
        try #require(second.focused.lifecycle == .suspended)
        let pages = first.context.pages
        await browser.delete(first.context.profile)
        #expect(first.context.pages == pages && browser.workspace === survivor)
    }

    @Test func duplicateGroupsAndStalePanesAreRepairedWithoutLosingTabs() async throws {
        let (library, _) = try Library.open(folder)
        let profile = Profile(name: "Personal")
        try await library.save(profile, position: 0)
        let home = UUID(), a = UUID(), b = UUID(), stale = UUID()
        let group = TabGroup(name: "Reading", collapsed: true)
        var layout = Layout(a)
        layout.split(.row, showing: stale)
        var changes = Library.Changes()
        changes.workspaces = [(WorkspaceRecord(id: home, name: "Home", profile: profile.id,
                                              groups: [group, group], layout: layout), 0)]
        changes.tabs = [
            (TabRecord(id: a, workspace: home, title: "", history: [nil], cursor: 0, group: group.id, lastActive: .now), 0, .unchanged),
            (TabRecord(id: b, workspace: home, title: "", history: [nil], cursor: 0, pinned: true, group: stale, lastActive: .now), 1, .unchanged),
        ]
        try await library.apply(changes)
        let restored = try session()
        #expect(restored.tabs.map(\.id) == [b, a] && restored.shown.map(\.id) == [a])
        #expect(restored.workspace.groups == [group] && restored.tabs.first?.group == nil)
        restored.move(restored.tabs[0], to: .group(stale))
        restored.update(group.id) { $0 = TabGroup(name: "Renamed") }
        await restored.flush()
        let saved = try Library.open(folder).1
        #expect(saved.workspaces.first?.layout?.tabs == [a])
        #expect(saved.workspaces.first?.groups == [TabGroup(id: group.id, name: "Renamed")])
        #expect(saved.tabs.first?.pinned == true && saved.tabs.last?.group == group.id)
    }

    @Test func aMissingSessionCannotWritePrivateHistoryOrRestoreItAfterDiscard() async throws {
        let (library, _) = try Library.open(folder)
        let browser = TestSession(library: library, session: nil, policy: policy, makeContext: TestContext.init)
        browser.startSession()
        let context = browser.workspace.context
        #expect(browser.isPrivate && browser.library == nil && context.isPrivate)
        let other = try session()
        other.cancelScheduledSave()
        #expect(await other.memory(of: context) == nil)
        #expect(await browser.memory(of: context) == nil)
        browser.close(browser.newTab(a))
        let tab = browser.newTab(b)
        let page = try #require(tab.web)
        browser.settings.searchEngine = .bing
        await browser.flush()
        #expect(browser.closed.isEmpty)
        await browser.discardPrivateSession()
        #expect(browser.shown.isEmpty && browser.contexts.isEmpty && context.cleared == [.distantPast])
        #expect(page.closes == 1 && !tab.isVisible && !tab.isFocused && tab.url == nil)
        let saved = try Library.open(folder).1
        #expect(saved.tabs.isEmpty && saved.closed.isEmpty && saved.settings == Settings())
        #expect(!FileManager.default.fileExists(atPath: library.folder(for: context.profile.id).path))
    }

    @Test func forgettingClearsParkedStateAndQueuedClosuresForOnlyOneProfile() async throws {
        let browser = try session()
        let parked = browser.selected
        parked.visit(a)
        parked.visit(b)
        let first = browser.newTab(a)
        let profile = await browser.newProfile(named: "Work")
        browser.newWorkspace(named: "Second", profile: profile)
        let second = browser.newTab(a)
        browser.close(second)
        browser.close(first)
        _ = await browser.suspend(parked)
        #expect(parked.lifecycle == .suspended)
        await browser.forget(.page(a), in: parked.context)
        #expect(try await browser.library?.state(of: parked.id) == nil)
        browser.select(parked)
        #expect(parked.url == b && parked.web?.canGoBack == false)
        await browser.flush()
        let saved = try Library.open(folder).1
        #expect(browser.closed.map(\.id) == [second.id] && saved.closed.map(\.id) == [second.id])
        #expect(try await browser.library?.state(of: parked.id) == nil)
    }

    @Test func failedFlushCannotArchiveOrResurrectForgottenTabs() async throws {
        let browser = try session()
        let parked = browser.newTab(b, select: false)
        let discard = browser.newTab(a, select: false)
        await browser.flush()
        browser.close(discard)
        var db: OpaquePointer?
        try #require(sqlite3_open(folder.appending(path: "Library.sqlite").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let fail = "CREATE TRIGGER unavailable BEFORE INSERT ON tabs BEGIN SELECT RAISE(ABORT, 'Full disk'); END;"
        try #require(sqlite3_exec(db, fail, nil, nil, nil) == SQLITE_OK)
        await browser.sweep(.critical)
        #expect(browser.message != nil && parked.lifecycle == .suspended && parked.stateIsStale)
        await browser.forget(.page(a), in: discard.context)
        try #require(sqlite3_exec(db, "DROP TRIGGER unavailable", nil, nil, nil) == SQLITE_OK)
        await browser.flush()
        let (library, saved) = try Library.open(folder)
        #expect(try await library.state(of: parked.id) != nil)
        #expect(saved.closed.isEmpty && !saved.tabs.contains(where: { $0.id == discard.id }))
    }

    @Test func forgettingAPagePurgesMixedBackListsAndPreventsLateReopening() async throws {
        let browser = try session()
        let mixed = browser.selected
        mixed.visit(a)
        let sample = URL(string: "ichor://examples/blue-orbit.html")!
        mixed.visit(sample)
        mixed.visit(b)
        let active = browser.newTab(a)
        await browser.flush()
        await browser.forget(.page(a), in: active.context)
        #expect(active.url == a)
        browser.close(active)
        await browser.flush()
        let saved = try Library.open(folder).1
        #expect(saved.closed.isEmpty)
        #expect(saved.tabs.first?.history == [nil, sample, b] && saved.tabs.first?.cursor == 2)
        mixed.back()
        #expect(mixed.url == sample)
        mixed.back()
        #expect(mixed.url == nil)
        let later = browser.newTab(a)
        browser.close(later)
        await browser.flush()
        #expect(try Library.open(folder).1.closed.map(\.id) == [later.id])
    }

    @Test func largeRestoresRespectPinsGroupsAndTheClosedLimit() async throws {
        let browser = try session()
        let first = browser.selected
        browser.togglePin(first)
        let hidden = (0..<500).map { i in browser.newTab(a.appending(component: String(i)), select: false) }
        for group in 0..<10 {
            browser.workspace.group(Array(hidden[(group * 20)..<(group * 20 + 20)]), named: "Group \(group)")
        }
        #expect(browser.workspace.sections.flatMap(\.tabs).map(\.id) == browser.tabs.map(\.id))
        browser.select(hidden.last!)
        browser.cycle(1)
        #expect(browser.selected === first)
        browser.settings.reopensTabs = false
        await browser.flush()
        let restored = try session()
        #expect(restored.tabs.map(\.id) == [first.id] && restored.workspace.context.pages == 0)
        #expect(restored.closed.count == Library.closedLimit)
        await restored.flush()
        let saved = try Library.open(folder).1
        #expect(saved.tabs.map(\.id) == [first.id])
        #expect(saved.closed.map(\.id) == restored.closed.map(\.id))
    }

    @Test func closingManyTabsIsOneChangeAndPreservesThePanes() throws {
        let browser = try session(private: true)
        let pinned = browser.newTab(a, select: false)
        browser.togglePin(pinned)
        browser.split(.column)
        let visible = browser.shown.map(\.id)
        let pages = try (0..<100).map { _ in try #require(browser.newTab(b, select: false).web) }
        var changes = 0
        browser.onChange = { changes += 1 }
        browser.closeOthers()
        #expect(changes == 1)
        #expect(pages.allSatisfy { $0.closes == 1 })
        #expect(browser.tabs.map(\.id) == [pinned.id] + visible)
        #expect(browser.shown.map(\.id) == visible)
    }
}
