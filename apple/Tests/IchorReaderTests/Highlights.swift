#if os(macOS)
import BloodletterWeb
import IchorCore
@testable import IchorMetal
import IchorReader
import XCTest

extension ReaderTests {
    func testReaderHighlightsAtThreeTimesScale() async throws {
        try await checkHighlights(scale: 3, colors: ReaderPage.night, active: "#5A2530", other: "#3C3221")
    }

    func testWebHighlightsAtTwoTimesScale() async throws {
        try await checkHighlights(scale: 2, colors: WebPage.lightColors, active: "#FFD6DE", other: "#FFF0C9")
    }

    func testFigureAndAltTextHighlightsLeaveTheImageIntact() async throws {
        let figure = PageDocument.Picture(id: 7, width: 160, height: 90, alt: "A sliced orange")
        let block = PageDocument.Block(id: "p1", kind: .figure, image: figure)
        let page = PageDocument(title: "Fruit", source: "https://example.invalid/",
                                captured: 0, omitted: [], blocks: [block])
        let rgb = Data(repeating: 180, count: figure.width * figure.height * 3)
        let picture = DocumentRenderer.Picture(id: 7, width: figure.width, height: figure.height, rgb: rgb)
        let document = try await render(page, width: 320, scale: 3, pictures: [picture])
        let layout = document.layout, pieces = document.pieces
        let plate = try XCTUnwrap(document.scene.plates.first)
        let texture = try XCTUnwrap(MetalContext.shared.makeTexture(rgb: rgb, width: figure.width, height: figure.height))
        let atlas = GlyphAtlas(device: MetalContext.shared.device)
        let metal = MetalRenderer()
        let session = UUID()
        func pixels(_ marks: [DocumentGeometry.Highlight]) throws -> Data {
            let clip = CGRect(x: 0, y: 0, width: 320, height: layout.height)
            let layer = RetainedLayer(clipRect: clip, scale: 3)
            document.scene.populate(layer: layer, session: session, originPx: .zero, scrollYPx: 0,
                                    viewportHeightPx: layout.pixelHeight, pictures: [7: texture],
                                    atlas: atlas, highlights: marks)
            return try XCTUnwrap(metal.renderOffscreenBGRA(layers: [layer], width: layout.pixelWidth, height: layout.pixelHeight))
        }
        let plain = try pixels([])
        let range = (figure.alt as NSString).range(of: "sliced")
        for marks in [DocumentGeometry.highlights(in: pieces, passage: block.id, matches: [], selected: -1),
                      DocumentGeometry.highlights(in: pieces, matches: [(block.id, range)], selected: 0)] {
            let marked = try pixels(marks)
            XCTAssertNotEqual(marked, plain)
            let edge = 4 * (Int(plate.y + plate.h / 2) * layout.pixelWidth + Int(plate.x) - 1)
            XCTAssertEqual(marked[edge..<(edge + 4)], Data([0x30, 0x25, 0x5A, 0xFF]))
            for y in Int(plate.y)..<Int(plate.y + plate.h) {
                let offset = 4 * (y * layout.pixelWidth + Int(plate.x))
                let row = offset..<(offset + 4 * Int(plate.w))
                XCTAssertEqual(marked[row], plain[row])
            }
        }
    }

    private func checkHighlights(scale: Double, colors: DocumentRenderer.Colors,
                                 active: String, other: String) async throws {
        let block = PageDocument.Block(id: "p1", kind: .paragraph, spans: [
            .init(t: "The kitchen smelled of "), .init(t: "cinnamon", m: [.strong]), .init(t: " and oranges. "),
            .init(t: "The recipe", h: "https://example.invalid/recipe"), .init(t: " called for "),
            .init(t: "200 g", m: [.code]), .init(t: " of dark chocolate and four eggs. We had exactly three.")
        ])
        let page = PageDocument(title: "The last orange", source: "https://example.invalid/",
                                captured: 0, omitted: [], blocks: [block])
        let document = try await render(page, width: 354, scale: scale, colors: colors)
        let width = document.layout.pixelWidth, height = document.layout.pixelHeight
        let pieces = document.pieces
        let matches = ["kitchen", "of cinnamon and oranges. The recipe called for 200 g of dark chocolate", "eggs"]
            .map { (block.id, (block.ownText as NSString).range(of: $0)) }
        let find = DocumentGeometry.highlights(in: pieces, matches: matches, selected: 1)
        let reveal = DocumentGeometry.highlights(in: pieces, passage: block.id, matches: [], selected: -1)

        // Let the independent CPU painter composite the same glyphs, link
        // underline and inline code on each solid highlight color.
        let reader = try await open(page)
        func reference(paper: String) async throws -> [UInt8] {
            var tinted = colors
            tinted.paper = paper
            tinted.codePaper = paper
            let layout = try await reader.layout(.init(width: 354, scale: scale, margin: 20, colors: tinted))
            let image = try await reader.band(of: layout, top: 0, rows: height)
            XCTAssertEqual(image.width, width)
            XCTAssertEqual(image.height, height)
            return Array(try XCTUnwrap(image.dataProvider?.data as Data?))
        }
        let current = try await reference(paper: active)
        let remaining = try await reference(paper: other)
        await reader.close()

        let session = UUID()
        let atlas = GlyphAtlas(device: MetalContext.shared.device)
        let metal = MetalRenderer()
        let layer = RetainedLayer(clipRect: .zero, scale: scale)
        func populate(_ marks: [DocumentGeometry.Highlight], top: Int = 0, rows: Int? = nil,
                      visible: Int? = nil, inset: Int = 0) {
            let clip = CGRect(x: 0, y: 0, width: 354, height: Double(visible ?? height) / scale)
            layer.clear(clipRect: clip, scale: scale)
            document.scene.populate(layer: layer, session: session, originPx: CGPoint(x: 0, y: inset),
                                    scrollYPx: top, viewportHeightPx: rows ?? height,
                                    pictures: [:], atlas: atlas, highlights: marks)
        }
        func pixels(_ rows: Int? = nil) throws -> Data {
            try XCTUnwrap(metal.renderOffscreenBGRA(layers: [layer], width: width, height: rows ?? height,
                                                    clearColor: RGBA(hex: document.scene.paperRGB)))
        }
        populate([])
        let plain = try pixels()
        let uploads = atlas.uploadCount
        XCTAssertGreaterThan(uploads, 0)
        populate(find)
        let found = try pixels()
        populate(reveal)
        let passage = try pixels()
        populate(DocumentGeometry.highlights(in: pieces, passage: block.id, matches: matches, selected: 1))
        XCTAssertEqual(try pixels(), found, "A fading passage obscured a subsequent search")
        populate([])
        XCTAssertEqual(try pixels(), plain)

        // Derive the expected painted area directly from block-local carets,
        // independently of DocumentGeometry's projection and hit lookup.
        func px(_ value: CGFloat) -> Int { Int((value * scale).rounded()) }
        var lines = Set<Int>()
        var covered = [Bool](repeating: false, count: width * height)
        var worst = 0
        let search = Array(found), marked = Array(passage)
        for piece in pieces where piece.block == block.id {
            for (index, match) in matches.enumerated() {
                let range = NSIntersectionRange(piece.range, match.1)
                guard range.length > 0 else { continue }
                let start = range.location - piece.range.location
                let x0 = px(piece.frame.minX + piece.carets[start])
                let x1 = px(piece.frame.minX + piece.carets[start + range.length])
                let y0 = px(piece.frame.minY)
                if index == 1 { lines.insert(y0) }
                let expected = index == 1 ? current : remaining
                for y in y0..<px(piece.frame.maxY) {
                    for x in x0..<x1 {
                        let i = y * width + x
                        covered[i] = true
                        for c in 0..<3 {
                            let rgb = i * 3 + c, bgra = i * 4 + 2 - c
                            worst = max(worst, abs(Int(search[bgra]) - Int(expected[rgb])),
                                        abs(Int(marked[bgra]) - Int(current[rgb])))
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThanOrEqual(lines.count, 3)
        XCTAssertLessThanOrEqual(worst, 1, "The highlight changed the ink or missed a run")
        let before = Array(plain)
        let leak = search.indices.first { !covered[$0 / 4] && search[$0] != before[$0] }
        XCTAssertNil(leak, "The search painted outside its UTF-16 ranges")

        // Use the phone's overscan and translate the retained commands nearly
        // to the edge. Compare with a newly composed viewport at that offset.
        let rows = px(110), margin = Int((Double(rows) * 0.55).rounded())
        let line = try XCTUnwrap(lines.min())
        let top = line - margin / 2
        let inset = px(36), band = px(45)
        populate([], top: line, rows: band, inset: inset)
        let split = try pixels()
        for marks in [find, reveal] {
            populate(marks, top: top - margin, rows: rows + 2 * margin, visible: rows)
            layer.scrollOffset.y = CGFloat(1 - 2 * margin)
            let translated = try pixels(rows)
            populate(marks, top: top + margin - 1, rows: rows, visible: rows)
            XCTAssertEqual(try pixels(rows), translated)

            // A Mac split pane shares an outer scissor with its header.
            populate(marks, top: line, rows: band, inset: inset)
            let clipped = try pixels()
            XCTAssertNotEqual(clipped, split)
            XCTAssertEqual(clipped.prefix(4 * width * inset), split.prefix(4 * width * inset))
            let start = 4 * width * (inset + band)
            XCTAssertEqual(clipped[start...], split[start...])
        }
        XCTAssertEqual(atlas.uploadCount, uploads, "Changing highlights re-uploaded cached masks")
    }
}
#endif
