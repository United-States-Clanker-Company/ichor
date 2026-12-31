import Foundation
import Metal
import QuartzCore
import simd

/// Shared GPU state, compiled pipelines and frame telemetry for every surface.
@MainActor public final class MetalContext {
    public static let shared = MetalContext()

    public struct FrameStats: Sendable {
        public var framesSubmitted: UInt64 = 0
        #if targetEnvironment(simulator)
        public var lastInFlightWaitUs: Double = 0
        public var lastDrawableWaitUs: Double = 0
        #endif
        public var lastCpuEncodeUs: Double = 0
        public var lastGpuUs: Double = 0
        public var lastDrawCalls: Int = 0
        public var lastRectCount: Int = 0
        public var lastGlyphCount: Int = 0
        public var lastImageCount: Int = 0
        public var totalAtlasUploads: UInt64 = 0
    }

    public var device: MTLDevice { pipelines.device }
    let pipelines: MetalPipelines
    let queue: MTLCommandQueue
    let nearestSampler: MTLSamplerState
    let linearSampler: MTLSamplerState
    public let atlas: GlyphAtlas
    public internal(set) var stats = FrameStats()

    #if targetEnvironment(simulator)
    // Simulator devices may report currentAllocatedSize == 0. Observe only
    // resources owned here, excluding borrowed drawables and video frames.
    public var allocated: ((any MTLResource) -> Void)? {
        didSet { atlas.allocated = allocated }
    }
    public private(set) var startup: [String: Double] = [:]
    #endif

    /// Overlap shader compilation with application and scene startup.
    public static func prepare() {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = MetalPipelines.shared
        }
    }

    private init() {
        #if targetEnvironment(simulator)
        let requested = CACurrentMediaTime()
        #endif
        let pipelines = MetalPipelines.shared
        self.pipelines = pipelines
        let device = pipelines.device
        #if targetEnvironment(simulator)
        let ready = CACurrentMediaTime()
        #endif
        guard let queue = device.makeCommandQueue() else {
            fatalError("Could not create a Metal command queue.")
        }
        self.queue = queue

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

        #if targetEnvironment(simulator)
        startup = ["device": pipelines.deviceMs, "library": pipelines.libraryMs, "shaders": pipelines.shaderMs,
                   "wait": (ready - requested) * 1_000, "queueAndAtlas": (CACurrentMediaTime() - ready) * 1_000]
        #endif
    }

    public func makeTexture(from cgImage: CGImage) -> MTLTexture? {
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
        #if targetEnvironment(simulator)
        allocated?(tex)
        #endif
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: pixels, bytesPerRow: bytesPerRow)
        return tex
    }

    public func makeTexture(rgb: Data, width: Int, height: Int) -> MTLTexture? {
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
        #if targetEnvironment(simulator)
        allocated?(tex)
        #endif
        tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bgra, bytesPerRow: width * 4)
        return tex
    }

    /// Programmatic Apple GPU Frame Capture (.gputrace) when MTL_CAPTURE_ENABLED=1.
    public func startCapture(to url: URL) -> Bool {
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

    public func stopCapture() {
        let manager = MTLCaptureManager.shared()
        if manager.isCapturing { manager.stopCapture() }
    }
}
