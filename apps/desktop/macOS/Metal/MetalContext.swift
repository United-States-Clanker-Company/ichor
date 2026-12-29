import CoreVideo
import Foundation
import Metal
import QuartzCore
import simd

/// Shared GPU state, compiled Option C pipelines (Rect/SDF, Glyph R8, Image RGBA), video texture
/// cache, and frame telemetry for every Ichor window.
@MainActor final class MetalContext {
    static let shared = MetalContext()

    struct FrameStats: Sendable {
        var framesSubmitted: UInt64 = 0
        var lastCpuEncodeUs: Double = 0
        var lastGpuUs: Double = 0
        var lastDrawCalls: Int = 0
        var lastRectCount: Int = 0
        var lastGlyphCount: Int = 0
        var lastImageCount: Int = 0
        var totalAtlasUploads: UInt64 = 0
    }

    let device: MTLDevice
    let queue: MTLCommandQueue
    let rectPSO: MTLRenderPipelineState
    let glyphPSO: MTLRenderPipelineState
    let imagePSO: MTLRenderPipelineState
    let nearestSampler: MTLSamplerState
    let linearSampler: MTLSamplerState
    let atlas: GlyphAtlas
    private(set) var videoTextureCache: CVMetalTextureCache?
    var stats = FrameStats()

    private var archiveURL: URL?

    private init() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            fatalError("Ichor requires a Metal-capable GPU.")
        }
        self.device = device
        self.queue = queue

        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("org.ichor.browser", isDirectory: true)
        if let cacheDir {
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            archiveURL = cacheDir.appendingPathComponent("shaders-v1.metallib")
        }

        let shaderValidation = ProcessInfo.processInfo.environment["MTL_SHADER_VALIDATION"] != nil
        var binaryArchive: MTLBinaryArchive?
        if !shaderValidation, let url = archiveURL, FileManager.default.fileExists(atPath: url.path) {
            let desc = MTLBinaryArchiveDescriptor()
            desc.url = url
            binaryArchive = try? device.makeBinaryArchive(descriptor: desc)
        }

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        } catch {
            fatalError("Failed to compile Ichor Metal shaders: \(error)")
        }

        func makePSO(_ label: String, _ vs: String, _ fs: String) -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.label = label
            desc.vertexFunction = library.makeFunction(name: vs)
            desc.fragmentFunction = library.makeFunction(name: fs)
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            if let binaryArchive { desc.binaryArchives = [binaryArchive] }
            do {
                return try device.makeRenderPipelineState(descriptor: desc)
            } catch {
                fatalError("Failed to create Metal pipeline \(vs)/\(fs): \(error)")
            }
        }

        self.rectPSO = makePSO("Ichor.RectPSO", "ichor_rect_vs", "ichor_rect_fs")
        self.glyphPSO = makePSO("Ichor.GlyphPSO", "ichor_glyph_vs", "ichor_glyph_fs")
        self.imagePSO = makePSO("Ichor.ImagePSO", "ichor_image_vs", "ichor_image_fs")

        if !shaderValidation, binaryArchive == nil, let url = archiveURL {
            Task.detached(priority: .utility) { [device, library] in
                guard let arch = try? device.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor()) else { return }
                for (vs, fs) in [("ichor_rect_vs", "ichor_rect_fs"), ("ichor_glyph_vs", "ichor_glyph_fs"), ("ichor_image_vs", "ichor_image_fs")] {
                    let desc = MTLRenderPipelineDescriptor()
                    desc.vertexFunction = library.makeFunction(name: vs)
                    desc.fragmentFunction = library.makeFunction(name: fs)
                    desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                    desc.colorAttachments[0].isBlendingEnabled = true
                    desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                    desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                    desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                    desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                    try? arch.addRenderPipelineFunctions(descriptor: desc)
                }
                try? arch.serialize(to: url)
            }
        }

        let nearDesc = MTLSamplerDescriptor()
        nearDesc.minFilter = .nearest
        nearDesc.magFilter = .nearest
        nearDesc.sAddressMode = .clampToEdge
        nearDesc.tAddressMode = .clampToEdge
        self.nearestSampler = device.makeSamplerState(descriptor: nearDesc)!

        let linDesc = MTLSamplerDescriptor()
        linDesc.minFilter = .linear
        linDesc.magFilter = .linear
        linDesc.sAddressMode = .clampToEdge
        linDesc.tAddressMode = .clampToEdge
        self.linearSampler = device.makeSamplerState(descriptor: linDesc)!

        self.atlas = GlyphAtlas(device: device)

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.videoTextureCache = cache
    }

    func makeTexture(from cgImage: CGImage) -> MTLTexture? {
        let w = cgImage.width, h = cgImage.height
        guard w > 0, h > 0, w <= 16384, h <= 16384 else { return nil }
        let bytesPerRow = w * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: pixels, bytesPerRow: bytesPerRow)
        return tex
    }

    func makeTexture(rgb: Data, width: Int, height: Int) -> MTLTexture? {
        guard width > 0, height > 0, width <= 16384, height <= 16384, rgb.count == width * height * 3 else { return nil }
        let count = width * height
        var bgra = [UInt8](repeating: 255, count: count * 4)
        rgb.withUnsafeBytes { srcRaw in
            let src = srcRaw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                let s = i * 3, d = i * 4
                bgra[d] = src[s + 2]     // B
                bgra[d + 1] = src[s + 1] // G
                bgra[d + 2] = src[s]     // R
                bgra[d + 3] = 255        // A
            }
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bgra, bytesPerRow: width * 4)
        return tex
    }

    /// Programmatic Apple GPU Frame Capture (.gputrace) when MTL_CAPTURE_ENABLED=1.
    func startCapture(to url: URL) -> Bool {
        let manager = MTLCaptureManager.shared()
        guard manager.supportsDestination(.gpuTraceDocument) else { return false }
        try? FileManager.default.removeItem(at: url)
        let desc = MTLCaptureDescriptor()
        desc.captureObject = device
        desc.destination = .gpuTraceDocument
        desc.outputURL = url
        do {
            try manager.startCapture(with: desc)
            return true
        } catch {
            return false
        }
    }

    func stopCapture() {
        let manager = MTLCaptureManager.shared()
        if manager.isCapturing { manager.stopCapture() }
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ViewportUniform {
        float2 size;
        float2 offset;
    };

    constant float2 kQuad[4] = { float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 1) };

    inline float sdRoundedBox(float2 p, float2 b, float r) {
        float2 q = abs(p) - b + r;
        return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    }

    // --- 1. Analytical SDF Rounded Rect / Gradient / Border / Soft Shadow ---
    struct RectInstance {
        float4 rect;        // x, y, w, h (device px)
        float4 color0;      // RGBA start (or shadow color when flags==2)
        float4 color1;      // RGBA end
        float4 borderColor; // RGBA border
        float4 params;      // x=radius, y=borderWidth, z=shadowBlur, w=flags (0=vertGrad, 1=horizGrad, 2=shadow)
    };

    struct RectOut {
        float4 pos [[position]];
        float2 localPos;
        float2 size;
        float4 color0;
        float4 color1;
        float4 borderColor;
        float4 params;
    };

    vertex RectOut ichor_rect_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                                 constant RectInstance* inst [[buffer(0)]],
                                 constant ViewportUniform& vp [[buffer(1)]]) {
        RectInstance u = inst[iid];
        float pad = u.params.w > 1.5 ? u.params.z * 2.0 : 0.0;
        float2 origin = u.rect.xy + vp.offset - float2(pad);
        float2 totalSize = u.rect.zw + float2(pad * 2.0);
        float2 corner = kQuad[vid];
        float2 pos = origin + corner * totalSize;
        float2 ndc = (pos / vp.size) * 2.0 - 1.0;
        ndc.y = -ndc.y;
        RectOut o;
        o.pos = float4(ndc, 0.0, 1.0);
        o.localPos = corner * totalSize - float2(pad);
        o.size = u.rect.zw;
        o.color0 = u.color0;
        o.color1 = u.color1;
        o.borderColor = u.borderColor;
        o.params = u.params;
        return o;
    }

    fragment float4 ichor_rect_fs(RectOut in [[stage_in]]) {
        float r = min(in.params.x, min(in.size.x, in.size.y) * 0.5);
        float bw = in.params.y;
        int mode = int(in.params.w + 0.5);
        if (mode == 2) {
            float blur = max(in.params.z, 1.0);
            float d = sdRoundedBox(in.localPos - in.size * 0.5, in.size * 0.5, r);
            float a = exp(-max(d, 0.0) * max(d, 0.0) / (blur * blur * 0.5)) * smoothstep(blur * 2.0, -1.0, d);
            return float4(in.color0.rgb, in.color0.a * clamp(a, 0.0, 1.0));
        }
        float t = mode == 1
            ? clamp(in.localPos.x / max(in.size.x, 1.0), 0.0, 1.0)
            : clamp(in.localPos.y / max(in.size.y, 1.0), 0.0, 1.0);
        float4 fill = mix(in.color0, in.color1, t);
        if (r <= 0.0 && bw <= 0.0) return fill;
        float d = sdRoundedBox(in.localPos - in.size * 0.5, in.size * 0.5, r);
        float aa = clamp(0.5 - d, 0.0, 1.0);
        if (bw > 0.0) {
            float inner = clamp(0.5 - (d + bw), 0.0, 1.0);
            float4 blended = float4(mix(in.borderColor.rgb, fill.rgb, inner), mix(in.borderColor.a, fill.a, inner));
            if (fill.a < 0.001) {
                return float4(in.borderColor.rgb, in.borderColor.a * aa * (1.0 - inner));
            }
            return float4(blended.rgb, blended.a * aa);
        }
        return float4(fill.rgb, fill.a * aa);
    }

    // --- 2. R8Unorm Glyph / Coverage Atlas Quad ---
    struct GlyphInstance {
        float4 rect;   // x, y, w, h (device px)
        float4 uv;     // u0, v0, u1, v1
        float4 color;  // RGBA
    };

    struct GlyphOut {
        float4 pos [[position]];
        float2 uv;
        float4 color;
    };

    vertex GlyphOut ichor_glyph_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                                   constant GlyphInstance* inst [[buffer(0)]],
                                   constant ViewportUniform& vp [[buffer(1)]]) {
        GlyphInstance g = inst[iid];
        float2 corner = kQuad[vid];
        float2 pos = g.rect.xy + vp.offset + corner * g.rect.zw;
        float2 ndc = (pos / vp.size) * 2.0 - 1.0;
        ndc.y = -ndc.y;
        GlyphOut o;
        o.pos = float4(ndc, 0.0, 1.0);
        o.uv = mix(g.uv.xy, g.uv.zw, corner);
        o.color = g.color;
        return o;
    }

    fragment float4 ichor_glyph_fs(GlyphOut in [[stage_in]],
                                   texture2d<float> atlas [[texture(0)]],
                                   sampler samp [[sampler(0)]]) {
        float cov = atlas.sample(samp, in.uv).r;
        return float4(in.color.rgb, in.color.a * cov);
    }

    // --- 3. Textured Image / Video Frame Quad with optional rounded-corner AA ---
    struct ImageInstance {
        float4 rect;   // x, y, w, h (device px)
        float4 uv;     // u0, v0, u1, v1
        float4 tint;   // RGBA multiplier
        float4 params; // x=cornerRadius, y=premultiplied (1=yes,0=no), z=0, w=0
    };

    struct ImageOut {
        float4 pos [[position]];
        float2 localPos;
        float2 size;
        float2 uv;
        float4 tint;
        float4 params;
    };

    vertex ImageOut ichor_image_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                                   constant ImageInstance* inst [[buffer(0)]],
                                   constant ViewportUniform& vp [[buffer(1)]]) {
        ImageInstance im = inst[iid];
        float2 corner = kQuad[vid];
        float2 pos = im.rect.xy + vp.offset + corner * im.rect.zw;
        float2 ndc = (pos / vp.size) * 2.0 - 1.0;
        ndc.y = -ndc.y;
        ImageOut o;
        o.pos = float4(ndc, 0.0, 1.0);
        o.localPos = corner * im.rect.zw;
        o.size = im.rect.zw;
        o.uv = mix(im.uv.xy, im.uv.zw, corner);
        o.tint = im.tint;
        o.params = im.params;
        return o;
    }

    fragment float4 ichor_image_fs(ImageOut in [[stage_in]],
                                   texture2d<float> tex [[texture(0)]],
                                   sampler samp [[sampler(0)]]) {
        float4 c = tex.sample(samp, in.uv);
        float a = c.a * in.tint.a;
        float3 rgb = in.params.y > 0.5 && c.a > 0.001 ? (c.rgb / c.a) * in.tint.rgb : c.rgb * in.tint.rgb;
        float r = min(in.params.x, min(in.size.x, in.size.y) * 0.5);
        if (r > 0.0) {
            float d = sdRoundedBox(in.localPos - in.size * 0.5, in.size * 0.5, r);
            a *= clamp(0.5 - d, 0.0, 1.0);
        }
        return float4(rgb, a);
    }
    """
}
