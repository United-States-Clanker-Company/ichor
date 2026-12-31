import CoreText
import CoreVideo
import Foundation
@testable import IchorMetal
import Metal
import QuartzCore
import XCTest

@MainActor final class LayerTests: XCTestCase {
    func testGlyphCacheUsesTheShapedFaceAndExactSize() throws {
        let atlas = GlyphAtlas(device: MetalContext.shared.device)
        let regular = atlas.ctFont(role: .regular, size: 18)
        let larger = atlas.ctFont(role: .regular, size: 18.04)
        let bold = atlas.ctFont(role: .bold, size: 18)
        let missing = atlas.ctFont(role: .named("Missing-Example-Face"), size: 18)
        XCTAssertEqual(CTFontGetSize(larger), 18.04, accuracy: 0.001)
        XCTAssertEqual(missing, bold)
        var letter: UniChar = 65
        var glyph: CGGlyph = 0
        XCTAssertTrue(CTFontGetGlyphsForCharacters(regular, &letter, &glyph, 1))
        for font in [regular, larger, bold, missing, regular] {
            let entry = try XCTUnwrap(atlas.chromeGlyph(font: font, scale: 2, glyph: glyph, phase: 0))
            XCTAssertGreaterThan(entry.width, 0)
        }
        XCTAssertEqual(atlas.uploadCount, 3)
    }

    func testTruncationNeverDrawsThroughNeighboringControls() {
        let layer = RetainedLayer(clipRect: .zero, scale: 3)
        for width: CGFloat in [-17, 0, 1, 10] {
            XCTAssertEqual(layer.drawText("Toolbar", at: .zero, size: 19, color: .white, maxWidth: width), 0)
            XCTAssertTrue(layer.glyphs.isEmpty)
        }
        let address = "misleading.unusually-long-subdomain.example.org"
        let width = layer.drawText(address, at: .zero, size: 15, color: .white, maxWidth: 124, truncation: .start)
        XCTAssertGreaterThan(width, 95)
        XCTAssertLessThanOrEqual(width, 124)
        XCTAssertFalse(layer.glyphs.isEmpty)
    }

    func testPreviewsBreakLongRunsAndKeepGlyphClusters() {
        for title in ["oneverylongdomain.example.org", "東海道新幹線", "e\u{301}❤️👩‍🚀👨🏿‍🦯🇨🇦"] {
            let lines = RetainedLayer.wrappedLines(title, width: 12, size: 15, limit: 3)
            XCTAssertEqual(lines.count, 3)
            XCTAssertFalse(lines.contains(""))
            XCTAssertEqual(lines.flatMap(Array.init), Array(title))
        }
        XCTAssertEqual(RetainedLayer.wrappedLines("A short label", width: 0, size: 15, limit: 3), [])
    }

    func testTransactionalPresentationAndOffscreenReadbackShareSlots() throws {
        let surface = CAMetalLayer()
        surface.device = MetalContext.shared.device
        surface.drawableSize = CGSize(width: 4, height: 4)
        surface.presentsWithTransaction = true
        let renderer = MetalRenderer()
        let frame = RetainedLayer(clipRect: CGRect(x: 0, y: 0, width: 4, height: 4), scale: 1)
        let finished = DispatchSemaphore(value: 0)
        for index in 0..<8 {
            let white = index.isMultiple(of: 2)
            frame.clear(clipRect: frame.clipRect, scale: 1)
            frame.fillRect(frame.clipRect, color: white ? .white : .black)
            autoreleasepool {
                CATransaction.begin()
                XCTAssertTrue(renderer.render(layers: [frame], to: surface) { _, _ in finished.signal() })
                CATransaction.commit()
                CATransaction.flush()
            }
            let pixels = try XCTUnwrap(renderer.renderOffscreenBGRA(layers: [frame], width: 4, height: 4))
            XCTAssertEqual(pixels, Data((0..<64).map { white || $0 % 4 == 3 ? 255 : 0 }))
            XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        }
    }

    func testDismissingSurfaceWhileFrameIsInFlight() throws {
        let context = MetalContext.shared
        let surface = CAMetalLayer()
        surface.device = context.device
        surface.drawableSize = CGSize(width: 8, height: 8)
        let event = try XCTUnwrap(context.device.makeSharedEvent())
        let wait = try XCTUnwrap(context.queue.makeCommandBuffer())
        wait.encodeWaitForEvent(event, value: 1)
        wait.commit()

        // Dismissing a sheet can release its renderer before GPU completion.
        let completed = DispatchSemaphore(value: 0)
        weak var owner: MetalRenderer?
        autoreleasepool {
            let renderer = MetalRenderer()
            owner = renderer
            XCTAssertTrue(renderer.render(layers: [], to: surface) { _, _ in completed.signal() })
        }
        XCTAssertNil(owner)
        XCTAssertEqual(completed.wait(timeout: .now()), .timedOut)
        event.signaledValue = 1
        XCTAssertEqual(completed.wait(timeout: .now() + 5), .success)
    }

    func testRetainedVideoOwnsItsBackingUntilCleared() async throws {
        let options = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        var pixels: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_32BGRA, options, &pixels), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixels)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        memset(CVPixelBufferGetBaseAddress(buffer), 255, CVPixelBufferGetBytesPerRow(buffer) * 8)
        XCTAssertEqual(CVPixelBufferUnlockBaseAddress(buffer, []), kCVReturnSuccess)
        let rect = CGRect(x: 0, y: 0, width: 2, height: 2)
        let layer = RetainedLayer(clipRect: rect, scale: 1)
        weak var owner: VideoTextureCache?
        try autoreleasepool {
            let cache = try XCTUnwrap(VideoTextureCache())
            owner = cache
            let frame = try XCTUnwrap(cache.frame(buffer))
            layer.drawImage(frame, in: rect)
        }
        XCTAssertNotNil(owner, "The decoder can stop before a retained frame is submitted")
        XCTAssertEqual(layer.videoFrames.count, 1)
        let renderer = MetalRenderer()
        let data = renderer.renderOffscreenBGRA(layers: [layer], width: 2, height: 2)
        XCTAssertEqual(data, Data(repeating: 255, count: 16))

        // Stop playback after submission while the GPU is still busy. A
        // queued wait makes that overlap independent of machine speed.
        let context = MetalContext.shared
        let surface = CAMetalLayer()
        surface.device = context.device
        surface.drawableSize = rect.size
        let event = try XCTUnwrap(context.device.makeSharedEvent())
        let wait = try XCTUnwrap(context.queue.makeCommandBuffer())
        wait.encodeWaitForEvent(event, value: 1)
        wait.commit()
        XCTAssertTrue(renderer.render(layers: [layer], to: surface))
        layer.clear(clipRect: rect, scale: 1)
        XCTAssertTrue(layer.videoFrames.isEmpty)
        XCTAssertNotNil(owner, "The submitted frame still needs its cache")
        event.signaledValue = 1
        for _ in 0..<100 where owner != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(owner, "The last completed frame must release the pool")
    }
}
