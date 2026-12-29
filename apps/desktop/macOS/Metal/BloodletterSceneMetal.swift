import Foundation
import Metal
import simd

extension BloodletterScene {
    /// Uploads all new 8-bit glyph masks into the shared Metal R8Unorm atlas (once per epoch).
    @MainActor func uploadMasks(session: UUID, atlas: GlyphAtlas) {
        if atlas.hasUploaded(session: session, epoch: epoch) { return }
        if resetAtlas { atlas.evict(session: session) }
        for m in newMasks where m.width > 0 && m.height > 0 {
            m.coverage.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                _ = atlas.insertBloodletterMask(session: session, epoch: epoch, maskID: m.maskID,
                                                width: Int(m.width), height: Int(m.height), coverage: base)
            }
        }
        atlas.markUploaded(session: session, epoch: epoch)
    }

    /// Emits visible primitives for device viewport `[originX, originY]` scrolled by `scrollYPx`
    /// into a `RetainedLayer` in exact `Scene.band` z-order.
    @MainActor func populate(layer: RetainedLayer, session: UUID, originPx: CGPoint, scrollYPx: Int,
                             viewportHeightPx: Int, pictures: [UInt32: MTLTexture],
                             atlas: GlyphAtlas = MetalContext.shared.atlas, zoom: CGFloat = 1.0) {
        uploadMasks(session: session, atlas: atlas)

        let top = scrollYPx - 128
        let bottom = scrollYPx + viewportHeightPx + 128
        let ox = Int(originPx.x.rounded())
        let oy = Int(originPx.y.rounded()) - scrollYPx
        let z = Float(zoom)

        let paperH = max(viewportHeightPx, Int((Float(pixelHeight) * z).rounded()))
        layer.fillDeviceRect(x: ox, y: Int(originPx.y.rounded()),
                             w: max(Int((Float(pixelWidth) * z).rounded()), Int(layer.clipRect.width * layer.scale)),
                             h: paperH, rgb: paperRGB)

        for r in bgRects {
            let ry = Int((Float(r.y) * z).rounded()), rh = max(1, Int((Float(r.h) * z).rounded()))
            if ry + rh < top || ry > bottom { continue }
            layer.fillDeviceRect(x: ox + Int((Float(r.x) * z).rounded()), y: oy + ry,
                                 w: max(1, Int((Float(r.w) * z).rounded())), h: rh, rgb: r.rgb)
        }

        for p in plates {
            let py = Int((Float(p.y) * z).rounded()), ph = max(1, Int((Float(p.h) * z).rounded()))
            if py + ph < top || py > bottom { continue }
            if let tex = pictures[p.pictureID] {
                layer.drawDeviceImage(tex, x: ox + Int((Float(p.x) * z).rounded()), y: oy + py,
                                      w: max(1, Int((Float(p.w) * z).rounded())), h: ph)
            }
        }

        for r in inlineBgRects {
            let ry = Int((Float(r.y) * z).rounded()), rh = max(1, Int((Float(r.h) * z).rounded()))
            if ry + rh < top || ry > bottom { continue }
            layer.fillDeviceRect(x: ox + Int((Float(r.x) * z).rounded()), y: oy + ry,
                                 w: max(1, Int((Float(r.w) * z).rounded())), h: rh, rgb: r.rgb)
        }

        for g in glyphs {
            let gy = Int((Float(g.y) * z).rounded()), gh = max(1, Int((Float(g.h) * z).rounded()))
            if gy + gh < top || gy > bottom { continue }
            guard let entry = atlas.bloodletterEntry(session: session, epoch: epoch, maskID: g.maskID) else { continue }
            layer.appendGlyph(GlyphInstance(
                rect: SIMD4(Float(ox) + Float(g.x) * z, Float(oy) + Float(g.y) * z, Float(g.w) * z, Float(g.h) * z),
                uv: entry.uv, color: RGBA(hex: g.rgb).vec
            ), linear: false)
        }

        for r in fgRects {
            let ry = Int((Float(r.y) * z).rounded()), rh = max(1, Int((Float(r.h) * z).rounded()))
            if ry + rh < top || ry > bottom { continue }
            layer.fillDeviceRect(x: ox + Int((Float(r.x) * z).rounded()), y: oy + ry,
                                 w: max(1, Int((Float(r.w) * z).rounded())), h: rh, rgb: r.rgb)
        }
    }
}
