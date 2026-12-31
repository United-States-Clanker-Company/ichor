import Foundation
import IchorCore
import SQLite3
import Testing

@MainActor private final class HistoryWindow: TestSession {
    var files: [DownloadRecord] = []
    var discardedPreviews = Set<UUID>()
    var preparing: Pause?
    var forgetting: Pause?

    override var downloadRecords: [DownloadRecord] { files }
    override func didForget(downloads ids: [UUID], previews: [UUID], in context: TestContext) async {
        files.removeAll { ids.contains($0.id) }
        discardedPreviews.formUnion(previews)
        await forgetting?.wait()
    }

    override func prepareForSuspension(_ tab: Tab, page: TestPage) async -> Set<Protection> {
        await preparing?.wait()
        return page.reasons
    }
}

@MainActor final class ForgettingTests {
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let story = URL(string: "https://journal.example/reports")!
    private let article = URL(string: "https://news.journal.example/reports?utm_source=canary")!
    private let nearby = URL(string: "https://journal.example.net/related")!

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func window() throws -> HistoryWindow {
        let (library, session) = try Library.open(folder)
        let policy = EvictionPolicy(maximumBytes: 200 << 20, maximumTabs: 2, idleLimit: 300)
        let window = HistoryWindow(library: library, session: session, policy: policy, makeContext: TestContext.init)
        window.files = session.downloads
        window.startSession()
        return window
    }

    @Test func savesSafeHistoryWhenAnEngineWithholdsState() async throws {
        let browser = try window()
        let tab = browser.selected
        let local = URL(string: "ichor://examples/blue-orbit")!
        tab.visit(local)
        tab.visit(story)
        tab.visit(article)
        tab.visit(nearby)
        tab.back()
        let live = try #require(tab.web)
        live.providesSession = false
        let expected: [URL?] = [nil, local, story, article, nearby]
        for reader in [false, true] {
            if reader { tab.reader = TestReader() }
            // A second flush may update the record without changing its
            // opaque payload. It must keep exactly one copy of the branch.
            for _ in 0..<2 {
                await browser.flush()
                let record = try #require(try Library.open(folder).1.tabs.first { $0.id == tab.id })
                #expect(record.history == expected)
                #expect(record.cursor == 3)
                let state = try await browser.library?.state(of: tab.id)
                #expect((state != nil) == reader)
                let restored = HistoryWindow.Tab(context: tab.context, record: record)
                restored.show()
                restored.wake(at: restored.revision, state: state)
                #expect(restored.url == article)
                restored.forward()
                #expect(restored.url == nearby)
                restored.back()
                restored.back()
                #expect(restored.url == story)
                restored.close()
            }
        }
        #expect(live.backURLs == [story] && live.forwardURLs == [nearby])
        browser.close(tab)
        await browser.flush()
        let closed = try #require(try Library.open(folder).1.closed.first { $0.id == tab.id })
        #expect(closed.tab.history == expected && closed.tab.cursor == 3)
    }

    @Test func liveScrollWithoutOpaqueStateSurvivesPressureClosureAndRelaunch() async throws {
        let browser = try window()
        let last = nearby.appending(path: "next")
        func reading() async throws -> TestSession.Tab {
            let tab = browser.newTab(story, select: false)
            for url in [article, nearby, last] { tab.visit(url) }
            tab.back()
            let page = try #require(tab.web)
            page.providesSession = false
            page.scroll(to: 0.65)
            return tab
        }
        let parked = try await reading(), closed = try await reading()
        browser.close(closed)
        await browser.sweep(.critical)
        #expect(parked.lifecycle == .archived)
        let library = try #require(browser.library)
        let saved = try #require(try await library.state(of: parked.id))
        #expect(TestPage.sessionURLs(saved) == nil)
        #expect(saved.range(of: Data("canary".utf8)) == nil)
        let restored = try window()
        await restored.reopenClosed()
        for id in [closed.id, parked.id] {
            let tab = try #require(restored.tab(id))
            restored.select(tab)
            try await waitFor { tab.web != nil }
            let page = try #require(tab.web)
            #expect(page.url == nearby && page.backURLs.isEmpty && page.forwardURLs.isEmpty)
            #expect(tab.resumeReading(on: page) == nil && tab.reader == nil)
            try await waitFor { page.lastPosition?.fraction == 0.65 }
            tab.forward()
            #expect(tab.url == last)
            tab.back()
            tab.back()
            #expect(tab.url == article)
        }
    }

    @Test func scrubbingAnUnsafeBranchKeepsJustTheAllowedLiveFraction() async throws {
        let browser = try window()
        func open() async throws -> TestSession.Tab {
            let tab = browser.newTab(article, select: false)
            tab.visit(nearby)
            let page = try #require(tab.web)
            page.scroll(to: 0.63)
            let original = try #require(page.session)
            try #require(original.range(of: Data("canary".utf8)) != nil)
            return tab
        }
        let archived = try await open()
        await browser.sweep(.critical)
        let suspended = try await open()
        _ = await browser.suspend(suspended)
        let warm = try await open()
        try #require(archived.lifecycle == .archived && suspended.lifecycle == .suspended)
        let ids = [archived.id, suspended.id, warm.id]
        try await browser.exclude("journal.example", in: warm.context)
        await browser.flush()
        let library = try #require(browser.library)
        let restored = try window()
        for id in ids {
            let clean = try #require(try await library.state(of: id))
            #expect(clean.range(of: Data("canary".utf8)) == nil)
            let found = try #require(restored.tab(id))
            restored.select(found)
            try await waitFor { found.web != nil }
            let live = try #require(found.web)
            #expect(found.resumeReading(on: live) == nil && live.url == nearby)
            try await waitFor { live.lastPosition?.fraction == 0.63 }
            #expect(live.backURLs.isEmpty && !found.record(in: restored.workspace.id).history.contains(article))
            live.providesSession = false
        }
        await restored.forget(.page(nearby), in: restored.workspace.context)
        await restored.flush()
        let erased = try window()
        for id in ids {
            #expect(try await library.state(of: id) == nil)
            #expect(erased.tab(id)?.url == nil)
        }
    }

    @Test func excludedEngineBranchKeepsAllowedHistoryAndReaderAcrossClosureAndPressure() async throws {
        let browser = try window()
        let context = browser.workspace.context
        try await browser.exclude("journal.example", in: context)
        let first = nearby.appending(path: "first"), last = nearby.appending(path: "next")
        let place = ReadingPosition(fraction: 0.64, passage: "p14")
        func open() -> TestSession.Tab {
            let tab = browser.newTab(first, select: false)
            for url in [article, nearby, story, last] { tab.visit(url) }
            tab.back()
            tab.back()
            tab.reader = TestReader()
            tab.reader?.position = place
            return tab
        }
        let resting = open(), lost = open(), closed = open()
        let sensitive = open(), temporary = open()
        sensitive.reader?.sensitive = true
        temporary.visits.preservesPosition = true
        let excluded = browser.newTab(article, select: false)
        excluded.reader = TestReader()
        excluded.reader?.position = place
        browser.close(closed)
        browser.pageLostProcess(try #require(lost.web))
        #expect(lost.lifecycle == .suspended)
        let expected: [URL?] = [nil, first, nearby, last]
        for archival in [false, true] {
            if archival { await browser.sweep(.critical) }
            await browser.flush()
            let (storage, saved) = try Library.open(folder)
            #expect(resting.lifecycle == (archival ? .archived : .warm))
            for id in [resting.id, lost.id] {
                let row = try #require(saved.tabs.first { $0.id == id })
                #expect(row.history == expected && row.cursor == 2)
                let bytes = try #require(try await storage.state(of: id))
                #expect(bytes.range(of: Data("canary".utf8)) == nil)
            }
            for id in [sensitive.id, temporary.id, excluded.id] {
                #expect(try await storage.state(of: id) == nil)
            }
            #expect(saved.tabs.first { $0.id == excluded.id }?.url == nil)
            #expect(saved.closed.first?.tab.history == expected)
        }
        let restored = try window()
        await restored.reopenClosed()
        for id in [closed.id, resting.id, lost.id] {
            let tab = try #require(restored.tab(id))
            restored.select(tab)
            try await waitFor { tab.web != nil }
            let page = try #require(tab.web)
            #expect(page.url == nearby && page.backURLs.isEmpty && page.forwardURLs.isEmpty)
            #expect(tab.resumeReading(on: page) == place)
            tab.forward()
            #expect(tab.url == last)
            tab.back()
            tab.back()
            #expect(tab.url == first)
        }
    }

    private func edition(_ text: String) -> PageDocument {
        PageDocument(title: "Magazine", source: story.absoluteString, captured: 0, omitted: [],
                     blocks: [.init(id: "p1", kind: .paragraph, spans: [.init(t: text)])])
    }

    @Test func passageProtectionFollowsTheNavigationAcrossAVisibilityChange() async throws {
        let browser = try window()
        let storage = await browser.memory(of: browser.workspace.context)
        let memory = try #require(storage)
        let first = try await memory.recordVisit(story, title: "Original")
        let place = ReadingPosition(fraction: 0.46, passage: "p1")
        try await memory.updateVisit(try #require(first), position: place)
        let origin = browser.selected
        let tab = browser.newTab(story)
        let page = try #require(tab.web)
        tab.protectPassagePosition()
        browser.select(origin)
        browser.select(tab)
        browser.began(page, in: tab)
        #expect(tab.visits.preservesPosition)
        // Leave after commit but before the page and its images finish.
        browser.select(origin)
        browser.select(tab)
        page.load(nearby)
        browser.began(page, in: tab)
        #expect(!tab.visits.preservesPosition)
        tab.protectPassagePosition()
        page.load(article)
        browser.began(page, in: tab)
        #expect(!tab.visits.preservesPosition)
        #expect(try await memory.readingPosition(for: story) == place)
    }

    @Test func livePassageSurvivesPressureRelaunchAndReaderBackWithoutMovingTheArticle() async throws {
        let browser = try window()
        let origin = browser.selected
        let storage = await browser.memory(of: origin.context)
        let memory = try #require(storage)
        let visit = try await memory.recordVisit(story, title: "Magazine")
        let original = ReadingPosition(fraction: 0.15, passage: "p1")
        try await memory.updateVisit(try #require(visit), position: original)

        let tab = browser.newTab(nearby)
        tab.visit(story)
        tab.protectPassagePosition()
        let live = try #require(tab.web)
        browser.began(live, in: tab)
        live.scroll(to: 0.81)
        browser.select(origin)
        _ = await browser.suspend(tab)
        #expect(tab.lifecycle == .suspended && tab.isPassage)
        await browser.sweep(.critical)
        #expect(tab.lifecycle == .archived && tab.isPassage)
        try await waitFor { try await memory.history().days.flatMap(\.entries).count == 2 }

        let restored = try window()
        let resting = try #require(restored.tab(tab.id))
        #expect(resting.isResting && resting.isPassage)
        restored.select(resting)
        try await waitFor { resting.web != nil }
        let page = try #require(resting.web)
        restored.began(page, in: resting)
        #expect(page.lastPosition?.fraction == 0.81)
        #expect(resting.isPassage && resting.visits.preservesPosition)
        resting.reader = TestReader()
        resting.back()
        #expect(resting.reader == nil && resting.isPassage && resting.url == story)
        restored.select(try #require(restored.tab(origin.id)))
        try await waitFor {
            let entries = try await memory.history().days.flatMap(\.entries)
            return entries.count == 3 && (entries.first?.dwell ?? 0) > 0
        }
        #expect(try await memory.readingPosition(for: story) == original)

        restored.select(resting)
        resting.back()
        restored.began(page, in: resting)
        #expect(resting.url == nearby && !resting.isPassage && !resting.visits.preservesPosition)
        page.scroll(to: 0.28)
        restored.paused(page)
        try await waitFor { try await memory.readingPosition(for: self.nearby)?.fraction == 0.28 }
        await restored.flush()
        #expect(try Library.open(folder).1.tabs.first { $0.id == tab.id }?.isPassage == false)
    }

    @Test func recoveryRestoresAnOpenPassageInReaderUntilItsPageIsForgotten() async throws {
        let browser = try window()
        let tab = browser.selected
        tab.visit(story)
        tab.protectPassagePosition()
        let first = try #require(tab.web)
        browser.began(first, in: tab)
        let place = ReadingPosition(fraction: 0.75, passage: "p20")
        tab.reader = TestReader()
        tab.reader?.position = place
        browser.pageLostProcess(first)
        let second = try #require(tab.web)
        #expect(first !== second && tab.isPassage)
        browser.began(second, in: tab)
        #expect(tab.resumeReading(on: second) == place)
        // The replacement Reader is still opening when the user forgets
        // the page. No delayed restoration may put its position back.
        await browser.flush()
        #expect(try Library.open(folder).1.tabs.first?.isPassage == true)
        await browser.forget(.page(story), in: tab.context)
        #expect(!tab.isPassage && !tab.visits.preservesPosition)
        tab.reader = TestReader()
        tab.reader?.position = place
        browser.recordPosition(of: tab)
        await browser.flush()
        #expect(try await browser.library?.state(of: tab.id) == nil)
        let record = try #require(try Library.open(folder).1.tabs.first)
        #expect(!record.isPassage && record.url == nil)
    }

    @Test func savedPassageRetainsItsOwnPlaceThroughRestCloseAndDeletion() async throws {
        let browser = try window()
        let origin = browser.selected
        let storage = await browser.memory(of: origin.context)
        let memory = try #require(storage)
        let id = try await memory.saveSnapshot(edition("Remember this paragraph."), pinned: true)
        let address = try #require(URL(string: "ichor://saved/\(id.value)"))
        let articlePlace = ReadingPosition(fraction: 0.21), excerpt = ReadingPosition(fraction: 0.85, passage: "p1")
        try await memory.updatePosition(articlePlace, for: id)
        let tab = browser.newTab(address)
        tab.protectPassagePosition()
        browser.select(origin)
        #expect(await browser.suspend(tab) == [.loading])
        #expect(!tab.suspend(at: tab.revision))
        #expect(tab.lifecycle == .warm && tab.isPassage)
        browser.select(tab)
        tab.reader = TestReader()
        await browser.flush()
        tab.reader?.position = excerpt
        browser.recordPosition(of: tab)
        await browser.flushPositions()
        #expect(try await memory.readingPosition(for: story) == articlePlace)
        browser.select(origin)
        await browser.sweep(.critical)
        #expect(tab.isPassage && tab.lifecycle == .archived)
        browser.close(tab)
        await browser.flush()
        let restored = try window()
        #expect(restored.recentlyClosed.first?.tab.isPassage == true)
        await restored.reopenClosed()
        let copy = try #require(restored.tab(tab.id))
        try await waitFor { !copy.isResting }
        let reader = TestReader()
        reader.position = articlePlace
        copy.reader = reader
        #expect(reader.position == excerpt && copy.isPassage && copy.visits.preservesPosition)
        reader.position = ReadingPosition(fraction: 0.93)
        restored.recordPosition(of: copy)
        await restored.flushPositions()
        #expect(try await memory.readingPosition(for: story) == articlePlace)
        try await restored.deleteSavedCopy(id, from: copy.context)
        #expect(!copy.isPassage && restored.tab(copy.id) == nil)
        let backup = try Data(contentsOf: folder.appending(path: "Library.backup.sqlite"))
        #expect(backup.range(of: Data(("passage " + copy.id.uuidString).utf8)) == nil)
    }

    @Test func savedPositionsSurviveCloseButCannotOverwriteAfterAPassageOrDeletion() async throws {
        let browser = try window()
        let context = browser.workspace.context
        let storage = await browser.memory(of: context)
        let memory = try #require(storage)
        _ = try await memory.recordVisit(story, title: "Magazine")
        let id = try await memory.saveSnapshot(edition("The first story"), pinned: true)
        let address = try #require(URL(string: "ichor://saved/\(id.value)"))
        let first = browser.newTab(address)
        first.reader = TestReader()
        let place = ReadingPosition(fraction: 0.32, passage: "p1")
        first.reader?.position = place
        browser.recordPosition(of: first)
        browser.close(first)
        await browser.flushPositions()
        #expect(try await memory.readingPosition(for: story) == place)

        let other = browser.newTab(address)
        other.reader = TestReader()
        other.reader?.position = ReadingPosition(fraction: 0.82)
        other.visits.preservesPosition = true
        browser.recordPosition(of: other)
        await browser.flushPositions()
        #expect(try await memory.readingPosition(for: story) == place)
        other.visits.preservesPosition = false
        browser.recordPosition(of: other)
        try await browser.deleteSavedCopy(id, from: context)
        await browser.flushPositions()
        #expect(try await memory.readingPosition(for: story) == place)
        #expect(try await memory.snapshot(id) == nil)
        #expect(browser.closed.allSatisfy { $0.tab.url != address })
    }

    @Test func movingBetweenSavedDocumentsInOneTabKeepsBothReadingPositions() async throws {
        let browser = try window()
        let tab = browser.selected
        let storage = await browser.memory(of: tab.context)
        let memory = try #require(storage)
        let articles = [(story, 0.23), (nearby, 0.71)]
        for (url, fraction) in articles {
            let document = PageDocument(title: "Magazine", source: url.absoluteString, captured: 0, omitted: [],
                                        blocks: [.init(id: "p1", kind: .paragraph, spans: [.init(t: "Article text")])])
            let id = try await memory.saveSnapshot(document)
            tab.visit(URL(string: "ichor://saved/\(id.value)"))
            tab.reader = TestReader()
            tab.reader?.position = ReadingPosition(fraction: fraction)
            browser.recordPosition(of: tab)
        }
        await browser.flushPositions()
        for (url, fraction) in articles {
            #expect(try await memory.readingPosition(for: url)?.fraction == fraction)
        }
    }

    @Test func deletingOneEditionRetiresItsOpenRestingAndRecentlyClosedTabs() async throws {
        let browser = try window()
        let home = browser.workspace
        let context = home.context
        let stored = await browser.memory(of: context)
        let memory = try #require(stored)
        let library = try #require(browser.library)
        let deleted = try await memory.saveSnapshot(edition("Older edition"), pinned: true)
        let retained = try await memory.saveSnapshot(edition("Revised edition"))
        let old = try #require(URL(string: "ichor://saved/\(deleted.value)"))
        let new = try #require(URL(string: "ichor://saved/\(retained.value)"))
        _ = try await memory.recordVisit(story, title: "Live edition")
        let live = browser.newTab(story)
        let copy = browser.newTab(new)
        let mixed = browser.newTab(old)
        mixed.visit(nearby)
        mixed.web?.scroll(to: 0.625)
        let state = try #require(mixed.web?.session)
        let archived = browser.newTab(old)
        browser.togglePin(archived)
        browser.close(browser.newTab(old))
        let stale = try #require(browser.closed.first)
        let other = browser.newWorkspace(named: "Study")
        await browser.sweep(.critical)
        try #require(archived.lifecycle == .archived && mixed.lifecycle == .archived)
        try await library.backUp()
        let backup = folder.appending(path: "Library.backup.sqlite")
        let marker = Data(String(deleted.value).utf8)
        try #require(try Data(contentsOf: backup).range(of: marker) != nil)
        for name in ["Library.damaged-123.sqlite", "Library.backup.sqlite.partial"] {
            try marker.write(to: folder.appending(path: name))
        }

        let suspended = browser.newTab(old, select: false)
        _ = await browser.suspend(suspended)
        try #require(suspended.lifecycle == .suspended)
        let visible = browser.newTab(old)
        let reader = TestReader()
        visible.reader = reader
        let queued = browser.newTab(old, select: false)
        browser.close(queued)
        try await browser.deleteSavedCopy(deleted, from: context)
        try await browser.deleteSavedCopy(deleted, from: context)
        await browser.reopenClosed(stale)
        #expect(browser.message == nil && browser.workspace === other && browser.closed.isEmpty)
        #expect(reader.closes == 1)
        for id in [archived.id, suspended.id, visible.id, stale.id, queued.id] {
            #expect(browser.tab(id) == nil && browser.discardedPreviews.contains(id))
        }
        #expect(browser.tab(live.id)?.url == story && browser.tab(copy.id)?.url == new)
        #expect(try await memory.snapshots(of: story).map(\.id) == [retained])
        #expect(try await memory.history().days.flatMap(\.entries).map(\.url) == [story])
        #expect(mixed.record(in: home.id).history == [nil, nearby])
        #expect(try await library.state(of: mixed.id) == state)
        await browser.flush()
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            where file.lastPathComponent.hasPrefix("Library.") {
            #expect(try Data(contentsOf: file).range(of: marker) == nil)
        }
        for _ in 0..<2 {
            let restored = try window()
            #expect(restored.closed.isEmpty && restored.tab(copy.id)?.url == new)
            #expect(restored.tab(archived.id) == nil && restored.tab(visible.id) == nil)
            let restoredMixed = try #require(restored.tab(mixed.id))
            restored.select(restoredMixed)
            try await waitFor { restoredMixed.web != nil }
            #expect(restoredMixed.web?.lastPosition?.fraction == 0.625)
            restoredMixed.back()
            #expect(restoredMixed.url == nil)
            restored.cancelScheduledSave()
        }
    }

    @Test func deletingACopyIsBoundToItsOwningContextEvenWhenAnotherProfileIsActive() async throws {
        let browser = try window()
        let original = browser.workspace.context
        let stored = await browser.memory(of: original)
        let memory = try #require(stored)
        let id = try await memory.saveSnapshot(edition("Personal copy"))
        let address = try #require(URL(string: "ichor://saved/\(id.value)"))
        let first = browser.newTab(address)
        browser.close(browser.newTab(address))
        let profile = await browser.newProfile(named: "School")
        let other = browser.newWorkspace(named: "Coursework", profile: profile)
        // Force two real independent stores to assign the same local ID.
        let library = try #require(browser.library)
        let directory = library.folder(for: profile.id)
        _ = try await Recall.open(directory)
        var db: OpaquePointer?
        try #require(sqlite3_open(directory.appending(path: "Memory.sqlite").path, &db) == SQLITE_OK)
        let result = sqlite3_exec(db, "UPDATE sqlite_sequence SET seq = \(id.value - 1) WHERE name = 'snapshots'", nil, nil, nil)
        sqlite3_close(db)
        try #require(result == SQLITE_OK)
        let loaded = await browser.memory(of: other.context)
        let second = try #require(loaded)
        let document = edition("School copy")
        try #require(try await second.saveSnapshot(document) == id)
        let keep = browser.newTab(address)
        let closed = browser.newTab(address)
        browser.close(closed)
        await browser.flush()
        let foreign = TestContext(original.profile, library: browser.library, decisions: [])
        try await browser.deleteSavedCopy(id, from: foreign)
        #expect(try await memory.snapshot(id) != nil)
        try await browser.deleteSavedCopy(id, from: original)
        #expect(try await second.snapshot(id)?.blocks == document.blocks)
        #expect(browser.workspace === other && browser.selected === keep)
        #expect(browser.tab(first.id) == nil && browser.closed.map(\.id) == [closed.id])
        let persisted = try Library.open(folder).1
        #expect(persisted.tabs.filter { $0.url == address }.map(\.id) == [keep.id])
        #expect(persisted.closed.map(\.id) == [closed.id])
        await browser.reopenClosed()
        #expect(browser.selected.id == closed.id && browser.selected.url == address)
        browser.cancelScheduledSave()
    }

    @Test func exclusionRemovesHistoryAndBackupWithoutTouchingLookalikesOrTheFile() async throws {
        let browser = try window()
        let context = browser.workspace.context
        let stored = await browser.memory(of: context)
        let memory = try #require(stored)
        let library = try #require(browser.library)
        let current = browser.newTab(story)
        let page = try #require(current.web)
        browser.began(page, in: current)
        try await waitFor { try await memory.recentlyRead().first?.url == self.story }
        let closed = browser.newTab(article)
        closed.visit(nearby)
        browser.close(closed)
        let keep = browser.newTab(nearby)
        browser.close(keep)
        let selected = browser.newTab(article)
        let adjacent = browser.newTab(nearby, select: false)
        await browser.flush()
        try await library.backUp()
        let saved = folder.appending(path: "download.txt")
        try Data("user file".utf8).write(to: saved)
        let file = DownloadRecord(profile: context.profile.id, source: article, file: saved, state: .finished)
        let running = DownloadRecord(profile: context.profile.id, source: story, file: saved, state: .running)
        browser.files = [file, running]
        try await library.save(file)
        try await library.save(running)
        try await browser.exclude(" https://www.JOURNAL.example/news ", in: context)
        #expect(await memory.excludedSites == ["journal.example"])
        #expect(await memory.isExcluded(article))
        #expect(try await memory.history().days.isEmpty)
        #expect(browser.closed.map(\.id) == [keep.id])
        #expect(browser.files == [running])
        #expect(try String(contentsOf: saved, encoding: .utf8) == "user file")
        #expect(browser.discardedPreviews == [current.id, selected.id, closed.id])
        #expect(try await library.state(of: current.id) == nil)
        #expect(try await library.state(of: adjacent.id) != nil)
        browser.close(selected)
        browser.close(current)
        await browser.flush()
        let persisted = try Library.open(folder).1
        #expect(persisted.closed.map(\.id) == [keep.id])
        #expect(persisted.downloads.map(\.id) == [running.id])
        let backup = folder.appending(path: "Library.backup.sqlite")
        let data = try Data(contentsOf: backup)
        #expect(data.range(of: Data("canary".utf8)) == nil)
        #expect(data.range(of: Data(nearby.host!.utf8)) != nil)
        #expect(try await memory.recordVisit(article, title: "Excluded") == nil)
        try await browser.include("journal.example", in: context)
        #expect(try await memory.recordVisit(article, title: "New visit") != nil)
    }

    @Test func forgettingAPageUsesItsCanonicalAddressAndClearsBothSidesOfLiveHistory() async throws {
        let browser = try window()
        let tab = browser.selected
        let before = story.appending(component: "old")
        let after = story.appending(component: "new")
        let canonical = try #require(KeptAddress(article)?.url)
        for url in [before, article, nearby, canonical, after] { tab.visit(url) }
        tab.back()
        tab.back()
        #expect(tab.url == nearby)
        await browser.forget(.page(canonical), in: tab.context)
        #expect(tab.url == nearby)
        tab.back()
        #expect(tab.url == before)
        tab.forward()
        #expect(tab.url == nearby)
        tab.forward()
        #expect(tab.url == after)
        #expect(!tab.canGoForward)
        await browser.flush()
        let row = try #require(try Library.open(folder).1.tabs.first)
        #expect(!row.history.contains(canonical) && !row.history.contains(article))
    }

    @Test func revisitingAfterForgettingCreatesANewBranchWithoutRevivingTheOldVisit() async throws {
        let browser = try window()
        let tab = browser.selected
        let storage = await browser.memory(of: tab.context)
        let memory = try #require(storage)
        tab.visit(story)
        tab.visit(article)
        tab.visit(nearby)
        let previous = try #require(tab.web)
        _ = try await memory.recordVisit(article, title: "Old visit")
        let canonical = try #require(KeptAddress(article)?.url)
        await browser.forget(.page(canonical), in: tab.context)
        #expect(try await memory.history().days.isEmpty)
        tab.visit(article)
        let page = try #require(tab.web)
        #expect(page !== previous && previous.closes == 1 && tab.canRemember)
        browser.began(page, in: tab)
        try await waitFor { try await memory.recentlyRead().first?.url == canonical }
        await browser.flush()
        let row = try #require(try Library.open(folder).1.tabs.first { $0.id == tab.id })
        #expect(row.history == [nil, story, nearby, article] && row.url == article)
        browser.close(tab)
        await browser.flush()
        let restored = try window()
        await restored.reopenClosed()
        let fresh = try #require(restored.tab(tab.id))
        try await waitFor { fresh.web != nil }
        #expect(fresh.url == article)
        fresh.back()
        #expect(fresh.url == nearby)
        fresh.back()
        #expect(fresh.url == story)
        fresh.forward()
        #expect(fresh.url == nearby)
        fresh.forward()
        #expect(fresh.url == article && !fresh.canGoForward)
    }

    @Test func anExplicitRevisitOfTheVisiblePageHonorsTheCurrentExclusions() async throws {
        let browser = try window()
        let tab = browser.selected
        let storage = await browser.memory(of: tab.context)
        let memory = try #require(storage)
        tab.visit(story)
        tab.protectPassagePosition()
        let first = try #require(tab.web)
        browser.began(first, in: tab)
        await browser.flush()
        try await browser.exclude("journal.example", in: tab.context)
        #expect(!tab.canRemember && !tab.isPassage)
        tab.visit(story)
        browser.began(try #require(tab.web), in: tab)
        await browser.flush()
        #expect(try await memory.history().days.isEmpty)
        #expect(try Library.open(folder).1.tabs.first?.url == nil)
        try await browser.include("journal.example", in: tab.context)
        tab.visit(story)
        browser.began(try #require(tab.web), in: tab)
        try await waitFor { try await memory.recentlyRead().first?.url == self.story }
        await browser.flush()
        #expect(try Library.open(folder).1.tabs.first?.history == [nil, story])
        tab.back()
        #expect(tab.url == nil)
    }

    @Test func deletingASiteRemovesItsOfflineDocumentFromOpenAndClosedLists() async throws {
        let browser = try window()
        let context = browser.workspace.context
        let stored = await browser.memory(of: context)
        let memory = try #require(stored)
        let id = try await memory.saveSnapshot(edition("A saved copy."))
        let url = try #require(URL(string: "ichor://saved/\(id.value)"))
        browser.close(browser.newTab(url))
        let mixed = browser.newTab(url)
        mixed.visit(nearby)
        let tab = browser.newTab(url)
        let reader = TestReader()
        tab.reader = reader
        await browser.forget(.site("journal.example"), in: context)
        #expect(reader.closes == 1 && browser.tab(tab.id) == nil)
        #expect(try await memory.snapshot(id) == nil)
        #expect(browser.closed.isEmpty)
        await browser.flush()
        let persisted = try Library.open(folder).1
        #expect(!persisted.tabs.flatMap(\.history).contains(url) && persisted.closed.isEmpty)
    }

    @Test func deletingAnIntervalUsesTheSameExclusiveEndForVisitsDownloadsAndTabs() async throws {
        let browser = try window()
        let context = browser.workspace.context
        let stored = await browser.memory(of: context)
        let memory = try #require(stored)
        let interval = DateInterval(start: Date(timeIntervalSince1970: 1000), duration: 600)
        for (date, url) in [(interval.start, story), (interval.end, nearby)] {
            _ = try await memory.recordVisit(url, title: "Read", at: date)
            let file = DownloadRecord(profile: context.profile.id, source: url, file: folder, state: .finished, started: date)
            browser.files.append(file)
            try await browser.library?.save(file)
        }
        let kept = browser.newTab(article, select: false)
        await browser.flush()
        await browser.forget(.dates(interval), in: context)
        #expect(try await memory.history().days.flatMap(\.entries).map(\.url) == [nearby])
        #expect(browser.files.map(\.source) == [nearby])
        #expect(try Library.open(folder).1.downloads.map(\.source) == [nearby])
        #expect(try await browser.library?.state(of: kept.id) != nil)
        browser.close(kept)
        await browser.forget(.dates(.init(start: Date.now - 60, end: Date.now + 60)), in: context)
        #expect(browser.closed.isEmpty && browser.files.map(\.source) == [nearby])
        #expect(try Library.open(folder).1.closed.isEmpty)
    }

    @Test func forgettingRecentCommitsInAContinuouslyVisibleTabScrubsTheBranch() async throws {
        let browser = try window(), tab = browser.selected
        let context = tab.context, library = try #require(browser.library)
        let stored = await browser.memory(of: context)
        let memory = try #require(stored)
        tab.visit(nearby)
        let page = try #require(tab.web)
        browser.began(page, in: tab)
        try await waitFor { try await memory.recentlyRead().first?.url == self.nearby }
        let initial = tab.lastActive
        let start = Date.now
        // The site, rather than an address submission, initiated this load.
        page.load(article)
        browser.began(page, in: tab)
        try await waitFor { try await memory.recentlyRead().first?.url == KeptAddress(self.article)?.url }
        await browser.flush()
        try await library.backUp()
        let backup = folder.appending(path: "Library.backup.sqlite")
        let canary = Data("utm_source=canary".utf8)
        #expect(try Data(contentsOf: backup).range(of: canary) != nil)
        #expect(initial < start && tab.lastActive >= start && tab.isVisible)
        #expect(await browser.forget(.dates(.init(start: start, end: .now)), in: context))
        #expect(tab.url == article && !tab.canRemember && !tab.canGoBack)
        #expect(try await memory.history().days.flatMap(\.entries).map(\.url) == [nearby])
        #expect(try await library.state(of: tab.id) == nil)
        #expect(try Library.open(folder).1.tabs.first?.url == nil)
        #expect(try Data(contentsOf: backup).range(of: canary) == nil)
        browser.close(tab)
        await browser.flush()
        #expect(try Library.open(folder).1.closed.isEmpty)
    }

    @Test func clearAllPreventsLateSavesAndReopeningTheCurrentVisit() async throws {
        let browser = try window()
        let tab = browser.selected
        let stored = await browser.memory(of: tab.context)
        let memory = try #require(stored)
        tab.visit(article)
        tab.visit(nearby)
        let page = try #require(tab.web)
        browser.began(page, in: tab)
        let archived = browser.newTab(story, select: false)
        await browser.sweep(.critical)
        let oldState = try await browser.library?.state(of: archived.id)
        try #require(oldState != nil && archived.lifecycle == .archived)
        browser.close(browser.newTab(story, select: false))
        await browser.forget(.everything, in: tab.context)
        #expect(browser.closed.isEmpty)
        #expect(tab.web === page && !tab.canGoBack)
        #expect(try await browser.library?.state(of: tab.id) == nil)
        #expect(try await browser.library?.state(of: archived.id) == nil)
        tab.back()
        #expect(tab.url == nearby)
        browser.began(page, in: tab)
        browser.paused(page)
        browser.close(tab)
        await browser.flush()
        let saved = try Library.open(folder).1
        #expect(saved.closed.isEmpty)
        #expect(try await memory.history().days.isEmpty)
        #expect(try await memory.readingPosition(for: nearby) == nil)
    }

    @Test func finalPositionIsCapturedBeforeNavigationEvenDuringAnOpeningVisit() async throws {
        let browser = try window()
        let tab = browser.selected
        let stored = await browser.memory(of: tab.context)
        let memory = try #require(stored)
        tab.visit(story)
        let page = try #require(tab.web)
        page.scroll(to: 0.8)
        browser.began(page, in: tab)
        browser.paused(page)
        tab.visits.end()
        page.load(article)
        page.scroll(to: 0.1)
        try await waitFor { try await memory.readingPosition(for: self.story)?.fraction == 0.8 }
        browser.began(page, in: tab)
        browser.close(tab)
        try await waitFor { try await memory.readingPosition(for: self.article)?.fraction == 0.1 }
        #expect(try await memory.history().days.flatMap(\.entries).count == 2)
    }

    @Test func switchingClosingAndEditingDuringPreviewCapturePreventSuspension() async throws {
        let browser = try window()
        let first = browser.selected
        let tab = browser.newTab(article, select: false)
        let page = try #require(tab.web)
        for operation in 0..<4 {
            let pause = Pause()
            browser.preparing = pause
            let task = Task { await browser.suspend(tab) }
            try await waitFor { pause.waiting }
            switch operation {
            case 0: browser.select(tab); browser.select(first)
            case 1: page.reasons = [.editing]
            case 2: tab.visit(nearby)
            default: browser.close(tab)
            }
            pause.resume()
            let result = await task.value
            if operation == 1 { #expect(result == [.editing]) }
            if operation < 3 { #expect(tab.web === page && page.closes == 0) }
            else { #expect(page.closes == 1 && browser.tab(tab.id) == nil) }
            page.reasons = []
        }
    }

    @Test func exclusionAppliesBeforeRecallOpensOnTheNextLaunch() async throws {
        do {
            let browser = try window()
            try await browser.exclude("journal.example", in: browser.workspace.context)
            browser.close(browser.newTab(story))
            #expect(browser.closed.isEmpty)
            await browser.flush()
        }
        let browser = try window()
        let context = browser.workspace.context
        #expect(browser.memories.isEmpty)
        let current = browser.newTab(article)
        let adjacent = browser.newTab(story)
        adjacent.visit(nearby)
        let local = browser.newTab(story)
        local.visit(URL(string: "ichor://examples/blue-orbit"))
        browser.close(local)
        browser.close(browser.newTab(article))
        await browser.flush()
        let (library, saved) = try Library.open(folder)
        #expect(saved.closed.map(\.id) == [local.id])
        #expect(!saved.closed.flatMap(\.tab.history).contains(story))
        #expect(saved.tabs.first { $0.id == current.id }?.url == nil && current.url == article)
        #expect(saved.tabs.first { $0.id == adjacent.id }?.url == nearby)
        #expect(try await library.state(of: current.id) == nil)
        #expect(try await library.state(of: adjacent.id) == nil)
        adjacent.back()
        #expect(adjacent.url == story)
        try await browser.include("journal.example", in: context)
        let allowed = browser.newTab(article)
        browser.close(allowed)
        await browser.flush()
        #expect(try Library.open(folder).1.closed.first?.id == allowed.id)
    }

    @Test func allowingASiteNeverRecordsVisitsMadeDuringExclusion() async throws {
        let browser = try window(), context = browser.workspace.context
        try await browser.exclude("journal.example", in: context)
        let current = browser.newTab(article)
        let mixed = browser.newTab(article)
        mixed.visit(nearby)
        let parked = browser.newTab(article, select: false)
        parked.visit(nearby)
        _ = await browser.suspend(parked)
        await browser.flush()
        #expect(try Library.open(folder).1.tabs.allSatisfy { !$0.history.contains(article) })
        try await browser.include("journal.example", in: context)
        #expect(current.url == article && !current.canRemember)
        #expect(mixed.url == nearby)
        await browser.flush()
        let (library, state) = try Library.open(folder)
        #expect(state.tabs.allSatisfy { !$0.history.contains(article) })
        for tab in [current, mixed, parked] {
            #expect(try await library.state(of: tab.id) == nil)
        }
        browser.close(current)
        browser.close(mixed)
        await browser.flush()
        let restored = try window()
        #expect(restored.closed.map(\.id) == [mixed.id])
        await restored.reopenClosed()
        try await waitFor { restored.selected.web != nil }
        #expect(restored.selected.url == nearby && restored.selected.web?.backURLs.isEmpty == true)
        restored.selected.back()
        #expect(restored.selected.url == nil)
        restored.selected.visit(article)
        // A stale Allow action must not delete a fresh, permitted visit.
        try await restored.include("journal.example", in: restored.workspace.context)
        await restored.flush()
        #expect(try Library.open(folder).1.tabs.contains { $0.url == article })
    }

    @Test func navigationDuringAllowCannotEscapeTheOldExclusion() async throws {
        let browser = try window(), context = browser.workspace.context
        try await browser.exclude("journal.example", in: context)
        let pause = Pause()
        browser.forgetting = pause
        let allowing = Task { try await browser.include("journal.example", in: context) }
        try await waitFor { pause.waiting }
        let current = browser.newTab(article)
        if let page = current.web { browser.began(page, in: current) }
        let mixed = browser.newTab(story)
        mixed.visit(nearby)
        pause.resume()
        try await allowing.value
        await browser.flush()
        #expect(current.url == article && !current.canRemember)
        let (library, state) = try Library.open(folder)
        #expect(state.tabs.allSatisfy { !$0.history.contains(article) && !$0.history.contains(story) })
        #expect(try await library.state(of: mixed.id) == nil)
        let memory = await browser.memory(of: context)
        #expect(try await memory?.history().days.isEmpty == true)
    }

    @Test func allowingAfterAnInterruptedExclusionScrubsDormantOpaqueHistory() async throws {
        let id: UUID
        do {
            let browser = try window()
            let tab = browser.newTab(article, select: false)
            tab.visit(nearby)
            id = tab.id
            await browser.flush()
            let bytes = try await browser.library?.state(of: id)
            let data = try #require(bytes)
            #expect(TestPage.sessionURLs(data)?.contains(article) == true)
            // Exclusion committed in Recall, then the app exited before
            // Library could scrub the engine's private Back list.
            try await browser.memory(of: tab.context)?.exclude("journal.example")
        }
        let browser = try window()
        let tab = try #require(browser.tab(id))
        #expect(tab.isResting)
        try await browser.include("journal.example", in: tab.context)
        #expect(try await browser.library?.state(of: id) == nil)
        browser.select(tab)
        try await waitFor { tab.web != nil }
        #expect(tab.url == nearby && tab.web?.backURLs.isEmpty == true)
    }

    @Test func recoveringAnOlderBackupCannotRestoreNewlyExcludedAddresses() async throws {
        let hidden: UUID, mixed: UUID, allowed: UUID, dormant: UUID
        do {
            let browser = try window()
            let context = browser.workspace.context
            let stored = await browser.memory(of: context)
            let memory = try #require(stored)
            let library = try #require(browser.library)
            let live = browser.newTab(article)
            live.visit(nearby)
            mixed = live.id
            let parked = browser.newTab(article)
            parked.visit(nearby)
            dormant = parked.id
            let closed = browser.newTab(article)
            closed.visit(nearby)
            browser.close(closed)
            let other = browser.newTab(nearby)
            other.web?.scroll(to: 0.8)
            allowed = other.id
            browser.close(browser.newTab(story))
            hidden = browser.newTab(article).id
            await browser.flush()
            try await library.backUp()
            // The backup predates the profile's exclusion, as after an interrupted save.
            try await memory.exclude("journal.example")
        }
        try Data("simulated damage".utf8).write(to: folder.appending(path: "Library.sqlite"))
        for _ in 0..<2 {
            let restored = try window()
            await restored.flush()
            #expect(restored.closed.isEmpty)
            #expect(restored.tab(hidden)?.url == nil && restored.tab(hidden)?.canGoBack == false)
            #expect(restored.tab(dormant)?.isResting == true)
            #expect(try await restored.library?.state(of: dormant) == nil)
            let live = try #require(restored.tab(mixed))
            restored.select(live)
            try await waitFor { live.web != nil }
            #expect(live.url == nearby && live.web?.backURLs.isEmpty == true)
            let other = try #require(restored.tab(allowed))
            restored.select(other)
            try await waitFor { other.web != nil }
            #expect(other.web?.lastPosition?.fraction == 0.8)
            await restored.flush()
            try await restored.library?.backUp()
        }
        let marker = Data("utm_source=canary".utf8)
        let backup = folder.appending(path: "Library.backup.sqlite")
        #expect(try Data(contentsOf: backup).range(of: marker) == nil)
    }

    @Test func archivedReadBegunBeforeDeletionCannotRestoreAForgottenBranch() async throws {
        let browser = try window()
        let parked = browser.newTab(article, select: false)
        parked.visit(nearby)
        let unaffected = browser.newTab(story, select: false)
        await browser.sweep(.critical)
        let revision = parked.revision
        let library = try #require(browser.library)
        let before = try await library.state(of: parked.id)
        try #require(parked.lifecycle == .archived && before != nil)
        let kept = try await library.state(of: unaffected.id)
        try #require(kept != nil)
        let canonical = try #require(KeptAddress(article)?.url)
        await browser.forget(.page(canonical), in: parked.context)
        #expect(try await library.state(of: parked.id) == nil)
        #expect(try await library.state(of: unaffected.id) == kept)
        parked.wake(at: revision, state: before, reading: true)
        #expect(parked.isResting)
        browser.select(parked)
        try await waitFor { parked.web != nil }
        #expect(parked.url == nearby && parked.web?.backURLs.isEmpty == true)
        #expect(browser.message == nil)
    }

    @Test func excludingAnOlderSiteRetainsOnlyTheCurrentAllowedReaderWhileResting() async throws {
        let browser = try window()
        let position = ReadingPosition(fraction: 0.52, passage: "p7")
        func reading() -> HistoryWindow.Tab {
            let tab = browser.newTab(article, select: false)
            tab.visit(nearby)
            tab.reader = TestReader()
            tab.reader?.position = position
            return tab
        }
        let archived = reading()
        await browser.sweep(.critical)
        let suspended = reading()
        _ = await browser.suspend(suspended)
        let live = reading()
        let hidden = browser.newTab(article, select: false)
        hidden.reader = TestReader()
        hidden.reader?.position = position
        await browser.flush()
        let library = try #require(browser.library)
        try #require(archived.lifecycle == .archived && suspended.lifecycle == .suspended)
        let ids = [archived.id, suspended.id, live.id]
        var originals: [UUID: Data] = [:]
        for id in ids {
            let data = try #require(try await library.state(of: id))
            originals[id] = data
        }
        try await browser.exclude("journal.example", in: archived.context)
        #expect(try await library.state(of: hidden.id) == nil)
        for id in ids {
            let data = try #require(try await library.state(of: id))
            #expect(data != originals[id])
        }
        browser.select(suspended)
        let page = try #require(suspended.web)
        #expect(page.backURLs.isEmpty && suspended.resumeReading(on: page) == position)
        await browser.flush()
        let restored = try window()
        for id in ids {
            let tab = try #require(restored.tab(id))
            restored.select(tab)
            try await waitFor { tab.web != nil }
            let page = try #require(tab.web)
            #expect(page.url == nearby && page.backURLs.isEmpty)
            #expect(tab.resumeReading(on: page) == position)
        }
    }

    @Test func privateForgettingDoesNotModifyThePersistentProfile() async throws {
        let browser = try window()
        let context = browser.workspace.context
        let stored = await browser.memory(of: context)
        let memory = try #require(stored)
        _ = try await memory.recordVisit(story, title: "Published")
        let saved = try await memory.saveSnapshot(edition("Published copy"))
        browser.close(browser.newTab(story))
        await browser.flush()
        let ephemeral = TestSession(library: nil, session: nil, policy: browser.policy, makeContext: TestContext.init)
        ephemeral.startSession()
        let personal = ephemeral.workspace.context
        await ephemeral.forget(.everything, in: context)
        await browser.forget(.everything, in: personal)
        try await ephemeral.deleteSavedCopy(saved, from: context)
        do {
            try await ephemeral.deleteSavedCopy(saved, from: personal)
            Issue.record("A private window accepted persistent copy deletion")
        } catch SnapshotRefused.privateWindow {}
        try await ephemeral.exclude("journal.example", in: personal)
        #expect(try await memory.snapshot(saved) != nil)
        #expect(try await memory.history().days.flatMap(\.entries).map(\.url) == [story])
        #expect(await memory.excludedSites.isEmpty)
        #expect(try Library.open(folder).1.closed.map(\.tab.url) == [story])
    }
}
