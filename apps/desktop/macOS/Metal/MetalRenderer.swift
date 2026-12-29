import CoreGraphics
import Foundation
import Metal
import QuartzCore
import simd

/// Submits retained chrome + document layers to a window's CAMetalLayer using Option C typed
/// instanced batches and triple-buffered shared MTLBuffers for 120 Hz zero-stall rendering.
@MainActor final class MetalRenderer {
    private static let maxInFlight = 3

    private let context: MetalContext
    private let inFlight = DispatchSemaphore(value: maxInFlight)
    private var slot = 0

    private var rectBufs: [MTLBuffer?] = [nil, nil, nil]
    private var glyphBufs: [MTLBuffer?] = [nil, nil, nil]
    private var imageBufs: [MTLBuffer?] = [nil, nil, nil]

    init(context: MetalContext = .shared) {
        self.context = context
    }

    private func ensureBuffer(_ slotBufs: inout [MTLBuffer?], slot: Int, bytes: Int, label: String) -> MTLBuffer? {
        let needed = max(4096, bytes)
        if let existing = slotBufs[slot], existing.length >= needed { return existing }
        let cap = max(needed, (slotBufs[slot]?.length ?? 4096) * 2)
        let buf = context.device.makeBuffer(length: cap, options: .storageModeShared)
        buf?.label = "\(label)[\(slot)]"
        slotBufs[slot] = buf
        return buf
    }

    /// Renders all layers into `metalLayer`'s next drawable.
    @discardableResult
    func render(layers: [RetainedLayer], to metalLayer: CAMetalLayer, clearColor: RGBA = .ink, synchronous: Bool = false) -> Bool {
        let width = Int(metalLayer.drawableSize.width)
        let height = Int(metalLayer.drawableSize.height)
        guard width > 0, height > 0 else { return false }

        inFlight.wait()
        metalLayer.presentsWithTransaction = synchronous
        guard let drawable = metalLayer.nextDrawable() else {
            inFlight.signal()
            return false
        }

        let encodeStart = DispatchTime.now().uptimeNanoseconds
        let s = slot
        slot = (slot + 1) % Self.maxInFlight

        var committedCB: MTLCommandBuffer?
        let ok = encode(layers: layers, target: drawable.texture, width: width, height: height,
                        slot: s, clearColor: clearColor) { [weak self] cb in
            committedCB = cb
            if !synchronous { cb.present(drawable) }
            cb.addCompletedHandler { [weak self] finished in
                let gpuUs = (finished.gpuEndTime - finished.gpuStartTime) * 1e6
                Task { @MainActor [weak self] in
                    if let self, gpuUs.isFinite && gpuUs >= 0 { self.context.stats.lastGpuUs = gpuUs }
                }
                self?.inFlight.signal()
            }
        }
        if !ok {
            inFlight.signal()
            return false
        }
        if synchronous, let cb = committedCB {
            cb.waitUntilScheduled()
            drawable.present()
        }
        context.stats.lastCpuEncodeUs = Double(DispatchTime.now().uptimeNanoseconds - encodeStart) / 1e3
        context.stats.framesSubmitted += 1
        context.stats.totalAtlasUploads = context.atlas.uploadCount
        return true
    }

    /// Renders layers synchronously to an offscreen RGBA/RGB pixel buffer for deterministic GPU vs
    /// software equivalence testing and tab preview snapshots (zero WebKit!).
    func renderOffscreen(layers: [RetainedLayer], width: Int, height: Int, clearColor: RGBA = .ink) -> CGImage? {
        guard let bgra = renderOffscreenBGRA(layers: layers, width: width, height: height, clearColor: clearColor) else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let provider = CGDataProvider(data: bgra as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    func renderOffscreenBGRA(layers: [RetainedLayer], width: Int, height: Int, clearColor: RGBA = .ink) -> Data? {
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let tex = context.device.makeTexture(descriptor: desc) else { return nil }
        inFlight.wait()
        let s = slot
        slot = (slot + 1) % Self.maxInFlight
        var committedCB: MTLCommandBuffer?
        let ok = encode(layers: layers, target: tex, width: width, height: height, slot: s, clearColor: clearColor) { cb in
            committedCB = cb
        }
        if !ok { inFlight.signal(); return nil }
        committedCB?.waitUntilCompleted()
        inFlight.signal()
        var out = Data(count: width * height * 4)
        out.withUnsafeMutableBytes { raw in
            tex.getBytes(raw.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return out
    }

    private func encode(layers: [RetainedLayer], target: MTLTexture, width: Int, height: Int, slot s: Int,
                        clearColor: RGBA, finalize: (MTLCommandBuffer) -> Void) -> Bool {
        var totalRects = 0, totalGlyphs = 0, totalImages = 0
        for layer in layers {
            totalRects += layer.rects.count
            totalGlyphs += layer.glyphs.count
            totalImages += layer.images.count
        }

        let rBuf = ensureBuffer(&rectBufs, slot: s, bytes: totalRects * MemoryLayout<RectInstance>.stride, label: "Ichor.RectInstances")
        let gBuf = ensureBuffer(&glyphBufs, slot: s, bytes: totalGlyphs * MemoryLayout<GlyphInstance>.stride, label: "Ichor.GlyphInstances")
        let iBuf = ensureBuffer(&imageBufs, slot: s, bytes: totalImages * MemoryLayout<ImageInstance>.stride, label: "Ichor.ImageInstances")
        guard let rBuf, let gBuf, let iBuf, let cb = context.queue.makeCommandBuffer() else { return false }
        cb.label = "Ichor.Frame"

        let rPtr = rBuf.contents().bindMemory(to: RectInstance.self, capacity: max(1, totalRects))
        let gPtr = gBuf.contents().bindMemory(to: GlyphInstance.self, capacity: max(1, totalGlyphs))
        let iPtr = iBuf.contents().bindMemory(to: ImageInstance.self, capacity: max(1, totalImages))

        var rBase: [Int] = [], gBase: [Int] = [], iBase: [Int] = []
        rBase.reserveCapacity(layers.count); gBase.reserveCapacity(layers.count); iBase.reserveCapacity(layers.count)
        var rOff = 0, gOff = 0, iOff = 0
        for layer in layers {
            rBase.append(rOff)
            if !layer.rects.isEmpty {
                layer.rects.withUnsafeBufferPointer { rPtr.advanced(by: rOff).update(from: $0.baseAddress!, count: $0.count) }
                rOff += layer.rects.count
            }
            gBase.append(gOff)
            if !layer.glyphs.isEmpty {
                layer.glyphs.withUnsafeBufferPointer { gPtr.advanced(by: gOff).update(from: $0.baseAddress!, count: $0.count) }
                gOff += layer.glyphs.count
            }
            iBase.append(iOff)
            if !layer.images.isEmpty {
                layer.images.withUnsafeBufferPointer { iPtr.advanced(by: iOff).update(from: $0.baseAddress!, count: $0.count) }
                iOff += layer.images.count
            }
        }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: Double(clearColor.r), green: Double(clearColor.g), blue: Double(clearColor.b), alpha: Double(clearColor.a))
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return false }
        enc.label = "Ichor.CompositePass"

        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(width), height: Double(height), znear: 0, zfar: 1))
        var draws = 0
        enum ActivePSO { case none, rect, glyph, image }
        var activePSO = ActivePSO.none
        var activeScissor: (Int, Int, Int, Int)?
        var activeTexID: ObjectIdentifier?
        var activeSamplerID: ObjectIdentifier?
        var activeOffset: SIMD2<Float>?

        for (li, layer) in layers.enumerated() where !layer.commands.isEmpty {
            let sc = layer.scale
            let sx = max(0, min(width, Int((layer.clipRect.minX * sc).rounded(.down))))
            let sy = max(0, min(height, Int((layer.clipRect.minY * sc).rounded(.down))))
            let ex = max(sx, min(width, Int((layer.clipRect.maxX * sc).rounded(.up))))
            let ey = max(sy, min(height, Int((layer.clipRect.maxY * sc).rounded(.up))))
            guard ex > sx, ey > sy else { continue }
            let scTuple = (sx, sy, ex - sx, ey - sy)
            if activeScissor == nil || activeScissor! != scTuple {
                enc.setScissorRect(MTLScissorRect(x: sx, y: sy, width: ex - sx, height: ey - sy))
                activeScissor = scTuple
            }

            let off = SIMD2(Float(layer.scrollOffset.x), Float(layer.scrollOffset.y))
            if activeOffset != off {
                var vp = ViewportUniform(size: SIMD2(Float(width), Float(height)), offset: off)
                enc.setVertexBytes(&vp, length: MemoryLayout<ViewportUniform>.stride, index: 1)
                activeOffset = off
            }

            for cmd in layer.commands {
                switch cmd {
                case .rects(let range):
                    guard !range.isEmpty else { continue }
                    if activePSO != .rect {
                        enc.setRenderPipelineState(context.rectPSO)
                        activePSO = .rect
                    }
                    let byteOff = (rBase[li] + range.lowerBound) * MemoryLayout<RectInstance>.stride
                    enc.setVertexBuffer(rBuf, offset: byteOff, index: 0)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: range.count)
                    draws += 1

                case .glyphs(let range, let linear):
                    guard !range.isEmpty else { continue }
                    if activePSO != .glyph {
                        enc.setRenderPipelineState(context.glyphPSO)
                        activePSO = .glyph
                    }
                    let atlasID = ObjectIdentifier(context.atlas.texture)
                    if activeTexID != atlasID {
                        enc.setFragmentTexture(context.atlas.texture, index: 0)
                        activeTexID = atlasID
                    }
                    let samp = linear ? context.linearSampler : context.nearestSampler
                    let sampID = ObjectIdentifier(samp)
                    if activeSamplerID != sampID {
                        enc.setFragmentSamplerState(samp, index: 0)
                        activeSamplerID = sampID
                    }
                    let byteOff = (gBase[li] + range.lowerBound) * MemoryLayout<GlyphInstance>.stride
                    enc.setVertexBuffer(gBuf, offset: byteOff, index: 0)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: range.count)
                    draws += 1

                case .image(let idx, let tex):
                    if activePSO != .image {
                        enc.setRenderPipelineState(context.imagePSO)
                        activePSO = .image
                    }
                    let sampID = ObjectIdentifier(context.linearSampler)
                    if activeSamplerID != sampID {
                        enc.setFragmentSamplerState(context.linearSampler, index: 0)
                        activeSamplerID = sampID
                    }
                    let tid = ObjectIdentifier(tex)
                    if activeTexID != tid {
                        enc.setFragmentTexture(tex, index: 0)
                        activeTexID = tid
                    }
                    let byteOff = (iBase[li] + idx) * MemoryLayout<ImageInstance>.stride
                    enc.setVertexBuffer(iBuf, offset: byteOff, index: 0)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 1)
                    draws += 1
                }
            }
        }

        enc.endEncoding()
        finalize(cb)
        cb.commit()
        context.stats.lastDrawCalls = draws
        context.stats.lastRectCount = totalRects
        context.stats.lastGlyphCount = totalGlyphs
        context.stats.lastImageCount = totalImages
        return true
    }
}
