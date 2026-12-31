import Foundation
@testable import IchorMetal
import Metal
import XCTest

@MainActor final class AtlasTests: XCTestCase {
    private struct Reference {
        weak var texture: MTLTexture?
    }

    func testOnlyRetainedAndCurrentAtlasTexturesSurviveRollover() throws {
        let atlas = GlyphAtlas(device: MetalContext.shared.device)
        let frame = CGRect(x: 0, y: 0, width: 2, height: 1)
        let layer = RetainedLayer(clipRect: frame, scale: 1)
        let scrolling = RetainedLayer(clipRect: frame, scale: 1)
        let session = UUID()
        let start = atlas.generation
        let side = GlyphAtlas.dimension - 4 // one mask fits in each generation
        var references: [Reference] = []

        for i in 0..<8 {
            try autoreleasepool {
                let pixels = [UInt8](repeating: i == 0 ? 255 : 96, count: side * side)
                let id = UInt32(i)
                let entry = try XCTUnwrap(pixels.withUnsafeBufferPointer {
                    atlas.insertMask(session: session, epoch: 1, maskID: id, width: side,
                                     height: side, coverage: $0.baseAddress!)
                })
                XCTAssertEqual(atlas.generation, start + UInt64(i))
                XCTAssertEqual(atlas.uploadCount, UInt64(i + 1))
                XCTAssertTrue(atlas.mask(session: session, epoch: 1, maskID: id)?.texture === entry.texture)
                if i > 0 { XCTAssertNil(atlas.mask(session: session, epoch: 1, maskID: id - 1)) }
                references.append(Reference(texture: entry.texture))
                // Replacing the scrolling viewport must release its old commands.
                scrolling.clear(clipRect: frame, scale: 1)
                scrolling.drawMask(entry, rect: SIMD4(0, 0, 1, 1), color: .white)
                // The first mask must still be usable after the cache has
                // discarded its lookup entry and filled seven more textures.
                if i == 0 || i == 7 {
                    layer.drawMask(entry, rect: SIMD4(i == 0 ? 0 : 1, 0, 1, 1), color: .white)
                }
            }
            let live = references.indices.filter { references[$0].texture != nil }
            XCTAssertEqual(live, i == 0 ? [0] : [0, i])
        }
        scrolling.clear(clipRect: frame, scale: 1)
        atlas.evict(session: session)
        XCTAssertNil(atlas.mask(session: session, epoch: 1, maskID: 7))
        let pixels = try XCTUnwrap(MetalRenderer().renderOffscreenBGRA(
            layers: [layer], width: 2, height: 1, clearColor: .black))
        XCTAssertEqual(pixels, Data([255, 255, 255, 255, 96, 96, 96, 255]))
    }
}
