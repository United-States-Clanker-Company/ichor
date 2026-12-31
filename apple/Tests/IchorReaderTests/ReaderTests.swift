#if os(macOS)
import IchorCore
import IchorReader
import XCTest

@MainActor final class ReaderTests: XCTestCase {
    private var root: URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    struct Document {
        let layout: DocumentRenderer.Layout
        let pieces: [DocumentRenderer.Piece]
        let scene: BloodletterScene
    }

    func open(_ page: PageDocument, pictures: [DocumentRenderer.Picture] = []) async throws -> DocumentRenderer {
        let bundle = ProcessInfo.processInfo.environment["ICHOR_APP_BUNDLE"].map { URL(filePath: $0) }
            ?? root.appending(path: ".build/Ichor.app")
        let helper = bundle.appending(path: "Contents/MacOS/BloodletterReader")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helper.path),
                      "Run tools/build-desktop.sh or set ICHOR_APP_BUNDLE to a built Ichor.app.")
        let fonts = try DocumentRenderer.Fonts.bundled(in: bundle.appending(path: "Contents/Resources/Fonts"))
        let reader = try DocumentRenderer(helper: helper, fonts: fonts)
        try await reader.open(page, pictures: pictures)
        return reader
    }

    func render(_ page: PageDocument, width: Double, scale: Double, colors: DocumentRenderer.Colors = ReaderPage.night,
                pictures: [DocumentRenderer.Picture] = []) async throws -> Document {
        let reader = try await open(page, pictures: pictures)
        let layout = try await reader.layout(.init(width: width, scale: scale, margin: 20, colors: colors))
        let scene = try await reader.gpuScene(of: layout)
        let pieces = try await reader.geometry(of: layout, top: 0, rows: layout.pixelHeight)
        await reader.close()
        return Document(layout: layout, pieces: pieces, scene: scene)
    }

    private func fixture(_ name: String) throws -> PageDocument {
        let url = root.appending(path: "tests/visual/document/corpus/\(name).json")
        return try PageDocument.validated(Data(contentsOf: url))
    }

    func testOverheightSceneRefusesBeforeDrawingAndRecoversAtSmallerType() async throws {
        let page = try PageDocument.validated(.init(title: "Notebook", source: "https://example.invalid/",
            captured: 0, omitted: [], blocks: [
                .init(id: "", kind: .code, text: String(repeating: "x\n", count: 14_000))
            ]))
        let renderer = try await open(page)
        let tall = try await renderer.layout(.init(width: 390, scale: 3, size: 46.8, margin: 20))
        XCTAssertGreaterThan(tall.pixelHeight, 2_000_000)
        for rows in [0, 100] {
            do {
                _ = try await renderer.gpuScene(of: tall, rows: rows)
                XCTFail("A BLSC scene cannot represent this page height")
            } catch DocumentRenderer.Failure.unsupported(let reason) {
                XCTAssertTrue(reason.contains("tall"), reason)
            }
        }
        let band = try await renderer.band(of: tall, top: 0, rows: 100)
        XCTAssertEqual(band.height, 100)
        let next = try await renderer.layout(.init(width: 390, scale: 3, margin: 20))
        let scene = try await renderer.gpuScene(of: next)
        XCTAssertTrue(scene.resetAtlas)
        XCTAssertGreaterThanOrEqual(scene.glyphs.count, 14_000)
        await renderer.close()
    }

    func testCancelledSceneRequiresFreshMasks() async throws {
        let renderer = try await open(fixture("article-long"))
        let style = DocumentRenderer.Style(width: 390, scale: 3, margin: 20)
        let layout = try await renderer.layout(style)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await renderer.gpuScene(of: layout)
        }
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled request returned a scene")
        } catch is CancellationError {}
        do {
            _ = try await renderer.gpuScene(of: layout)
            XCTFail("A cancelled mask stream was reused")
        } catch DocumentRenderer.Failure.superseded {}
        let replacement = try await renderer.layout(style)
        let scene = try await renderer.gpuScene(of: replacement)
        let masks = Set(scene.newMasks.map(\.maskID))
        XCTAssertTrue(scene.resetAtlas)
        XCTAssertFalse(masks.isEmpty)
        XCTAssertTrue(scene.glyphs.allSatisfy { masks.contains($0.maskID) })
        await renderer.close()
    }

    func testHTMLFiguresUseIntrinsicDimensionsForMissingSizes() async throws {
        let html = """
            <article><h1>Shorelines</h1>
            <img src="/lake"><img src="/bay" width="90"><img src="/river" height="100">
            <img src="/sea" width="96" height="76"><img src="/coast" width="500">
            </article>
            """
        let reader = try await open(fixture("figures"))
        let extracted = try await reader.extractHTML(Data(html.utf8), baseURL: XCTUnwrap(URL(string: "https://pictures.test/")))
        await reader.close()
        XCTAssertEqual(extracted.full_pictures.map(\.width), [0, 90, 0, 96, 500])
        XCTAssertEqual(extracted.full_pictures.map(\.height), [0, 0, 100, 76, 0])
        let pictures = extracted.full_pictures.indices.map { id in
            DocumentRenderer.Picture(id: id, width: 120, height: 80, rgb: Data(repeating: 42, count: 120 * 80 * 3))
        }
        let page = try await render(extracted.full_document, width: 370, scale: 3, pictures: pictures)
        let frames = page.pieces.filter { $0.picture != nil }.map(\.frame)
        XCTAssertEqual(frames.map(\.width), [120, 90, 150, 96, 330])
        XCTAssertEqual(frames.map(\.height), [80, 60, 100, 76, 220])
    }

    func testPictureIdentifiersAndExportsCannotCrossDocumentBoundaries() async throws {
        let image = DocumentRenderer.Picture(id: 1, width: 2, height: 2, rgb: Data(repeating: 1, count: 12))
        let original = try fixture("figures")
        var replacement = original
        replacement.title = "Another document"
        replacement.source = "https://replacement.invalid/"
        for pictures: [DocumentRenderer.Picture] in [[], [image]] {
            let renderer = try await open(fixture("article-short"))
            try await renderer.open(original, pictures: [image])
            let layout = try await renderer.layout(.init(width: 390, scale: 2))
            let scene = try await renderer.gpuScene(of: layout)
            XCTAssertEqual(scene.plates.map(\.pictureID), [1])
            do {
                try await renderer.open(replacement, pictures: pictures)
                XCTFail("A replacement document inherited registered picture IDs")
            } catch DocumentRenderer.Failure.failed {}
            do {
                _ = try await renderer.exportPDF()
                XCTFail("An unsuccessful open left the prior document exportable")
            } catch DocumentRenderer.Failure.failed {}
            await renderer.close()
        }
    }

    func testLocalValidationFailureCannotExportPreviousDocument() async throws {
        let renderer = try await open(fixture("article-short"))
        let incomplete = DocumentRenderer.Picture(id: 1, width: 2, height: 2, rgb: Data([1]))
        do {
            try await renderer.open(fixture("figures"), pictures: [incomplete])
            XCTFail("Accepted a truncated picture")
        } catch DocumentRenderer.Failure.failed {}
        do {
            _ = try await renderer.exportPDF()
            XCTFail("Exported the previous document after a local refusal")
        } catch DocumentRenderer.Failure.failed {}
        await renderer.close()
    }

    func testNestedListSelectionsStartInTheParentText() async throws {
        for name in ["lists-nested", "lists-loose", "deep-nesting"] {
            let page = try fixture(name)
            let document = try await render(page, width: 390, scale: 3)
            let geometry = DocumentGeometry(document: page, layout: document.layout, pieces: document.pieces)
            let parents = page.blocksInOrder.filter { $0.blocks != nil && !$0.ownText.isEmpty }
            XCTAssertFalse(parents.isEmpty, name)
            for parent in parents {
                let local = NSRange(location: 0, length: parent.ownText.utf16.count)
                let range = try XCTUnwrap(geometry.range(in: parent.id, local: local))
                let parts = geometry.fragments(in: range)
                let first = try XCTUnwrap(parts.first, "\(name) \(parent.id)")
                XCTAssertEqual(first.piece.range.location, 0)
                XCTAssertEqual(parts.last.map { NSMaxRange($0.range) }, NSMaxRange(range))
                XCTAssertTrue(parts.allSatisfy { $0.piece.block == parent.id })
                XCTAssertEqual((geometry.text as NSString).substring(with: range), parent.ownText)
                let rect = try XCTUnwrap(first.rect(for: range))
                let left = CGPoint(x: rect.minX + 0.1, y: rect.midY)
                XCTAssertEqual(geometry.closestPosition(to: left), range.location)
                XCTAssertEqual(geometry.caret(at: range.location).minX, rect.minX, accuracy: 0.01)
                XCTAssertEqual(document.layout.block(at: rect.midY)?.id, parent.id)
            }
        }
    }

    func testSelectionAcrossWrappedLinesSurvivesReflow() async throws {
        let page = try fixture("lists-nested")
        let passage = try XCTUnwrap(page.blocksInOrder.first { $0.id == "p11" })
        let phrase = "spare battery, because the last one gave out halfway down the ridge"
        let local = (passage.ownText as NSString).range(of: phrase)
        var selections: [NSRange] = []
        var counts: [Int] = []
        for width in [320.0, 720.0] {
            let document = try await render(page, width: width, scale: 2)
            let geometry = DocumentGeometry(document: page, layout: document.layout, pieces: document.pieces)
            let range = try XCTUnwrap(geometry.range(in: passage.id, local: local))
            let fragments = geometry.fragments(in: range)
            XCTAssertEqual((geometry.text as NSString).substring(with: range), phrase)
            let first = try XCTUnwrap(fragments.first?.rect(for: range))
            let last = try XCTUnwrap(fragments.last?.rect(for: range))
            XCTAssertEqual(geometry.closestPosition(to: CGPoint(x: first.minX, y: first.midY)), range.location)
            XCTAssertEqual(geometry.closestPosition(to: CGPoint(x: last.maxX, y: last.midY)), NSMaxRange(range))
            selections.append(range)
            counts.append(fragments.count)
        }
        XCTAssertEqual(selections[0], selections[1])
        XCTAssertGreaterThan(counts[0], counts[1])
    }
}
#endif
