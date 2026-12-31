import CoreGraphics
import Foundation
import Metal
import QuartzCore
import simd

/// Submits retained chrome + document layers to a CAMetalLayer using typed
/// instanced batches and triple-buffered shared MTLBuffers for bounded in-flight work.
@MainActor public final class MetalRenderer {
    private static let maxInFlight = 3

    private let context: MetalContext
    private let inFlight = DispatchSemaphore(value: maxInFlight)
    private var slot = 0

    private var rectBufs: [MTLBuffer?] = [nil, nil, nil]
    private var glyphBufs: [MTLBuffer?] = [nil, nil, nil]
    private var imageBufs: [MTLBuffer?] = [nil, nil, nil]

    public init(context: MetalContext = .shared) {
        self.context = context
    }

    private func ensureBuffer(_ slotBufs: inout [MTLBuffer?], slot: Int, bytes: Int, label: String) -> MTLBuffer? {
        let needed = max(4096, bytes)
        if let existing = slotBufs[slot], existing.length >= needed { return existing }
        let cap = max(needed, (slotBufs[slot]?.length ?? 4096) * 2)
        let buf = context.device.makeBuffer(length: cap, options: .storageModeShared)
        #if targetEnvironment(simulator)
        if let buf { context.allocated?(buf) }
        #endif
        buf?.label = "\(label)[\(slot)]"
        slotBufs[slot] = buf
        return buf
    }

    /// Renders all layers into `metalLayer`'s next drawable.
    @discardableResult
    public func render(layers: [RetainedLayer], to metalLayer: CAMetalLayer, clearColor: RGBA = RGBA(hex: 0x06090C),
                       completed: (@Sendable (CFTimeInterval, CFTimeInterval) -> Void)? = nil) -> Bool {
        let width = Int(metalLayer.drawableSize.width)
        let height = Int(metalLayer.drawableSize.height)
        guard width > 0, height > 0 else { return false }

        #if targetEnvironment(simulator)
        let waitStart = DispatchTime.now().uptimeNanoseconds
        #endif
        inFlight.wait()
        #if targetEnvironment(simulator)
        let drawableStart = DispatchTime.now().uptimeNanoseconds
        #endif
        guard let drawable = metalLayer.nextDrawable() else {
            inFlight.signal()
            return false
        }

        let encodeStart = DispatchTime.now().uptimeNanoseconds
        #if targetEnvironment(simulator)
        context.stats.lastInFlightWaitUs = Double(drawableStart - waitStart) / 1e3
        context.stats.lastDrawableWaitUs = Double(encodeStart - drawableStart) / 1e3
        #endif
        guard let cb = encode(layers: layers, target: drawable.texture, width: width, height: height,
                              clearColor: clearColor) else {
            inFlight.signal()
            return false
        }
        // The command owns its permit. The surface and renderer can go
        // away before the GPU finishes, while the semaphore is in use.
        cb.addCompletedHandler { [context, inFlight] finished in
            inFlight.signal()
            completed?(finished.gpuStartTime, finished.gpuEndTime)
            let gpuUs = (finished.gpuEndTime - finished.gpuStartTime) * 1e6
            Task { @MainActor in
                if gpuUs.isFinite && gpuUs >= 0 { context.stats.lastGpuUs = gpuUs }
            }
        }
        if metalLayer.presentsWithTransaction {
            // The caller needs the new pixels and layer geometry to appear
            // together. Join its current transaction on this thread.
            cb.commit()
            cb.waitUntilScheduled()
            guard cb.status != .error else { return false }
            drawable.present()
        } else {
            // A static surface may have no further transactions for minutes.
            cb.present(drawable)
            cb.commit()
        }
        context.stats.lastCpuEncodeUs = Double(DispatchTime.now().uptimeNanoseconds - encodeStart) / 1e3
        context.stats.framesSubmitted += 1
        context.stats.totalAtlasUploads = context.atlas.uploadCount
        return true
    }

    /// Renders layers synchronously to an offscreen RGBA/RGB pixel buffer for deterministic GPU vs
    /// software equivalence testing and preview snapshots.
    public func renderOffscreen(layers: [RetainedLayer], width: Int, height: Int, clearColor: RGBA = RGBA(hex: 0x06090C)) -> CGImage? {
        guard let bgra = renderOffscreenBGRA(layers: layers, width: width, height: height, clearColor: clearColor) else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let provider = CGDataProvider(data: bgra as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    public func renderOffscreenBGRA(layers: [RetainedLayer], width: Int, height: Int, clearColor: RGBA = RGBA(hex: 0x06090C)) -> Data? {
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let tex = context.device.makeTexture(descriptor: desc) else { return nil }
        #if targetEnvironment(simulator)
        context.allocated?(tex)
        #endif
        inFlight.wait()
        guard let cb = encode(layers: layers, target: tex, width: width, height: height,
                              clearColor: clearColor) else {
            inFlight.signal()
            return nil
        }
        cb.commit()
        cb.waitUntilCompleted()
        inFlight.signal()
        guard cb.status == .completed else { return nil }
        var out = Data(count: width * height * 4)
        out.withUnsafeMutableBytes { raw in
            tex.getBytes(raw.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return out
    }

    private func encode(layers: [RetainedLayer], target: MTLTexture, width: Int, height: Int,
                        clearColor: RGBA) -> MTLCommandBuffer? {
        let s = slot
        var totalRects = 0, totalGlyphs = 0, totalImages = 0
        for layer in layers {
            totalRects += layer.rects.count
            totalGlyphs += layer.glyphs.count
            totalImages += layer.images.count
        }

        let rBuf = ensureBuffer(&rectBufs, slot: s, bytes: totalRects * MemoryLayout<RectInstance>.stride, label: "Ichor.RectInstances")
        let gBuf = ensureBuffer(&glyphBufs, slot: s, bytes: totalGlyphs * MemoryLayout<GlyphInstance>.stride, label: "Ichor.GlyphInstances")
        let iBuf = ensureBuffer(&imageBufs, slot: s, bytes: totalImages * MemoryLayout<ImageInstance>.stride, label: "Ichor.ImageInstances")
        guard let rBuf, let gBuf, let iBuf, let cb = context.queue.makeCommandBuffer() else { return nil }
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
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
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
                        enc.setRenderPipelineState(context.pipelines.rect)
                        activePSO = .rect
                        enc.setVertexBuffer(rBuf, offset: 0, index: 0)
                    }
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                                       instanceCount: range.count, baseInstance: rBase[li] + range.lowerBound)
                    draws += 1

                case .glyphs(let range, let linear, let texture):
                    guard !range.isEmpty else { continue }
                    if activePSO != .glyph {
                        enc.setRenderPipelineState(context.pipelines.glyph)
                        activePSO = .glyph
                        enc.setVertexBuffer(gBuf, offset: 0, index: 0)
                    }
                    let atlasID = ObjectIdentifier(texture)
                    if activeTexID != atlasID {
                        enc.setFragmentTexture(texture, index: 0)
                        activeTexID = atlasID
                    }
                    let samp = linear ? context.linearSampler : context.nearestSampler
                    let sampID = ObjectIdentifier(samp)
                    if activeSamplerID != sampID {
                        enc.setFragmentSamplerState(samp, index: 0)
                        activeSamplerID = sampID
                    }
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                                       instanceCount: range.count, baseInstance: gBase[li] + range.lowerBound)
                    draws += 1

                case .image(let idx, let tex):
                    if activePSO != .image {
                        enc.setRenderPipelineState(context.pipelines.image)
                        activePSO = .image
                        enc.setVertexBuffer(iBuf, offset: 0, index: 0)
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
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                                       instanceCount: 1, baseInstance: iBase[li] + idx)
                    draws += 1
                }
            }
        }

        enc.endEncoding()
        for layer in layers where !layer.videoFrames.isEmpty {
            let frames = layer.videoFrames
            cb.addCompletedHandler { _ in withExtendedLifetime(frames) {} }
        }
        // Each permit corresponds to the oldest slot on the one FIFO queue.
        // A failed encode returns its permit without consuming a slot.
        slot = (slot + 1) % Self.maxInFlight
        context.stats.lastDrawCalls = draws
        context.stats.lastRectCount = totalRects
        context.stats.lastGlyphCount = totalGlyphs
        context.stats.lastImageCount = totalImages
        return cb
    }
}
