#if os(macOS)
import BloodletterWeb
import IchorCore
import IchorReader
import Metal
import XCTest

@MainActor final class LiveTests: XCTestCase, PageHost {
    private var committed = [URL]()
    private var committedStatuses = [Int?]()
    private var redraws = 0
    private var finished = [URL]()
    private var downloads = [(URL, String?, Int64)]()
    private var received = [(String, Data)]()
    private var downloadErrors = [String]()
    private var mayRetry = [Bool]()
    private var staging: URL?
    private var opened = [URL]()
    private var nextDeparture: ((WebPage) -> Void)?
    private var takeAttachment: ((WebPage, URL, WebDownload) -> Void)?

    func pageCommitted(_ page: WebPage) {
        committed.append(page.url)
        committedStatuses.append(page.responseStatus)
    }
    func pageFinished(_ page: WebPage) { finished.append(page.url) }
    func page(_ page: WebPage, opens url: URL, inBackground: Bool) { opened.append(url) }
    func page(_ page: WebPage, startDownload url: URL, transfer: WebDownload?) {
        downloads.append((url, transfer?.filename, transfer?.response.expectedContentLength ?? 0))
        if let transfer { mayRetry.append(transfer.canRetry) }
        if let transfer, let takeAttachment { return takeAttachment(page, url, transfer) }
        guard let staging else { transfer?.cancel(); return }
        page.temporaryDownload(url, transfer: transfer, in: staging) { result in
            do {
                let (file, name) = try result.get()
                self.received.append((name, try Data(contentsOf: file)))
            } catch { self.downloadErrors.append(error.localizedDescription) }
        }
    }
    func pageWantsToClose(_ page: WebPage) { XCTFail("Unexpected window close") }
    func pageLeft(_ page: WebPage) {
        let action = nextDeparture
        nextDeparture = nil
        action?(page)
    }
    func pagePainted(_ page: WebPage) {}
    func pageLostProcess(_ page: WebPage) { XCTFail("Unexpected process loss") }
    func pageNeedsRender(_ page: WebPage) { redraws += 1 }

    private func origin() async throws -> Loopback {
        if !FileManager.default.isExecutableFile(atPath: ReaderPage.helperURL.path) {
            let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            ReaderPage.overrideBundleURL = root.appending(path: ".build/Ichor.app")
        }
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReaderPage.helperURL.path),
                          "Run tools/build-desktop.sh or set ICHOR_APP_BUNDLE to a built Ichor.app.")
        return try await Loopback()
    }

    private func open(_ url: URL, context: WebContext? = nil, state: Data? = nil) -> WebPage {
        let context = context ?? WebContext(profile: Profile(name: "Private fixture"), library: nil)
        context.host = self
        let page = context.makePage(state.map { .session($0, url) } ?? .address(url))
        page.setViewport(width: 390, scale: 3, zoom: 100)
        page.viewportHeight = 600
        page.start()
        return page
    }

    private func wait(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("The HTTP fixture or page did not reach the expected state.", file: file, line: line)
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testResponseStatusBelongsToTheFinalVisibleDocument() async throws {
        let site = try await origin()
        defer { site.close() }
        let page = open(site.url("/maintenance-redirect"))
        defer { page.close() }
        XCTAssertNil(page.responseStatus)
        try await page.settle()
        XCTAssertEqual(page.responseStatus, 503)
        XCTAssertEqual(page.url, site.url("/maintenance"))
        XCTAssertEqual(page.title, "Maintenance")
        XCTAssertNil(page.failure)
        XCTAssertNotNil(page.scene)
        await page.find("Try again tomorrow.")
        XCTAssertEqual(page.finder?.count, 1)
        XCTAssertEqual(committedStatuses, [503])

        page.activateLink(site.url("/maintenance#details"))
        try await page.settle()
        XCTAssertEqual(page.responseStatus, 503)
        XCTAssertEqual(page.url.fragment, "details")
        page.load(site.url("/redirect"))
        try await page.settle()
        XCTAssertEqual(page.url, site.url("/article"))
        XCTAssertEqual(page.responseStatus, 200)
        XCTAssertTrue(page.back())
        try await page.settle()
        XCTAssertEqual(page.responseStatus, 503)
        XCTAssertTrue(page.forward())
        try await page.settle()
        XCTAssertEqual(page.responseStatus, 200)
        page.loadHTML("<title>Local</title><p>Inline content.</p>", url: page.url)
        try await page.settle()
        XCTAssertEqual(page.title, "Local")
        XCTAssertNil(page.responseStatus)
    }

    func testResponseStatusIgnoresProvisionalLoadsAndClearsOnTransportFailure() async throws {
        let site = try await origin()
        defer { site.close() }
        let page = open(site.url("/maintenance"))
        defer { page.close() }
        try await page.settle()
        page.load(site.url("/waiting"))
        try await wait { !site.hits("/waiting").isEmpty }
        XCTAssertNil(page.responseStatus)
        page.stopLoading()
        try await wait { site.disconnected("/waiting") }
        XCTAssertEqual(page.responseStatus, 503)
        page.load(site.url("/attachment"))
        try await wait { !page.loading && site.disconnected("/attachment") }
        XCTAssertEqual(page.responseStatus, 503)
        XCTAssertEqual(committedStatuses, [503])

        page.load(site.url("/disconnect"))
        try await wait { !page.loading }
        XCTAssertNotNil(page.failure)
        XCTAssertNil(page.responseStatus)
        XCTAssertTrue(page.back())
        try await page.settle()
        XCTAssertEqual(page.responseStatus, 503)
        page.load(URL(string: "about:blank")!)
        XCTAssertNil(page.responseStatus)
    }

    func testResponseStatusAfterRestorationUsesTheNewResponseForTheSameAddress() async throws {
        let site = try await origin()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { site.close(); try? FileManager.default.removeItem(at: root) }
        let (library, _) = try Library.open(root)
        let context = WebContext(profile: Profile(name: "Restore"), library: library)
        let address = site.url("/expires#section")
        let page = open(address, context: context)
        try await page.settle()
        XCTAssertEqual(page.responseStatus, 200)
        let state = try XCTUnwrap(page.session)
        page.close()
        XCTAssertNil(page.responseStatus)
        let restored = open(address, context: context, state: state)
        defer { restored.close() }
        XCTAssertNil(restored.responseStatus)
        try await restored.settle()
        XCTAssertEqual(restored.url, address)
        XCTAssertEqual(restored.title, "Expired")
        XCTAssertEqual(restored.responseStatus, 410)
        XCTAssertEqual(committedStatuses, [200, 410])
    }

    func testFindAndRevealReachTheMatchingLineInsideOneParagraph() async throws {
        let site = try await origin()
        defer { site.close() }
        let page = open(site.url("/trail"))
        defer { page.close() }
        try await page.settle()

        // The link destinations identify the expected lines independently of Find.
        func marker(_ path: String) throws -> DocumentRenderer.Piece {
            try XCTUnwrap(page.pieces.first { $0.link == site.url(path).absoluteString })
        }
        func checkVisible(_ path: String, line: UInt = #line) throws {
            let frame = try marker(path).frame
            XCTAssertGreaterThanOrEqual(Double(frame.minY), page.scrollY, line: line)
            XCTAssertLessThanOrEqual(Double(frame.maxY), page.scrollY + page.viewportHeight, line: line)
        }
        let east = try marker("/east"), west = try marker("/west")
        XCTAssertEqual(east.block, west.block)
        XCTAssertGreaterThan(Double(east.frame.minY), page.viewportHeight)
        XCTAssertGreaterThan(Double(west.frame.minY - east.frame.maxY), page.viewportHeight)

        await page.find("juniper", step: -1)
        XCTAssertEqual(page.finder?.count, 2)
        XCTAssertEqual(page.finder?.current, 2)
        try checkVisible("/west")
        await page.find("juniper", step: -1)
        XCTAssertEqual(page.finder?.current, 1)
        try checkVisible("/east")
        await page.find("juniper", step: -1)
        try checkVisible("/west")
        await page.find("juniper", step: 1)
        try checkVisible("/east")
        page.viewportHeight = 152
        try checkVisible("/east")
        try await page.relayout(width: 700, scale: 2, zoom: 115)
        try checkVisible("/east")
        await page.endFind()
        // The search bar can dismiss before the host reports its new bounds.
        page.viewportHeight = 300
        try await page.relayout(width: 390, scale: 3, zoom: 100)
        try checkVisible("/east")

        page.scrollTo(0)
        let restored = await page.reveal("Juniper by the bend.", marked: false)
        XCTAssertTrue(restored)
        XCTAssertNil(page.passageHighlight)
        try checkVisible("/east")
        let found = await page.reveal("JUNIPER across the water near the old bridge.")
        XCTAssertTrue(found)
        XCTAssertEqual(page.passageHighlight, west.block)
        try checkVisible("/west")
        try await page.relayout(width: 375, scale: 2, zoom: 100)
        try checkVisible("/west")
        page.scrollTo(0)
        page.viewportHeight = 500
        try await page.relayout(width: 740, scale: 2, zoom: 100)
        XCTAssertEqual(page.scrollY, 0, "Resizing must respect manual scrolling after a reveal")
        XCTAssertEqual(site.hits("/trail").count, 1)
    }

    func testScrollThenNavigateKeepsTheLivePassageInRecall() async throws {
        let site = try await origin()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { site.close(); try? FileManager.default.removeItem(at: root) }
        let library = try Library.open(root).0
        let memory = try await Recall.open(root.appending(path: "Recall"))
        let address = site.url("/article")
        let context = WebContext(profile: Profile(name: "Article"), library: library)
        let page = open(address, context: context)
        defer { page.close() }
        try await page.settle()
        let visit = VisitRecorder()
        visit.begin(page, visible: true) { memory }
        visit.finished(page)
        let deadline = ContinuousClock.now + .seconds(5)
        while try await memory.search("chalcedony").isEmpty {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }

        let document = try await page.capture().document
        let wanted = try XCTUnwrap(document.passages.first { $0.text.contains("site 23 through") })
        let full = try XCTUnwrap(page.extracted?.full_document.passages.first { $0.text == wanted.text })
        let block = try XCTUnwrap(page.layout?.blocks.first { $0.id == full.id })
        page.scrollBy(200)
        page.scrollTo(block.y)
        let position = try XCTUnwrap(page.lastPosition)
        XCTAssertEqual(position.anchor, wanted.text)
        XCTAssertGreaterThan(position.fraction, 0.25)
        XCTAssertLessThan(position.fraction, 0.8)

        nextDeparture = { _ in
            visit.pause()
            visit.end()
        }
        page.load(site.url("/other"))
        try await page.settle()
        let expected = ReadingPosition(fraction: position.fraction, passage: wanted.id)
        let timeout = ContinuousClock.now + .seconds(3)
        while try await memory.readingPosition(for: address) == nil, ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(10))
        }
        let saved = try await memory.readingPosition(for: address)
        XCTAssertEqual(saved, expected)
        XCTAssertEqual(page.lastPosition?.fraction, 0)
    }

    func testReaderDepartureKeepsThePassageAndActualBackPosition() async throws {
        let site = try await origin()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { site.close(); try? FileManager.default.removeItem(at: root) }
        let (library, state) = try Library.open(root)
        let browser = BrowserSession<WebContext, ReaderPage, Frame>(library: library, session: state,
            policy: EvictionPolicy(maximumBytes: 64 << 20, maximumTabs: 4, idleLimit: 60),
            makeContext: WebContext.init)
        browser.startSession()
        browser.workspace.context.host = self
        let tab = browser.newTab(site.url("/trail"))
        let page = try XCTUnwrap(tab.web)
        defer { tab.close() }
        page.setViewport(width: 390, scale: 2, zoom: 100)
        page.viewportHeight = 520
        try await page.settle()
        let store = await browser.memory(of: tab.context)
        let memory = try XCTUnwrap(store)

        func read() async throws -> ReadingPosition {
            browser.began(page, in: tab)
            let reader = try await ReaderPage.reading(page, requireArticle: false)
            tab.reader = reader
            await reader.lay(width: 390, scale: 2, zoom: 100, viewportHeight: 520)
            let layout = try XCTUnwrap(reader.layout)
            reader.scrollY = (layout.height - 520) * 0.625
            reader.updatePosition(viewportHeight: 520)
            XCTAssertGreaterThan(reader.position.fraction, 0.6)
            XCTAssertNotNil(reader.position.passage)
            nextDeparture = { departing in
                browser.paused(departing)
                tab.visits.end()
            }
            return reader.position
        }
        func checkRecall(_ expected: ReadingPosition) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                if try await memory.readingPosition(for: site.url("/trail")) == expected { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            let stored = try await memory.readingPosition(for: site.url("/trail"))
            XCTAssertEqual(stored, expected)
        }

        let original = try await read()
        tab.visit(site.url("/other"))
        try await page.settle()
        XCTAssertNil(tab.reader)
        try await checkRecall(original)
        tab.back()
        try await page.settle()
        XCTAssertEqual(page.url, site.url("/trail"))
        XCTAssertEqual(page.lastPosition?.fraction ?? 0, original.fraction, accuracy: 0.001)

        _ = try await read()
        tab.visit(site.url("/waiting"))
        try await wait { !site.hits("/waiting").isEmpty }
        page.stopLoading()
        page.scroll(to: 0.25)
        tab.visit(site.url("/other"))
        try await page.settle()
        try await checkRecall(ReadingPosition(fraction: 0.25))
        await browser.flush()
    }

    func testNavigationReplacesSceneAndHonorsPendingViewport() async throws {
        let site = try await origin()
        defer { site.close() }
        let page = open(site.url("/redirect"))
        defer { page.close() }
        page.setViewport(width: 375, scale: 2, zoom: 110)
        try await page.settle()
        XCTAssertEqual(page.title, "River")
        XCTAssertEqual(page.url, site.url("/article"))
        XCTAssertEqual(page.lastLayoutZoom, 110)
        XCTAssertEqual(page.layout?.pixelWidth, 750)
        XCTAssertFalse(page.pieces.isEmpty)
        let first = try XCTUnwrap(page.scene)
        let session = page.sceneSession
        let visit = page.visit
        let capture = try await page.capture()
        XCTAssertEqual(capture.document.source, page.url.absoluteString)
        let next = try XCTUnwrap(page.pieces.compactMap(\.link).first.flatMap(URL.init(string:)))
        XCTAssertEqual(next, site.url("/other"))
        await page.find("grains")
        XCTAssertEqual(page.finder?.count, 45)
        let revealed = await page.reveal("Blue chalcedony and a distant shore.")
        XCTAssertTrue(revealed)
        XCTAssertNotNil(page.passageHighlight)
        let position = page.scrollY
        XCTAssertGreaterThan(position, 100)
        let place = try XCTUnwrap(page.lastPosition)
        XCTAssertGreaterThan(place.fraction, 0)
        XCTAssertFalse(place.anchor.isEmpty)
        let firstImage = await page.picture()?.dataProvider?.data as Data?
        XCTAssertNotNil(firstImage)
        page.activateLink(next, inNewTab: true)
        XCTAssertEqual(opened, [next])
        page.activateLink(next)
        try await page.settle()
        XCTAssertEqual(page.title, "Next")
        XCTAssertNotEqual(visit, page.visit)
        XCTAssertNotEqual(session, page.sceneSession)
        XCTAssertNotEqual(first.identity, page.scene?.identity)
        XCTAssertNil(page.passageHighlight)
        XCTAssertNil(page.finder)
        XCTAssertEqual(page.scrollY, 0)
        let secondImage = await page.picture()?.dataProvider?.data as Data?
        XCTAssertNotNil(secondImage)
        XCTAssertNotEqual(firstImage, secondImage)
        XCTAssertTrue(page.back())
        try await page.settle()
        XCTAssertEqual(page.scrollY, position, accuracy: 1)
        let restored = await page.picture()?.dataProvider?.data as Data?
        XCTAssertTrue(firstImage == restored)
        XCTAssertTrue(page.forward())
        try await page.settle()
        XCTAssertEqual(page.url, next)
        XCTAssertEqual(finished, [site.url("/article"), next, site.url("/article"), next])
        XCTAssertEqual(committed, finished)
    }

    func testOversizeHeadersEndlessBodyAndDownloadHandoff() async throws {
        let site = try await origin()
        defer { site.close() }
        for path in ["/huge", "/endless"] {
            let page = open(site.url(path))
            defer { page.close() }
            try await wait { !page.loading && site.disconnected(path) }
            XCTAssertTrue(page.failure?.message.contains("4 MiB") == true)
            XCTAssertNil(page.extracted)
            XCTAssertNil(page.scene)
        }
        XCTAssertLessThan(site.bytesSent, 32 << 20)
        let page = open(site.url("/article"))
        defer { page.close() }
        try await page.settle()
        let saved = page.visit
        page.activateLink(site.url("/attachment"))
        try await wait { !page.loading && site.disconnected("/attachment") }
        XCTAssertEqual(downloads.count, 1)
        XCTAssertEqual(downloads.first?.0, site.url("/attachment"))
        XCTAssertEqual(downloads.first?.1, "note.txt")
        XCTAssertEqual(downloads.first?.2, 4_194_305)
        XCTAssertFalse(page.canGoBack)
        XCTAssertEqual(page.url, site.url("/article"))
        XCTAssertEqual(page.visit, saved)
        XCTAssertNil(page.failure)
        page.load(site.url("/inflated"))
        try await wait { !page.loading }
        XCTAssertTrue(page.failure?.message.contains("4 MiB") == true, page.failure?.message ?? "Response accepted")
        XCTAssertNil(page.extracted)
    }

    private func downloadContext(in root: URL) throws -> WebContext {
        let directory = root.appending(path: "staging", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        staging = directory
        let (library, _) = try Library.open(root.appending(path: "library"))
        return WebContext(profile: Profile(name: "Test download"), library: library)
    }

    func testDownloadUsesTheOriginalPostAndProfileCookies() async throws {
        let site = try await origin()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { site.close(); try? FileManager.default.removeItem(at: root) }
        let context = try downloadContext(in: root)
        let page = open(site.url("/save-cookie"), context: context)
        defer { page.close() }
        try await page.settle()
        page.load(site.url("/export-form"))
        try await page.settle()
        let visit = page.visit, history = page.backURLs
        try page.submitForm(0)
        try await wait { !page.loading && page.activeDownloads == 0 }
        XCTAssertEqual(downloadErrors, [])
        XCTAssertEqual(received.map(\.0), ["export.txt"])
        XCTAssertEqual(received.map(\.1), [Data("exported format=text".utf8)])
        XCTAssertEqual(site.hits("/export-redirect").map(\.method), ["POST"])
        XCTAssertEqual(site.hits("/export").map(\.method), ["POST"])
        XCTAssertEqual(site.hits("/export").first?.headers["cookie"], "marker=first")
        XCTAssertEqual(mayRetry, [false])
        XCTAssertEqual(page.visit, visit)
        XCTAssertEqual(page.backURLs, history)
        XCTAssertEqual(page.url, site.url("/export-form"))
        XCTAssertNil(page.failure)

        page.load(site.url("/single-file"))
        try await wait { !page.loading && page.activeDownloads == 0 }
        XCTAssertEqual(received.last?.0, "report.txt")
        XCTAssertEqual(received.last?.1, Data("one use only".utf8))
        XCTAssertEqual(site.hits("/single-file").map(\.method), ["GET"])
        XCTAssertNil(context.urlCache.cachedResponse(for: URLRequest(url: site.url("/single-file"))))
        XCTAssertEqual(mayRetry, [false, true])

        page.activateLink(site.url("/download-redirect"), download: true)
        try await wait { page.activeDownloads == 0 }
        XCTAssertEqual(received.last?.0, "quick.txt")
        XCTAssertEqual(received.last?.1, Data("quick".utf8))
        XCTAssertEqual(site.hits("/quick.txt").count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: XCTUnwrap(staging).path), [])

        let second = try downloadContext(in: root.appending(path: "second"))
        let range = try await second.download(site.url("/quick.txt"), offset: 2)
        let tail = root.appending(path: "tail")
        try Data().write(to: tail)
        let handle = try FileHandle(forWritingTo: tail)
        defer { try? handle.close() }
        let size = try await range.write(to: handle)
        XCTAssertEqual(size, 3)
        XCTAssertEqual(try Data(contentsOf: tail), Data("ick".utf8))
        XCTAssertNil(site.hits("/quick.txt").last?.headers["cookie"])
        XCTAssertEqual(site.hits("/quick.txt").last?.headers["range"], "bytes=2-")
    }

    func testDownloadCloseAndWebsiteDataClearCancelPendingAndStreamingBodies() async throws {
        for close in [false, true] {
            for path in ["/waiting", "/attachment"] {
                let site = try await origin()
                let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
                defer { site.close(); try? FileManager.default.removeItem(at: root) }
                let context = try downloadContext(in: root)
                let directory = try XCTUnwrap(staging)
                let page = open(site.url("/article"), context: context)
                defer { page.close() }
                try await page.settle()
                if path == "/waiting" {
                    page.activateLink(site.url(path), download: true)
                    try await wait { site.hits(path).count == 1 }
                } else {
                    page.load(site.url(path))
                    try await wait {
                        guard let files = try? FileManager.default.contentsOfDirectory(at: directory,
                            includingPropertiesForKeys: nil), let folder = files.first else { return false }
                        return (try? Data(contentsOf: folder.appending(path: "payload"))) == Data("x".utf8)
                    }
                }
                let active = await page.protections()
                XCTAssertTrue(active.contains(.downloading))
                if close { page.close() } else { try await context.clearWebsiteData() }
                try await wait { site.disconnected(path) && page.activeDownloads == 0 }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
                XCTAssertTrue(received.isEmpty)
                XCTAssertTrue(downloadErrors.isEmpty)
                XCTAssertEqual(site.hits(path).count, 1)
            }
        }
    }

    func testClearingAStreamingInitialAttachmentReturnsItsTabToStart() async throws {
        let site = try await origin()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { site.close(); try? FileManager.default.removeItem(at: root) }
        let (library, _) = try Library.open(root)
        let profile = Profile(name: "First")
        let context = WebContext(profile: profile, library: library)
        context.host = self
        let tab = BrowserTab<WebContext, ReaderPage, Frame>(context: context)
        defer { tab.close(); takeAttachment = nil }
        var cancelled = 0
        takeAttachment = { page, address, transfer in
            XCTAssertNil(page.extracted)
            XCTAssertFalse(page.hasHistory)
            tab.beganDirectDownload(on: page)
            page.temporaryDownload(address, transfer: transfer, onCancel: {
                cancelled += 1
                tab.finishedDirectDownload(on: page)
            }) { _ in XCTFail("Cancellation must not produce a download or a failure.") }
        }
        tab.visit(site.url("/attachment"))
        let page = try XCTUnwrap(tab.web)
        let staging = library.folder(for: profile.id).appending(path: "IncomingDownloads")
        try await wait {
            guard let files = try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil),
                  let folder = files.first else { return false }
            return (try? Data(contentsOf: folder.appending(path: "payload"))) == Data("x".utf8)
        }
        XCTAssertTrue(tab.isDownloadOnly)
        XCTAssertNil(tab.record(in: UUID()).url)
        XCTAssertEqual(try staging.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        try await context.clearWebsiteData()
        try await wait { page.activeDownloads == 0 && site.disconnected("/attachment") }
        XCTAssertEqual(cancelled, 1)
        XCTAssertFalse(tab.isDownloadOnly)
        XCTAssertTrue(page.isClosed)
        XCTAssertNil(tab.url)
        XCTAssertNil(tab.web)
        XCTAssertNil(tab.record(in: UUID()).url)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
        XCTAssertEqual(site.hits("/attachment").count, 1)
    }

    func testEarlyCancellationOnlyNotifiesTheOpenOwner() async throws {
        let site = try await origin()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { site.close(); try? FileManager.default.removeItem(at: root) }
        let (library, _) = try Library.open(root)
        let context = WebContext(profile: Profile(name: "Existing page"), library: library)
        let page = open(site.url("/article"), context: context)
        defer { page.close() }
        try await page.settle()
        let address = site.url("/attachment")
        var cancelled = 0
        for close in [false, true] {
            let transfer = try await context.download(address, from: page)
            page.temporaryDownload(address, transfer: transfer, onCancel: {
                cancelled += 1
            }) { _ in XCTFail("A cancelled transfer must not report success or failure.") }
            if close { page.close() } else { transfer.cancel() }
            try await wait { page.activeDownloads == 0 }
            XCTAssertEqual(cancelled, 1)
            if !close {
                XCTAssertEqual(page.title, "River")
                XCTAssertNotNil(page.scene)
                XCTAssertEqual(page.url, site.url("/article"))
            }
        }
    }

    func testDownloadLimitsAndPrivateRefusalDoNotLeaveFiles() async throws {
        let site = try await origin()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { site.close(); try? FileManager.default.removeItem(at: root) }
        let context = try downloadContext(in: root)
        let directory = try XCTUnwrap(staging)
        let page = open(site.url("/article"), context: context)
        defer { page.close() }
        try await page.settle()
        page.load(site.url("/large-file"))
        try await wait { site.disconnected("/large-file") && page.activeDownloads == 0 }
        XCTAssertTrue(downloadErrors.last?.contains("size limit") == true)
        page.activateLink(site.url("/embedded-user"), download: true)
        try await wait { page.activeDownloads == 0 }
        XCTAssertTrue(site.hits("/private").isEmpty)
        page.activateLink(site.url("/export"), download: true)
        try await wait { page.activeDownloads == 0 }
        XCTAssertTrue(downloadErrors.last?.contains("405") == true)
        page.activateLink(site.url("/unsolicited-range"), download: true)
        try await wait { page.activeDownloads == 0 }
        XCTAssertTrue(downloadErrors.last?.contains("part of the download") == true)
        let errors = downloadErrors.count
        page.load(site.url("/short-file"))
        try await wait { !page.loading && page.activeDownloads == 0 }
        XCTAssertEqual(downloadErrors.count, errors + 1)

        for _ in 0..<4 { page.activateLink(site.url("/waiting"), download: true) }
        page.activateLink(site.url("/quick.txt"), download: true)
        XCTAssertEqual(page.activeDownloads, 4)
        XCTAssertTrue(downloadErrors.last?.contains("Wait") == true)
        try await context.clearWebsiteData()
        try await wait { page.activeDownloads == 0 }

        let privatePage = open(site.url("/article"))
        defer { privatePage.close() }
        try await privatePage.settle()
        privatePage.activateLink(site.url("/quick.txt"), download: true)
        XCTAssertTrue(downloadErrors.last?.contains("private") == true)
        privatePage.load(site.url("/attachment"))
        try await wait { !privatePage.loading && site.disconnected("/attachment") }
        XCTAssertEqual(downloadErrors.filter { $0.contains("private") }.count, 2)
        XCTAssertTrue(site.hits("/quick.txt").isEmpty)
        XCTAssertTrue(received.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertNil(privatePage.session)
    }

    func testDownloadCannotOutliveItsProfile() async throws {
        let site = try await origin()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { site.close(); try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "staging")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        staging = directory
        let (library, state) = try Library.open(root.appending(path: "library"))
        let browser = BrowserSession<WebContext, ReaderPage, Frame>(library: library, session: state,
            policy: EvictionPolicy(maximumBytes: 64 << 20, maximumTabs: 4, idleLimit: 60),
            makeContext: WebContext.init)
        browser.startSession()
        let context = browser.workspace.context
        context.host = self
        let other = await browser.newProfile(named: "Survivor")
        let tab = browser.newTab(site.url("/save-cookie"))
        let page = try XCTUnwrap(tab.web)
        page.start()
        try await page.settle()
        page.load(site.url("/attachment"))
        try await wait { page.activeDownloads == 1 }
        await browser.delete(context.profile)
        try await wait { page.activeDownloads == 0 && site.disconnected("/attachment") }
        XCTAssertTrue(page.isClosed)
        XCTAssertEqual(browser.workspace.context.profile.id, other.id)
        XCTAssertNil(browser.contexts[context.profile.id])
        XCTAssertTrue(received.isEmpty && downloadErrors.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.folder(for: context.profile.id).path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testDownloadBoundsUnannouncedAndDecompressedBytes() async throws {
        let site = try await origin()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { site.close(); try? FileManager.default.removeItem(at: root) }
        let context = try downloadContext(in: root)
        for path in ["/endless", "/inflated"] {
            let transfer = try await context.download(site.url(path))
            let target = root.appending(path: "partial")
            try Data().write(to: target)
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            do {
                _ = try await transfer.write(to: handle, maximumBytes: 128 << 10)
                XCTFail("An oversized body was stored.")
            } catch { XCTAssertTrue(error.localizedDescription.contains("size limit"), error.localizedDescription) }
            XCTAssertLessThanOrEqual(try handle.offset(), 128 << 10)
        }
        try await wait { site.disconnected("/endless") }
        XCTAssertLessThan(site.bytesSent, 32 << 20)
    }

    func testDownloadWriterCancellationReleasesTheFileAndCannotBeReused() async throws {
        let site = try await origin()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { site.close(); try? FileManager.default.removeItem(at: root) }
        let context = try downloadContext(in: root)
        let transfer = try await context.download(site.url("/attachment"))
        let file = root.appending(path: "partial")
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let task = Task { try await transfer.write(to: handle) }
        try await wait { (try? Data(contentsOf: file)) == Data("x".utf8) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("The cancelled transfer reported success.")
        } catch {
            XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
        try await wait { site.disconnected("/attachment") }
        do {
            _ = try await transfer.write(to: handle)
            XCTFail("A second consumer was allowed.")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(site.hits("/attachment").count, 1)
        XCTAssertEqual(try handle.offset(), 1)
    }

    func testDownloadPausedForSavePanelCancelsOnDataClear() async throws {
        let site = try await origin()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { site.close(); try? FileManager.default.removeItem(at: root) }
        let context = try downloadContext(in: root)
        let transfer = try await context.download(site.url("/attachment"))
        XCTAssertFalse(transfer.isCancelled)
        try await context.clearWebsiteData()
        XCTAssertTrue(transfer.isCancelled)
        try await wait { site.disconnected("/attachment") }
        XCTAssertEqual(site.hits("/attachment").count, 1)
    }

    func testStopReplacementAndCloseCancelObsoleteWork() async throws {
        let site = try await origin()
        defer { site.close() }
        let page = open(site.url("/article"))
        defer { page.close() }
        try await page.settle()
        let initial = page.sceneSession
        page.load(site.url("/waiting"))
        try await wait { !site.hits("/waiting").isEmpty }
        page.stopLoading()
        try await wait { site.disconnected("/waiting") }
        XCTAssertFalse(page.loading)
        XCTAssertFalse(page.canGoBack)
        XCTAssertEqual(page.url, site.url("/article"))
        XCTAssertEqual(page.sceneSession, initial)
        page.loadHTML("<title>Stale</title><p>Should never commit</p>", url: site.url("/stale"))
        page.load(site.url("/other"))
        try await page.settle()
        XCTAssertEqual(page.title, "Next")
        XCTAssertEqual(committed, [site.url("/article"), site.url("/other")])
        page.load(site.url("/disconnect"))
        try await wait { !page.loading }
        XCTAssertNotNil(page.failure)
        XCTAssertTrue(page.back())
        try await page.settle()
        XCTAssertEqual(page.title, "Next")
        page.loadHTML("<title>Late</title>", url: site.url("/late"))
        page.close()
        page.loadHTML("<title>After close</title>", url: site.url("/after"))
        await Task.yield()
        XCTAssertTrue(page.isClosed)
        XCTAssertFalse(page.loading)
        XCTAssertNil(page.scene)
        XCTAssertNil(page.extracted)
        XCTAssertFalse(committed.contains(site.url("/late")))
        XCTAssertFalse(committed.contains(site.url("/after")))
    }

    func testSupersededLayoutAndNavigationCannotReplaceNewerSurface() async throws {
        let site = try await origin()
        defer { site.close() }
        let page = open(site.url("/article"))
        defer { page.close() }
        try await page.settle()
        let original = await page.picture()?.dataProvider?.data as Data?
        XCTAssertNotNil(original)
        let session = page.sceneSession
        let old = Task { try await page.relayout(width: 620, scale: 2, zoom: 130) }
        await Task.yield()
        try await wait { page.lastLayoutWidth == 620 }
        try await page.relayout(width: 420, scale: 3, zoom: 110)
        try await old.value
        XCTAssertEqual(page.layout?.pixelWidth, 1260)
        XCTAssertEqual(page.scene?.pixelWidth, page.layout?.pixelWidth)
        XCTAssertEqual(page.sceneSession, session)
        try await page.relayout(width: 390, scale: 3, zoom: 100)
        let resized = await page.picture()?.dataProvider?.data as Data?
        XCTAssertTrue(original == resized)
        let revision = page.layout?.revision
        try await page.relayout(width: 390, scale: 3, zoom: 100)
        XCTAssertEqual(page.layout?.revision, revision)
        nextDeparture = { $0.load(site.url("/other")) }
        page.load(site.url("/form"))
        try await page.settle()
        XCTAssertEqual(page.title, "Next")
        XCTAssertNil(page.controlValues.first)
        XCTAssertEqual(page.backURLs, [site.url("/article")])
        XCTAssertEqual(committed, [site.url("/article"), site.url("/other")])
        XCTAssertEqual(finished, committed)
    }

    func testResizeRecoversDeclinedTableAndItsImageWithoutRefetching() async throws {
        let site = try await origin()
        defer { site.close() }
        let address = site.url("/timetable")
        let page = open(address)
        defer { page.close() }
        try await wait { !page.loading }
        let visit = page.visit
        let session = page.sceneSession
        let imageBytes = 80 * 64 * 3
        XCTAssertTrue(page.failure?.message.contains("columns") == true)
        XCTAssertFalse(page.needsLayout)
        XCTAssertNil(page.scene)
        XCTAssertTrue(page.pictureTextures.isEmpty)
        XCTAssertEqual(page.bytes, 2 * imageBytes)
        let attempts = redraws
        try await page.relayout(width: 390, scale: 3, zoom: 100)
        XCTAssertEqual(redraws, attempts)

        for _ in 0..<2 {
            page.setViewport(width: 1024, scale: 2, zoom: 100)
            XCTAssertTrue(page.needsLayout)
            try await page.relayout(width: 1024, scale: 2, zoom: 100)
            XCTAssertNil(page.failure)
            XCTAssertFalse(page.needsLayout)
            XCTAssertEqual(page.responseStatus, 200)
            XCTAssertEqual(page.scene?.pixelWidth, 2048)
            XCTAssertEqual(page.scene?.plates.count, 1)
            let texture = try XCTUnwrap(page.pictureTextures.values.first)
            XCTAssertGreaterThan(page.bytes, texture.allocatedSize + imageBytes)
            XCTAssertFalse(page.pieces.isEmpty)

            // A UIKit scroll view can set the offset directly. No intervening
            // read of lastPosition should be necessary before a failed reflow.
            page.viewportHeight = 80
            let limit = page.contentHeight - page.viewportHeight
            XCTAssertGreaterThan(limit, 0)
            page.scrollY = 0.6 * limit
            try await page.relayout(width: 390, scale: 3, zoom: 100)
            XCTAssertTrue(page.failure?.message.contains("columns") == true)
            XCTAssertNil(page.lastPosition)
            let position = await page.position()
            XCTAssertEqual(position.fraction, 0.6, accuracy: 0.0001)
            XCTAssertFalse(page.needsLayout)
            XCTAssertNil(page.layout)
            XCTAssertNil(page.scene)
            XCTAssertTrue(page.pieces.isEmpty)
            XCTAssertEqual(page.bytes, texture.allocatedSize + imageBytes)
        }
        XCTAssertEqual(page.visit, visit)
        XCTAssertEqual(page.sceneSession, session)
        XCTAssertEqual(committed, [address])
        XCTAssertEqual(finished, [address])
        XCTAssertEqual(site.hits("/timetable").count, 1)
        XCTAssertEqual(site.hits("/figure.jpg").count, 1)

        page.load(site.url("/waiting"))
        try await wait { !site.hits("/waiting").isEmpty }
        XCTAssertNil(page.failure)
        page.stopLoading()
        XCTAssertTrue(page.failure?.message.contains("columns") == true)
        page.load(site.url("/disconnect"))
        try await wait { !page.loading }
        page.setViewport(width: 1024, scale: 2, zoom: 100)
        XCTAssertFalse(page.needsLayout)
        try await page.relayout(width: 1024, scale: 2, zoom: 100)
        XCTAssertNotNil(page.failure)
        XCTAssertNil(page.scene)
        XCTAssertEqual(page.bytes, 0)
        let reset = await page.position()
        XCTAssertEqual(reset.fraction, 0)
        XCTAssertTrue(reset.anchor.isEmpty)
    }

    func testViewportChangesDuringReflowPublishOnlyTheFinalSize() async throws {
        let site = try await origin()
        defer { site.close() }
        let page = open(site.url("/article"))
        defer { page.close() }
        try await page.settle()
        let before = redraws
        let resizing = Task { try await page.relayout(width: 620, scale: 2, zoom: 100) }
        let deadline = ContinuousClock.now + .seconds(3)
        while page.lastLayoutWidth != 620 {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            await Task.yield()
        }
        for width in 621...720 {
            page.setViewport(width: Double(width), scale: 2, zoom: 100)
        }
        XCTAssertFalse(page.needsLayout)
        try await resizing.value
        XCTAssertEqual(page.layout?.pixelWidth, 1440)
        XCTAssertEqual(page.scene?.pixelWidth, 1440)
        XCTAssertEqual(redraws, before + 1)
        XCTAssertFalse(page.needsLayout)
        XCTAssertNil(page.failure)
    }

    func testAuthenticationAndRedirectPrivacy() async throws {
        let site = try await origin()
        defer { site.close() }
        let page = open(site.url("/save-cookie"))
        defer { page.close() }
        try await page.settle()
        page.load(site.url("/login"))
        try await wait { !page.prompts.isEmpty }
        let pending = try XCTUnwrap(page.prompts.first)
        XCTAssertEqual(pending.origin, site.url("/login").origin)
        let protections = await page.protections()
        XCTAssertTrue(protections.contains(.prompting))
        page.load(site.url("/other"))
        page.answer(pending, .credentials(user: "reader", password: "synthetic"))
        try await page.settle()
        XCTAssertTrue(page.prompts.isEmpty)
        XCTAssertEqual(site.hits("/login").count, 1)
        page.load(site.url("/private-redirect"))
        try await wait { !page.prompts.isEmpty }
        page.answer(try XCTUnwrap(page.prompts.first), .credentials(user: "reader", password: "synthetic"))
        try await page.settle()
        XCTAssertEqual(page.url, site.url("/outside", other: true))
        let arrival = try XCTUnwrap(site.hits("/outside").first)
        XCTAssertNil(arrival.headers["authorization"])
        XCTAssertNil(arrival.headers["cookie"])
        let authenticated = try XCTUnwrap(site.hits("/private-redirect").last)
        XCTAssertNotNil(authenticated.headers["authorization"])
        XCTAssertEqual(authenticated.headers["cookie"], "marker=first")
        page.load(site.url("/embedded-user"))
        try await wait { !page.loading }
        XCTAssertTrue(site.hits("/private").isEmpty)
        XCTAssertTrue(page.prompts.isEmpty)
        XCTAssertEqual(page.url, site.url("/outside", other: true))
        page.load(site.url("/cross-post"), method: "POST", body: Data("q=private".utf8))
        try await wait { !page.loading }
        XCTAssertNotNil(page.failure)
        XCTAssertEqual(site.hits("/outside").count, 1)
        page.load(site.url("/same-post"), method: "POST", body: Data("q=allowed".utf8))
        try await page.settle()
        XCTAssertEqual(site.hits("/outside").last?.body, "q=allowed")
        page.load(site.url("/post-then-get"), method: "POST", body: Data("q=hidden".utf8))
        try await page.settle()
        XCTAssertEqual(site.hits("/outside").last?.method, "GET")
        XCTAssertEqual(site.hits("/outside").last?.body, "")
        XCTAssertNil(site.hits("/outside").last?.headers["cookie"])
    }

    func testAutomationGateStopsRedirectAndDownload() async throws {
        let site = try await origin()
        defer { site.close() }
        let page = open(site.url("/article"))
        defer { page.close() }
        try await page.settle()
        let restriction = Gate()
        page.navigationGate = restriction
        page.load(site.url("/away"))
        try await wait { !page.loading }
        XCTAssertEqual(restriction.refused, site.url("/outside", other: true))
        XCTAssertTrue(site.hits("/outside").isEmpty)
        XCTAssertEqual(page.title, "River")
        page.load(site.url("/attachment"))
        try await wait { !page.loading }
        XCTAssertEqual(restriction.refused, site.url("/attachment"))
        XCTAssertTrue(downloads.isEmpty)
        XCTAssertEqual(committed, [site.url("/article")])
    }

    func testVisibleLinkMetadataSurvivesEscapingAndBaseResolution() async throws {
        let site = try await origin()
        defer { site.close() }
        let page = open(site.url("/catalog/links"))
        defer { page.close() }
        try await page.settle()
        let links = page.pieces.compactMap(\.link).compactMap(URL.init(string:))
        let destination = site.url("/books/caf%C3%A9")
        let notes = site.url("/books/editions/%E6%97%A5%E6%9C%AC.txt")
        XCTAssertTrue(links.contains(destination))
        XCTAssertTrue(links.contains(notes))
        page.activateLink(destination)
        page.activateLink(notes)
        XCTAssertEqual(opened, [destination])
        XCTAssertEqual(downloads.map(\.0), [notes])
        XCTAssertEqual(page.url, site.url("/catalog/links"))
        XCTAssertFalse(page.loading)
    }

    func testInvalidFormDestinationsDoNotSubmitToTheCurrentPage() async throws {
        let site = try await origin()
        defer { site.close() }
        let source = site.url("/catalog/forms")
        let page = open(source)
        defer { page.close() }
        try await page.settle()
        let visit = page.visit
        let result = try XCTUnwrap(page.extracted)
        XCTAssertEqual(result.forms.count, 7)
        XCTAssertEqual(result.forms[5].action, source.absoluteString)
        XCTAssertEqual(result.full_document.source, source.absoluteString)
        XCTAssertEqual(result.controls.first { $0.name == "edition" }?.form, 0)
        XCTAssertEqual(result.controls.first { $0.name == "unrelated" }?.form, -1)
        XCTAssertEqual(result.controls.first { $0.label == "All books" }?.href, site.url("/books/index").absoluteString)
        XCTAssertEqual(result.controls.first { $0.label == "Catalogue name" }?.href, "urn:example:books")
        XCTAssertEqual(Set(page.pieces.compactMap(\.link)), [site.url("/books/index").absoluteString])
        let instead = try XCTUnwrap(result.controls.first { $0.label == "Instead" })
        XCTAssertEqual(try result.forms[4].submission(by: instead).method, "POST")
        let invalid = try XCTUnwrap(result.controls.first { $0.label == "Other" })
        XCTAssertThrowsError(try page.submitForm(0, submitControl: invalid))
        for index in 1...4 {
            XCTAssertThrowsError(try page.submitForm(index))
        }
        try await page.settle()
        XCTAssertEqual(site.paths, ["/catalog/forms"])
        XCTAssertEqual(page.visit, visit)
        XCTAssertEqual(page.url, source)
        XCTAssertFalse(page.loading)
        XCTAssertFalse(page.canGoBack)
    }

    func testSubmitterOverridesAlsoApplyToReturn() async throws {
        let site = try await origin()
        defer { site.close() }
        for implicit in [false, true] {
            let page = open(site.url("/catalog/forms"))
            defer { page.close() }
            try await page.settle()
            let button = try XCTUnwrap(page.extracted?.controls.first { $0.name == "order" })
            try page.submitForm(0, submitControl: implicit ? nil : button)
            try await page.settle()
            XCTAssertEqual(page.url, site.url("/books/reserve"))
        }
        let submitted = site.hits("/books/reserve")
        XCTAssertEqual(submitted.count, 2)
        for request in submitted {
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.body, "edition=linen&order=yes")
        }
        XCTAssertEqual(site.paths, ["/catalog/forms", "/books/reserve", "/catalog/forms", "/books/reserve"])
        let page = open(site.url("/catalog/forms"))
        defer { page.close() }
        try await page.settle()
        try page.submitForm(6)
        try await page.settle()
        XCTAssertEqual(page.url, site.url("/lookup?q="))
    }

    func testReturnDoesNotChooseAnUnrelatedSubmitter() async throws {
        let site = try await origin()
        defer { site.close() }
        let page = open(site.url("/implicit"))
        defer { page.close() }
        try await page.settle()
        try page.submitForm(0)
        XCTAssertThrowsError(try page.submitForm(1))
        XCTAssertFalse(page.loading)
        try page.submitForm(2)
        try await page.settle()
        XCTAssertEqual(site.paths, ["/implicit", "/lookup?q=ants"])
    }

    func testRealGETAndPOSTForms() async throws {
        let site = try await origin()
        defer { site.close() }
        let page = open(site.url("/form"))
        defer { page.close() }
        try await page.settle()
        let controls = try XCTUnwrap(page.extracted?.controls)
        let q = try XCTUnwrap(controls.first { $0.name == "q" })
        let extra = try XCTUnwrap(controls.first { $0.name == "extra" })
        let submit = try XCTUnwrap(controls.first { $0.name == "go" })
        page.updateControlValue(q.id, value: "A+B C&d")
        XCTAssertThrowsError(try page.submitForm(0, submitControl: submit))
        page.toggleControlCheck(extra.id)
        let dirty = await page.protections()
        XCTAssertTrue(dirty.contains(.editing))
        try page.submitForm(0, submitControl: submit)
        try await page.settle()
        XCTAssertEqual(site.hits("/search?q=A%2BB+C%26d&extra=show&go=yes").first?.method, "GET")
        XCTAssertTrue(page.controlValues.isEmpty)
        XCTAssertTrue(page.back())
        try await page.settle()
        let key = try XCTUnwrap(controls.first { $0.name == "key" })
        let radios = controls.filter { $0.name == "branch" }
        let choice = try XCTUnwrap(controls.first { $0.name == "choice" })
        page.updateControlValue(key.id, value: "café+x")
        page.selectControlOption(choice.id, index: 0)
        page.toggleControlCheck(try XCTUnwrap(radios.last).id)
        XCTAssertEqual(page.controlChecked[try XCTUnwrap(radios.first).id], false)
        try page.submitForm(1)
        try await page.settle()
        let post = try XCTUnwrap(site.hits("/submit").first)
        XCTAssertEqual(post.method, "POST")
        XCTAssertEqual(post.headers["content-type"], "application/x-www-form-urlencoded")
        XCTAssertEqual(post.body, "token=t&key=caf%C3%A9%2Bx&choice=west&branch=right")
    }

    func testCookieIsolationPersistenceAndSessionRestore() async throws {
        let site = try await origin()
        defer { site.close() }
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = Profile(name: "One")
        let (library, _) = try Library.open(root)
        let context = WebContext(profile: profile, library: library)
        let page = open(site.url("/save-cookie"), context: context)
        try await page.settle()
        page.load(site.url("/article"))
        try await page.settle()
        page.scrollTo(420)
        let state = try XCTUnwrap(page.session)
        XCTAssertEqual(WebPage.sessionURLs(state), [site.url("/save-cookie"), site.url("/article")])
        XCTAssertNil(WebPage.sessionURLs(Data([1, 2, 3])))
        page.close()
        let fresh = WebContext(profile: profile, library: library)
        let fallback = site.url("/article")
        var legacyData = try XCTUnwrap(JSONSerialization.jsonObject(with: state) as? [String: Any])
        legacyData.removeValue(forKey: "profile")
        let legacyBytes = try JSONSerialization.data(withJSONObject: legacyData)
        XCTAssertEqual(WebPage.sessionURLs(legacyBytes), WebPage.sessionURLs(state))
        let legacy = fresh.makePage(.session(legacyBytes, fallback))
        XCTAssertEqual(legacy.backURLs, [site.url("/save-cookie")])
        XCTAssertEqual(legacy.scrollY, 420, accuracy: 1)
        legacy.close()
        legacyData["back"] = [["url": "file:///private/document", "title": "Other", "scrollY": 0]]
        let malformedBytes = try JSONSerialization.data(withJSONObject: legacyData)
        XCTAssertNil(WebPage.sessionURLs(malformedBytes))
        let malformed = fresh.makePage(.session(malformedBytes, fallback))
        XCTAssertEqual(malformed.url, fallback)
        XCTAssertTrue(malformed.backURLs.isEmpty)
        malformed.close()
        let restored = open(site.url("/article"), context: fresh, state: state)
        defer { restored.close() }
        try await restored.settle()
        XCTAssertEqual(restored.backURLs, [site.url("/save-cookie")])
        XCTAssertEqual(restored.scrollY, 420, accuracy: 1)
        XCTAssertEqual(site.hits("/article").last?.headers["cookie"], "marker=first")
        XCTAssertEqual(fresh.cookieStorage.cookies?.first?.isHTTPOnly, true)
        XCTAssertEqual(fresh.cookieStorage.cookies?.first?.sameSitePolicy?.rawValue, "strict")
        for context in [WebContext(profile: Profile(name: "Other"), library: library),
                        WebContext(profile: profile, library: nil)] {
            let isolated = open(site.url("/article"), context: context, state: state)
            try await isolated.settle()
            XCTAssertFalse(isolated.canGoBack)
            XCTAssertNil(site.hits("/article").last?.headers["cookie"])
            if context.isPrivate { XCTAssertNil(isolated.session) }
            isolated.close()
        }
        try await fresh.clearWebsiteData()
        let erased = WebContext(profile: profile, library: library)
        XCTAssertTrue(erased.cookieStorage.cookies?.isEmpty == true)
        XCTAssertTrue(fresh.cookieStorage.cookies?.isEmpty == true)
        let mismatch = open(site.url("/other"), context: fresh, state: state)
        defer { mismatch.close() }
        try await mismatch.settle()
        XCTAssertFalse(mismatch.canGoBack)
        XCTAssertEqual(mismatch.title, "Next")
    }

    func testClearReportsAReadOnlyCookieFileAndRetriesAfterUnlock() async throws {
        let site = try await origin()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { site.close(); try? FileManager.default.removeItem(at: root) }
        let profile = Profile(name: "Cookies")
        let (library, _) = try Library.open(root)
        let context = WebContext(profile: profile, library: library)
        let page = open(site.url("/save-cookie"), context: context)
        try await page.settle()
        page.close()
        let file = library.folder(for: profile.id).appending(component: "Cookies.json")
        let files = FileManager.default
        try files.setAttributes([.immutable: true], ofItemAtPath: file.path)
        defer { try? files.setAttributes([.immutable: false], ofItemAtPath: file.path) }
        do {
            try await context.clearWebsiteData()
            XCTFail("An inaccessible persistent cookie must not report success.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("saved cookies"))
        }
        XCTAssertTrue(context.cookieStorage.cookies?.isEmpty == true)
        let stale = WebContext(profile: profile, library: library)
        XCTAssertEqual(stale.cookieStorage.cookies?.map(\.name), ["marker"])
        try files.setAttributes([.immutable: false], ofItemAtPath: file.path)
        try await context.clearWebsiteData()
        XCTAssertFalse(files.fileExists(atPath: file.path))
        try await context.clearWebsiteData()
        let clean = WebContext(profile: profile, library: library)
        XCTAssertTrue(clean.cookieStorage.cookies?.isEmpty == true)
    }

    func testClearingWebsiteDataWhileLoadingAndPermissionBoundaries() async throws {
        let site = try await origin()
        defer { site.close() }
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = Profile(name: "One")
        let (library, _) = try Library.open(root)
        let origin = try XCTUnwrap(site.url("/").origin)
        let saved = SiteDecision(profile: profile.id, origin: origin, permission: .camera, answer: .deny)
        let other = SiteDecision(profile: UUID(), origin: origin, permission: .camera, answer: .allow)
        let context = WebContext(profile: profile, library: library, decisions: [other, saved])
        let ephemeral = WebContext(profile: profile, library: nil, decisions: [saved])
        XCTAssertEqual(context.answer(origin, .camera), .deny)
        XCTAssertNil(ephemeral.answer(origin, .camera))
        let page = open(site.url("/save-cookie"), context: context)
        defer { page.close() }
        try await page.settle()
        page.load(site.url("/session-cookie"))
        try await page.settle()
        XCTAssertEqual(context.cookieStorage.cookies?.count, 2)
        try await context.clearWebsiteData(since: .distantFuture)
        let copy = WebContext(profile: profile, library: library)
        XCTAssertEqual(copy.cookieStorage.cookies?.map(\.name), ["marker"])
        let oldJar = context.cookieStorage
        let cookie = try XCTUnwrap(oldJar.cookies?.first)
        page.load(site.url("/waiting"))
        try await wait { !site.hits("/waiting").isEmpty }
        try await context.clearWebsiteData()
        try await wait { site.disconnected("/waiting") }
        XCTAssertFalse(page.loading)
        XCTAssertEqual(page.title, "Session")
        oldJar.setCookie(cookie)
        XCTAssertTrue(context.cookieStorage.cookies?.isEmpty == true)
        let privatePage = open(site.url("/save-cookie"), context: ephemeral)
        defer { privatePage.close() }
        try await privatePage.settle()
        XCTAssertEqual(ephemeral.cookieStorage.cookies?.count, 1)
        XCTAssertNil(privatePage.session)
        XCTAssertTrue(WebContext(profile: profile, library: library).cookieStorage.cookies?.isEmpty == true)
    }
}

@MainActor private final class Gate: NavigationGate {
    var refused: URL?
    func permits(_ url: URL?) -> Bool {
        if url?.host == "127.0.0.1" { return true }
        refuse(url)
        return false
    }
    func refuse(_ url: URL?) { refused = url }
}
#endif
