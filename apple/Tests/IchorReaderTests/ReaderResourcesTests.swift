#if os(macOS)
import BloodletterWeb
import Darwin
import IchorCore
import IchorReader
import Metal
import PDFKit
import XCTest

@MainActor final class ReaderResourcesTests: XCTestCase {
    private typealias Session = BrowserSession<WebContext, ReaderPage, IchorReader.Frame>

    private struct Resources {
        weak var page: ReaderPage?
        weak var texture: MTLTexture?
        weak var renderer: DocumentRenderer?
        let cost: Int
    }

    private func read(_ number: Int, in browser: Session) async throws -> Resources {
        let tab = browser.newTab(try XCTUnwrap(URL(string: "ichor://saved/\(number)")))
        let text = String(repeating: "Reading in the archive. ", count: 30)
        let document = try PageDocument.validated(.init(title: "Archive", source: "https://example.invalid/",
            captured: 0, omitted: [], blocks: [
                .init(id: "", kind: .figure, image: .init(id: 1, width: 512, height: 384, alt: "Etching")),
                .init(id: "", kind: .paragraph, spans: [.init(t: text)])
            ]))
        let rgb = Data(repeating: UInt8(number), count: 512 * 384 * 3)
        let picture = DocumentRenderer.Picture(id: 1, width: 512, height: 384, rgb: rgb)
        let page = ReaderPage(document, pictures: [picture], origin: .saved(.now))
        XCTAssertEqual(tab.sourceLabel, "Saved copy")
        XCTAssertNil(tab.publicAddress)
        tab.reader = page
        XCTAssertEqual(tab.sourceLabel, "Saved copy · example.invalid")
        XCTAssertEqual(tab.publicAddress?.absoluteString, document.source)
        XCTAssertNil(tab.web)
        XCTAssertTrue(page.pictureTextures.isEmpty)
        let before = page.bytes
        XCTAssertGreaterThanOrEqual(before, rgb.count + text.utf8.count)
        await page.lay(width: 390, scale: 2, zoom: 100, viewportHeight: 600)
        guard case .bloodletter(let renderer, let scene) = page.surface else {
            throw Message("The illustrated document did not render. \(page.surface)")
        }
        let texture = try XCTUnwrap(page.pictureTextures[1])
        let glyphs = scene.glyphs.count * MemoryLayout<BloodletterScene.Glyph>.stride
        XCTAssertGreaterThan(page.bytes, before + rgb.count + texture.allocatedSize + glyphs)
        return Resources(page: page, texture: texture, renderer: renderer, cost: page.bytes)
    }

    private func useTestBundle() -> URL? {
        let previous = ReaderPage.overrideBundleURL
        if ProcessInfo.processInfo.environment["ICHOR_APP_BUNDLE"] == nil {
            ReaderPage.overrideBundleURL = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appending(path: ".build/Ichor.app")
        }
        return previous
    }

    private func article() throws -> ReaderPage {
        let words = ["A", "short", "longitudinal", "sample"]
        let passage = (0..<500).map { "\($0) " + words[$0 % words.count] }.joined(separator: " ")
        let document = try PageDocument.validated(.init(title: "Article", source: "https://example.invalid/",
            captured: 0, omitted: [], blocks: [.init(id: "p1", kind: .paragraph, spans: [.init(t: passage)])]))
        return ReaderPage(document, pictures: [], origin: .live)
    }

    func testRefusedReflowReleasesDrawingAndRebuildsAfterResize() async throws {
        let previous = useTestBundle()
        defer { ReaderPage.overrideBundleURL = previous }
        let row = Array(repeating: PageDocument.Cell(spans: [.init(t: "Travel")]), count: 10)
        let document = try PageDocument.validated(.init(title: "Timetable", source: "https://example.invalid/",
            captured: 0, omitted: [], blocks: [
                .init(id: "", kind: .figure, image: .init(id: 1, width: 512, height: 384, alt: "Route")),
                .init(id: "", kind: .table, rows: [row])
            ]))
        let rgb = Data(repeating: 32, count: 512 * 384 * 3)
        let image = DocumentRenderer.Picture(id: 1, width: 512, height: 384, rgb: rgb)
        let page = ReaderPage(document, pictures: [image], origin: .live)
        defer { page.close() }
        var updates = 0
        page.onChange = { updates += 1 }
        let sourceCost = page.bytes
        await page.lay(width: 844, scale: 2, zoom: 100, viewportHeight: 300)
        let wide = try XCTUnwrap(page.layout)
        let texture = try XCTUnwrap(page.pictureTextures[1])
        XCTAssertGreaterThan(page.bytes, sourceCost + rgb.count + texture.allocatedSize)
        page.scrollY = 127
        page.updatePosition(viewportHeight: 300)
        await page.lay(width: 390, scale: 2, zoom: 100, viewportHeight: 600)
        guard case .failed(let reason) = page.surface else { return XCTFail("The narrow table should not fit") }
        XCTAssertTrue(reason.contains("columns"), reason)
        XCTAssertNil(page.layout)
        XCTAssertTrue(page.pieces.isEmpty)
        XCTAssertTrue(page.pictureTextures.isEmpty)
        XCTAssertEqual(page.bytes, sourceCost)
        await page.lay(width: 390, scale: 2, zoom: 100, viewportHeight: 600)
        XCTAssertEqual(updates, 2, "An unchanged viewport must not retry a refused layout")
        await page.lay(width: 844, scale: 2, zoom: 100, viewportHeight: 300)
        XCTAssertEqual(page.layout?.pixelHeight, wide.pixelHeight)
        XCTAssertEqual(page.scrollY, 127, accuracy: 0.01)
        XCTAssertFalse(page.pieces.isEmpty)
        XCTAssertNotNil(page.pictureTextures[1])
        XCTAssertEqual(updates, 3)
        page.close()
        XCTAssertEqual(page.bytes, 0)
    }

    func testExportCleansPDFAnnotationsWithoutChangingLiveLinksOrLayout() async throws {
        let previous = useTestBundle()
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            ReaderPage.overrideBundleURL = previous
            try? FileManager.default.removeItem(at: folder)
        }
        let marker = "crimsoncanary"
        let source = "https://journal.example/article?access_token=\(marker)"
        let signed = "https://user:\(marker)@files.example/book?version=2&X-Amz-Signature=\(marker)#part"
        let control = "https://db.example/read?edition=4#section"
        let mail = "mailto:editor@example.test?body=https%3A%2F%2Fdb.example%2F%3Fsig%3D\(marker)"
        let document = try PageDocument.validated(.init(title: "Preview – \(source)", source: source,
            captured: 0, omitted: [], blocks: [
                .init(id: "", kind: .paragraph, spans: [.init(t: "Notes", h: source + "#notes")]),
                .init(id: "", kind: .paragraph, spans: [.init(t: "Book", h: signed)]),
                .init(id: "", kind: .paragraph, spans: [.init(t: "Article", h: control)]),
                .init(id: "", kind: .paragraph, spans: [.init(t: "Write", h: mail)]),
            ]))
        let live = ReaderPage(document, pictures: [], origin: .live)
        let memory = try await Recall.open(folder)
        let id = try await live.save(to: memory)
        let saved = try await ReaderPage.saved(id, in: memory)
        let sensitive = ReaderPage(document, pictures: [], origin: .live, sensitive: true)
        defer { live.close(); saved.close(); sensitive.close() }
        let expected = Set(["https://journal.example/article#notes", "https://files.example/book?version=2#part",
                            control, "mailto:editor@example.test"])
        for page in [live, saved, sensitive] {
            await page.lay(width: 390, scale: 2, zoom: 100)
            let layout = try XCTUnwrap(page.layout)
            let links = Set(page.pieces.compactMap(\.link))
            if page === saved { XCTAssertEqual(links, expected) }
            else { XCTAssertEqual(links, Set([source + "#notes", signed, control, mail])) }
            let data = try await page.exportPDF()
            XCTAssertNil(data.range(of: Data(marker.utf8)))
            let pdf = try XCTUnwrap(PDFDocument(data: data))
            let title = pdf.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String
            XCTAssertEqual(title, "Preview – https://journal.example/article")
            let annotations = (0..<pdf.pageCount).flatMap { pdf.page(at: $0)?.annotations ?? [] }
            let destinations = annotations.compactMap { ($0.action as? PDFActionURL)?.url?.absoluteString }
            XCTAssertEqual(Set(destinations), expected)
            XCTAssertEqual(page.layout, layout)
            XCTAssertEqual(Set(page.pieces.compactMap(\.link)), links)
            guard case .bloodletter(let renderer, _) = page.surface else { return XCTFail("Export closed Reader.") }
            let pieces = try await renderer.geometry(of: layout, top: 0, rows: layout.pixelHeight)
            XCTAssertEqual(Set(pieces.compactMap(\.link)), links)
        }
    }

    func testFindNearEndStaysVisibleAsKeyboardChangesHeight() async throws {
        let previous = useTestBundle()
        defer { ReaderPage.overrideBundleURL = previous }
        let reader = try article()
        defer { reader.close() }
        func resize(_ height: Double) async {
            await reader.lay(width: 390, scale: 2, zoom: 100, viewportHeight: height)
        }
        await resize(850)
        let revision = try XCTUnwrap(reader.layout?.revision)
        reader.find("454 longitudinal", step: 0)
        let hit = try XCTUnwrap(reader.matches.first)
        let line = try XCTUnwrap(reader.pieces.first {
            $0.block == hit.block && NSIntersectionRange($0.range, hit.range).length > 0
        })
        XCTAssertEqual(reader.position.fraction, 1)
        for height in [155.0, 850.0, 230.0] {
            await resize(height)
            XCTAssertEqual(reader.layout?.revision, revision)
            XCTAssertGreaterThanOrEqual(line.frame.minY, reader.scrollY)
            XCTAssertLessThanOrEqual(line.frame.maxY, reader.scrollY + height)
        }
        reader.scrollY = 100
        reader.updatePosition(viewportHeight: 230)
        await resize(850)
        XCTAssertEqual(reader.scrollY, 100, accuracy: 0.01)
    }

    func testRepeatedReflowRetainsAnInteriorLineUntilTheReaderMoves() async throws {
        let previous = useTestBundle()
        defer { ReaderPage.overrideBundleURL = previous }
        let reader = try article()
        defer { reader.close() }
        func portrait() async { await reader.lay(width: 390, scale: 2, zoom: 100, viewportHeight: 700) }
        func landscape() async { await reader.lay(width: 844, scale: 2, zoom: 100, viewportHeight: 344) }
        await portrait()
        XCTAssertNotNil(reader.layout)
        reader.scrollY = 512.52
        reader.updatePosition(viewportHeight: 700)
        let place = reader.position
        for _ in 0..<4 {
            await landscape()
            await portrait()
            XCTAssertEqual(reader.scrollY, 512.52, accuracy: 0.01)
            XCTAssertEqual(reader.position.fraction, place.fraction, accuracy: 0.00001)
        }
        reader.find("302 longitudinal", step: 1)
        XCTAssertGreaterThan(reader.scrollY, 1000)
        let found = reader.scrollY
        await reader.lay(width: 390, scale: 3, zoom: 150, viewportHeight: 700)
        await portrait()
        XCTAssertEqual(reader.scrollY, found, accuracy: 0.01)
        reader.scrollY = 750
        reader.updatePosition(viewportHeight: 700)
        await landscape()
        await portrait()
        XCTAssertEqual(reader.scrollY, 750, accuracy: 0.01)
    }

    func testOverlappingInitialLayoutsUseOneHelperAndPresentOnlyTheLatestWidth() async throws {
        let previous = useTestBundle()
        defer { ReaderPage.overrideBundleURL = previous }
        let reader = try article()
        defer { reader.close() }
        func helpers() -> Set<pid_t> {
            var pids = [pid_t](repeating: 0, count: 128)
            let count = proc_listchildpids(getpid(), &pids, Int32(128 * MemoryLayout<pid_t>.stride))
            return Set(pids.prefix(max(0, Int(count))).filter { pid in
                var name = [CChar](repeating: 0, count: 128)
                let size = proc_name(pid, &name, 128)
                return size > 0 && String(decoding: name.prefix(Int(size)).map(UInt8.init(bitPattern:)), as: UTF8.self)
                    .hasPrefix("Bloodletter")
            })
        }
        let baseline = helpers()
        var presented: [Int] = []
        reader.onChange = { [weak reader] in
            if let layout = reader?.layout { presented.append(layout.pixelWidth) }
        }
        let requests = (390...395).map { width in
            Task { await reader.lay(width: Double(width), scale: 2, zoom: 100, viewportHeight: 700) }
        }
        var seen = Set<pid_t>()
        for _ in 0..<200 {
            seen.formUnion(helpers().subtracting(baseline))
            if reader.layout != nil { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        for request in requests { await request.value }
        seen.formUnion(helpers().subtracting(baseline))
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(presented, [790])
        let layout = try XCTUnwrap(reader.layout)
        await reader.lay(width: 395, scale: 2, zoom: 100, viewportHeight: 320)
        XCTAssertEqual(reader.layout, layout)
    }

    func testSavedPassageCanRestBeforeFirstLayoutWithoutLosingItsTarget() async throws {
        let previous = useTestBundle()
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            ReaderPage.overrideBundleURL = previous
            try? FileManager.default.removeItem(at: folder)
        }
        let (library, state) = try Library.open(folder)
        let policy = EvictionPolicy(maximumBytes: .max, maximumTabs: 32, idleLimit: 3600)
        let browser = Session(library: library, session: state, policy: policy, makeContext: WebContext.init)
        browser.startSession()
        let home = browser.selected
        let storage = await browser.memory(of: home.context)
        let memory = try XCTUnwrap(storage)
        let blocks: [PageDocument.Block] = (1...60).map { n in
            .init(id: "", kind: .paragraph, spans: [.init(t: "Paragraph \(n) in the saved edition.")])
        }
        let document = try PageDocument.validated(.init(title: "Saved", source: "https://example.invalid/article",
                                                       captured: 0, omitted: [], blocks: blocks))
        let id = try await memory.saveSnapshot(document, pinned: true)
        let address = try XCTUnwrap(URL(string: "ichor://saved/\(id.value)"))
        let tab = browser.newTab(address)
        tab.protectPassagePosition()
        let first = try await ReaderPage.saved(id, in: memory)
        let target = document.blocks[30].id
        first.target = target
        tab.reader = first
        browser.select(home)
        _ = await browser.suspend(tab)
        XCTAssertEqual(tab.lifecycle, .suspended)
        browser.select(tab)
        let reader = try await ReaderPage.saved(id, in: memory)
        tab.reader = reader
        await reader.lay(width: 390, scale: 2, zoom: 100, viewportHeight: 600)
        let block = try XCTUnwrap(reader.layout?.blocks.first { $0.id == target })
        XCTAssertEqual(reader.scrollY, block.y - 24, accuracy: 0.01)
        XCTAssertTrue(tab.isPassage)
        browser.recordPosition(of: tab)
        await browser.flushPositions()
        let source = try XCTUnwrap(URL(string: document.source))
        let place = try await memory.readingPosition(for: source)
        XCTAssertNil(place)
        browser.close(tab)
        await browser.flush()
    }

    func testWarmSavedReadersReleaseImagesAndHelperSessionsUnderPressure() async throws {
        let previous = useTestBundle()
        defer { ReaderPage.overrideBundleURL = previous }
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (library, state) = try Library.open(folder)
        let policy = EvictionPolicy(maximumBytes: .max, maximumTabs: 32, idleLimit: 3600)
        let browser = Session(library: library, session: state, policy: policy, makeContext: WebContext.init)
        browser.startSession()
        let home = browser.selected
        var resources: [Resources] = []
        for index in 1...3 { resources.append(try await read(index, in: browser)) }
        browser.select(home)
        XCTAssertTrue(resources.allSatisfy { $0.page != nil && $0.texture != nil && $0.renderer != nil })

        // Let the most expensive of the three fit. Count and age cannot cause eviction.
        browser.policy.maximumBytes = try XCTUnwrap(resources.map(\.cost).max())
        await browser.sweep()
        XCTAssertEqual(browser.workspace.tabs.filter { $0.lifecycle == .suspended }.count, 2)
        XCTAssertEqual(resources.filter { $0.page != nil }.count, 1)

        await browser.sweep(.warning)
        XCTAssertEqual(browser.workspace.tabs.filter { $0.lifecycle == .archived }.count, 3)
        for tab in browser.tabs where tab.lifecycle == .archived {
            XCTAssertNil(tab.publicAddress)
            XCTAssertEqual(tab.sourceLabel, "Saved copy")
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while resources.contains(where: { $0.renderer != nil || $0.texture != nil }) && .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(resources.allSatisfy { $0.page == nil && $0.texture == nil && $0.renderer == nil })
        await browser.flush()
    }
}
#endif
