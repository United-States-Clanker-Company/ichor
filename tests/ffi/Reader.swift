// Exercise the same Swift modules with the sandboxed Mac helper and the native iOS simulator library.
import CryptoKit
import Foundation
import IchorCore
import IchorMetal
import IchorReader
import Metal

@main @MainActor struct ReaderTest {
    static func makeReader(_ fonts: DocumentRenderer.Fonts) throws -> DocumentRenderer {
        #if os(macOS)
        return try DocumentRenderer(helper: URL(fileURLWithPath: CommandLine.arguments[3]), fonts: fonts)
        #else
        return try DocumentRenderer(fonts: fonts)
        #endif
    }

    static func main() async throws {
        try testSceneBoundaries()
        let fonts = try DocumentRenderer.Fonts.bundled(in: URL(fileURLWithPath: CommandLine.arguments[1]))
        let corpus = URL(fileURLWithPath: CommandLine.arguments[2])
        if CommandLine.arguments.dropFirst(3).contains("--profile") {
            try await profile(fonts: fonts, corpus: corpus)
            return
        }
        if CommandLine.arguments.dropFirst(3).contains("--memory") {
            try await profileLifetimes(fonts: fonts, corpus: corpus)
            return
        }
        #if os(iOS)
        try await testNativeSession(fonts)
        #endif
        let metal = MetalRenderer()
        let atlas = MetalContext.shared.atlas
        var digest = SHA256()
        let files = try FileManager.default.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let missingFonts: Set = ["arabic", "cjk", "emoji", "hebrew-hindi"]
        let wideTables: Set = ["table-wide", "table-columns"]
        precondition(files.count >= 36)
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            let page = try PageDocument.validated(Data(contentsOf: file))
            let reader = try makeReader(fonts)
            let session = UUID()
            let pictures = page.blocks.compactMap { picture($0.image) }
            var textures: [UInt32: MTLTexture] = [:]
            for image in pictures {
                textures[UInt32(image.id)] = MetalContext.shared.makeTexture(rgb: image.rgb, width: image.width, height: image.height)
            }
            try await reader.open(page, pictures: pictures)
            let layout: DocumentRenderer.Layout
            do {
                layout = try await reader.layout(.init(width: 390, scale: 3, margin: 20, colors: ReaderPage.night))
                precondition(!missingFonts.contains(name) && !wideTables.contains(name))
            } catch DocumentRenderer.Failure.unsupported(let reason) {
                precondition((missingFonts.contains(name) && reason.contains("fonts lack")) ||
                             (wideTables.contains(name) && reason.contains("columns")), "\(name): \(reason)")
                print("\(name) declined as expected")
                await reader.close()
                continue
            }
            let scene = try await reader.gpuScene(of: layout)
            let pieces = try await reader.geometry(of: layout, top: 0, rows: layout.pixelHeight)
            precondition(pieces.isEmpty == (name == "empty"))
            precondition(pieces.allSatisfy { $0.picture != nil || $0.carets.count == $0.range.length + 1 })
            testGeometry(name, page: page, layout: layout, pieces: pieces)
            if name == "docs-page" { precondition(pieces.contains { $0.link == "https://example.com/ichor" }) }
            if name == "figures" { precondition(pieces.filter { $0.picture != nil }.count == 3) }

            if name == "article-long" { fillAtlas(atlas) }
            let startingGeneration = atlas.generation
            let before = atlas.uploadCount
            let worst = try await comparePixels(metal, reader: reader, layout: layout, scene: scene,
                                                session: session, textures: textures, digest: &digest)
            print("\(name) 390pt @3x, \(pieces.count) pieces, \(atlas.uploadCount - before) uploads, max channel difference \(worst)")
            precondition(worst <= 1, "\(name): CPU and Metal differ by \(worst)/255")

            if name == "article-long" {
                precondition(atlas.generation > startingGeneration, "Did not exercise atlas overflow")
                let huge = try await reader.layout(.init(width: 2048, scale: 4, size: 64, measure: 1800, margin: 20))
                do {
                    _ = try await reader.gpuScene(of: huge)
                    fatalError("Accepted mixed mask identifiers after exhausting the engine cache")
                } catch DocumentRenderer.Failure.unsupported(let reason) {
                    precondition(reason.contains("glyph coverage"))
                }
                let part = try await reader.gpuScene(of: huge, rows: 1200)
                precondition(part.resetAtlas && !part.glyphs.isEmpty)
            }

            if name == "article-short" {
                let other = try makeReader(fonts)
                try await other.open(page)
                _ = try await other.layout(.init(width: 390, scale: 3, margin: 20, colors: ReaderPage.night))
                do {
                    _ = try await other.geometry(of: layout, top: 0, rows: layout.pixelHeight)
                    fatalError("Accepted a different session's layout")
                } catch DocumentRenderer.Failure.superseded {}
                await other.close()
                try await testLayoutChanges(reader, original: layout, identity: scene.identity)
            }
            await reader.close()
            do {
                _ = try await reader.layout(.init(width: 320, scale: 2))
                fatalError("Accepted work after close")
            } catch DocumentRenderer.Failure.failed {}
            atlas.evict(session: session)
        }
        #if os(macOS)
        try await testReadingPosition()
        #endif
        print("Metal pixel digest", digest.finalize())
        print("Reader, Metal parity, scroll reuse, cache rollover, stale layout, cancellation and PDF passed")
    }

    static func testGeometry(_ name: String, page: PageDocument, layout: DocumentRenderer.Layout,
                             pieces: [DocumentRenderer.Piece]) {
        let geometry = DocumentGeometry(document: page, layout: layout, pieces: pieces)
        let text = geometry.text as NSString
        let expected = pieces.filter { $0.range.length > 0 }
        precondition(geometry.fragments.count == expected.count, "Invalid block offsets in \(name)")
        let all = geometry.fragments(in: NSRange(location: 0, length: text.length))
        precondition(all.count == expected.count)
        for fragment in all {
            let piece = fragment.piece
            precondition(geometry.range(in: piece.block, local: piece.range) == fragment.range)
            precondition(fragment.rect(for: fragment.range) != nil)
            let midpoint = CGPoint(x: piece.frame.midX, y: piece.frame.midY)
            guard let nearest = geometry.nearest(to: midpoint), let index = geometry.closestPosition(to: midpoint) else {
                fatalError("No hit inside \(piece.block) of \(name)")
            }
            precondition(nearest.piece.frame.insetBy(dx: -0.1, dy: -0.1).contains(midpoint))
            precondition(index >= nearest.range.location && index <= NSMaxRange(nearest.range))
            if name == "lists-nested", piece.block == "p2" {
                precondition(text.substring(with: fragment.range) == "Clothes")
            }
        }
        for block in layout.blocks {
            precondition(layout.block(at: block.y) == layout.blocks.last { $0.y <= block.y })
        }
    }

    #if os(macOS)
    static func testReadingPosition() async throws {
        let fm = FileManager.default
        let bundle = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let resources = bundle.appendingPathComponent("Contents/Resources")
        let macOS = bundle.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { ReaderPage.overrideBundleURL = nil; try? fm.removeItem(at: bundle) }
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: macOS.appendingPathComponent("BloodletterReader"),
                                  withDestinationURL: URL(fileURLWithPath: CommandLine.arguments[3]))
        try fm.createSymbolicLink(at: resources.appendingPathComponent("Fonts"),
                                  withDestinationURL: URL(fileURLWithPath: CommandLine.arguments[1]))
        ReaderPage.overrideBundleURL = bundle
        let words = String(repeating: "A long passage with multiple lines. ", count: 300)
        let paragraph = PageDocument.Block(id: "p1", kind: .paragraph, spans: [.init(t: words + "Final marker.")])
        let document = PageDocument(title: "Text and position", source: "https://example.invalid/",
                                    captured: 0, omitted: [], blocks: [paragraph])
        let first = ReaderPage(document, pictures: [], origin: .live)
        first.position = ReadingPosition(fraction: 0.43)
        await first.lay(width: 390, scale: 3, zoom: 100, viewportHeight: 615)
        guard let layout = first.layout else { fatalError("Reader layout failed") }
        precondition(abs(first.scrollY - (layout.height - 615) * 0.43) < 0.001)
        let saved = first.position
        guard let anchor = first.pieces.last(where: { $0.frame.minY <= first.scrollY + 24 }) else {
            fatalError("Missing line anchor")
        }
        await first.lay(width: 612, scale: 2, zoom: 135, viewportHeight: 375)
        let line = first.pieces.first { $0.block == anchor.block && NSLocationInRange(anchor.range.location, $0.range) }
        precondition(line?.frame.contains(CGPoint(x: line?.frame.midX ?? 0, y: first.scrollY + 24)) == true)
        first.find("Final marker", step: 1)
        precondition(first.matches.count == 1 && first.position.fraction > 0.98)
        first.find("multiple lines", step: 1)
        let y = first.scrollY
        first.find("multiple lines", step: 1)
        precondition(first.match == 1 && first.scrollY > y)
        first.close()
        let restored = ReaderPage(document, pictures: [], origin: .live)
        restored.position = saved
        await restored.lay(width: 390, scale: 3, zoom: 100, viewportHeight: 615)
        precondition(abs(restored.scrollY - (layout.height - 615) * 0.43) < 0.001)
        restored.close()
        print("Reading position, reflow and passage search passed")
    }
    #endif

    #if os(iOS)
    static func testNativeSession(_ fonts: DocumentRenderer.Fonts) async throws {
        let html = Data(#"<title>Library</title><form action="/search"><input name="q"></form>"#.utf8)
        let page = try await DocumentRenderer.extractHTML(html, baseURL: URL(string: "https://example.invalid/article")!)
        precondition(page.document.title == "Library")
        precondition(page.forms.first?.action == "https://example.invalid/search")
        precondition(page.controls.first?.name == "q")

        // Acknowledgements for startup fonts are asynchronous. The next operation must
        // report the original error even if another loaded face could substitute.
        var damaged = fonts
        damaged.body = Data(repeating: 0, count: 3)
        let reader = try makeReader(damaged)
        do {
            try await reader.open(page.document)
            fatalError("Lost a failed startup font request")
        } catch DocumentRenderer.Failure.unsupported(let message) {
            precondition(message.contains("TrueType"))
        }
        await reader.close()
    }
    #endif

    static func fillAtlas(_ atlas: GlyphAtlas) {
        // Leave just enough room for the first few visible glyphs. Subsequent uploads
        // must roll over to a new texture while the first commands still refer to it.
        precondition(atlas.reset())
        let padding = [UInt8](repeating: 0, count: 2044 * 1900)
        let spacer = UUID()
        let stored = padding.withUnsafeBufferPointer { buffer in
            atlas.insertMask(session: spacer, epoch: 1, maskID: 0, width: 2044,
                             height: 1900, coverage: buffer.baseAddress!)
        }
        precondition(stored != nil)
        atlas.evict(session: spacer)
    }

    static func comparePixels(_ metal: MetalRenderer, reader: DocumentRenderer, layout: DocumentRenderer.Layout,
                              scene: BloodletterScene, session: UUID, textures: [UInt32: MTLTexture],
                              digest: inout SHA256) async throws -> Int {
        let atlas = MetalContext.shared.atlas
        var worst = 0
        let rows = min(1800, layout.pixelHeight)
        for top in [0, (layout.pixelHeight - rows) / 2, layout.pixelHeight - rows] {
            let frame = CGRect(x: 0, y: 0, width: 390, height: CGFloat(rows) / 3)
            let layer = RetainedLayer(clipRect: frame, scale: 3)
            let count = atlas.uploadCount
            let generation = atlas.generation
            let newlyVisible = Set(scene.glyphs.lazy.filter { glyph in
                Int(glyph.y) + Int(glyph.h) >= top - 128 && Int(glyph.y) <= top + rows + 128
            }.map(\.maskID)).filter { id in
                atlas.mask(session: session, epoch: scene.epoch, maskID: id) == nil
            }
            scene.populate(layer: layer, session: session, originPx: .zero, scrollYPx: top,
                           viewportHeightPx: rows, pictures: textures)
            if generation == atlas.generation {
                precondition(atlas.uploadCount - count == newlyVisible.count, "Redundant glyph uploads")
            }
            let cpu = try await reader.band(of: layout, top: top, rows: rows)
            guard let pixels = cpu.dataProvider?.data as Data?,
                  let gpu = metal.renderOffscreenBGRA(layers: [layer], width: layout.pixelWidth, height: rows,
                                                      clearColor: RGBA(hex: scene.paperRGB)) else {
                fatalError("Offscreen rendering failed")
            }
            digest.update(data: gpu)
            worst = max(worst, difference(pixels, gpu))
        }
        return worst
    }

    static func testLayoutChanges(_ reader: DocumentRenderer, original: DocumentRenderer.Layout, identity: UUID) async throws {
        // Multiple scales fill the engine's CPU cache independently of Metal.
        // Reused numeric mask IDs must still refer to the correct coverage.
        for size in [18.0, 32, 44, 56, 64, 56, 44, 32, 18] {
            let style = DocumentRenderer.Style(width: 2048, scale: 4, size: size, measure: 1800, margin: 20)
            let resized = try await reader.layout(style)
            let updated = try await reader.gpuScene(of: resized)
            let masks = Dictionary(uniqueKeysWithValues: updated.newMasks.map { ($0.maskID, $0) })
            precondition(updated.resetAtlas && updated.identity != identity)
            precondition(updated.glyphs.allSatisfy { glyph in
                let mask = masks[glyph.maskID]
                return mask?.width == glyph.w && mask?.height == glyph.h
            })
        }
        let next = try await reader.layout(.init(width: 320, scale: 2))
        do {
            _ = try await reader.gpuScene(of: original)
            fatalError("Accepted an obsolete layout")
        } catch DocumentRenderer.Failure.superseded {}
        let cancelled = Task { try await reader.band(of: next, top: 0, rows: 100) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            fatalError("Ignored cancellation")
        } catch is CancellationError {}
        let pdf = try await reader.exportPDF()
        precondition(pdf.starts(with: Data("%PDF-".utf8)))
    }

    static func testSceneBoundaries() throws {
        func words(_ values: UInt32...) -> Data {
            values.map(\.bigEndian).withUnsafeBytes { Data($0) }
        }
        let header = words(0x424C5343, 0x101, 100, 100, 0, 1)
        // No background or plates. One white glyph at (0, 0) references mask 7.
        let body = header + words(0, 0, 0, 1, 0, 0, 0x10001, 7, 0xFFFFFF, 0)
        let mask = words(7, 0x10001) + Data([255])
        let complete = body + words(1) + mask
        let scene = try BloodletterScene.decode((Data([42]) + complete).dropFirst())
        precondition(scene.newMasks[0].coverage == Data([255]))
        for end in 0..<complete.count {
            precondition((try? BloodletterScene.decode(complete.prefix(end))) == nil)
        }
        for broken in [body + words(0), body + words(2) + mask + mask, body + words(UInt32.max),
                       header + words(UInt32.max), complete + Data([1])] {
            precondition((try? BloodletterScene.decode(broken)) == nil)
        }
    }

    // Match tests/visual/document/markup.py's synthetic illustrations.
    static func picture(_ reference: PageDocument.Picture?) -> DocumentRenderer.Picture? {
        guard let reference, let id = reference.id else { return nil }
        let width = reference.width, height = reference.height
        var rgb = Data(capacity: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                rgb.append(UInt8(x * 255 / width))
                rgb.append(UInt8(y * 255 / height))
                rgb.append(UInt8(60 + id * 40 % 196))
            }
        }
        return .init(id: id, width: width, height: height, rgb: rgb)
    }

    static func difference(_ cpu: Data, _ gpu: Data) -> Int {
        precondition(cpu.count * 4 == gpu.count * 3)
        return cpu.withUnsafeBytes { rgb in
            gpu.withUnsafeBytes { bgra in
                var worst = 0
                for i in 0..<(cpu.count / 3) {
                    for j in 0..<3 {
                        worst = max(worst, abs(Int(rgb[3 * i + j]) - Int(bgra[4 * i + 2 - j])))
                    }
                }
                return worst
            }
        }
    }
}
