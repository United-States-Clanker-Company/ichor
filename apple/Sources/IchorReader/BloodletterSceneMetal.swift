import Foundation
import IchorMetal
import Metal
import simd

extension BloodletterScene {
    // Allocate only when a visible glyph needs its mask. Filling the atlas can retire its
    // texture in the middle of a scene. Commands already emitted retain that texture, and
    // subsequent glyphs can repopulate the new atlas from this scene's immutable coverage.
    @MainActor private func maskEntry(_ id: UInt32, session: UUID, atlas: GlyphAtlas) -> GlyphAtlas.Entry? {
        if let cached = atlas.mask(session: session, epoch: epoch, maskID: id) { return cached }
        guard let index = maskIndex[id] else { return nil }
        let mask = newMasks[index]
        return mask.coverage.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return atlas.insertMask(session: session, epoch: epoch, maskID: id,
                                    width: Int(mask.width), height: Int(mask.height), coverage: base)
        }
    }

    /// Emits visible primitives for device viewport `[originX, originY]` scrolled by `scrollYPx`
    /// into a `RetainedLayer` in exact `Scene.band` z-order.
    @MainActor public func populate(layer: RetainedLayer, session: UUID, originPx: CGPoint, scrollYPx: Int,
                             viewportHeightPx: Int, pictures: [UInt32: MTLTexture],
                             atlas: GlyphAtlas = MetalContext.shared.atlas, zoom: CGFloat = 1.0,
                             highlights: [DocumentGeometry.Highlight] = []) {
        if resetAtlas && !atlas.hasUploaded(session: session, scene: identity) { atlas.evict(session: session) }

        let top = scrollYPx - 128
        let bottom = scrollYPx + viewportHeightPx + 128
        let ox = Int(originPx.x.rounded())
        let oy = Int(originPx.y.rounded()) - scrollYPx
        let z = Float(zoom)

        let paperH = max(viewportHeightPx, Int((Float(pixelHeight) * z).rounded()))
        layer.fillDeviceRect(x: ox, y: Int(originPx.y.rounded()),
                             w: max(Int((Float(pixelWidth) * z).rounded()), Int(layer.clipRect.width * layer.scale)),
                             h: paperH, rgb: paperRGB)

        func draw(_ rects: [Rect], onlyInk: Set<UInt32>? = nil) {
            for r in rects {
                let ry = Int((Float(r.y) * z).rounded()), rh = max(1, Int((Float(r.h) * z).rounded()))
                if ry + rh < top || ry > bottom { continue }
                if let onlyInk, !onlyInk.contains(r.rgb) { continue }
                layer.fillDeviceRect(x: ox + Int((Float(r.x) * z).rounded()), y: oy + ry,
                                     w: max(1, Int((Float(r.w) * z).rounded())), h: rh, rgb: r.rgb)
            }
        }

        func visibleRun(_ run: GlyphRun) -> Bool {
            Float(run.bottom) * z >= Float(top - 1) && Float(run.top) * z <= Float(bottom + 1)
        }

        draw(bgRects)

        for p in plates {
            let py = Int((Float(p.y) * z).rounded()), ph = max(1, Int((Float(p.h) * z).rounded()))
            if py + ph < top || py > bottom { continue }
            if let tex = pictures[p.pictureID] {
                layer.drawDeviceImage(tex, x: ox + Int((Float(p.x) * z).rounded()), y: oy + py,
                                      w: max(1, Int((Float(p.w) * z).rounded())), h: ph)
            }
        }

        draw(inlineBgRects)

        // Highlights replace the background, including inline code paper, but
        // never tint the ink. Round both edges so adjacent style runs meet.
        if !highlights.isEmpty {
            let paper = RGBA(hex: paperRGB)
            let dark = paper.r * 0.299 + paper.g * 0.587 + paper.b * 0.114 < 0.5
            let active: UInt32 = dark ? 0x5A2530 : 0xFFD6DE
            let other: UInt32 = dark ? 0x3C3221 : 0xFFF0C9
            let scale = layer.scale
            // A desktop pane may include chrome above the viewport. A retained
            // scrolling layer instead extends beyond its scissor on both sides.
            let limit = scrollYPx + viewportHeightPx
            let minY = Int((layer.clipRect.minY * scale).rounded()) < oy + scrollYPx ? scrollYPx : top
            let maxY = Int((layer.clipRect.maxY * scale).rounded()) > oy + limit ? limit : bottom
            func px(_ point: CGFloat) -> Int { Int((point * zoom * scale).rounded()) }
            var painted = false
            for mark in highlights {
                // Put a picture's outline outside its pixels.
                let rect = mark.picture ? mark.frame.insetBy(dx: -2, dy: -2) : mark.frame
                let y0 = max(minY, px(rect.minY)), y1 = min(maxY, px(rect.maxY))
                guard y1 > y0 else { continue }
                let x0 = max(0, px(rect.minX))
                let x1 = min(Int((CGFloat(pixelWidth) * zoom).rounded()), px(rect.maxX))
                guard x1 > x0 else { continue }
                painted = true
                let color = mark.kind == .other ? other : active
                if mark.kind == .passage || mark.picture {
                    // Keep the full corners in retained geometry. The layer's
                    // scissor clips them after applying the scroll translation.
                    let frame = CGRect(x: CGFloat(ox + x0) / scale, y: CGFloat(oy + y0) / scale,
                                       width: CGFloat(x1 - x0) / scale, height: CGFloat(y1 - y0) / scale)
                    layer.fillRect(frame, color: mark.picture ? .clear : RGBA(hex: color),
                                   radius: mark.picture ? 2 * zoom : 6 * zoom,
                                   borderWidth: mark.picture ? 2 * zoom : 0, borderColor: RGBA(hex: color))
                } else {
                    layer.fillDeviceRect(x: ox + x0, y: oy + y0, w: x1 - x0, h: y1 - y0, rgb: color)
                }
            }
            // BLSC v1 also paints link underlines in the inline background
            // band. Restore the ink rectangles, leaving code paper covered.
            if painted && !inlineBgRects.isEmpty {
                var ink = Set<UInt32>()
                for run in runs where visibleRun(run) {
                    for glyph in glyphs[run.indices] { ink.insert(glyph.rgb) }
                }
                draw(inlineBgRects, onlyInk: ink)
            }
        }

        var visible = [UInt32: GlyphAtlas.Entry](minimumCapacity: min(256, newMasks.count))
        for run in runs where visibleRun(run) {
            for g in glyphs[run.indices] {
                let gy = Int((Float(g.y) * z).rounded()), gh = Int((Float(g.h) * z).rounded())
                if gy + gh < top || gy > bottom { continue }
                let entry: GlyphAtlas.Entry
                if let existing = visible[g.maskID] {
                    entry = existing
                } else {
                    guard let inserted = maskEntry(g.maskID, session: session, atlas: atlas) else { continue }
                    visible[g.maskID] = inserted
                    entry = inserted
                }
                layer.drawMask(entry, rect: SIMD4(Float(ox) + Float(g.x) * z, Float(oy) + Float(g.y) * z,
                                                  Float(g.w) * z, Float(g.h) * z), color: RGBA(hex: g.rgb))
            }
        }
        atlas.markUploaded(session: session, scene: identity)

        draw(fgRects)
    }
}
