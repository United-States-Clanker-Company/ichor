import Foundation
import IchorCore
import Testing

@MainActor func waitFor(_ ready: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while ContinuousClock.now < deadline {
        if try await ready() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    try #require(try await ready())
}

@MainActor struct TabTests {
    let context = TestContext(Profile(name: "Private"), library: nil, decisions: [])
    let a = URL(string: "https://read.example/one")!
    let b = URL(string: "https://read.example/two")!
    let c = URL(string: "https://read.example/three")!
    let local = URL(string: "ichor://examples/after-the-last-train")!

    @Test func savedCopyIdentityRequiresALocalCanonicalAddress() throws {
        let tab = TestSession.Tab(context: context)
        for route in ["ichor://saved/-1", "ichor://saved/0", "ichor://saved/01", "ichor://saved/1?x",
                      "ichor://saved/1/2", "ichor://saved/9223372036854775808", "ichor://site@saved/1",
                      "ichor://saved:42/3", "ichor://saved/missing"] {
            let url = try #require(URL(string: route))
            #expect(url.snapshotID == nil)
            tab.visit(url)
            #expect(tab.url == nil)
        }
        #expect(URL(string: "https://saved/35")?.snapshotID == nil)
        let url = try #require(URL(string: "ichor://saved/35"))
        tab.visit(url)
        #expect(tab.url?.snapshotID == SnapshotID(value: 35))
        #expect(context.pages == 0)
    }

    @Test func backAndForwardCrossEngineAndDocumentBoundariesInOrder() throws {
        let tab = TestSession.Tab(context: context)
        tab.visit(local)
        let loading = tab.revision
        let document = TestReader()
        tab.reader = document
        tab.visit(a)
        tab.visit(b)
        tab.visit(c)
        let live = try #require(tab.web)
        #expect(document.closes == 1 && context.pages == 1)
        tab.back()
        tab.back()
        #expect(tab.url == a && tab.web === live)
        tab.back()
        #expect(tab.url == local && tab.web == nil && live.closes == 1)
        tab.failDocument("obsolete failure", at: loading)
        guard case .loading = tab.content else { Issue.record("Revisited a stale document"); return }
        for url in [a, b, c] {
            #expect(tab.canGoForward)
            tab.forward()
            #expect(tab.url == url)
        }
        #expect(!tab.canGoForward)
        tab.back()
        tab.visit(a)
        #expect(!tab.canGoForward)
        let saved = tab.record(in: UUID())
        #expect(saved.cursor == saved.history.count - 1)
        tab.back()
        #expect(tab.url == b)
        tab.back()
        #expect(tab.url == a)
        tab.back()
        #expect(tab.url == local)
    }

    @Test func readerTracksTheVisitAndHistoryChangesInvalidateSavedState() {
        let tab = TestSession.Tab(context: context)
        tab.visit(a)
        let firstNavigation = tab.revision
        tab.visit(b)
        #expect(!tab.suspend(at: firstNavigation))
        let first = TestReader()
        tab.reader = first
        tab.back()
        #expect(tab.url == b && first.closes == 1)
        _ = tab.takeState()
        tab.back()
        #expect(tab.url == a && tab.stateIsStale)
        _ = tab.takeState()
        let second = TestReader()
        tab.reader = second
        tab.forward()
        #expect(tab.url == b && tab.stateIsStale)
        #expect(tab.reader == nil && second.closes == 1)
        let third = TestReader()
        tab.reader = third
        tab.reload()
        #expect(tab.reader == nil && third.closes == 1)
    }

    @Test func aPageWithoutOpaqueStateStillHasHistoryAfterSuspension() throws {
        let tab = TestSession.Tab(context: context)
        tab.visit(local)
        tab.visit(a)
        tab.visit(b)
        tab.visit(c)
        tab.back()
        let live = try #require(tab.web)
        live.providesSession = false
        let before = tab.revision
        #expect(tab.suspend(at: before))
        tab.show()
        tab.wake(at: before, state: nil)
        #expect(tab.isResting)
        tab.wake(at: tab.revision, state: nil)
        #expect(tab.url == b && tab.canGoForward && tab.canGoBack)
        tab.forward()
        #expect(tab.url == c)
        tab.back()
        tab.back()
        #expect(tab.url == a)
        tab.back()
        #expect(tab.url == local)
    }

    @Test func newAttachmentCannotReplayOrResetASupersedingPage() throws {
        let tab = TestSession.Tab(context: context)
        tab.visit(a)
        let first = try #require(tab.web)
        tab.beganDirectDownload(on: first)
        #expect(!tab.canRemember && tab.isDownloadOnly)
        #expect(tab.record(in: UUID()).history == [nil])
        if case .replaced(let payload) = tab.takeState() {
            #expect(payload == nil)
        } else { Issue.record("A direct attachment must clear serialized state") }
        tab.finishedDirectDownload(on: first)
        #expect(tab.url == nil && tab.web == nil && !tab.canGoBack)
        tab.visit(b)
        let next = try #require(tab.web)
        tab.beganDirectDownload(on: next)
        tab.visit(c)
        tab.finishedDirectDownload(on: next)
        #expect(tab.url == c && tab.canRemember)
        tab.back()
        #expect(tab.url == nil && !tab.canGoBack)
    }

    @Test func earlierLiveReaderStateStillUsesItsOriginalEngineHistory() async throws {
        struct LegacyReader: Encodable {
            let url: URL
            let position: ReadingPosition
            let engine: Data
        }
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (library, _) = try Library.open(folder)
        let profile = TestContext(Profile(name: "Personal"), library: library, decisions: [])
        let tab = TestSession.Tab(context: profile)
        tab.visit(a)
        tab.visit(b)
        let place = ReadingPosition(fraction: 0.71, passage: "p12")
        let engine = try #require(tab.web?.session)
        let legacy = LegacyReader(url: b, position: place, engine: engine)
        let state = try Data("ICHOR-READER-1\n".utf8) + PropertyListEncoder().encode(legacy)
        let restored = TestSession.Tab(context: profile, record: tab.record(in: UUID()))
        restored.show()
        restored.wake(at: restored.revision, state: state)
        let page = try #require(restored.web)
        #expect(page.url == b && page.backURLs == [a])
        #expect(restored.resumeReading(on: page) == place)
        restored.back()
        #expect(restored.url == a)
    }

    @Test func liveFallbackRequiresTheOriginalVisitAndYieldsToUserInput() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (library, _) = try Library.open(folder)
        let profile = TestContext(Profile(name: "Personal"), library: library, decisions: [])
        let tab = TestSession.Tab(context: profile)
        tab.visit(a)
        let first = try #require(tab.web)
        first.providesSession = false
        first.scroll(to: 0.62)
        #expect(tab.suspend(at: tab.revision))
        let record = tab.record(in: UUID())
        guard case .replaced(let saved?) = tab.takeState() else {
            Issue.record("Missing URL-only reading position")
            return
        }
        func restore(_ state: Data, at address: URL? = nil) -> TestSession.Tab {
            var entry = record
            if let address { entry.history[entry.cursor] = address }
            let next = TestSession.Tab(context: profile, record: entry)
            next.show()
            next.wake(at: next.revision, state: state)
            return next
        }
        // A native surface can restore when its content size becomes known.
        // A gesture all the way back to the top must supersede that target.
        profile.preparesScroll = true
        let native = restore(saved)
        let prepared = try #require(native.web)
        #expect(prepared.lastPosition?.fraction == 0.62 && prepared.starts == 1)
        prepared.scroll(to: 0)
        #expect(native.resumeReading(on: prepared) == nil)
        let other = restore(saved, at: b)
        let damaged = restore(saved.dropLast())
        #expect(other.web?.lastPosition?.fraction == 0 && damaged.web?.lastPosition?.fraction == 0)
        let unrelated = TestContext(Profile(name: "Another"), library: library, decisions: [])
        unrelated.preparesScroll = true
        let crossProfile = TestSession.Tab(context: unrelated, record: record)
        crossProfile.show()
        crossProfile.wake(at: crossProfile.revision, state: saved)
        #expect(crossProfile.web?.lastPosition?.fraction == 0)

        // An envelope claiming to be a live fallback must never smuggle an
        // opaque state into the fresh address load.
        let marker = Data("ICHOR-SCROLL-1\n".utf8)
        try #require(saved.starts(with: marker))
        let fields = try PropertyListSerialization.propertyList(from: saved.dropFirst(marker.count), format: nil)
        var invalid = try #require(fields as? [String: Any])
        first.providesSession = true
        let engine = try #require(first.session)
        invalid["engine"] = engine
        let mixed = try marker + PropertyListSerialization.data(fromPropertyList: invalid, format: .binary, options: 0)
        #expect(restore(mixed).web?.lastPosition?.fraction == 0)

        profile.preparesScroll = false
        let redirected = restore(saved)
        let moved = try #require(redirected.web)
        moved.load(b)
        #expect(redirected.resumeReading(on: moved) == nil)
        let manual = restore(saved)
        let scrolled = try #require(manual.web)
        scrolled.scroll(to: 0.21)
        #expect(manual.resumeReading(on: scrolled) == nil)
        let reloaded = restore(saved)
        let stale = try #require(reloaded.web)
        #expect(reloaded.resumeReading(on: stale) == nil)
        reloaded.reload()

        // If the host suspends before the finish callback, keep the pending
        // fraction even though the new engine currently reports zero.
        let again = restore(saved)
        again.hide()
        #expect(again.suspend(at: again.revision))
        guard case .suspended(let pending?) = again.content else {
            Issue.record("An immediate second suspension discarded the reading position")
            return
        }
        again.show()
        again.wake(at: again.revision, state: pending)
        let page = try #require(again.web)
        #expect(again.resumeReading(on: page) == nil && again.reader == nil)
        try await waitFor { page.lastPosition?.fraction == 0.62 }
        #expect(prepared.lastPosition?.fraction == 0 && moved.lastPosition?.fraction == 0)
        #expect(scrolled.lastPosition?.fraction == 0.21 && stale.lastPosition?.fraction == 0)
    }

    @Test func readerRestoresOnceWithItsOwnPositionAndTheEnginesHistory() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (library, _) = try Library.open(folder)
        let context = TestContext(Profile(name: "Primary"), library: library, decisions: [])
        let tab = TestSession.Tab(context: context)
        tab.visit(a)
        tab.visit(b)
        tab.web?.scroll(to: 0.1)
        let reader = TestReader()
        reader.position = ReadingPosition(fraction: 0.78, passage: "paragraph17")
        tab.reader = reader
        #expect(tab.suspend(at: tab.revision))
        #expect(reader.closes == 1)
        guard case .replaced(let state?) = tab.takeState() else {
            Issue.record("Missing Reader and engine session")
            return
        }
        tab.archive()
        let record = tab.record(in: UUID())
        let restored = TestSession.Tab(context: context, record: record)
        restored.show()
        restored.wake(at: restored.revision, state: state)
        let page = try #require(restored.web)
        #expect(page.url == b && page.lastPosition?.fraction == 0.1)
        #expect(restored.resumeReading(on: page) == reader.position)
        #expect(restored.resumeReading(on: page) == nil)
        restored.hide()
        guard case .replaced(let pending?) = restored.takeState() else {
            Issue.record("Interrupted Reader capture lost its position")
            return
        }
        let retried = TestSession.Tab(context: context, record: record)
        retried.show()
        retried.wake(at: retried.revision, state: pending)
        let reloaded = try #require(retried.web)
        #expect(retried.resumeReading(on: reloaded) == reader.position)
        retried.cancelReaderRestore(on: page)
        retried.cancelReaderRestore(on: reloaded)
        guard case .replaced(let raw?) = retried.takeState() else {
            Issue.record("Cancelling Reader restoration lost browser history")
            return
        }
        #expect(raw == reloaded.session)
        restored.back()
        #expect(restored.url == a)

        for obsolete in [false, true] {
            let stale = TestSession.Tab(context: context, record: record)
            stale.show()
            stale.wake(at: stale.revision, state: obsolete ? state : state.dropLast())
            let next = try #require(stale.web)
            if obsolete { next.reload() }
            #expect(stale.resumeReading(on: next) == nil)
            #expect(next.url == b)
        }
    }

    @Test func readerStateHonorsExclusionsSensitivePagesAndPassageVisits() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (library, _) = try Library.open(folder)
        let context = TestContext(Profile(name: "Primary"), library: library, decisions: [])
        let tab = TestSession.Tab(context: context)
        tab.visit(a)
        tab.visit(URL(string: "https://other.example/two")!)
        tab.reader = TestReader()
        guard case .replaced(nil) = tab.takeState(excluding: ["read.example"]) else {
            Issue.record("An excluded URL in the engine back list was retained")
            return
        }
        let page = try #require(tab.web)
        page.providesSession = false
        for sensitive in [false, true] {
            let reader = TestReader()
            reader.sensitive = sensitive
            tab.reader = reader
            tab.visits.preservesPosition = !sensitive
            if case .replaced(nil) = tab.takeState() { continue }
            Issue.record("Transient reading position was retained")
        }
    }

    @Test func liveFallbackRejectsTransientPositionsAndExcludedCurrentPages() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (library, _) = try Library.open(folder)
        let profile = TestContext(Profile(name: "Personal"), library: library, decisions: [])
        let tab = TestSession.Tab(context: profile)
        tab.visit(a)
        let page = try #require(tab.web)
        page.providesSession = false
        page.scroll(to: 0.88)
        func checkEmpty(excluding sites: Set<String> = []) {
            tab.stateIsStale = true
            guard case .replaced(nil) = tab.takeState(excluding: sites) else {
                Issue.record("Persisted an ineligible live position")
                return
            }
        }
        checkEmpty(excluding: ["read.example"])
        page.loading = true
        checkEmpty()
        page.loading = false
        page.failure = (b, "Load failed")
        checkEmpty()
        page.failure = nil
        tab.visits.preservesPosition = true
        checkEmpty()
        tab.visits.preservesPosition = false
        for invalid in [Double.nan, .infinity, 1.2, -1] {
            page.scroll(to: invalid)
            checkEmpty()
        }
    }

    @Test func privatePositionSurvivesSuspensionInMemoryOnly() async throws {
        let tab = TestSession.Tab(context: context)
        tab.visit(a)
        tab.visit(b)
        let live = try #require(tab.web)
        live.providesSession = false
        live.scroll(to: 0.71)
        #expect(tab.suspend(at: tab.revision))
        guard case .replaced(nil) = tab.takeState() else {
            Issue.record("Private page produced persistent state")
            return
        }
        tab.show()
        tab.wake(at: tab.revision, state: nil)
        let resumed = try #require(tab.web)
        #expect(tab.resumeReading(on: resumed) == nil)
        try await waitFor { resumed.lastPosition?.fraction == 0.71 }
        let reader = TestReader()
        reader.position = ReadingPosition(fraction: 0.38)
        tab.reader = reader
        resumed.providesSession = false
        tab.hide()
        #expect(tab.suspend(at: tab.revision))
        tab.show()
        tab.wake(at: tab.revision, state: nil)
        let next = try #require(tab.web)
        #expect(tab.resumeReading(on: next) == reader.position)
        tab.back()
        #expect(tab.url == a)
    }

    @Test func documentsAndUnsupportedAddressesNeverReachALivePage() {
        let bad = URL(string: "javascript:alert(1)")!
        let file = URL(string: "file://other.example/archive")!
        let saved = URL(string: "ichor://saved/32")!
        let record = TabRecord(id: UUID(), workspace: UUID(), title: "Saved", history: [bad, file, local, saved],
                               cursor: 3, lastActive: .now)
        let tab = TestSession.Tab(context: context, record: record)
        tab.show()
        tab.wake(at: tab.revision, state: Data([1, 2]))
        #expect(tab.web == nil && tab.url == saved)
        tab.back()
        #expect(tab.url == local)
        tab.back()
        tab.back()
        tab.visit(file)
        tab.visit(bad)
        #expect(context.pages == 0)
        #expect(!tab.record(in: record.workspace).history.contains(bad))
    }

    @Test func supersededAndCancelledFramesAreReleasedExactlyOnce() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let html = Data("<h1>Local</h1>".utf8)
        try html.write(to: file)
        let tab = TestSession.Tab(context: context)
        tab.visit(file)
        let old = TestFrame(320), current = TestFrame(550), cancelled = TestFrame(280)
        let slow = Pause()
        let rendering = Task {
            await tab.render(width: old.width) { snapshot, _ in
                #expect(snapshot.bytes == html)
                await slow.wait()
                return old
            }
        }
        try await waitFor { slow.waiting }
        await tab.render(width: current.width) { _, _ in current }
        slow.resume()
        await rendering.value
        #expect(tab.frame === current && current.closes == 0 && old.closes == 1)
        let abandoned = Pause()
        let zooming = Task {
            await tab.render(width: cancelled.width) { _, _ in
                await abandoned.wait()
                return cancelled
            }
        }
        try await waitFor { abandoned.waiting }
        zooming.cancel()
        abandoned.resume()
        await zooming.value
        #expect(tab.frame === current && cancelled.closes == 1)
        await tab.render(width: 240) { _, _ in throw Message("Unsupported document") }
        #expect(current.closes == 1 && tab.frame == nil)
        guard case .failed("Unsupported document") = tab.content else { Issue.record("Missing failure"); return }
        tab.close()
        #expect(current.closes == 1)
    }

    @Test func restingALocalDocumentReleasesItsFrameAndKeepsItsOffset() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("<p>Page</p>".utf8).write(to: file)
        let tab = TestSession.Tab(context: context)
        tab.visit(file)
        let first = TestFrame(320)
        await tab.render(width: first.width) { _, _ in first }
        tab.localScrollY = 257
        #expect(tab.suspend(at: tab.revision))
        tab.archive()
        #expect(first.closes == 1 && tab.lifecycle == .suspended)
        _ = tab.takeState()
        tab.archive()
        #expect(tab.lifecycle == .archived)
        tab.wake(at: tab.revision, state: nil, reading: true)
        #expect(tab.localScrollY == 257 && tab.web == nil && tab.lifecycle == .warm)
        tab.visit(a)
        #expect(tab.localScrollY == 0)
    }

    @Test func aProcessCrashRestartsOnceAndHiddenCrashesRestUntilSelected() async throws {
        let tab = TestSession.Tab(context: context)
        tab.show()
        tab.visit(a)
        let first = try #require(tab.web)
        first.scroll(to: 0.375)
        tab.recover()
        let second = try #require(tab.web)
        #expect(first !== second && first.closes == 1 && second.starts == 1)
        #expect(await second.position().fraction == 0.375)
        tab.recover()
        #expect(second.failure != nil && context.pages == 2)
        tab.hide()
        tab.recover()
        #expect(second.closes == 1 && tab.lifecycle == .suspended && context.pages == 2)
        let beforeClose = tab.revision
        tab.close()
        tab.wake(at: beforeClose, state: first.session, reading: true)
        let late = TestReader()
        tab.reader = late
        #expect(tab.web == nil && tab.url == nil && tab.reader == nil && late.closes == 1)
    }
}
